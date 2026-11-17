extends MarginContainer

## itch.io plugin settings: login, library filters and visible collections.

const ItchClient := preload("res://plugins/itch/core/itch_client.gd")
const SettingsKeys := preload("res://plugins/itch/core/settings_keys.gd")
const TOGGLE_SCENE := preload("res://core/ui/components/toggle.tscn")
const ITCH_ICON := preload("res://plugins/itch/assets/itch.svg")

var settings_manager := load("res://core/global/settings_manager.tres") as SettingsManager
var notification_manager := load("res://core/global/notification_manager.tres") as NotificationManager

@onready var itch: ItchClient = get_tree().get_first_node_in_group("itch_client")
@onready var butler_status := $%Status as StatusPanel
@onready var connected_status := $%ConnectedStatus as StatusPanel
@onready var logged_in_status := $%LoggedInStatus as StatusPanel
@onready var login_method_dropdown := $%LoginMethod as Dropdown
@onready var api_key_input := $%ApiKeyInput as ComponentTextInput
@onready var username_input := $%UsernameInput as ComponentTextInput
@onready var password_input := $%PasswordInput as ComponentTextInput
@onready var save_button := $%SaveButton as CardButton
@onready var logout_button := $%LogoutButton as CardButton
@onready var filter_unsupported_toggle := $%FilterUnsupported as Toggle
@onready var show_purchases_toggle := $%ShowPurchases as Toggle
@onready var collections_container := $%CollectionsContainer as VBoxContainer


func _ready() -> void:
	_show_butler_status()
	_show_connected_status()
	_show_logged_in_status(ItchClient.LOGIN_STATUS.OK if itch.is_logged_in else ItchClient.LOGIN_STATUS.INVALID_CREDENTIALS)
	_load_saved_settings()
	itch.bootstrap_finished.connect(_on_itch_bootstrap_finished)
	itch.client_ready.connect(_on_itch_client_ready)
	itch.logged_in.connect(_on_itch_logged_in)
	itch.logged_out.connect(_on_itch_logged_out)
	save_button.pressed.connect(_on_save_button_pressed)
	logout_button.pressed.connect(_on_logout_button_pressed)
	login_method_dropdown.item_selected.connect(_on_login_method_dropdown_item_selected)
	filter_unsupported_toggle.toggled.connect(_on_filter_unsupported_toggle_toggled)
	show_purchases_toggle.toggled.connect(_on_show_purchases_toggle_toggled)
	if itch.is_logged_in:
		_build_collection_toggles()


func _load_saved_settings() -> void:
	login_method_dropdown.add_item("API Key", SettingsKeys.LOGIN_METHODS.API_KEY)
	login_method_dropdown.add_item("Username & Password", SettingsKeys.LOGIN_METHODS.PASSWORD)
	var login_method: int = _get_setting(SettingsKeys.LOGIN_METHOD, SettingsKeys.LOGIN_METHODS.API_KEY)
	login_method_dropdown.select(login_method)
	_show_inputs_for_login_method(login_method)
	api_key_input.secret = true
	api_key_input.text = _get_setting(SettingsKeys.API_KEY, "")
	username_input.text = _get_setting(SettingsKeys.USERNAME, "")
	filter_unsupported_toggle.button_pressed = _get_setting(SettingsKeys.FILTER_UNSUPPORTED, true)
	show_purchases_toggle.button_pressed = _get_setting(SettingsKeys.SHOW_PURCHASES, true)


func _show_butler_status() -> void:
	butler_status.status = StatusPanel.STATUS.ACTIVE if itch.client_started else StatusPanel.STATUS.CANCELLED
	butler_status.color = "green" if itch.client_started else "red"


func _show_connected_status() -> void:
	connected_status.status = StatusPanel.STATUS.ACTIVE
	connected_status.color = "green" if itch.state == ItchClient.STATE.CONNECTED else "gray"


func _show_logged_in_status(login_status: ItchClient.LOGIN_STATUS) -> void:
	var is_logged_in := login_status == ItchClient.LOGIN_STATUS.OK
	logged_in_status.status = StatusPanel.STATUS.CLOSED if is_logged_in else StatusPanel.STATUS.ACTIVE
	logged_in_status.color = "green" if is_logged_in else "gray"


func _show_inputs_for_login_method(login_method: int) -> void:
	var uses_api_key := login_method == SettingsKeys.LOGIN_METHODS.API_KEY
	api_key_input.visible = uses_api_key
	username_input.visible = not uses_api_key
	password_input.visible = not uses_api_key


func _on_itch_bootstrap_finished() -> void:
	_show_butler_status()


func _on_itch_client_ready() -> void:
	_show_connected_status()


func _on_itch_logged_in(login_status: ItchClient.LOGIN_STATUS, _profile: Dictionary) -> void:
	_show_logged_in_status(login_status)
	if login_status == ItchClient.LOGIN_STATUS.OK:
		_build_collection_toggles()


func _on_itch_logged_out() -> void:
	_show_logged_in_status(ItchClient.LOGIN_STATUS.INVALID_CREDENTIALS)
	_remove_collection_toggles()


func _on_login_method_dropdown_item_selected(login_method: int) -> void:
	_show_inputs_for_login_method(login_method)


func _on_save_button_pressed() -> void:
	var login_method: int = login_method_dropdown.selected
	_set_setting(SettingsKeys.LOGIN_METHOD, login_method)
	if login_method == SettingsKeys.LOGIN_METHODS.API_KEY:
		var api_key := api_key_input.text.strip_edges()
		_set_setting(SettingsKeys.USERNAME, "")
		_set_setting(SettingsKeys.API_KEY, api_key)
		if api_key != "":
			itch.login_with_api_key(api_key)
		return
	var username := username_input.text.strip_edges()
	_set_setting(SettingsKeys.USERNAME, username)
	# The password is never saved: butlerd keeps the session instead.
	if username != "" and password_input.text != "":
		itch.login_with_password(username, password_input.text)


func _on_logout_button_pressed() -> void:
	_set_setting(SettingsKeys.API_KEY, "")
	_set_setting(SettingsKeys.USERNAME, "")
	api_key_input.text = ""
	username_input.text = ""
	password_input.text = ""
	itch.logout()
	var logout_notification := Notification.new("Logged out of itch.io")
	logout_notification.icon = ITCH_ICON
	notification_manager.show(logout_notification)


## The library reloads itself when this or the other library settings change.
func _on_filter_unsupported_toggle_toggled(pressed: bool) -> void:
	_set_setting(SettingsKeys.FILTER_UNSUPPORTED, pressed)


func _on_show_purchases_toggle_toggled(pressed: bool) -> void:
	_set_setting(SettingsKeys.SHOW_PURCHASES, pressed)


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


func _get_setting(key: String, default_value: Variant) -> Variant:
	return settings_manager.get_value(SettingsKeys.SECTION, key, default_value)


func _set_setting(key: String, value: Variant) -> void:
	settings_manager.set_value(SettingsKeys.SECTION, key, value)
