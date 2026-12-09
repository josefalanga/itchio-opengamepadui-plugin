extends RefCounted

## Works out the command that starts an installed itch.io game.
##
## butlerd's Launch.GetTargets lists the files it can launch, best first,
## including actions the developer declared in an .itch.toml manifest. For some
## Unity games it only finds the debug stubs (UnityPlayer_s.debug), so files that
## aren't the game itself are skipped. When nothing usable is left, the largest
## executable in the install folder is used.
##
## Windows builds run through the preferred Windows runner installed here
## (umu, else wine, see WindowsRunners). butlerd lists Windows targets only
## when it found a runner itself, and which runners it looks for depends on
## the butler version, so Windows executables are also looked for in the
## folder scan.

const ItchClient := preload("res://plugins/itch/core/itch_client.gd")
const ProgramSearch := preload("res://plugins/itch/core/program_search.gd")
const WindowsRunners := preload("res://plugins/itch/core/windows_runners.gd")

const NATIVE_STRATEGY := "native"
## Programs that run a game file, by dash's name for the kind of file.
## `args_before_file` go between the program and the game file.
const RUNTIMES_BY_FLAVOR := {
	"love": {"command": "love", "label": "LÖVE", "args_before_file": []},
	"jar": {"command": "java", "label": "Java", "args_before_file": ["-jar"]},
}
## Game files the folder scan looks for when there's no executable, and the
## flavor dash would give them.
const RUNTIME_FLAVOR_BY_EXTENSION := {"love": "love", "jar": "jar"}
## How deep into the install folder the fallback scan looks.
const MAX_SCAN_DEPTH := 4
## How files Linux runs directly begin: ELF binaries and scripts. Installs
## can also hold macOS or Windows binaries with the execute bit set.
const LINUX_EXECUTABLE_SIGNATURES: Array[String] = ["\u007fELF", "#!"]
## Windows executables begin with "MZ", and the folder scan finds them by
## this extension (any case).
const WINDOWS_EXECUTABLE_SIGNATURE := "MZ"
const WINDOWS_EXECUTABLE_EXTENSION := "exe"
const SIGNATURE_LENGTH_BYTES := 4
const BUTLER_METADATA_DIR := "/.itch/"
## Not the game itself: shared libraries, Windows binaries, Unity debug stubs,
## and Unity data files that keep their execute bit from the zip.
const NOT_GAME_BINARY_SUFFIXES: Array[String] = [
	".so", ".debug", ".dll", "unity default resources", "unity_builtin_extra",
]
## Not the game either, by how their lowercased file name begins: crash
## reporters, installers and uninstallers that ship next to Windows games.
## UnityCrashHandler64.exe is often larger than the game's own .exe.
const NOT_GAME_EXECUTABLE_NAME_PREFIXES: Array[String] = [
	"unitycrashhandler", "crashpad_handler", "unins", "vc_redist", "vcredist", "dxsetup", "dxwebsetup", "ue4prereqsetup",
]
## Users drop missing shared libraries (libvlc.so.5, ...) here. It lives in
## OpenGamepadUI's data dir, so it survives plugin updates.
const USER_LIBRARY_DIR := ".local/share/opengamepadui/lib"
## Where a launch item records the Windows runner it starts through, "" for
## games that start without one.
const WINDOWS_RUNNER_METADATA_KEY := "windows_runner"
const NO_LAUNCH := {"command": "", "args": []}

var itch: ItchClient
var logger: Logger


func _init(itch_client: ItchClient, owner_logger: Logger) -> void:
	itch = itch_client
	logger = owner_logger


static func user_library_dir() -> String:
	return "/".join([OS.get_environment("HOME"), USER_LIBRARY_DIR])


## The program names in RUNTIMES_BY_FLAVOR, e.g. "java".
static func runtime_commands() -> Array[String]:
	var commands: Array[String] = []
	for runtime in RUNTIMES_BY_FLAVOR.values():
		commands.append(runtime["command"])
	return commands


## Configures a launch item to run the game installed in a butlerd cave.
## The environment is replaced, not merged: a game that moved from wine to
## umu must not keep wine's settings.
func apply_to_item(item: LibraryLaunchItem, cave: Dictionary) -> void:
	var install_folder: String = cave.get("installInfo", {}).get("installFolder", "")
	var game_id := int(cave.get("game", {}).get("id", 0))
	var launch := await resolve(cave.get("id", ""), install_folder, game_id)
	item.cwd = launch.get("cwd", install_folder)
	item.command = launch["command"]
	item.args = launch["args"]
	item.env = launch.get("env", {}).duplicate()
	item.metadata[WINDOWS_RUNNER_METADATA_KEY] = launch.get(WINDOWS_RUNNER_METADATA_KEY, "")
	apply_user_library_path(item)


## Returns {"command": String, "args": Array}, with an empty command when
## nothing launchable was found. Launches through a Windows runner also
## carry the "cwd" and "env" they need, and the runner's name under
## WINDOWS_RUNNER_METADATA_KEY.
func resolve(cave_id: String, install_folder: String, game_id: int) -> Dictionary:
	if install_folder == "":
		return NO_LAUNCH
	var windows_runner := WindowsRunners.find_preferred()
	_log_windows_runner(windows_runner)
	var targets: Variant = await itch.get_launch_targets(cave_id)
	var launch := launch_from_targets(targets if targets is Array else [], windows_runner, game_id)
	if launch["command"] == "":
		launch = launch_from_folder_scan(install_folder, windows_runner, game_id)
	return launch


func _log_windows_runner(windows_runner: Dictionary) -> void:
	if windows_runner.is_empty():
		logger.debug("No Windows runner installed. Looked in: " + ", ".join(ProgramSearch.search_dirs()))
	else:
		logger.debug("Windows builds run through " + windows_runner["label"] + " at " + windows_runner["path"])


## Adds the user library dir to the item's LD_LIBRARY_PATH, when it exists.
func apply_user_library_path(item: LibraryLaunchItem) -> void:
	var library_dir := user_library_dir()
	if not DirAccess.dir_exists_absolute(library_dir):
		return
	var current_paths: String = item.env.get("LD_LIBRARY_PATH", "")
	if library_dir in current_paths.split(":", false):
		return
	item.env["LD_LIBRARY_PATH"] = library_dir if current_paths == "" else library_dir + ":" + current_paths


## The first of butlerd's launch targets that runs on this machine.
## `windows_runner` is WindowsRunners.find_preferred()'s, {} for none.
func launch_from_targets(targets: Array, windows_runner: Dictionary, game_id: int) -> Dictionary:
	for target in targets:
		var strategy: Dictionary = target.get("strategy", {})
		var target_path: String = strategy.get("fullTargetPath", "")
		var flavor := _target_flavor(strategy)
		var skip_reason := _reason_to_skip_target(strategy, target_path, flavor, windows_runner)
		if skip_reason != "":
			logger.info("Skipping launch target " + target_path + ": " + skip_reason)
			continue
		var launch := _launch_for_target(target_path, flavor, _manifest_args(target), windows_runner, game_id)
		if launch["command"] != "":
			logger.info("Launching " + target_path + " (from butlerd's launch targets)")
			return launch
		logger.info("Skipping launch target " + target_path + ": it can't be run")
	return NO_LAUNCH


## Native executables first, then game files a runtime runs, then Windows
## executables when a Windows runner is installed.
func launch_from_folder_scan(install_folder: String, windows_runner: Dictionary, game_id: int) -> Dictionary:
	for path in _find_files_largest_first(install_folder, ["-executable"]):
		if _looks_like_game_binary(path) and _file_begins_with_any(path, LINUX_EXECUTABLE_SIGNATURES):
			logger.info("Launching " + path + " (the largest executable in the install folder)")
			return {"command": path, "args": []}
	for path in _find_files_largest_first(install_folder, _runtime_game_file_filters()):
		if not path.contains(BUTLER_METADATA_DIR):
			logger.info("Found the game file " + path + " in the install folder")
			return _launch_for_target(path, RUNTIME_FLAVOR_BY_EXTENSION.get(path.get_extension(), ""), [], windows_runner, game_id)
	if not windows_runner.is_empty():
		for path in _find_files_largest_first(install_folder, ["-iname", "*." + WINDOWS_EXECUTABLE_EXTENSION]):
			if _looks_like_game_binary(path) and _file_begins_with_any(path, [WINDOWS_EXECUTABLE_SIGNATURE]):
				logger.info("Found the Windows executable " + path + " in the install folder (the largest one)")
				return _launch_through_windows_runner(windows_runner, path, [], game_id)
	logger.warn("Nothing launchable found in " + install_folder)
	return NO_LAUNCH


## "" when the target can be tried.
func _reason_to_skip_target(strategy: Dictionary, target_path: String, flavor: String, windows_runner: Dictionary) -> String:
	var strategy_name: String = strategy.get("strategy", "")
	if strategy_name != NATIVE_STRATEGY:
		return "its launch strategy is '" + strategy_name + "', and only native games can be launched"
	if not _looks_like_game_binary(target_path):
		return "it isn't the game itself (debug stub, crash handler, installer, shared library or butler metadata)"
	if flavor == WindowsRunners.WINDOWS_EXECUTABLE_FLAVOR and windows_runner.is_empty():
		return "it's a Windows executable, and no Windows runner (umu-run, wine) is installed"
	return ""


func _launch_for_target(target_path: String, flavor: String, extra_args: Array, windows_runner: Dictionary, game_id: int) -> Dictionary:
	if RUNTIMES_BY_FLAVOR.has(flavor):
		return _launch_with_runtime(RUNTIMES_BY_FLAVOR[flavor], target_path, extra_args)
	if flavor == WindowsRunners.WINDOWS_EXECUTABLE_FLAVOR:
		return _launch_through_windows_runner(windows_runner, target_path, extra_args, game_id)
	if ProgramSearch.is_runnable_file(target_path):
		return {"command": target_path, "args": extra_args}
	return NO_LAUNCH


## The target only has to exist: runners start .exe files without an
## execute bit.
func _launch_through_windows_runner(windows_runner: Dictionary, target_path: String, extra_args: Array, game_id: int) -> Dictionary:
	if windows_runner.is_empty() or not FileAccess.file_exists(target_path):
		return NO_LAUNCH
	var launch := WindowsRunners.launch_through(windows_runner, target_path, extra_args, game_id)
	launch[WINDOWS_RUNNER_METADATA_KEY] = windows_runner["name"]
	logger.info("Launching through " + windows_runner["label"] + ": " + launch["command"] + " " + str(launch["args"]) + ", from " + launch["cwd"] + ", with " + str(launch["env"]))
	return launch


## dash's name for the kind of file: "linux", "love", "jar", ...
func _target_flavor(strategy: Dictionary) -> String:
	var candidate: Variant = strategy.get("candidate", null)
	return candidate.get("flavor", "") if candidate is Dictionary else ""


## Arguments the developer declared for this action in .itch.toml.
func _manifest_args(target: Dictionary) -> Array:
	var action: Variant = target.get("action", null)
	var args: Variant = action.get("args", null) if action is Dictionary else null
	return args if args is Array else []


## `runtime` is one of RUNTIMES_BY_FLAVOR.
func _launch_with_runtime(runtime: Dictionary, game_file: String, extra_args: Array) -> Dictionary:
	var runtime_command: String = runtime["command"]
	var runtime_path := ProgramSearch.find_program(runtime_command)
	if runtime_path == "":
		logger.warn("This is a " + runtime["label"] + " game, but no '" + runtime_command + "' runtime was found. Drop one into " + ProgramSearch.user_runtime_dir())
		return NO_LAUNCH
	return {"command": runtime_path, "args": runtime["args_before_file"] + [game_file] + extra_args}


func _looks_like_game_binary(path: String) -> bool:
	if path == "" or path.contains(BUTLER_METADATA_DIR):
		return false
	for suffix in NOT_GAME_BINARY_SUFFIXES:
		if path.ends_with(suffix):
			return false
	var file_name := path.get_file().to_lower()
	for name_prefix in NOT_GAME_EXECUTABLE_NAME_PREFIXES:
		if file_name.begins_with(name_prefix):
			return false
	return true


func _file_begins_with_any(path: String, signatures: Array) -> bool:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return false
	var file_start := file.get_buffer(SIGNATURE_LENGTH_BYTES).get_string_from_ascii()
	for signature in signatures:
		if file_start.begins_with(signature):
			return true
	return false


## `find` arguments matching the files of RUNTIME_FLAVOR_BY_EXTENSION, e.g.
## ( -name *.love -o -name *.jar ).
func _runtime_game_file_filters() -> Array:
	var name_filters := []
	for extension in RUNTIME_FLAVOR_BY_EXTENSION:
		if not name_filters.is_empty():
			name_filters.append("-o")
		name_filters.append_array(["-name", "*." + extension])
	return ["("] + name_filters + [")"]


## Regular files matching `find_filters` (extra `find` arguments), largest
## first. Sizes and paths are TAB separated because game paths can contain
## spaces (Unity ships "unity default resources").
func _find_files_largest_first(install_folder: String, find_filters: Array) -> PackedStringArray:
	var find_args := [install_folder, "-maxdepth", str(MAX_SCAN_DEPTH), "-type", "f"] + find_filters + ["-printf", "%s\\t%p\\n"]
	var output := []
	OS.execute("find", find_args, output)
	if output.is_empty():
		return PackedStringArray()
	var files_by_size := []
	for line in (output[0] as String).split("\n", false):
		var fields := line.split("\t", true, 1)
		if fields.size() == 2:
			files_by_size.append([int(fields[0]), fields[1]])
	files_by_size.sort_custom(func(a: Array, b: Array) -> bool: return a[0] > b[0])
	var paths := PackedStringArray()
	for file_entry in files_by_size:
		paths.append(file_entry[1])
	return paths
