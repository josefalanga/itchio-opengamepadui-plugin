extends NodeThread

## Godot interface for butlerd, itch.io's JSON-RPC launcher daemon.
##
## Spawns `butler daemon`, reads its startup handshake from stdout and then
## speaks JSON-RPC 2.0 to it over TCP:
## https://itch.io/docs/butler/launcher-integration.html
## Field names follow https://pkg.go.dev/github.com/itchio/butler/butlerd

const ButlerInstaller := preload("res://plugins/itch/core/butler_installer.gd")
const DownloadStaging := preload("res://plugins/itch/core/download_staging.gd")
const HostPlatforms := preload("res://plugins/itch/core/host_platforms.gd")
const ProgramSearch := preload("res://plugins/itch/core/program_search.gd")

## Separator between an upload name and its size in the install-options
## dropdown, e.g. "bubble-tower-linux.zip  (31.3 MB)".
const UPLOAD_SIZE_SEPARATOR := "  ("
## Install option ids, shared with the library that builds the options.
const UPLOAD_OPTION := "upload"
const INSTALL_LOCATION_OPTION := "install_location_id"
## Installed games live next to butler.db, because OpenGamepadUI trashes the
## plugin directory (user://plugins/itch) on every plugin update.
const GAMES_DIR := "user://butler/games"
const PLUGIN_DIR := "user://plugins/itch"
const ITCH_ADDRESS := "https://itch.io"
const USER_AGENT := "OpenGamepadUI-itch"
const CONNECT_TIMEOUT_MS := 1000
const CONNECT_POLL_INTERVAL_MS := 20
const NEWLINE_BYTE := 10
const UNKNOWN_GAME_TITLE := "Unknown itch.io game"
const ENV_COMMAND := "env"
const BUTLERD_LISTEN_NOTIFICATION := "butlerd/listen-notification"
const PROGRESS_NOTIFICATION := "Progress"
## JSON-RPC's "method not found" error code, sent back for butlerd requests
## this plugin can't answer.
const JSON_RPC_METHOD_NOT_FOUND := -32601
## butlerd asks for these during a password login on accounts with two-factor
## authentication or a captcha challenge. There's no UI to answer them.
const LOGIN_CHALLENGE_REQUESTS: Array[String] = ["Profile.RequestCaptcha", "Profile.RequestTOTP"]
## itch.io's answer when butlerd asks for a build without a download key: the
## game is owned, but butlerd never synced its key.
const MISSING_DOWNLOAD_KEY_ERROR := "you must buy this game to download"
## butler's panic when it resumes a download from a corrupt checkpoint.
const DOWNLOAD_RESUME_PANIC_ERROR := "slice bounds out of range"
## The error calls get when butlerd's connection closes before it answered.
const CONNECTION_LOST_ERROR := "the connection to butlerd was lost"

enum STATE {
	BOOT,
	WAITING_HANDSHAKE,
	CONNECTED,
	## butlerd closed the connection (it crashed or was killed). Nothing will
	## be answered any more.
	DISCONNECTED,
}

enum LOGIN_STATUS {
	OK,
	INVALID_CREDENTIALS,
	UNSUPPORTED_CHALLENGE,
}

# Signals are emitted deferred, because most are raised on the butlerd thread.
signal rpc_response(id: int, result: Variant, error: Variant)
signal rpc_notification(method: String, params: Variant)
signal bootstrap_finished
signal client_ready
signal logged_in(status: LOGIN_STATUS, profile: Dictionary)
signal logged_out
signal connection_lost
## Install or update progress, from 0.0 to 1.0.
signal install_progressed(progress: float)
signal install_failed(game_title: String, message: String)

var proc: InteractiveProcess
var socket: StreamPeerTCP
var state := STATE.BOOT
var client_started := false
## True once butler was looked for and, if found, started.
var is_bootstrap_finished := false
var is_logged_in := false
var profile := {}
var logger := Log.get_logger("ItchClient", Log.LEVEL.INFO)

var _stdout_buffer := ""
var _socket_buffer := PackedByteArray()
var _next_request_id := 1
## Ids of the requests still waiting for butlerd's answer. Requests are sent
## from the client thread and answered on the main thread, hence the mutex.
var _pending_request_ids := {}
var _pending_requests_mutex := Mutex.new()
var _default_install_location_id := ""
var _login_challenge_rejected := false
var _butler_installer := ButlerInstaller.new()


func _ready() -> void:
	add_to_group("itch_client")
	thread_group = SharedThread.new()
	thread_group.name = "ItchClient"
	add_child(_butler_installer)
	bootstrap()


func bootstrap() -> void:
	client_started = await _start_butlerd()
	is_bootstrap_finished = true
	bootstrap_finished.emit.call_deferred()


## Returns true when the butlerd process is running.
func _start_butlerd() -> bool:
	var butler_bin := await _butler_installer.ensure_butler()
	if butler_bin == "":
		return false
	# Started through `env` to give butlerd the PATH the plugin finds runners
	# in, so butlerd offers, lists and updates the same Windows builds.
	var butlerd_path := ":".join(ProgramSearch.search_dirs())
	logger.info("Starting butlerd with PATH=" + butlerd_path)
	proc = InteractiveProcess.new(ENV_COMMAND, ["PATH=" + butlerd_path, butler_bin] + _butlerd_arguments())
	if proc.start() != OK:
		logger.error("Unable to spawn butlerd")
		return false
	state = STATE.WAITING_HANDSHAKE
	return true


func _butlerd_arguments() -> Array:
	return [
		"daemon",
		"--json",
		"--transport", "tcp",
		"--keep-alive",
		"--dbpath", "/".join([ButlerInstaller.butler_dir_path(), "butler.db"]),
		"--address", ITCH_ADDRESS,
		"--user-agent", USER_AGENT,
		# butlerd exits on its own once OpenGamepadUI is gone.
		"--destiny-pid", str(OS.get_process_id()),
	]


func _exit_tree() -> void:
	if socket:
		socket.disconnect_from_host()
	if proc:
		proc.stop()


#region Wire protocol

func _thread_process(_delta: float) -> void:
	if state == STATE.WAITING_HANDSHAKE and proc:
		_read_handshake()
	elif state == STATE.CONNECTED and socket:
		_read_rpc_messages()


## butlerd prints a single JSON line with its TCP address and secret.
func _read_handshake() -> void:
	_stdout_buffer += proc.read()
	var lines := _stdout_buffer.split("\n")
	_stdout_buffer = lines[-1]
	for line_index in range(lines.size() - 1):
		var message := _parse_json_line(lines[line_index])
		if message.get("type", "") != BUTLERD_LISTEN_NOTIFICATION:
			continue
		var address: String = message.get("tcp", {}).get("address", "")
		var secret: String = message.get("secret", "")
		_connect_and_authenticate.call_deferred(address, secret)
		return


## Bytes are buffered until a full line arrives, so a multi-byte character
## split across two reads still decodes correctly.
func _read_rpc_messages() -> void:
	socket.poll()
	if socket.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_handle_lost_connection()
		return
	var available_bytes := socket.get_available_bytes()
	if available_bytes <= 0:
		return
	var chunk := socket.get_partial_data(available_bytes)
	if chunk[0] != OK:
		return
	_socket_buffer.append_array(chunk[1])
	var newline_index := _socket_buffer.find(NEWLINE_BYTE)
	while newline_index != -1:
		var line := _socket_buffer.slice(0, newline_index).get_string_from_utf8()
		_socket_buffer = _socket_buffer.slice(newline_index + 1)
		_dispatch_rpc_message(_parse_json_line(line))
		newline_index = _socket_buffer.find(NEWLINE_BYTE)


## Every call still waiting gets an error answer, so none of them hang, and
## later calls fail right away (_rpc_call checks the state).
func _handle_lost_connection() -> void:
	state = STATE.DISCONNECTED
	_pending_requests_mutex.lock()
	var waiting_request_ids := _pending_request_ids.keys()
	_pending_requests_mutex.unlock()
	logger.error("Lost the connection to butlerd (socket status " + str(socket.get_status()) + "). Failing " + str(waiting_request_ids.size()) + " waiting call(s).")
	for request_id in waiting_request_ids:
		rpc_response.emit.call_deferred(request_id, null, {"message": CONNECTION_LOST_ERROR})
	connection_lost.emit.call_deferred()


func _dispatch_rpc_message(message: Dictionary) -> void:
	var is_request_from_butlerd := message.has("id") and message.has("method")
	if is_request_from_butlerd:
		_reject_butlerd_request(int(message["id"]), message["method"])
	elif message.has("id"):
		rpc_response.emit.call_deferred(int(message["id"]), message.get("result"), message.get("error"))
	elif message.has("method"):
		rpc_notification.emit.call_deferred(message["method"], message.get("params", {}))


## butlerd waits for an answer to every request it sends, so an unanswered
## one hangs the call that caused it. Reply with an error so it fails instead.
func _reject_butlerd_request(request_id: int, method: String) -> void:
	if method in LOGIN_CHALLENGE_REQUESTS:
		_login_challenge_rejected = true
		logger.warn("itch.io asked for " + method + ". Two-factor and captcha logins aren't supported. Log in with an API key instead.")
	else:
		logger.warn("butlerd asked for " + method + ", which this plugin can't answer.")
	var reply := {
		"jsonrpc": "2.0",
		"id": request_id,
		"error": {"code": JSON_RPC_METHOD_NOT_FOUND, "message": method + " is not supported by this client"},
	}
	_send_line(JSON.stringify(reply))


## Returns {} for blank lines and anything that isn't a JSON object.
func _parse_json_line(line: String) -> Dictionary:
	if line.strip_edges() == "":
		return {}
	var parsed: Variant = _normalize_json(JSON.parse_string(line))
	if parsed is Dictionary:
		return parsed
	return {}


func _connect_and_authenticate(address: String, secret: String) -> void:
	socket = StreamPeerTCP.new()
	if socket.connect_to_host(address.get_slice(":", 0), int(address.get_slice(":", 1))) != OK:
		logger.error("Unable to connect to butlerd at " + address)
		return
	var waited_ms := 0
	while socket.get_status() == StreamPeerTCP.STATUS_CONNECTING and waited_ms < CONNECT_TIMEOUT_MS:
		socket.poll()
		OS.delay_msec(CONNECT_POLL_INTERVAL_MS)
		waited_ms += CONNECT_POLL_INTERVAL_MS
	if socket.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		logger.error("Timed out connecting to butlerd at " + address)
		return
	state = STATE.CONNECTED
	var result := await _rpc_call("Meta.Authenticate", {"secret": secret})
	if result.has("error"):
		logger.error("butlerd authentication failed: " + _rpc_error_message(result))
		return
	logger.info("Connected and authenticated with butlerd")
	client_ready.emit.call_deferred()


func _send_line(text: String) -> void:
	if socket:
		socket.put_data((text + "\n").to_utf8_buffer())


## Godot parses every JSON number as a float and writes 7670.0 back out, which
## butlerd's int64 fields reject (RPC error -32700). Whole floats become ints
## on the way in and on the way out (game dicts also come from the JSON cache).
static func _normalize_json(value: Variant) -> Variant:
	if value is Dictionary:
		var normalized_dictionary := {}
		for key in value:
			normalized_dictionary[key] = _normalize_json(value[key])
		return normalized_dictionary
	if value is Array:
		var normalized_array := []
		for item in value:
			normalized_array.append(_normalize_json(item))
		return normalized_array
	if value is float and is_finite(value) and value == floor(value):
		return int(value)
	return value


## Sends a request and waits for the response with the same id. Returns the
## result dictionary, or {"error": ...} when butlerd answered with an error.
func _rpc_call(method: String, params: Dictionary = {}) -> Dictionary:
	# Before the connection there's nobody to answer, so waiting would hang.
	if state != STATE.CONNECTED:
		return {"error": {"message": method + " called before butlerd connected"}}
	var request_id := _next_request_id
	_next_request_id += 1
	var request := {"jsonrpc": "2.0", "id": request_id, "method": method, "params": params}
	_set_request_pending(request_id, true)
	_send_line(JSON.stringify(_normalize_json(request)))
	# rpc_response's arguments: id, result, error.
	var response: Array = [-1, null, null]
	while response[0] != request_id:
		response = await rpc_response
	_set_request_pending(request_id, false)
	if response[2] != null:
		return {"error": response[2]}
	if response[1] is Dictionary:
		return response[1]
	return {}


func _set_request_pending(request_id: int, is_pending: bool) -> void:
	_pending_requests_mutex.lock()
	if is_pending:
		_pending_request_ids[request_id] = true
	else:
		_pending_request_ids.erase(request_id)
	_pending_requests_mutex.unlock()


## butlerd answers Fetch.* calls from its local cache and flags `stale` when
## that cache is old, or empty on a new database, so stale answers are asked
## again from itch.io.
func _fetch(method: String, params: Dictionary) -> Dictionary:
	var result := await _rpc_call(method, params)
	if result.get("stale", false):
		logger.info(method + " answered from a stale cache. Fetching fresh data from itch.io.")
		var fresh_params := params.duplicate()
		fresh_params["fresh"] = true
		result = await _rpc_call(method, fresh_params)
	if result.has("error"):
		logger.warn(method + " failed: " + _rpc_error_message(result))
	return result


## The concise "message" of a butlerd error, or the whole error without one.
func _rpc_error_message(result: Dictionary) -> String:
	var error: Variant = result.get("error", null)
	if error is Dictionary and (error as Dictionary).get("message", "") != "":
		return error["message"]
	return str(error)


## SharedThread.exec() hands each caller the result whose Callable equals its
## own, and Godot treats f.bind(a) and f.bind(b) as equal, so two calls with
## different arguments could swap results, or one could be dropped from the
## queue. A new lambda per call is unique.
func _run_on_thread(method: Callable) -> Variant:
	var unique_call := func() -> Variant: return await method.call()
	return await thread_group.exec(unique_call)

#endregion


#region Login

func login_with_api_key(api_key: String) -> void:
	await _run_on_thread(_login.bind("Profile.LoginWithAPIKey", {"apiKey": api_key}))


func login_with_password(username: String, password: String) -> void:
	await _run_on_thread(_login.bind("Profile.LoginWithPassword", {"username": username, "password": password}))


func _login(method: String, params: Dictionary) -> void:
	_login_challenge_rejected = false
	var result := await _rpc_call(method, params)
	if result.has("error"):
		logger.warn(method + " failed: " + _rpc_error_message(result))
		var status := LOGIN_STATUS.UNSUPPORTED_CHALLENGE if _login_challenge_rejected else LOGIN_STATUS.INVALID_CREDENTIALS
		_set_logged_out()
		logged_in.emit.call_deferred(status, {})
		return
	_set_logged_in(result.get("profile", {}))


## Resumes the most recent login butlerd remembers. Returns true on success.
func try_saved_login() -> bool:
	return await _run_on_thread(_try_saved_login)


func _try_saved_login() -> bool:
	var list_result := await _rpc_call("Profile.List")
	var saved_profiles: Array = list_result.get("profiles", [])
	if saved_profiles.is_empty():
		return false
	var latest_profile: Dictionary = saved_profiles[0]
	for saved_profile in saved_profiles:
		if str(saved_profile.get("lastConnected", "")) > str(latest_profile.get("lastConnected", "")):
			latest_profile = saved_profile
	var use_result := await _rpc_call("Profile.UseSavedLogin", {"profileId": latest_profile.get("id", 0)})
	if use_result.has("error"):
		logger.warn("Profile.UseSavedLogin failed: " + _rpc_error_message(use_result))
		return false
	_set_logged_in(use_result.get("profile", {}))
	return true


## Makes butlerd forget the profile, so the next start doesn't log back in.
func logout() -> void:
	await _run_on_thread(_logout)


func _logout() -> void:
	if not is_logged_in:
		return
	var result := await _rpc_call("Profile.Forget", {"profileId": _profile_id()})
	if result.has("error"):
		logger.warn("Profile.Forget failed: " + _rpc_error_message(result))
	logger.info("Logged out of itch.io")
	_set_logged_out()
	logged_out.emit.call_deferred()


func _set_logged_in(logged_in_profile: Dictionary) -> void:
	profile = logged_in_profile
	is_logged_in = true
	logged_in.emit.call_deferred(LOGIN_STATUS.OK, profile)


func _set_logged_out() -> void:
	profile = {}
	is_logged_in = false


func _profile_id() -> int:
	return int(profile.get("id", profile.get("user", {}).get("id", 0)))

#endregion


#region Library

## Every game the profile owns a download key for, as {"downloadKey", "game"}.
## Returns null when itch.io couldn't be asked, so callers can tell that apart
## from "owns nothing".
func get_owned_games() -> Variant:
	return await _run_on_thread(_get_owned_games)


func _get_owned_games() -> Variant:
	if not is_logged_in:
		return null
	return _items_or_null(await _fetch("Fetch.ProfileOwnedKeys", {"profileId": _profile_id()}))


## The profile's collections, each with its "id" and "title". Returns null
## when itch.io couldn't be asked.
func get_collections() -> Variant:
	return await _run_on_thread(_get_collections)


func _get_collections() -> Variant:
	if not is_logged_in:
		return null
	return _items_or_null(await _fetch("Fetch.ProfileCollections", {"profileId": _profile_id()}))


## Every collection except the hidden ones, as {"id", "title", "games"}.
## Collection games aren't necessarily owned: users also collect free games.
## `hidden_collection_ids` holds collection ids as strings. Returns null when
## any collection couldn't be fetched, since a partial list would drop games.
func get_collection_groups(hidden_collection_ids: Dictionary = {}) -> Variant:
	return await _run_on_thread(_get_collection_groups.bind(hidden_collection_ids))


func _get_collection_groups(hidden_collection_ids: Dictionary) -> Variant:
	var collections: Variant = await _get_collections()
	if collections == null:
		return null
	var groups := []
	for collection in collections:
		var collection_id: int = collection.get("id", 0)
		if hidden_collection_ids.has(str(collection_id)):
			continue
		var games: Variant = await _fetch_collection_games(collection_id)
		if games == null:
			return null
		groups.append({"id": collection_id, "title": collection.get("title", ""), "games": games})
	return groups


## Collection games come in pages linked by a cursor. Returns null when a page
## couldn't be fetched.
func _fetch_collection_games(collection_id: int) -> Variant:
	var games := []
	var cursor: Variant = null
	while true:
		var params := {"profileId": _profile_id(), "collectionId": collection_id}
		if cursor != null:
			params["cursor"] = cursor
		var result := await _fetch("Fetch.Collection.Games", params)
		if result.has("error"):
			return null
		for collection_game in result.get("items", []):
			var game: Dictionary = collection_game.get("game", {})
			if not game.is_empty():
				games.append(game)
		cursor = result.get("nextCursor", null)
		if cursor == null:
			break
	return games


## Every installed game ("cave" in butlerd terms). Returns null when butlerd
## couldn't answer, so callers can tell that apart from "nothing installed".
func get_caves() -> Variant:
	return await _run_on_thread(_get_caves)


func _get_caves() -> Variant:
	return _items_or_null(await _fetch("Fetch.Caves", {}))


## The "items" of a Fetch.* result, or null when the fetch failed.
func _items_or_null(fetch_result: Dictionary) -> Variant:
	if fetch_result.has("error"):
		return null
	return fetch_result.get("items", [])


## The uploads of a game that are builds for a platform this machine runs,
## native builds first, then butlerd's order of preference.
func get_installable_uploads(game_id: int) -> Array:
	return await _run_on_thread(_get_installable_uploads.bind(game_id))


## butlerd's "compatible" also keeps uploads that aren't builds (HTML games,
## soundtracks, source code, ...). Those are never offered.
func _get_installable_uploads(game_id: int) -> Array:
	var offered_platforms := HostPlatforms.offered_platforms()
	var uploads := await _fetch_game_uploads(game_id, true)
	if offered_platforms.has(HostPlatforms.WINDOWS_PLATFORM):
		# butlerd counts Windows builds as compatible only when it found a
		# runner itself, and which runners it knows depends on its version.
		uploads = _with_uploads_appended(uploads, await _fetch_game_uploads(game_id, false))
	var native_uploads := []
	var other_platform_uploads := []
	for upload in uploads:
		if HostPlatforms.lists_native_platform(upload):
			native_uploads.append(upload)
		elif HostPlatforms.lists_any_platform(upload, offered_platforms):
			other_platform_uploads.append(upload)
		else:
			logger.info("Game " + str(game_id) + ": upload '" + str(upload.get("filename", "")) + "' (type " + str(upload.get("type", "")) + ") is not a build for " + ", ".join(offered_platforms) + ", not offered.")
	logger.info("Game " + str(game_id) + ": " + str(native_uploads.size()) + " native and " + str(other_platform_uploads.size()) + " other platform upload(s) installable.")
	return native_uploads + other_platform_uploads


func _fetch_game_uploads(game_id: int, only_compatible: bool) -> Array:
	var result := await _fetch("Fetch.GameUploads", {"gameId": game_id, "compatible": only_compatible})
	return result.get("uploads", [])


## `uploads`, then the ones of `more_uploads` it doesn't have yet.
func _with_uploads_appended(uploads: Array, more_uploads: Array) -> Array:
	var upload_ids := {}
	for upload in uploads:
		upload_ids[int(upload.get("id", 0))] = true
	var merged_uploads := uploads.duplicate()
	for upload in more_uploads:
		if not upload_ids.has(int(upload.get("id", 0))):
			merged_uploads.append(upload)
	return merged_uploads


## Every install location, the default one first so OpenGamepadUI's picker
## focuses it. Locations inside the plugin directory are left out: older
## builds installed games there, and OpenGamepadUI wipes it on plugin updates.
func get_install_locations() -> Array:
	return await _run_on_thread(_get_install_locations)


func _get_install_locations() -> Array:
	var result := await _rpc_call("Install.Locations.List")
	if result.has("error"):
		logger.warn("Install.Locations.List failed: " + _rpc_error_message(result))
		return []
	var default_path := ProjectSettings.globalize_path(GAMES_DIR)
	var plugin_path := ProjectSettings.globalize_path(PLUGIN_DIR)
	var default_locations := []
	var other_locations := []
	for location in result.get("installLocations", []):
		var path: String = location.get("path", "")
		if path.begins_with(plugin_path):
			logger.info("Ignoring install location inside the plugin directory: " + path)
		elif path == default_path:
			default_locations.append(location)
		else:
			other_locations.append(location)
	return default_locations + other_locations


## The id of the GAMES_DIR install location, created on first use.
func _default_install_location() -> String:
	if _default_install_location_id != "":
		return _default_install_location_id
	var default_path := ProjectSettings.globalize_path(GAMES_DIR)
	var list_result := await _rpc_call("Install.Locations.List")
	for location in list_result.get("installLocations", []):
		if location.get("path", "") == default_path:
			_default_install_location_id = location.get("id", "")
			return _default_install_location_id
	DirAccess.make_dir_recursive_absolute(default_path)
	var add_result := await _rpc_call("Install.Locations.Add", {"path": default_path})
	if add_result.has("error"):
		logger.error("Install.Locations.Add failed: " + _rpc_error_message(add_result))
		return ""
	_default_install_location_id = add_result.get("installLocation", {}).get("id", "")
	return _default_install_location_id


## Looks for updates. With no cave ids, butlerd checks every installed game.
## Returns the GameUpdate dicts found, or null when the check itself failed,
## so a failed check never reads as "no updates".
func check_updates(cave_ids: Array = []) -> Variant:
	return await _run_on_thread(_check_updates.bind(cave_ids))


func _check_updates(cave_ids: Array) -> Variant:
	var params := {}
	if not cave_ids.is_empty():
		params["caveIds"] = cave_ids
	var result := await _rpc_call("CheckUpdate", params)
	if result.has("error"):
		logger.warn("CheckUpdate failed: " + _rpc_error_message(result))
		return null
	# One game failing its check shows up here while the rest stays valid.
	for warning in result.get("warnings", []):
		logger.warn("CheckUpdate warning: " + str(warning))
	var updates: Array = result.get("updates", [])
	logger.info("CheckUpdate found " + str(updates.size()) + " update(s) for " + (str(cave_ids) if not cave_ids.is_empty() else "all games"))
	return updates


## The files butlerd can launch for an installed game, best first. Returns null
## when butlerd couldn't answer.
func get_launch_targets(cave_id: String) -> Variant:
	return await _run_on_thread(_get_launch_targets.bind(cave_id))


func _get_launch_targets(cave_id: String) -> Variant:
	var result := await _rpc_call("Launch.GetTargets", {"caveId": cave_id})
	if result.has("error"):
		logger.warn("Launch.GetTargets failed for cave " + cave_id + ": " + _rpc_error_message(result))
		return null
	return result.get("targets", [])

#endregion


#region Install, update, uninstall

## Installs a game. `options` may name the upload (UPLOAD_OPTION, the value
## the user picked in the install-options dropdown) and the install location
## (INSTALL_LOCATION_OPTION). Returns true on success.
func install(game: Dictionary, options: Dictionary = {}) -> bool:
	return await _run_on_thread(_install.bind(game, options))


func _install(game: Dictionary, options: Dictionary) -> bool:
	var game_id: int = int(game.get("id", 0))
	var installed_cave: Variant = await _find_installed_cave(game_id)
	if installed_cave == null:
		_report_install_failure(game, "Couldn't check whether this game is already installed. Try again.")
		return false
	# butlerd refuses a second install of the same upload, and the library
	# only offers Install when its cached state missed this install.
	if not installed_cave.is_empty():
		logger.info("Game " + str(game_id) + " is already installed in cave " + str(installed_cave.get("id", "")) + ". Using that install, the picked upload and location are ignored.")
		return true
	var upload := await _choose_installable_upload(game_id, options.get(UPLOAD_OPTION, ""))
	if upload.is_empty():
		_report_install_failure(game, "This game has no download for this platform.")
		return false
	var queue_params := {
		"game": game,
		"upload": upload,
		"reason": "install",
		"installLocationId": await _install_location_from(options),
	}
	return await _queue_and_perform_install(game, queue_params)


## Installs the upload and build of a GameUpdateChoice over an installed game.
func update(game: Dictionary, cave_id: String, update_choice: Dictionary) -> bool:
	return await _run_on_thread(_update.bind(game, cave_id, update_choice))


func _update(game: Dictionary, cave_id: String, update_choice: Dictionary) -> bool:
	var cave_result := await _rpc_call("Fetch.Cave", {"caveId": cave_id})
	var cave: Dictionary = cave_result.get("cave", {})
	if cave.is_empty():
		_report_install_failure(game, "The installed copy of this game could not be found. Reinstall it.")
		return false
	var update_build: Variant = update_choice.get("build", null)
	# Without a build, butlerd reuses the installed one (Install.Queue fills
	# in cave.Build), which would pair an old build with a different upload.
	if update_build == null and cave.get("build") is Dictionary:
		_report_install_failure(game, "This update replaces the installed version with a different upload. Uninstall the game and install it again to get it.")
		return false
	var queue_params := {
		"caveId": cave_id,
		"game": game,
		"upload": update_choice.get("upload", {}),
		"reason": "update",
	}
	if update_build is Dictionary:
		queue_params["build"] = update_build
	logger.info("Updating cave " + cave_id + " to upload " + str(queue_params["upload"].get("id", 0)) + ", build " + str(queue_params.get("build", {}).get("id", "none")))
	return await _queue_and_perform_install(game, queue_params)


## Uninstalls a cave. Returns true on success.
func uninstall(cave_id: String) -> bool:
	return await _run_on_thread(_uninstall.bind(cave_id))


func _uninstall(cave_id: String) -> bool:
	var result := await _rpc_call("Uninstall.Perform", {"caveId": cave_id})
	if result.has("error"):
		logger.error("Uninstall.Perform failed for cave " + cave_id + ": " + _rpc_error_message(result))
		return false
	return true


## The upload matching the user's dropdown pick, or butlerd's first
## installable upload when nothing was picked. {} when there's none.
func _choose_installable_upload(game_id: int, picked_upload_label: String) -> Dictionary:
	var uploads := await _get_installable_uploads(game_id)
	if uploads.is_empty():
		return {}
	if picked_upload_label == "":
		return uploads[0]
	for upload in uploads:
		if upload_matches_label(upload, picked_upload_label):
			return upload
	logger.warn("Picked upload '" + picked_upload_label + "' not found. Installing the default upload.")
	return uploads[0]


## True when `label` (an install-options dropdown value) names `upload`. The
## dropdown shows "<name>  (<size>)", so the bare name matches too.
static func upload_matches_label(upload: Dictionary, label: String) -> bool:
	for name_key in ["displayName", "filename"]:
		var upload_name: String = upload.get(name_key, "")
		if upload_name != "" and (label == upload_name or label.begins_with(upload_name + UPLOAD_SIZE_SEPARATOR)):
			return true
	return false


func _install_location_from(options: Dictionary) -> String:
	var picked_location_id: String = options.get(INSTALL_LOCATION_OPTION, "")
	if picked_location_id != "":
		return picked_location_id
	return await _default_install_location()


## The game's installed cave, {} when it isn't installed, or null when
## butlerd couldn't answer. Caves whose folder is gone (OpenGamepadUI wiped it
## with the plugin directory) are uninstalled on the way, since butlerd would
## refuse a new install over them.
func _find_installed_cave(game_id: int) -> Variant:
	var result := await _rpc_call("Fetch.Caves", {"filters": {"gameId": game_id}})
	if result.has("error"):
		logger.warn("Fetch.Caves failed for game " + str(game_id) + ": " + _rpc_error_message(result))
		return null
	var installed_cave := {}
	for cave in result.get("items", []):
		var install_folder: String = cave.get("installInfo", {}).get("installFolder", "")
		if DirAccess.dir_exists_absolute(install_folder):
			installed_cave = cave
			continue
		logger.info("Uninstalling cave " + str(cave.get("id", "")) + " of game " + str(game_id) + ": its install folder is missing")
		await _rpc_call("Uninstall.Perform", {"caveId": cave.get("id", "")})
	return installed_cave


## Install.Queue is called without queueDownload: that flag also records a
## download for butler's own download loop (Downloads.Drive), which this plugin
## doesn't run. Nothing would ever mark it finished, and butlerd refuses to
## queue an update for a game with an unfinished download.
func _queue_and_perform_install(game: Dictionary, queue_params: Dictionary) -> bool:
	var queue_result := await _rpc_call("Install.Queue", queue_params)
	if MISSING_DOWNLOAD_KEY_ERROR in _rpc_error_message(queue_result):
		logger.info("itch.io refused the download for lack of a download key. Syncing owned keys and retrying.")
		await _fetch("Fetch.ProfileOwnedKeys", {"profileId": _profile_id(), "fresh": true})
		queue_result = await _rpc_call("Install.Queue", queue_params)
	if queue_result.has("error"):
		_report_install_failure(game, _rpc_error_message(queue_result))
		return false
	# One handler per install, so an install finishing first doesn't
	# disconnect another one's progress.
	var forward_progress := func(method: String, params: Variant) -> void:
		if method == PROGRESS_NOTIFICATION and params is Dictionary:
			install_progressed.emit.call_deferred(float(params.get("progress", 0.0)))
	rpc_notification.connect(forward_progress)
	var perform_result := await _perform_install(queue_result.get("id", ""), queue_result.get("stagingFolder", ""))
	rpc_notification.disconnect(forward_progress)
	if perform_result.has("error"):
		_report_install_failure(game, _rpc_error_message(perform_result))
		return false
	return true


## Retries once from scratch when butler can't resume a corrupt download.
func _perform_install(task_id: String, staging_folder: String) -> Dictionary:
	var perform_params := {"id": task_id, "stagingFolder": staging_folder}
	var result := await _rpc_call("Install.Perform", perform_params)
	# The panic text can sit in the error's data rather than its message.
	if DOWNLOAD_RESUME_PANIC_ERROR in str(result.get("error", "")):
		logger.warn("butler couldn't resume the download. Clearing it and downloading again.")
		DownloadStaging.clear_download_state(staging_folder, logger)
		result = await _rpc_call("Install.Perform", perform_params)
	return result


func _report_install_failure(game: Dictionary, message: String) -> void:
	var game_title: String = game.get("title", UNKNOWN_GAME_TITLE)
	logger.error("Install of '" + game_title + "' failed: " + message)
	install_failed.emit.call_deferred(game_title, message)

#endregion
