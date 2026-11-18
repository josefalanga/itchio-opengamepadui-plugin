extends Plugin

## itch.io plugin: starts butlerd, itch.io's official launcher daemon, logs in
## and adds the user's itch.io games to the OpenGamepadUI library.

const ItchClient := preload("res://plugins/itch/core/itch_client.gd")
const SettingsKeys := preload("res://plugins/itch/core/settings_keys.gd")
const ITCH_ICON := preload("res://plugins/itch/assets/itch.svg")

var settings_manager := load("res://core/global/settings_manager.tres") as SettingsManager
var notification_manager := load("res://core/global/notification_manager.tres") as NotificationManager
var settings_menu := load("res://plugins/itch/core/itch_settings.tscn") as PackedScene
var itch: ItchClient


func _ready() -> void:
	logger = Log.get_logger("Itch", Log.LEVEL.INFO)
	itch = load("res://plugins/itch/core/itch_client.tscn").instantiate()
	itch.bootstrap_finished.connect(_on_itch_bootstrap_finished)
	itch.client_ready.connect(_on_itch_client_ready)
	itch.logged_in.connect(_on_itch_logged_in)
	itch.connection_lost.connect(_on_itch_connection_lost)
	add_child(itch)
	add_child(load("res://plugins/itch/core/library_itch.tscn").instantiate())


func get_settings_menu() -> Control:
	return settings_menu.instantiate()


func _on_itch_bootstrap_finished() -> void:
	if not itch.client_started:
		_notify("Unable to start the itch.io (butlerd) client")


## butlerd remembers past logins, so its saved session is resumed. Older
## versions of this plugin saved the API key in the settings: it's used once
## when butlerd has no session, and removed after any successful login.
func _on_itch_client_ready() -> void:
	if await itch.try_saved_login():
		return
	var legacy_api_key: String = settings_manager.get_value(SettingsKeys.SECTION, SettingsKeys.API_KEY, "")
	if legacy_api_key != "":
		itch.login_with_api_key(legacy_api_key)
	else:
		_notify("itch.io: open the plugin settings to log in")


func _on_itch_logged_in(status: ItchClient.LOGIN_STATUS, logged_in_profile: Dictionary) -> void:
	match status:
		ItchClient.LOGIN_STATUS.OK:
			_remove_legacy_api_key()
			_notify("Logged in to itch.io as " + logged_in_profile.get("user", {}).get("username", ""))
		ItchClient.LOGIN_STATUS.UNSUPPORTED_CHALLENGE:
			_notify("itch.io asked for a two-factor code or captcha. Log in with an API key instead.")
		_:
			_notify("Failed to log in to itch.io. Check your credentials in the plugin settings.")


func _on_itch_connection_lost() -> void:
	_notify("The itch.io client (butler) stopped. Restart OpenGamepadUI to use your itch.io games.")


func _remove_legacy_api_key() -> void:
	if settings_manager.get_value(SettingsKeys.SECTION, SettingsKeys.API_KEY, "") == "":
		return
	settings_manager.set_value(SettingsKeys.SECTION, SettingsKeys.API_KEY, "")
	logger.info("Removed the API key saved by an older version. butlerd keeps the session instead.")


func _notify(text: String) -> void:
	logger.info(text)
	var itch_notification := Notification.new(text)
	itch_notification.icon = ITCH_ICON
	notification_manager.show(itch_notification)
