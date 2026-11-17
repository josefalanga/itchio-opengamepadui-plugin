extends RefCounted

## Works out the command that starts an installed itch.io game.
##
## butlerd's Launch.GetTargets lists the files it can launch, best first,
## including actions the developer declared in an .itch.toml manifest. For some
## Unity games it only finds the debug stubs (UnityPlayer_s.debug), so files that
## aren't the game itself are skipped. When nothing usable is left, the largest
## executable in the install folder is used.

const ItchClient := preload("res://plugins/itch/core/itch_client.gd")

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
## Execute permission for owner, group or others (chmod 111).
const ANY_EXECUTE_PERMISSION := 0b001_001_001
## How files Linux runs directly begin: ELF binaries and scripts. Installs
## can also hold macOS or Windows binaries with the execute bit set.
const LINUX_EXECUTABLE_SIGNATURES: Array[String] = ["\u007fELF", "#!"]
const SIGNATURE_LENGTH_BYTES := 4
const BUTLER_METADATA_DIR := "/.itch/"
## Not the game itself: shared libraries, Windows binaries, Unity debug stubs,
## and Unity data files that keep their execute bit from the zip.
const NOT_GAME_BINARY_SUFFIXES: Array[String] = [
	".so", ".debug", ".dll", "unity default resources", "unity_builtin_extra",
]
## Users drop missing shared libraries (libvlc.so.5, ...) and runtimes (love,
## java) here. Both live in OpenGamepadUI's data dir, so they survive plugin
## updates.
const USER_LIBRARY_DIR := ".local/share/opengamepadui/lib"
const USER_RUNTIME_DIR := ".local/share/opengamepadui/libexec"
const NO_LAUNCH := {"command": "", "args": []}

var itch: ItchClient
var logger: Logger


func _init(itch_client: ItchClient, owner_logger: Logger) -> void:
	itch = itch_client
	logger = owner_logger


static func user_library_dir() -> String:
	return "/".join([OS.get_environment("HOME"), USER_LIBRARY_DIR])


static func user_runtime_dir() -> String:
	return "/".join([OS.get_environment("HOME"), USER_RUNTIME_DIR])


## The program names in RUNTIMES_BY_FLAVOR, e.g. "java".
static func runtime_commands() -> Array[String]:
	var commands: Array[String] = []
	for runtime in RUNTIMES_BY_FLAVOR.values():
		commands.append(runtime["command"])
	return commands


static func is_runnable_file(path: String) -> bool:
	if path == "" or not FileAccess.file_exists(path):
		return false
	return FileAccess.get_unix_permissions(path) & ANY_EXECUTE_PERMISSION != 0


## Configures a launch item to run the game installed in a butlerd cave.
func apply_to_item(item: LibraryLaunchItem, cave: Dictionary) -> void:
	var install_folder: String = cave.get("installInfo", {}).get("installFolder", "")
	var launch := await resolve(cave.get("id", ""), install_folder)
	item.cwd = install_folder
	item.command = launch["command"]
	item.args = launch["args"]
	apply_user_library_path(item)


## Returns {"command": String, "args": Array}, with an empty command when
## nothing launchable was found.
func resolve(cave_id: String, install_folder: String) -> Dictionary:
	if install_folder == "":
		return NO_LAUNCH
	var targets: Variant = await itch.get_launch_targets(cave_id)
	var launch := launch_from_targets(targets if targets is Array else [])
	if launch["command"] == "":
		launch = launch_from_folder_scan(install_folder)
	return launch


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
func launch_from_targets(targets: Array) -> Dictionary:
	for target in targets:
		var strategy: Dictionary = target.get("strategy", {})
		var target_path: String = strategy.get("fullTargetPath", "")
		var skip_reason := _reason_to_skip_target(strategy, target_path)
		if skip_reason != "":
			logger.info("Skipping launch target " + target_path + ": " + skip_reason)
			continue
		var launch := _launch_for_target(target_path, _target_flavor(strategy), _manifest_args(target))
		if launch["command"] != "":
			logger.info("Launching " + target_path + " (from butlerd's launch targets)")
			return launch
		logger.info("Skipping launch target " + target_path + ": it can't be run")
	return NO_LAUNCH


func launch_from_folder_scan(install_folder: String) -> Dictionary:
	for path in _find_files_largest_first(install_folder, ["-executable"]):
		if _looks_like_game_binary(path) and _is_linux_executable(path):
			logger.info("Launching " + path + " (the largest executable in the install folder)")
			return {"command": path, "args": []}
	for path in _find_files_largest_first(install_folder, _runtime_game_file_filters()):
		if not path.contains(BUTLER_METADATA_DIR):
			logger.info("Found the game file " + path + " in the install folder")
			return _launch_for_target(path, RUNTIME_FLAVOR_BY_EXTENSION.get(path.get_extension(), ""), [])
	logger.warn("Nothing launchable found in " + install_folder)
	return NO_LAUNCH


## "" when the target can be tried.
func _reason_to_skip_target(strategy: Dictionary, target_path: String) -> String:
	var strategy_name: String = strategy.get("strategy", "")
	if strategy_name != NATIVE_STRATEGY:
		return "its launch strategy is '" + strategy_name + "', and only native games can be launched"
	if not _looks_like_game_binary(target_path):
		return "it isn't the game itself (debug stub, shared library or butler metadata)"
	return ""


func _launch_for_target(target_path: String, flavor: String, extra_args: Array) -> Dictionary:
	if RUNTIMES_BY_FLAVOR.has(flavor):
		return _launch_with_runtime(RUNTIMES_BY_FLAVOR[flavor], target_path, extra_args)
	if is_runnable_file(target_path):
		return {"command": target_path, "args": extra_args}
	return NO_LAUNCH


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
	var runtime_path := _find_runtime(runtime_command)
	if runtime_path == "":
		logger.warn("This is a " + runtime["label"] + " game, but no '" + runtime_command + "' runtime was found. Drop one into " + user_runtime_dir())
		return NO_LAUNCH
	return {"command": runtime_path, "args": runtime["args_before_file"] + [game_file] + extra_args}


## Looks in the user runtime dir first, then PATH.
func _find_runtime(runtime_name: String) -> String:
	var search_dirs := [user_runtime_dir()] + Array(OS.get_environment("PATH").split(":", false))
	for dir in search_dirs:
		var candidate_path := "/".join([dir, runtime_name])
		if is_runnable_file(candidate_path):
			return candidate_path
	return ""


func _looks_like_game_binary(path: String) -> bool:
	if path == "" or path.contains(BUTLER_METADATA_DIR):
		return false
	for suffix in NOT_GAME_BINARY_SUFFIXES:
		if path.ends_with(suffix):
			return false
	return true


func _is_linux_executable(path: String) -> bool:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return false
	var file_start := file.get_buffer(SIGNATURE_LENGTH_BYTES).get_string_from_ascii()
	for signature in LINUX_EXECUTABLE_SIGNATURES:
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
