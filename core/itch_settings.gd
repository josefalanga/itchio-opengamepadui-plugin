extends MarginContainer

## itch.io plugin settings: login, library filters and visible collections.
##
## The menu shows one account state at a time: a login form while logged
## out, and the account, a logout button and the library options once logged
## in.

const ItchClient := preload("res://plugins/itch/core/itch_client.gd")
const SettingsKeys := preload("res://plugins/itch/core/settings_keys.gd")
const TOGGLE_SCENE := preload("res://core/ui/components/toggle.tscn")
const ITCH_ICON := preload("res://plugins/itch/assets/itch.svg")

enum ACCOUNT_STATE {
	STARTING,
	FAILED_TO_START,
	CONNECTION_LOST,
	LOGGED_OUT,
	LOGGING_IN,
	LOGGED_IN,
}

const LOGIN_ERROR_MESSAGES := {
	ItchClient.LOGIN_STATUS.INVALID_CREDENTIALS: "itch.io didn't accept these credentials.",
	ItchClient.LOGIN_STATUS.UNSUPPORTED_CHALLENGE: "This account asks for a two-factor code or a captcha, which can't be answered here. Log in with an API key instead.",
}
const MISSING_API_KEY_MESSAGE := "Enter an API key."
const MISSING_PASSWORD_LOGIN_MESSAGE := "Enter your username and password."

var settings_manager := load("res://core/global/settings_manager.tres") as SettingsManager
var notification_manager := load("res://core/global/notification_manager.tres") as NotificationManager
var _is_login_in_progress := false

@onready var itch: ItchClient = get_tree().get_first_node_in_group("itch_client")
@onready var account_status := $%AccountStatus as StatusPanel
@onready var login_form := $%LoginForm as VBoxContainer
@onready var login_method_dropdown := $%LoginMethod as Dropdown
@onready var api_key_input := $%ApiKeyInput as ComponentTextInput
@onready var username_input := $%UsernameInput as ComponentTextInput
@onready var password_input := $%PasswordInput as ComponentTextInput
@onready var login_error_label := $%LoginErrorLabel as Label
@onready var login_button := $%LoginButton as CardButton
@onready var logout_button := $%LogoutButton as CardButton
@onready var library_section := $%LibrarySection as VBoxContainer
@onready var filter_unsupported_toggle := $%FilterUnsupported as Toggle
@onready var show_purchases_toggle := $%ShowPurchases as Toggle
@onready var offer_windows_builds_toggle := $%OfferWindowsBuilds as Toggle
@onready var collections_container := $%CollectionsContainer as VBoxContainer


func _ready() -> void:
	_load_saved_settings()
	_connect_signals()
	_show_account_state()
	if itch.is_logged_in:
		_build_collection_toggles()


func _load_saved_settings() -> void:
	login_method_dropdown.add_item("API Key", SettingsKeys.LOGIN_METHODS.API_KEY)
	login_method_dropdown.add_item("Username & Password", SettingsKeys.LOGIN_METHODS.PASSWORD)
	var login_method: int = _get_setting(SettingsKeys.LOGIN_METHOD, SettingsKeys.LOGIN_METHODS.API_KEY)
	login_method_dropdown.select(login_method)
	_show_inputs_for_login_method(login_method)
	username_input.text = _get_setting(SettingsKeys.USERNAME, "")
	filter_unsupported_toggle.button_pressed = _get_setting(SettingsKeys.FILTER_UNSUPPORTED, true)
	show_purchases_toggle.button_pressed = _get_setting(SettingsKeys.SHOW_PURCHASES, true)
	offer_windows_builds_toggle.button_pressed = _get_setting(SettingsKeys.OFFER_WINDOWS_BUILDS, true)


func _connect_signals() -> void:
	itch.bootstrap_finished.connect(_on_itch_bootstrap_finished)
	itch.client_ready.connect(_on_itch_client_ready)
	itch.logged_in.connect(_on_itch_logged_in)
	itch.logged_out.connect(_on_itch_logged_out)
	itch.connection_lost.connect(_on_itch_connection_lost)
	login_button.pressed.connect(_on_login_button_pressed)
	logout_button.pressed.connect(_on_logout_button_pressed)
	login_method_dropdown.item_selected.connect(_on_login_method_dropdown_item_selected)
	filter_unsupported_toggle.toggled.connect(_on_filter_unsupported_toggle_toggled)
	show_purchases_toggle.toggled.connect(_on_show_purchases_toggle_toggled)
	offer_windows_builds_toggle.toggled.connect(_on_offer_windows_builds_toggle_toggled)


#region Account state

func _account_state() -> ACCOUNT_STATE:
	if itch.state == ItchClient.STATE.DISCONNECTED:
		return ACCOUNT_STATE.CONNECTION_LOST
	if itch.is_logged_in:
		return ACCOUNT_STATE.LOGGED_IN
	if _is_login_in_progress:
		return ACCOUNT_STATE.LOGGING_IN
	if itch.is_bootstrap_finished and not itch.client_started:
		return ACCOUNT_STATE.FAILED_TO_START
	if itch.state != ItchClient.STATE.CONNECTED:
		return ACCOUNT_STATE.STARTING
	return ACCOUNT_STATE.LOGGED_OUT


func _show_account_state() -> void:
	var account_state := _account_state()
	_show_account_status(account_state)
	login_form.visible = account_state in [ACCOUNT_STATE.LOGGED_OUT, ACCOUNT_STATE.LOGGING_IN]
	login_button.disabled = account_state == ACCOUNT_STATE.LOGGING_IN
	logout_button.visible = account_state == ACCOUNT_STATE.LOGGED_IN
	library_section.visible = account_state == ACCOUNT_STATE.LOGGED_IN


func _show_account_status(account_state: ACCOUNT_STATE) -> void:
	match account_state:
		ACCOUNT_STATE.STARTING:
			_set_account_status("Starting itch.io...", StatusPanel.STATUS.PAUSED, "gray")
		ACCOUNT_STATE.FAILED_TO_START:
			_set_account_status("The itch.io client (butler) couldn't start. Check your network and restart.", StatusPanel.STATUS.CANCELLED, "red")
		ACCOUNT_STATE.CONNECTION_LOST:
			_set_account_status("The itch.io client (butler) stopped. Restart OpenGamepadUI.", StatusPanel.STATUS.CANCELLED, "red")
		ACCOUNT_STATE.LOGGED_OUT:
			_set_account_status("Not logged in", StatusPanel.STATUS.ALERT, "orange")
		ACCOUNT_STATE.LOGGING_IN:
			_set_account_status("Logging in...", StatusPanel.STATUS.PAUSED, "gray")
		ACCOUNT_STATE.LOGGED_IN:
			_set_account_status("Logged in as " + _profile_name(), StatusPanel.STATUS.ACTIVE, "green")


func _set_account_status(description: String, status: StatusPanel.STATUS, color: String) -> void:
	account_status.description = description
	account_status.status = status
	account_status.color = color


func _profile_name() -> String:
	var user: Dictionary = itch.profile.get("user", {})
	var display_name: String = user.get("displayName", "")
	return display_name if display_name != "" else user.get("username", "")


func _show_login_error(message: String) -> void:
	login_error_label.text = message
	login_error_label.visible = message != ""

#endregion


#region Login

func _show_inputs_for_login_method(login_method: int) -> void:
	var uses_api_key := login_method == SettingsKeys.LOGIN_METHODS.API_KEY
	api_key_input.visible = uses_api_key
	username_input.visible = not uses_api_key
	password_input.visible = not uses_api_key


func _on_login_method_dropdown_item_selected(login_method: int) -> void:
	_show_inputs_for_login_method(login_method)
	_show_login_error("")


## Credentials are never saved: butlerd keeps the session, and resumes it on
## the next start.
func _on_login_button_pressed() -> void:
	var login_method: int = login_method_dropdown.selected
	_set_setting(SettingsKeys.LOGIN_METHOD, login_method)
	if login_method == SettingsKeys.LOGIN_METHODS.API_KEY:
		_log_in_with_api_key(api_key_input.text.strip_edges())
	else:
		_log_in_with_password(username_input.text.strip_edges(), password_input.text)


func _log_in_with_api_key(api_key: String) -> void:
	if api_key == "":
		_show_login_error(MISSING_API_KEY_MESSAGE)
		return
	_start_login()
	itch.login_with_api_key(api_key)


func _log_in_with_password(username: String, password: String) -> void:
	if username == "" or password == "":
		_show_login_error(MISSING_PASSWORD_LOGIN_MESSAGE)
		return
	# The username is kept to fill the form next time. It isn't a secret.
	_set_setting(SettingsKeys.USERNAME, username)
	_start_login()
	itch.login_with_password(username, password)


func _start_login() -> void:
	_is_login_in_progress = true
	_show_login_error("")
	_show_account_state()


func _on_logout_button_pressed() -> void:
	itch.logout()
	var logout_notification := Notification.new("Logged out of itch.io")
	logout_notification.icon = ITCH_ICON
	notification_manager.show(logout_notification)

#endregion


#region itch.io client signals

func _on_itch_bootstrap_finished() -> void:
	_show_account_state()


func _on_itch_client_ready() -> void:
	_show_account_state()


func _on_itch_logged_in(login_status: ItchClient.LOGIN_STATUS, _profile: Dictionary) -> void:
	_is_login_in_progress = false
	if login_status == ItchClient.LOGIN_STATUS.OK:
		api_key_input.text = ""
		password_input.text = ""
		_build_collection_toggles()
	else:
		_show_login_error(LOGIN_ERROR_MESSAGES.get(login_status, ""))
	_show_account_state()


func _on_itch_logged_out() -> void:
	_remove_collection_toggles()
	_show_account_state()


func _on_itch_connection_lost() -> void:
	_show_account_state()

#endregion


#region Library options

## The library reloads itself when this or the other library settings change.
func _on_filter_unsupported_toggle_toggled(pressed: bool) -> void:
	_set_setting(SettingsKeys.FILTER_UNSUPPORTED, pressed)


func _on_show_purchases_toggle_toggled(pressed: bool) -> void:
	_set_setting(SettingsKeys.SHOW_PURCHASES, pressed)


## The library installs umu when this is turned on.
func _on_offer_windows_builds_toggle_toggled(pressed: bool) -> void:
	_set_setting(SettingsKeys.OFFER_WINDOWS_BUILDS, pressed)


func _build_collection_toggles() -> void:
	var collections: Variant = await itch.get_collections()
	# The client already logged the failure. The toggles shown stay as they are.
	if collections == null:
		return
	var hidden_collections: Dictionary = _get_setting(SettingsKeys.HIDDEN_COLLECTIONS, {})
	_remove_collection_toggles()
	for collection in collections:
		var collection_id := str(collection.get("id", 0))
		var collection_toggle: Toggle = TOGGLE_SCENE.instantiate()
		collection_toggle.text = collection.get("title", "Collection " + collection_id)
		collection_toggle.button_pressed = not hidden_collections.has(collection_id)
		collection_toggle.toggled.connect(_on_collection_toggle_toggled.bind(collection_id))
		collections_container.add_child(collection_toggle)


func _remove_collection_toggles() -> void:
	for collection_toggle in collections_container.get_children():
		collection_toggle.queue_free()


func _on_collection_toggle_toggled(pressed: bool, collection_id: String) -> void:
	var hidden_collections: Dictionary = _get_setting(SettingsKeys.HIDDEN_COLLECTIONS, {})
	if pressed:
		hidden_collections.erase(collection_id)
	else:
		hidden_collections[collection_id] = true
	_set_setting(SettingsKeys.HIDDEN_COLLECTIONS, hidden_collections)

#endregion


func _get_setting(key: String, default_value: Variant) -> Variant:
	return settings_manager.get_value(SettingsKeys.SECTION, key, default_value)


func _set_setting(key: String, value: Variant) -> void:
	settings_manager.set_value(SettingsKeys.SECTION, key, value)
