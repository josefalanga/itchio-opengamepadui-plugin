extends RefCounted

## Which itch.io platforms this machine can run: its own, plus Windows when
## wine is on PATH. butlerd decides the same way (manager/host.go), so the
## builds offered here are the ones it has launch targets for.

## butlerd's platform names, by OS.get_name().
const PLATFORM_BY_OS_NAME := {"Linux": "linux", "macOS": "osx", "Windows": "windows"}
const WINDOWS_PLATFORM := "windows"
const WINE_COMMAND := "wine"
## Execute permission for owner, group or others (chmod 111).
const ANY_EXECUTE_PERMISSION := 0b001_001_001


## butlerd's name for this OS, "" when itch.io has none for it.
static func native_platform() -> String:
	return PLATFORM_BY_OS_NAME.get(OS.get_name(), "")


## The platforms whose builds run here, the native one first.
static func runnable_platforms() -> Array[String]:
	var platforms: Array[String] = [native_platform()]
	if native_platform() != WINDOWS_PLATFORM and find_on_path(WINE_COMMAND) != "":
		platforms.append(WINDOWS_PLATFORM)
	return platforms


## Whether itch.io lists one of the runnable platforms for a game or an
## upload. Both carry the same `platforms` map, e.g. {"linux": "all"}.
static func lists_runnable_platform(game_or_upload: Dictionary) -> bool:
	for platform in runnable_platforms():
		if lists_platform(game_or_upload, platform):
			return true
	return false


static func lists_native_platform(game_or_upload: Dictionary) -> bool:
	return lists_platform(game_or_upload, native_platform())


static func lists_platform(game_or_upload: Dictionary, platform: String) -> bool:
	return platform != "" and game_or_upload.get("platforms", {}).get(platform, "") != ""


## The full path of an executable on PATH, "" when there's none.
static func find_on_path(command: String) -> String:
	for dir in OS.get_environment("PATH").split(":", false):
		var candidate_path := "/".join([dir, command])
		if is_runnable_file(candidate_path):
			return candidate_path
	return ""


static func is_runnable_file(path: String) -> bool:
	if path == "" or not FileAccess.file_exists(path):
		return false
	return FileAccess.get_unix_permissions(path) & ANY_EXECUTE_PERMISSION != 0
