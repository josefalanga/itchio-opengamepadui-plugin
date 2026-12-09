extends RefCounted

## Finds the programs games are run with: runtimes (love, java) and Windows
## runners (umu-run, wine). They're looked up in the user runtime dir, then
## ~/.local/bin, then PATH, and last in the folder the plugin installs
## programs into itself (umu, see UmuInstaller). The user's own copies always
## win. The first two dirs are often missing from PATH in a gaming session,
## and are where per-user installs land (umu's `--user-install` puts umu-run
## in ~/.local/bin).

## Users drop missing runtimes (love, java, umu-run) here. It lives in
## OpenGamepadUI's data dir, so it survives plugin updates.
const USER_RUNTIME_DIR := ".local/share/opengamepadui/libexec"
const USER_BIN_DIR := ".local/bin"
## Next to butler, outside the plugin directory OpenGamepadUI trashes on
## every plugin update.
const PLUGIN_BIN_DIR := "user://butler/bin"
## Execute permission for owner, group or others (chmod 111).
const ANY_EXECUTE_PERMISSION := 0b001_001_001


static func user_runtime_dir() -> String:
	return "/".join([OS.get_environment("HOME"), USER_RUNTIME_DIR])


static func user_bin_dir() -> String:
	return "/".join([OS.get_environment("HOME"), USER_BIN_DIR])


static func plugin_bin_dir() -> String:
	return ProjectSettings.globalize_path(PLUGIN_BIN_DIR)


## The dirs searched by find_program, in order.
static func search_dirs() -> Array[String]:
	var dirs: Array[String] = [user_runtime_dir(), user_bin_dir()]
	for path_dir in OS.get_environment("PATH").split(":", false):
		if not path_dir in dirs:
			dirs.append(path_dir)
	dirs.append(plugin_bin_dir())
	return dirs


## The full path of a program installed by the user or the system, ignoring
## the copies the plugin installed itself. "" when there's none.
static func find_user_program(command: String) -> String:
	var program_path := find_program(command)
	return "" if program_path.get_base_dir() == plugin_bin_dir() else program_path


## The full path of a program, "" when there's none.
static func find_program(command: String) -> String:
	for dir in search_dirs():
		var candidate_path := "/".join([dir, command])
		if is_runnable_file(candidate_path):
			return candidate_path
	return ""


static func is_runnable_file(path: String) -> bool:
	if path == "" or not FileAccess.file_exists(path):
		return false
	return FileAccess.get_unix_permissions(path) & ANY_EXECUTE_PERMISSION != 0
