extends RefCounted

## Works out the command that starts an installed itch.io game.
##
## butlerd writes .itch/receipt.json.gz into every install folder, and its
## `launch` block names the real target (a Unity game's launcher instead of
## its debug stub, a .love file that needs the LÖVE runtime, ...). When the
## receipt is missing or unusable, the largest executable in the folder is
## used instead, then .love and .jar files.

const RECEIPT_PATH := ".itch/receipt.json.gz"
const BUTLER_METADATA_DIR := "/.itch/"
const MAX_RECEIPT_SIZE_BYTES := 1024 * 1024
## How deep into the install folder the fallback scan looks.
const MAX_SCAN_DEPTH := 4
## Execute permission for owner, group or others (chmod 111).
const ANY_EXECUTE_PERMISSION := 0b001_001_001
## Not the game itself: shared libraries, Windows binaries, Unity debug
## players, and Unity data files that keep their exec bit from the zip.
const NOT_GAME_BINARY_SUFFIXES: Array[String] = [
	".so", ".debug", ".dll", "unity default resources", "unity_builtin_extra",
]
## Users drop missing shared libraries (libvlc.so.5, ...) and runtimes (love,
## java) here. Both live in OpenGamepadUI's data dir, so they survive plugin
## updates.
const USER_LIBRARY_DIR := ".local/share/opengamepadui/lib"
const USER_RUNTIME_DIR := ".local/share/opengamepadui/libexec"
const NO_LAUNCH := {"command": "", "args": []}

var logger: Logger


func _init(owner_logger: Logger) -> void:
	logger = owner_logger


static func user_library_dir() -> String:
	return "/".join([OS.get_environment("HOME"), USER_LIBRARY_DIR])


static func user_runtime_dir() -> String:
	return "/".join([OS.get_environment("HOME"), USER_RUNTIME_DIR])


## Returns {"command": String, "args": Array}, with an empty command when
## nothing launchable was found.
func resolve(install_folder: String) -> Dictionary:
	if install_folder == "":
		return NO_LAUNCH
	var receipt_launch := _read_receipt_launch(install_folder)
	if not receipt_launch.is_empty():
		var launch := _launch_from_receipt(install_folder, receipt_launch)
		if launch.get("command", "") != "":
			return launch
	return _launch_from_folder_scan(install_folder)


## Configures a launch item to run the game installed in `install_folder`.
func apply_to_item(item: LibraryLaunchItem, install_folder: String) -> void:
	var launch := resolve(install_folder)
	item.cwd = install_folder
	item.command = launch["command"]
	item.args = launch["args"]
	apply_user_library_path(item)


## Adds the user library dir to the item's LD_LIBRARY_PATH, when it exists.
func apply_user_library_path(item: LibraryLaunchItem) -> void:
	var library_dir := user_library_dir()
	if not DirAccess.dir_exists_absolute(library_dir):
		return
	var current_paths: String = item.env.get("LD_LIBRARY_PATH", "")
	if library_dir in current_paths.split(":", false):
		return
	item.env["LD_LIBRARY_PATH"] = library_dir if current_paths == "" else library_dir + ":" + current_paths


static func is_runnable_file(path: String) -> bool:
	if path == "" or not FileAccess.file_exists(path):
		return false
	return FileAccess.get_unix_permissions(path) & ANY_EXECUTE_PERMISSION != 0


## The receipt's `launch` block, or {} when there's no usable receipt.
func _read_receipt_launch(install_folder: String) -> Dictionary:
	var receipt_bytes := FileAccess.get_file_as_bytes("/".join([install_folder, RECEIPT_PATH]))
	if receipt_bytes.is_empty():
		return {}
	# Receipts are plain gzip, which FileAccess.open_compressed can't read.
	var receipt_text := receipt_bytes.decompress_dynamic(MAX_RECEIPT_SIZE_BYTES, FileAccess.COMPRESSION_GZIP).get_string_from_utf8()
	var receipt: Variant = JSON.parse_string(receipt_text)
	if not receipt is Dictionary:
		return {}
	var launch: Variant = receipt.get("launch", {})
	return launch if launch is Dictionary else {}


func _launch_from_receipt(install_folder: String, receipt_launch: Dictionary) -> Dictionary:
	var target_path := install_folder
	var relative_path: String = receipt_launch.get("path", "")
	if relative_path != "":
		target_path = "/".join([install_folder, relative_path])
	var extra_args: Array = receipt_launch.get("withArgs", [])
	match receipt_launch.get("type", ""):
		"executable", "shell":
			if is_runnable_file(target_path):
				return {"command": target_path, "args": extra_args}
		"love":
			if FileAccess.file_exists(target_path):
				return _launch_with_runtime("love", "LÖVE", [target_path] + extra_args)
		"jar":
			if FileAccess.file_exists(target_path):
				return _launch_with_runtime("java", "Java", ["-jar", target_path] + extra_args)
		"web", "html":
			logger.warn("HTML5 games can't be launched from OpenGamepadUI: " + target_path)
	return NO_LAUNCH


func _launch_from_folder_scan(install_folder: String) -> Dictionary:
	for path in _find_files_largest_first(install_folder, ["-executable"]):
		if _looks_like_game_binary(path):
			return {"command": path, "args": []}
	for path in _find_files_largest_first(install_folder, ["(", "-name", "*.love", "-o", "-name", "*.jar", ")"]):
		if path.contains(BUTLER_METADATA_DIR):
			continue
		if path.ends_with(".love"):
			return _launch_with_runtime("love", "LÖVE", [path])
		return _launch_with_runtime("java", "Java", ["-jar", path])
	return NO_LAUNCH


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
		var candidate := "/".join([dir, runtime_name])
		if is_runnable_file(candidate):
			return candidate
	return ""


func _looks_like_game_binary(path: String) -> bool:
	if path.contains(BUTLER_METADATA_DIR):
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
