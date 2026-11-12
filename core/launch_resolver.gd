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
const LOVE_FLAVOR := "love"
const JAR_FLAVOR := "jar"
## How deep into the install folder the fallback scan looks.
const MAX_SCAN_DEPTH := 4
## Execute permission for owner, group or others (chmod 111).
const ANY_EXECUTE_PERMISSION := 0b001_001_001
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
		if strategy.get("strategy", "") != NATIVE_STRATEGY or not _looks_like_game_binary(target_path):
			continue
		var launch := _launch_for_target(target_path, _target_flavor(strategy), _manifest_args(target))
		if launch["command"] != "":
			logger.info("Launching " + target_path + " (from butlerd's launch targets)")
			return launch
	return NO_LAUNCH


func launch_from_folder_scan(install_folder: String) -> Dictionary:
	for path in _find_files_largest_first(install_folder, ["-executable"]):
		if _looks_like_game_binary(path):
			logger.info("Launching " + path + " (the largest executable in the install folder)")
			return {"command": path, "args": []}
	for path in _find_files_largest_first(install_folder, ["(", "-name", "*.love", "-o", "-name", "*.jar", ")"]):
		if not path.contains(BUTLER_METADATA_DIR):
			return _launch_for_target(path, path.get_extension(), [])
	return NO_LAUNCH


func _launch_for_target(target_path: String, flavor: String, extra_args: Array) -> Dictionary:
	match flavor:
		LOVE_FLAVOR:
			return _launch_with_runtime("love", "LÖVE", [target_path] + extra_args)
		JAR_FLAVOR:
			return _launch_with_runtime("java", "Java", ["-jar", target_path] + extra_args)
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


func _launch_with_runtime(runtime_name: String, runtime_label: String, args: Array) -> Dictionary:
	var runtime_path := _find_runtime(runtime_name)
	if runtime_path == "":
		logger.warn("This is a " + runtime_label + " game, but no '" + runtime_name + "' runtime was found. Drop one into " + user_runtime_dir())
		return NO_LAUNCH
	return {"command": runtime_path, "args": args}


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
