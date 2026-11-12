extends Node

## Adds an Update button to OpenGamepadUI's game launch menu.
##
## OpenGamepadUI's libraries can report and install updates, but its launch
## menu has no button to start one. This one sits in the launch menu's icon
## bar, before Uninstall, and shows while the itch.io game on screen has an
## update, isn't running and isn't already installing.

## Emitted when the launch menu opens an installed itch.io game, so it can be
## checked for updates right away.
signal update_check_requested(item: LibraryLaunchItem)

const CARD_ICON_BUTTON_SCENE := preload("res://core/ui/components/card_icon_button.tscn")
const UPDATE_ICON := preload("res://assets/ui/icons/upgrade.svg")
const ITCH_ICON := preload("res://plugins/itch/assets/itch.svg")
const UPDATE_BUTTON_NODE_NAME := "ItchUpdateButton"
## Names from OpenGamepadUI's game_launch_menu.tscn and .gd.
const LAUNCH_MENU_NODE_NAME := "GameLaunchMenu"
const UNINSTALL_CONTAINER_PATH := "%DeleteContainer"
const LAUNCH_BUTTON_PATH := "%LaunchButton"
const SHOWN_LAUNCH_ITEM_PROPERTY := "launch_item"
## Same size as the launch menu's Uninstall button.
const UPDATE_BUTTON_SIZE_PX := Vector2(28, 28)

var install_manager := load("res://core/global/install_manager.tres") as InstallManager
var launch_manager := load("res://core/global/launch_manager.tres") as LaunchManager
var notification_manager := load("res://core/global/notification_manager.tres") as NotificationManager
var launcher_state := load("res://assets/state/states/game_launcher.tres") as State
var logger := Log.get_logger("ItchUpdateButton", Log.LEVEL.INFO)
## The itch.io library that owns the games this button updates.
var library: Library

var _launch_menu: Control
var _update_button: CardIconButton


func _ready() -> void:
	set_process(false)
	launcher_state.state_entered.connect(_on_launcher_state_entered)
	launcher_state.state_exited.connect(_on_launcher_state_exited)


func _on_launcher_state_entered(_from: State) -> void:
	if not _ensure_update_button():
		return
	_update_button.visible = false
	set_process(true)
	# The plugin connects to state_entered before the launch menu does, so the
	# menu only picks the game to show after this handler.
	_request_update_check_for_shown_game.call_deferred()


func _on_launcher_state_exited(_to: State) -> void:
	set_process(false)


## The button lives in OpenGamepadUI's launch menu, so it has to go with the
## plugin when it's disabled or updated.
func _exit_tree() -> void:
	if is_instance_valid(_update_button):
		_update_button.queue_free()


## Re-evaluated every frame, like the launch menu's own buttons.
func _process(_delta: float) -> void:
	_update_button.visible = _shown_game_can_be_updated()


func _request_update_check_for_shown_game() -> void:
	var item := _shown_itch_launch_item()
	if item != null and item.installed:
		logger.info("Checking '" + item.name + "' for updates.")
		update_check_requested.emit(item)


func _shown_game_can_be_updated() -> bool:
	var item := _shown_itch_launch_item()
	if item == null or not item.installed:
		return false
	if install_manager.is_queued_or_installing(item) or launch_manager.is_running(item.name):
		return false
	return library.has_update(item)


## The launch item on screen, or null when it isn't an itch.io one.
func _shown_itch_launch_item() -> LibraryLaunchItem:
	var item: LibraryLaunchItem = _launch_menu.get(SHOWN_LAUNCH_ITEM_PROPERTY)
	# _provider_id is the only record of which library owns a launch item.
	if item == null or item._provider_id != library.library_id:
		return null
	return item


## Returns true when the button is in the launch menu, added now or earlier.
func _ensure_update_button() -> bool:
	if is_instance_valid(_update_button):
		return true
	_launch_menu = get_tree().root.find_child(LAUNCH_MENU_NODE_NAME, true, false)
	if _launch_menu == null:
		logger.warn("Could not find " + LAUNCH_MENU_NODE_NAME + ". The update button wasn't added.")
		return false
	var uninstall_container := _launch_menu.get_node_or_null(UNINSTALL_CONTAINER_PATH)
	if uninstall_container == null:
		logger.warn("Could not find the launch menu's uninstall button. The update button wasn't added.")
		return false
	_update_button = _build_update_button()
	var icon_bar := uninstall_container.get_parent()
	icon_bar.add_child(_update_button)
	icon_bar.move_child(_update_button, uninstall_container.get_index())
	logger.info("Added the update button to the launch menu.")
	return true


func _build_update_button() -> CardIconButton:
	var button: CardIconButton = CARD_ICON_BUTTON_SCENE.instantiate()
	button.name = UPDATE_BUTTON_NODE_NAME
	button.texture = UPDATE_ICON
	button.custom_minimum_size = UPDATE_BUTTON_SIZE_PX
	button.visible = false
	button.button_up.connect(_on_update_button_button_up)
	return button


func _on_update_button_button_up() -> void:
	var item := _shown_itch_launch_item()
	if item == null or not _shown_game_can_be_updated():
		return
	logger.info("Update requested for '" + item.name + "'.")
	_show_notification("Updating " + item.name)
	var request := InstallManager.Request.new(library, item)
	request.completed.connect(_on_update_request_completed.bind(item), CONNECT_ONE_SHOT)
	install_manager.update(request)
	focus_launch_button()


func _on_update_request_completed(success: bool, item: LibraryLaunchItem) -> void:
	var outcome := "completed" if success else "failed"
	logger.info("Update " + outcome + " for '" + item.name + "'.")
	_show_notification("Update " + outcome + " for " + item.name)


## Godot drops focus entirely when the focused control hides, which leaves the
## D-pad dead. That happens to this button when an update starts, and to the
## Uninstall button after uninstalling. The Play button takes focus instead.
## Two frames let the launch menu hide its buttons first.
func focus_launch_button() -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	var launch_button: Control = null
	if is_instance_valid(_launch_menu):
		launch_button = _launch_menu.get_node_or_null(LAUNCH_BUTTON_PATH)
	if launch_button == null or not launch_button.is_visible_in_tree():
		logger.warn("No visible launch button to move focus to.")
		return
	launch_button.grab_focus()


func _show_notification(text: String) -> void:
	var update_notification := Notification.new(text)
	update_notification.icon = ITCH_ICON
	notification_manager.show(update_notification)
