extends RefCounted

## Which itch.io platforms' builds this machine offers to install: its own,
## plus Windows while a Windows runner (umu or wine, see WindowsRunners) is
## installed and the "Offer Windows builds" setting is on.

const SettingsKeys := preload("res://plugins/itch/core/settings_keys.gd")
const WindowsRunners := preload("res://plugins/itch/core/windows_runners.gd")

## butlerd's platform names, by OS.get_name().
const PLATFORM_BY_OS_NAME := {"Linux": "linux", "macOS": "osx", "Windows": "windows"}
const WINDOWS_PLATFORM := "windows"
const SETTINGS_MANAGER_PATH := "res://core/global/settings_manager.tres"


## butlerd's name for this OS, "" when itch.io has none for it.
static func native_platform() -> String:
	return PLATFORM_BY_OS_NAME.get(OS.get_name(), "")


## The platforms whose builds are offered here, the native one first.
static func offered_platforms() -> Array[String]:
	var platforms: Array[String] = [native_platform()]
	if offers_windows_builds():
		platforms.append(WINDOWS_PLATFORM)
	return platforms


static func offers_windows_builds() -> bool:
	if native_platform() == WINDOWS_PLATFORM:
		return false
	var settings_manager := load(SETTINGS_MANAGER_PATH) as SettingsManager
	if not settings_manager.get_value(SettingsKeys.SECTION, SettingsKeys.OFFER_WINDOWS_BUILDS, true):
		return false
	return not WindowsRunners.find_preferred().is_empty()


## Whether itch.io lists one of `platforms` for a game or an upload. Both
## carry the same `platforms` map, e.g. {"linux": "all"}.
static func lists_any_platform(game_or_upload: Dictionary, platforms: Array[String]) -> bool:
	for platform in platforms:
		if lists_platform(game_or_upload, platform):
			return true
	return false


static func lists_native_platform(game_or_upload: Dictionary) -> bool:
	return lists_platform(game_or_upload, native_platform())


static func lists_platform(game_or_upload: Dictionary, platform: String) -> bool:
	return platform != "" and game_or_upload.get("platforms", {}).get(platform, "") != ""
