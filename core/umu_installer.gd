extends Node

## Installs and updates umu-run, the runner Windows builds start through
## (see WindowsRunners), so Windows games work without setting anything up.
##
## umu's GitHub releases ship it as a self-contained Python zipapp, which
## only needs python3. It goes into ProgramSearch's plugin bin dir. A
## umu-run the user or the system installed always wins, and then nothing
## is downloaded.

## Emitted after umu-run was installed for the first time, so the library can
## offer Windows builds.
signal installed

const ProgramSearch := preload("res://plugins/itch/core/program_search.gd")
const HttpDownloader := preload("res://plugins/itch/core/http_downloader.gd")

const UMU_COMMAND := "umu-run"
const PYTHON_COMMAND := "python3"
const LATEST_RELEASE_URL := "https://api.github.com/repos/Open-Wine-Components/umu-launcher/releases/latest"
## The release asset holding the zipapp, e.g. "umu-launcher-1.4.4-zipapp.tar".
const ZIPAPP_ASSET_SUFFIX := "-zipapp.tar"
## Where umu-run is inside that tarball.
const ZIPAPP_PATH_IN_ARCHIVE := "umu/umu-run"
## GitHub's checksum of an asset, e.g. "sha256:eb5906...".
const ASSET_DIGEST_PREFIX := "sha256:"
## Records which release is installed, next to umu-run.
const VERSION_FILE_NAME := "umu-run.version"
const EXTRACT_DIR_NAME := "umu-extract"
const ARCHIVE_FILE_NAME := "umu.tar"
## The library waits for nothing here, but a stalled network shouldn't keep a
## request open longer than this.
const RELEASE_CHECK_TIMEOUT_SEC := 10.0
## The zipapp is under 1 MB. No limit: a slow download still finishes.
const NO_TIMEOUT_SEC := 0.0

var logger := Log.get_logger("UmuInstaller", Log.LEVEL.INFO)
var _downloader := HttpDownloader.new()
var _is_running := false


func _ready() -> void:
	_downloader.logger = logger
	add_child(_downloader)


## Installs umu-run, or updates the copy installed earlier, unless the user
## or the system has one. Calls made while one runs are ignored.
func ensure_umu() -> void:
	if _is_running:
		return
	_is_running = true
	await _install_or_update_umu()
	_is_running = false


func _install_or_update_umu() -> void:
	var user_umu := ProgramSearch.find_user_program(UMU_COMMAND)
	if user_umu != "":
		logger.info("Using the umu-run already installed at " + user_umu + ". Not downloading one.")
		return
	if ProgramSearch.find_program(PYTHON_COMMAND) == "":
		logger.warn("umu-run needs python3, which isn't installed. Windows builds can't be offered.")
		return
	var release := await _fetch_latest_release()
	var installed_version := _installed_version()
	if release.is_empty():
		logger.warn("Couldn't check umu's latest release. Installed version: " + _version_for_log(installed_version))
		return
	if release["version"] == installed_version:
		logger.info("umu-run " + installed_version + " is up to date.")
		return
	logger.info("Installing umu-run " + release["version"] + " (installed: " + _version_for_log(installed_version) + ")")
	if await _install_release(release) and installed_version == "":
		installed.emit()


func _version_for_log(version: String) -> String:
	return version if version != "" else "none"


## {"version", "url", "sha256"} of the latest release's zipapp, {} when it
## couldn't be found.
func _fetch_latest_release() -> Dictionary:
	var body := await _downloader.download(LATEST_RELEASE_URL, RELEASE_CHECK_TIMEOUT_SEC)
	var release: Variant = JSON.parse_string(body.get_string_from_utf8())
	if not release is Dictionary:
		return {}
	for asset in release.get("assets", []):
		var asset_name: String = asset.get("name", "")
		if asset_name.ends_with(ZIPAPP_ASSET_SUFFIX):
			return _release_info(release, asset)
	logger.warn("umu release " + str(release.get("tag_name", "")) + " has no zipapp.")
	return {}


func _release_info(release: Dictionary, asset: Dictionary) -> Dictionary:
	var digest: String = str(asset.get("digest", ""))
	return {
		"version": str(release.get("tag_name", "")),
		"url": str(asset.get("browser_download_url", "")),
		"sha256": digest.trim_prefix(ASSET_DIGEST_PREFIX) if digest.begins_with(ASSET_DIGEST_PREFIX) else "",
	}


func _installed_version() -> String:
	var version_path := "/".join([ProgramSearch.plugin_bin_dir(), VERSION_FILE_NAME])
	var umu_path := "/".join([ProgramSearch.plugin_bin_dir(), UMU_COMMAND])
	if not FileAccess.file_exists(version_path) or not FileAccess.file_exists(umu_path):
		return ""
	return FileAccess.get_file_as_string(version_path).strip_edges()


## Only an archive matching GitHub's checksum is installed: the file runs
## every Windows game.
func _install_release(release: Dictionary) -> bool:
	if release["sha256"] == "":
		logger.error("umu release " + release["version"] + " has no checksum. Not installing it.")
		return false
	var archive := await _downloader.download(release["url"], NO_TIMEOUT_SEC)
	if archive.is_empty():
		return false
	var archive_sha256 := _sha256_of(archive)
	if archive_sha256 != release["sha256"]:
		logger.error("umu " + release["version"] + " download doesn't match its checksum (got " + archive_sha256 + ", expected " + release["sha256"] + "). Not installing it.")
		return false
	if not _extract_umu_run(archive, release["version"]):
		return false
	logger.info("Installed umu-run " + release["version"] + " in " + ProgramSearch.plugin_bin_dir())
	return true


func _sha256_of(data: PackedByteArray) -> String:
	var hashing := HashingContext.new()
	hashing.start(HashingContext.HASH_SHA256)
	hashing.update(data)
	return hashing.finish().hex_encode()


## Unpacks the zipapp next to the plugin bin dir, then moves it in, so a
## failed extraction never leaves a broken umu-run behind.
func _extract_umu_run(archive: PackedByteArray, version: String) -> bool:
	var bin_dir := ProgramSearch.plugin_bin_dir()
	var extract_dir := "/".join([bin_dir.get_base_dir(), EXTRACT_DIR_NAME])
	DirAccess.make_dir_recursive_absolute(extract_dir)
	DirAccess.make_dir_recursive_absolute(bin_dir)
	var archive_path := "/".join([extract_dir, ARCHIVE_FILE_NAME])
	var archive_file := FileAccess.open(archive_path, FileAccess.WRITE)
	archive_file.store_buffer(archive)
	archive_file.close()
	var tar_exit_code := OS.execute("tar", ["-xf", archive_path, "-C", extract_dir, ZIPAPP_PATH_IN_ARCHIVE])
	var extracted_path := "/".join([extract_dir, ZIPAPP_PATH_IN_ARCHIVE])
	var installed := tar_exit_code == OK and FileAccess.file_exists(extracted_path)
	if installed:
		installed = DirAccess.rename_absolute(extracted_path, "/".join([bin_dir, UMU_COMMAND])) == OK
	# Leftovers are harmless: the next install writes over them.
	OS.execute("rm", ["-rf", extract_dir])
	if not installed:
		logger.error("Unable to extract umu-run " + version + " (tar exit code " + str(tar_exit_code) + ")")
		return false
	OS.execute("chmod", ["+x", "/".join([bin_dir, UMU_COMMAND])])
	var version_file := FileAccess.open("/".join([bin_dir, VERSION_FILE_NAME]), FileAccess.WRITE)
	version_file.store_string(version)
	version_file.close()
	return true
