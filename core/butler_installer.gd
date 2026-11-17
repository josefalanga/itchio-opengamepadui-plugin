extends Node

## Downloads and updates the butler binary from itch.io's broth channel, the
## same channel the official itch.io app updates itself from.

const BROTH_BASE_URL := "https://broth.itch.zone/butler"
## Kept outside user://plugins/itch because OpenGamepadUI wipes the plugin
## directory on every plugin update.
const BUTLER_DIR := "user://butler"
## Where older plugin builds kept butler, before it moved to BUTLER_DIR.
const LEGACY_BUTLER_DIR := "user://plugins/itch/assets/butler"
const BUTLER_FILES: Array[String] = ["butler", "7z.so", "libc7zip.so"]
const HTTP_OK := 200
const HTTP_REDIRECT_CODES: Array[int] = [301, 302, 303, 307, 308]
const LOCATION_HEADER_PREFIX := "location:"
const MAX_REDIRECTS := 5
## butlerd starts after this check, and the library waits for butlerd, so a
## stalled network can't hold them up longer than this.
const VERSION_CHECK_TIMEOUT_SEC := 10.0
## The butler archive is about 20 MB. No limit: a slow download still finishes.
const NO_TIMEOUT_SEC := 0.0

var logger := Log.get_logger("ButlerInstaller", Log.LEVEL.INFO)


static func butler_dir_path() -> String:
	return ProjectSettings.globalize_path(BUTLER_DIR)


## Returns the path of a usable butler binary, downloading or updating it
## first when needed. Returns "" when no butler could be installed.
func ensure_butler() -> String:
	_migrate_legacy_butler()
	var butler_bin := "/".join([butler_dir_path(), "butler"])
	var latest_version := await _fetch_latest_butler_version()
	if not FileAccess.file_exists(butler_bin):
		logger.info("The butler binary wasn't found. Installing it.")
		if latest_version == "" or not await _install_butler(latest_version):
			logger.error("Unable to install butler")
			return ""
		return butler_bin
	if _butler_is_outdated(butler_bin, latest_version):
		# Not fatal: the installed butler still works, it's just behind.
		if not await _install_butler(latest_version):
			logger.warn("Unable to update butler, keeping the installed one.")
	return butler_bin


func _migrate_legacy_butler() -> void:
	var legacy_dir := ProjectSettings.globalize_path(LEGACY_BUTLER_DIR)
	var target_dir := butler_dir_path()
	if not FileAccess.file_exists("/".join([legacy_dir, "butler"])):
		return
	if FileAccess.file_exists("/".join([target_dir, "butler"])):
		return
	DirAccess.make_dir_recursive_absolute(target_dir)
	for file_name in BUTLER_FILES:
		var source := "/".join([legacy_dir, file_name])
		if FileAccess.file_exists(source):
			DirAccess.copy_absolute(source, "/".join([target_dir, file_name]))
	logger.info("Migrated butler from " + legacy_dir + " to " + target_dir)


## broth's name for this platform, e.g. "linux-amd64".
func _broth_platform_name() -> String:
	var os_name := "linux"
	if OS.get_name() == "Windows":
		os_name = "windows"
	elif OS.get_name() == "macOS":
		os_name = "darwin"
	var cpu_name := "amd64"
	var architecture := Engine.get_architecture_name()
	if "arm64" in architecture or "aarch64" in architecture:
		cpu_name = "arm64"
	return os_name + "-" + cpu_name


## The butler version broth currently serves, or "" when broth can't be
## reached, so callers can tell "unknown" apart from "current".
func _fetch_latest_butler_version() -> String:
	var latest_url := "/".join([BROTH_BASE_URL, _broth_platform_name(), "LATEST"])
	var body := await _download(latest_url, VERSION_CHECK_TIMEOUT_SEC)
	return body.get_string_from_utf8().strip_edges()


## Reads "15.30.0" out of `butler version`'s "v15.30.0, built on ...".
## Returns "" when the binary can't be run.
func _installed_butler_version(butler_bin: String) -> String:
	var output := []
	if OS.execute(butler_bin, ["version"], output) != OK or output.is_empty():
		return ""
	var version_text: String = (output[0] as String).strip_edges().get_slice(",", 0)
	return version_text.trim_prefix("v").strip_edges()


## An unknown version (broth unreachable, binary not runnable) counts as up
## to date: a working butler is never replaced on a guess.
func _butler_is_outdated(butler_bin: String, latest_version: String) -> bool:
	var installed_version := _installed_butler_version(butler_bin)
	if latest_version == "" or installed_version == "" or installed_version == latest_version:
		return false
	logger.info("butler " + installed_version + " is behind " + latest_version + ". Updating it.")
	return true


func _install_butler(version: String) -> bool:
	var archive_url := "/".join([BROTH_BASE_URL, _broth_platform_name(), version, "archive", "default"])
	var archive := await _download(archive_url, NO_TIMEOUT_SEC)
	if archive.is_empty():
		return false
	var target_dir := butler_dir_path()
	DirAccess.make_dir_recursive_absolute(target_dir)
	var archive_path := "/".join([target_dir, "butler-" + version + ".zip"])
	var file := FileAccess.open(archive_path, FileAccess.WRITE)
	file.store_buffer(archive)
	file.close()
	var unzip_exit_code := OS.execute("unzip", ["-o", archive_path, "-d", target_dir])
	# A leftover archive is harmless: the next update writes over it.
	DirAccess.remove_absolute(archive_path)
	if unzip_exit_code != OK:
		logger.error("Unable to extract butler " + version + " (unzip exit code " + str(unzip_exit_code) + ")")
		return false
	# unzip keeps the archive's permissions. This is in case they were lost.
	OS.execute("chmod", ["+x", "/".join([target_dir, "butler"])])
	logger.info("Installed butler " + version)
	return true


## Returns the response body, or an empty array when the request failed.
## Godot's HTTPRequest doesn't follow the 307 redirect broth answers archive
## downloads with, so redirects are followed here.
func _download(url: String, timeout_sec: float) -> PackedByteArray:
	var current_url := url
	for redirect_count in MAX_REDIRECTS + 1:
		var response := await _http_get(current_url, timeout_sec)
		var result: int = response[0]
		var response_code: int = response[1]
		if result == HTTPRequest.RESULT_SUCCESS and response_code == HTTP_OK:
			return response[3]
		var redirect_url := _redirect_location(response)
		if redirect_url == "":
			logger.error("Download of " + current_url + " failed (result " + str(result) + ", HTTP " + str(response_code) + ")")
			return PackedByteArray()
		logger.info("Download of " + url + " redirected (HTTP " + str(response_code) + ")")
		current_url = redirect_url
	logger.error("Download of " + url + " failed: more than " + str(MAX_REDIRECTS) + " redirects")
	return PackedByteArray()


## [result, response_code, headers, body], like HTTPRequest.request_completed.
func _http_get(url: String, timeout_sec: float) -> Array:
	var http := HTTPRequest.new()
	http.timeout = timeout_sec
	add_child(http)
	var response: Array = [HTTPRequest.RESULT_CANT_CONNECT, 0, PackedStringArray(), PackedByteArray()]
	if http.request(url) == OK:
		response = await http.request_completed
	else:
		logger.error("Unable to request " + url)
	http.queue_free()
	return response


## The Location of a redirect response, or "" for any other response.
func _redirect_location(response: Array) -> String:
	if response[0] != HTTPRequest.RESULT_SUCCESS or not int(response[1]) in HTTP_REDIRECT_CODES:
		return ""
	for header in response[2]:
		if header.to_lower().begins_with(LOCATION_HEADER_PREFIX):
			return header.substr(LOCATION_HEADER_PREFIX.length()).strip_edges()
	return ""
