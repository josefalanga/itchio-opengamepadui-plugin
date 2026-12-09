extends Library

## itch.io library: the games the user owns or collected on itch.io, installed
## and updated through butlerd.

const ItchClient := preload("res://plugins/itch/core/itch_client.gd")
const HostPlatforms := preload("res://plugins/itch/core/host_platforms.gd")
const SettingsKeys := preload("res://plugins/itch/core/settings_keys.gd")
const LaunchResolver := preload("res://plugins/itch/core/launch_resolver.gd")
const LaunchFailureWatcher := preload("res://plugins/itch/core/launch_failure_watcher.gd")
const UpdateTracker := preload("res://plugins/itch/core/update_tracker.gd")
const LaunchMenuUpdateButton := preload("res://plugins/itch/core/launch_menu_update_button.gd")
const ModalDialog := preload("res://plugins/itch/core/modal_dialog.gd")
const UmuInstaller := preload("res://plugins/itch/core/umu_installer.gd")
const WindowsRunners := preload("res://plugins/itch/core/windows_runners.gd")
const WindowsLaunchNotice := preload("res://plugins/itch/core/windows_launch_notice.gd")

const APPS_CACHE_FILE := "apps.json"
## itch.io also hosts tools, assets, soundtracks, comics, ...
const GAME_CLASSIFICATION := "game"
const BYTES_PER_MB := 1024 * 1024
const BYTES_PER_KB := 1024.0
const SIZE_UNITS: Array[String] = ["B", "KB", "MB", "GB", "TB"]
## The library can load before butlerd answers. Once butler started, keep
## asking for the installed games for up to 5 seconds before trusting the
## cached install state.
const CAVES_RETRY_ATTEMPTS := 10
const CAVES_RETRY_INTERVAL_SEC := 0.5
## Settings that change which games the library shows.
const LIBRARY_CONTENT_SETTINGS: Array[String] = [
	SettingsKeys.FILTER_UNSUPPORTED, SettingsKeys.SHOW_PURCHASES, SettingsKeys.HIDDEN_COLLECTIONS, SettingsKeys.OFFER_WINDOWS_BUILDS,
]
## Added to the install-options label of a Windows build, after the runner's
## label, e.g. "game-win.zip  (31.3 MB) · Windows, through umu (Proton)".
const WINDOWS_UPLOAD_LABEL_PREFIX := " · Windows, through "

var settings_manager := load("res://core/global/settings_manager.tres") as SettingsManager
var launch_resolver: LaunchResolver
var update_tracker := UpdateTracker.new()
var update_button := LaunchMenuUpdateButton.new()
var umu_installer := UmuInstaller.new()

@onready var itch: ItchClient = get_tree().get_first_node_in_group("itch_client")

## OpenGamepadUI installs one game at a time, so a single slot is enough to
## tell which launch item butlerd's progress belongs to.
var _installing_item: LibraryLaunchItem
## Settings are often toggled several times in a row. Changes made while a
## sync runs are applied by one more sync afterwards.
var _sync_running := false
var _sync_requested_again := false


func _ready() -> void:
	super()
	library_id = "itch"
	logger_name = "itch"
	logger = Log.get_logger(logger_name, log_level)
	launch_resolver = LaunchResolver.new(itch, logger)
	itch.logged_in.connect(_on_itch_logged_in)
	settings_manager.setting_changed.connect(_on_settings_manager_setting_changed)
	itch.install_progressed.connect(_on_itch_install_progressed)
	itch.install_failed.connect(_on_itch_install_failed)
	_add_helper_nodes()
	logger.info("itch.io library loaded")


func _add_helper_nodes() -> void:
	update_tracker.itch = itch
	update_tracker.logger = logger
	add_child(update_tracker)
	var launch_failure_watcher := LaunchFailureWatcher.new()
	launch_failure_watcher.logger = logger
	launch_failure_watcher.library_id = library_id
	add_child(launch_failure_watcher)
	# OpenGamepadUI has no update button of its own.
	update_button.library = self
	update_button.update_check_requested.connect(_on_update_button_update_check_requested)
	add_child(update_button)
	var windows_launch_notice := WindowsLaunchNotice.new()
	windows_launch_notice.library_id = library_id
	add_child(windows_launch_notice)
	umu_installer.installed.connect(_on_umu_installer_installed)
	add_child(umu_installer)
	_install_umu_when_windows_builds_are_offered()


## Runs in the background: the library shows native games meanwhile, and
## syncs again once umu is installed.
func _install_umu_when_windows_builds_are_offered() -> void:
	if settings_manager.get_value(SettingsKeys.SECTION, SettingsKeys.OFFER_WINDOWS_BUILDS, true):
		umu_installer.ensure_umu()


#region Library contract

func get_library_launch_items() -> Array[LibraryLaunchItem]:
	var loaded_items: Array[LibraryLaunchItem] = []
	var items: Variant = await _load_library(Cache.FLAGS.LOAD | Cache.FLAGS.SAVE)
	if items != null:
		loaded_items.assign(items)
	return loaded_items


## OpenGamepadUI shows its install-location picker whenever this returns
## locations.
func get_available_install_locations(_item: LibraryLaunchItem = null) -> Array[Library.InstallLocation]:
	var install_locations: Array[Library.InstallLocation] = []
	for butler_location in await itch.get_install_locations():
		var size_info: Dictionary = butler_location.get("sizeInfo", {})
		var install_location := Library.InstallLocation.new()
		install_location.id = butler_location.get("id", "")
		install_location.name = butler_location.get("path", "")
		install_location.description = "itch.io install folder"
		install_location.total_space_mb = int(size_info.get("totalSize", 0)) / BYTES_PER_MB
		install_location.free_space_mb = int(size_info.get("freeSize", 0)) / BYTES_PER_MB
		install_locations.append(install_location)
	return install_locations


## Lets the user pick the upload to install when a game has several builds
## that run here (32 and 64 bit, demo and full version, Windows through
## umu, ...). Windows builds say what they'd run through.
func get_install_options(item: LibraryLaunchItem) -> Array[Library.InstallOption]:
	var game_id := int(_game_of(item).get("id", 0))
	if item.installed or game_id == 0:
		return []
	var windows_runner := WindowsRunners.find_preferred()
	var upload_labels := []
	for upload in await itch.get_installable_uploads(game_id):
		var upload_label := _upload_label(upload, windows_runner)
		if upload_label != "":
			upload_labels.append(upload_label)
	if upload_labels.size() <= 1:
		return []
	var upload_option := Library.InstallOption.new()
	upload_option.id = ItchClient.UPLOAD_OPTION
	upload_option.name = "Version"
	upload_option.description = "Which upload of this game to install"
	upload_option.value_type = TYPE_STRING
	upload_option.values = upload_labels
	return [upload_option]


## "" for uploads without a name. Labels are matched back to uploads by
## ItchClient.upload_matches_label, which only reads up to the size.
func _upload_label(upload: Dictionary, windows_runner: Dictionary) -> String:
	var upload_name: String = upload.get("displayName", "")
	if upload_name == "":
		upload_name = upload.get("filename", "")
	if upload_name == "":
		return ""
	var upload_label := upload_name + ItchClient.UPLOAD_SIZE_SEPARATOR + _format_size(int(upload.get("size", 0))) + ")"
	var is_windows_only := not HostPlatforms.lists_native_platform(upload) and HostPlatforms.lists_platform(upload, HostPlatforms.WINDOWS_PLATFORM)
	if is_windows_only and not windows_runner.is_empty():
		upload_label += WINDOWS_UPLOAD_LABEL_PREFIX + windows_runner["label"]
	return upload_label


func install_to(item: LibraryLaunchItem, location: Library.InstallLocation = null, options: Dictionary = {}) -> void:
	var install_options := options.duplicate()
	if location != null and location.id != "":
		install_options[ItchClient.INSTALL_LOCATION_OPTION] = location.id
	_installing_item = item
	var success := await itch.install(_game_of(item), install_options)
	if success:
		await _point_item_at_installed_game(item)
	_installing_item = null
	logger.info("Install of '" + item.name + "' finished. Success: " + str(success))
	_emit_when_install_manager_waits(install_completed, item, success)
	if success:
		_refresh_library_menu(item)


func update(item: LibraryLaunchItem) -> void:
	var cave_id := item.provider_app_id
	if not update_tracker.has_update(cave_id):
		await update_tracker.check_one(cave_id)
	var update_choice := update_tracker.update_choice_for(cave_id)
	var success := false
	if update_choice.is_empty():
		ModalDialog.show_message(get_tree(), "No update is available for " + item.name + ".", logger)
	else:
		_installing_item = item
		success = await itch.update(_game_of(item), cave_id, update_choice)
		if success:
			update_tracker.forget(cave_id)
			await _point_item_at_installed_game(item)
		_installing_item = null
	logger.info("Update of '" + item.name + "' finished. Success: " + str(success))
	_emit_when_install_manager_waits(update_completed, item, success)
	if success:
		_refresh_library_menu(item)


func uninstall(item: LibraryLaunchItem) -> void:
	var cave_id := item.provider_app_id
	var success := await itch.uninstall(cave_id)
	if success:
		update_tracker.forget(cave_id)
		_mark_not_installed(item)
	logger.info("Uninstall of '" + item.name + "' finished. Success: " + str(success))
	_emit_when_install_manager_waits(uninstall_completed, item, success)
	if success:
		_refresh_library_menu(item)
		update_button.focus_launch_button()


func has_update(item: LibraryLaunchItem) -> bool:
	return item.installed and update_tracker.has_update(item.provider_app_id)

#endregion


#region Signal handlers

func _on_itch_logged_in(status: ItchClient.LOGIN_STATUS, _profile: Dictionary) -> void:
	if status != ItchClient.LOGIN_STATUS.OK:
		return
	logger.info("Logged in. Refreshing the itch.io library.")
	update_tracker.check_all()
	_request_library_sync()


func _on_settings_manager_setting_changed(section: String, key: String, _value: Variant) -> void:
	if section == SettingsKeys.SECTION and key == SettingsKeys.OFFER_WINDOWS_BUILDS:
		_install_umu_when_windows_builds_are_offered()
	if section == SettingsKeys.SECTION and key in LIBRARY_CONTENT_SETTINGS:
		logger.info("The '" + key + "' setting changed. Refreshing the itch.io library.")
		_request_library_sync()


func _on_itch_install_progressed(progress: float) -> void:
	if _installing_item != null:
		install_progressed.emit(_installing_item, progress)


func _on_itch_install_failed(game_title: String, message: String) -> void:
	ModalDialog.show_message(get_tree(), "Failed to install: " + game_title + "\n\n" + message, logger)


func _on_umu_installer_installed() -> void:
	logger.info("umu-run was installed. Refreshing the itch.io library to offer Windows builds.")
	_request_library_sync()


func _on_update_button_update_check_requested(item: LibraryLaunchItem) -> void:
	update_tracker.check_one(item.provider_app_id)

#endregion


#region Library loading

## The itch.io games to show on this platform. The cache keeps every game, so
## the platform filter can change without fetching again. Returns null when
## there's no library to load: logged out with no cache, or itch.io couldn't
## be asked.
func _load_library(caching_flags: int) -> Variant:
	var items: Variant = await _all_library_items(bool(caching_flags & Cache.FLAGS.LOAD))
	if items == null:
		return null
	if caching_flags & Cache.FLAGS.SAVE:
		_save_items_to_cache(items)
	return _items_available_on_this_platform(items)


## Every game of the itch.io library: from the cache when `use_cache` is set
## and the cache has games, else from itch.io. Null when neither has them.
func _all_library_items(use_cache: bool) -> Variant:
	var cached_items: Array = _read_cached_items() if use_cache else []
	if not cached_items.is_empty():
		logger.info("itch.io games found in cache. Checking their install state.")
		return await _reconcile_cached_items(cached_items)
	if not itch.is_logged_in:
		logger.info("Not logged in to itch.io yet.")
		return null
	logger.info("Fetching the itch.io library.")
	var fetched_items: Variant = await _fetch_library_items()
	if fetched_items == null:
		logger.warn("Couldn't fetch the itch.io library.")
	return fetched_items


func _read_cached_items() -> Array:
	if not Cache.is_cached(_cache_dir, APPS_CACHE_FILE):
		return []
	var cached_items: Variant = Cache.get_json(_cache_dir, APPS_CACHE_FILE)
	return cached_items if cached_items is Array else []


func _save_items_to_cache(items: Array[LibraryLaunchItem]) -> void:
	var item_dicts := []
	for item in items:
		item_dicts.append(item.to_dict())
	if Cache.save_json(_cache_dir, APPS_CACHE_FILE, item_dicts) != OK:
		logger.warn("Unable to save the itch.io games cache")


func _items_available_on_this_platform(items: Array[LibraryLaunchItem]) -> Array[LibraryLaunchItem]:
	var offered_platforms := HostPlatforms.offered_platforms()
	var available_items: Array[LibraryLaunchItem] = []
	for item in items:
		if _available_on_this_platform(_game_of(item), item.installed, offered_platforms):
			available_items.append(item)
	var hidden_count := items.size() - available_items.size()
	if hidden_count > 0:
		logger.info(str(hidden_count) + " itch.io game(s) hidden: no build for " + ", ".join(offered_platforms) + ".")
	return available_items


func _request_library_sync() -> void:
	if _sync_running:
		_sync_requested_again = true
		return
	_sync_running = true
	await _sync_library_menu()
	_sync_running = false
	if _sync_requested_again:
		_sync_requested_again = false
		_request_library_sync()


## Makes OpenGamepadUI's library show the itch.io games that belong in it now:
## fetched again from itch.io when logged in, else filtered again from the
## cache. When neither works, the games already shown stay.
func _sync_library_menu() -> void:
	var caching_flags: int = Cache.FLAGS.SAVE if itch.is_logged_in else Cache.FLAGS.LOAD
	var items: Variant = await _load_library(caching_flags)
	if items == null:
		logger.warn("Keeping the itch.io games already shown.")
		return
	_remove_games_not_in(items)
	for item in items:
		library_manager.add_library_launch_item(library_id, item)


func _remove_games_not_in(items: Array[LibraryLaunchItem]) -> void:
	var game_names := {}
	for item in items:
		game_names[item.name] = true
	for library_item in library_manager.get_library_items():
		if library_item.get_launch_item(library_id) != null and not game_names.has(library_item.name):
			logger.info("Removing '" + library_item.name + "': it no longer matches the itch.io library settings.")
			library_manager.remove_library_launch_item(library_id, library_item.name)


## Cached install state can be stale: butlerd may have installed, moved or
## lost a game since. butlerd's list of installed games has the last word.
func _reconcile_cached_items(cached_items: Array) -> Array[LibraryLaunchItem]:
	var caves: Variant = await _get_caves_once_butlerd_answers()
	var caves_by_game_id := _caves_by_game_id(caves if caves != null else [])
	var items: Array[LibraryLaunchItem] = []
	for cached_item in cached_items:
		var item := LibraryLaunchItem.from_dict(cached_item)
		var cave: Dictionary = caves_by_game_id.get(int(_game_of(item).get("id", 0)), {})
		if _cave_has_files(cave):
			await _mark_installed(item, cave)
		elif caves != null and item.installed:
			logger.info("'" + item.name + "' is no longer installed.")
			_mark_not_installed(item)
		elif item.installed:
			# butlerd didn't answer, so the cached install state stands.
			launch_resolver.apply_user_library_path(item)
		items.append(item)
	return items


## Returns null when butlerd didn't answer, or butler couldn't be started.
func _get_caves_once_butlerd_answers() -> Variant:
	if not itch.is_bootstrap_finished:
		await itch.bootstrap_finished
	var caves: Variant = await itch.get_caves()
	var attempts := 0
	while caves == null and itch.client_started and attempts < CAVES_RETRY_ATTEMPTS:
		await get_tree().create_timer(CAVES_RETRY_INTERVAL_SEC).timeout
		caves = await itch.get_caves()
		attempts += 1
	if caves == null:
		logger.warn("butlerd didn't list the installed games. Keeping the cached install state.")
	return caves


## Returns null when itch.io couldn't be asked: an empty library would remove
## every game shown.
func _fetch_library_items() -> Variant:
	var games: Variant = await _owned_and_collected_games()
	if games == null:
		return null
	var caves: Variant = await itch.get_caves()
	var installed_caves: Array = caves if caves != null else []
	_uninstall_caves_without_files(installed_caves)
	var caves_by_game_id := _caves_by_game_id(installed_caves)
	var items: Array[LibraryLaunchItem] = []
	var added_game_ids := {}
	for game in games:
		var game_id := int(game.get("id", 0))
		if added_game_ids.has(game_id) or not _is_game(game):
			continue
		added_game_ids[game_id] = true
		items.append(await _build_launch_item(game, caves_by_game_id.get(game_id, {})))
	return items


## Null when either list couldn't be fetched.
func _owned_and_collected_games() -> Variant:
	var owned_games: Variant = await _owned_games()
	var collection_games: Variant = await _visible_collection_games()
	if owned_games == null or collection_games == null:
		return null
	return owned_games + collection_games


func _owned_games() -> Variant:
	if not settings_manager.get_value(SettingsKeys.SECTION, SettingsKeys.SHOW_PURCHASES, true):
		return []
	var owned_keys: Variant = await itch.get_owned_games()
	if owned_keys == null:
		return null
	var games := []
	for owned_key in owned_keys:
		games.append(owned_key.get("game", {}))
	return games


func _visible_collection_games() -> Variant:
	var hidden_collections: Dictionary = settings_manager.get_value(SettingsKeys.SECTION, SettingsKeys.HIDDEN_COLLECTIONS, {})
	var collection_groups: Variant = await itch.get_collection_groups(hidden_collections)
	if collection_groups == null:
		return null
	var games := []
	for collection_group in collection_groups:
		games.append_array(collection_group.get("games", []))
	return games


## butlerd keeps caves whose folder is gone (OpenGamepadUI wiped it with the
## plugin directory in older builds). They're uninstalled in the background:
## nothing is left on disk to lose.
func _uninstall_caves_without_files(caves: Array) -> void:
	var cave_ids_without_files := []
	for cave in caves:
		if not _cave_has_files(cave):
			cave_ids_without_files.append(cave.get("id", ""))
	if cave_ids_without_files.is_empty():
		return
	logger.info("Uninstalling " + str(cave_ids_without_files.size()) + " game(s) whose files are gone.")
	for cave_id in cave_ids_without_files:
		await itch.uninstall(cave_id)


## Game ids are normalized to int: ids that went through the JSON cache come
## back as floats.
func _caves_by_game_id(caves: Array) -> Dictionary:
	var caves_by_game_id := {}
	for cave in caves:
		caves_by_game_id[int(cave.get("game", {}).get("id", 0))] = cave
	return caves_by_game_id


func _is_game(game: Dictionary) -> bool:
	return not game.is_empty() and game.get("classification", GAME_CLASSIFICATION) == GAME_CLASSIFICATION


func _build_launch_item(game: Dictionary, cave: Dictionary) -> LibraryLaunchItem:
	var item := LibraryLaunchItem.new()
	item.name = game.get("title", ItchClient.UNKNOWN_GAME_TITLE)
	item.tags = ["itch"]
	item.categories = ["Game"]
	item.metadata = {"game": game}
	if _cave_has_files(cave):
		await _mark_installed(item, cave)
	return item


## Installed games always show: they run here whatever platforms itch.io
## lists. Games without a build for `offered_platforms` (HTML5 only, Windows
## only without a Windows runner, ...) hide while filtering.
func _available_on_this_platform(game: Dictionary, installed: bool, offered_platforms: Array[String]) -> bool:
	if installed or not settings_manager.get_value(SettingsKeys.SECTION, SettingsKeys.FILTER_UNSUPPORTED, true):
		return true
	return HostPlatforms.lists_any_platform(game, offered_platforms)

#endregion


#region Launch items

func _game_of(item: LibraryLaunchItem) -> Dictionary:
	return item.metadata.get("game", {})


func _cave_has_files(cave: Dictionary) -> bool:
	var install_folder: String = cave.get("installInfo", {}).get("installFolder", "")
	return install_folder != "" and DirAccess.dir_exists_absolute(install_folder)


func _mark_installed(item: LibraryLaunchItem, cave: Dictionary) -> void:
	var install_folder: String = cave.get("installInfo", {}).get("installFolder", "")
	if item.installed and item.cwd != install_folder:
		logger.info("'" + item.name + "' is now installed in " + install_folder)
	item.installed = true
	item.provider_app_id = cave.get("id", "")
	await launch_resolver.apply_to_item(item, cave)


func _mark_not_installed(item: LibraryLaunchItem) -> void:
	item.installed = false
	item.provider_app_id = ""
	item.command = ""
	item.args = []
	item.cwd = ""


## The launch page holds on to this same item, so it's updated in place to
## launch the newly installed files right away.
func _point_item_at_installed_game(item: LibraryLaunchItem) -> void:
	var game_id := int(_game_of(item).get("id", 0))
	var caves: Variant = await itch.get_caves()
	if caves == null:
		caves = []
	for cave in caves:
		if int(cave.get("game", {}).get("id", 0)) == game_id and _cave_has_files(cave):
			await _mark_installed(item, cave)
			logger.info("'" + item.name + "' will launch: " + item.command)
			return
	logger.warn("Could not find the installed files of '" + item.name + "'")

#endregion


#region OpenGamepadUI workarounds

## InstallManager starts waiting for the *_completed signal only after the
## call into the library returns, so an emit before that would be missed.
func _emit_when_install_manager_waits(completed_signal: Signal, item: LibraryLaunchItem, success: bool) -> void:
	completed_signal.emit.call_deferred(item, success)


## OpenGamepadUI's library grid doesn't redraw after installs. Its refresh is
## triggered here. The item is patched in place and never removed and added
## again: the launch page and game settings keep references to the existing
## library item, and the game settings page crashes once its launch items
## are gone.
func _refresh_library_menu(item: LibraryLaunchItem) -> void:
	if not library_manager.has_app(item.name):
		library_manager.add_library_launch_item(library_id, item)
		return
	var library_item := library_manager.get_app_by_name(item.name)
	if library_item.get_launch_item(library_id) == null:
		# _provider_id is how OpenGamepadUI tells which library owns an item.
		item._provider_id = library_id
		library_item.launch_items.push_back(item)
	library_manager.library_item_added.emit(library_item)


#endregion


## e.g. 53712463 -> "51.2 MB". Zero-byte uploads (external link placeholders)
## show as "0 B" so they stand out.
func _format_size(size_bytes: int) -> String:
	var size := float(size_bytes)
	var unit_index := 0
	while size >= BYTES_PER_KB and unit_index < SIZE_UNITS.size() - 1:
		size /= BYTES_PER_KB
		unit_index += 1
	if unit_index == 0:
		return str(size_bytes) + " B"
	return str(snapped(size, 0.1)) + " " + SIZE_UNITS[unit_index]
