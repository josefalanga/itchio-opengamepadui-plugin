extends Node

## Adds an "Update" button to OpenGamepadUI's game launch menu for itch.io
## games that have a newer build available.
##
## OpenGamepadUI declares Library.has_update()/update() and its InstallManager
## knows how to run an UPDATE request, but the launch menu never offers an
## update action, so without this button an itch.io update can't be started.
## The button sits in the launch menu's icon bar, right before Uninstall, and
## only shows while the shown itch.io game has an update and isn't already
## installing.

## Emitted when the launch menu opens an installed itch.io game, so the
## library can check that game for updates right away.
signal update_check_requested(item: LibraryLaunchItem)

const CARD_ICON_BUTTON_SCENE := preload("res://core/ui/components/card_icon_button.tscn")
const UPDATE_ICON := preload("res://assets/ui/icons/upgrade.svg")
const ITCH_ICON := preload("res://plugins/itch/assets/itch.svg")
const LAUNCH_MENU_NODE_NAME := "GameLaunchMenu"
const UPDATE_BUTTON_NODE_NAME := "ItchUpdateButton"
## Same size as the launch menu's own Uninstall icon button.
const UPDATE_BUTTON_SIZE_PX := Vector2(28, 28)

var install_manager := load("res://core/global/install_manager.tres") as InstallManager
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


## The launch menu connects to this same signal at UI startup (before any
## plugin loads), so by the time this runs it already holds the new game.
func _on_launcher_state_entered(_from: State) -> void:
	if not _ensure_update_button():
		return
	_update_button.visible = false
	set_process(true)
	var item := _shown_itch_launch_item()
	if item != null and item.installed:
		logger.info("Launch menu opened '" + item.name + "'. Requesting an update check.")
		update_check_requested.emit(item)


func _on_launcher_state_exited(_to: State) -> void:
	set_process(false)


## Mirrors the launch menu, which also re-evaluates its buttons every frame.
func _process(_delta: float) -> void:
	_update_button.visible = _shown_game_can_be_updated()


func _shown_game_can_be_updated() -> bool:
	var item := _shown_itch_launch_item()
	if item == null or not item.installed:
		return false
	if install_manager.is_queued_or_installing(item):
		return false
	return library.has_update(item)


## The launch item the launch menu is showing, or null when it isn't an
## itch.io one.
func _shown_itch_launch_item() -> LibraryLaunchItem:
	var item: LibraryLaunchItem = _launch_menu.get("launch_item")
	if item == null:
		return null
	# _provider_id is the only record of which library owns a launch item;
	# OpenGamepadUI's own launch menu reads it the same way.
	if item._provider_id != library.library_id:
		return null
	return item


## Makes sure the update button lives in the launch menu's icon bar. Returns
## true when the button is there (just added or added earlier).
func _ensure_update_button() -> bool:
	if is_instance_valid(_update_button):
		return true
	_launch_menu = get_tree().root.find_child(LAUNCH_MENU_NODE_NAME, true, false)
	if _launch_menu == null:
		logger.warn("Could not find the launch menu (" + LAUNCH_MENU_NODE_NAME + "). Update button not added.")
		return false
	var uninstall_container := _launch_menu.get_node_or_null("%DeleteContainer")
	if uninstall_container == null:
		logger.warn("Could not find the launch menu's uninstall button. Update button not added.")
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
	if item == null or install_manager.is_queued_or_installing(item):
		return
	logger.info("Update requested for '" + item.name + "'.")
	_show_notification("Updating " + item.name)
	var request := InstallManager.Request.new(library, item)
	request.completed.connect(_on_update_request_completed.bind(item), CONNECT_ONE_SHOT)
	install_manager.update(request)
	_focus_launch_button()


func _on_update_request_completed(success: bool, item: LibraryLaunchItem) -> void:
	var outcome := "completed" if success else "failed"
	logger.info("Update " + outcome + " for '" + item.name + "'.")
	_show_notification("Update " + outcome + " for " + item.name)


## The update button hides while the update runs, and Godot drops focus
## entirely when the focused control hides, leaving the D-pad dead. Hand focus
## to the Play button, which shows the install progress meanwhile.
func _focus_launch_button() -> void:
	var launch_button := _launch_menu.get_node_or_null("%LaunchButton") as Control
	if launch_button == null:
		logger.warn("Could not find the launch button to move focus to.")
		return
	launch_button.grab_focus.call_deferred()


func _show_notification(text: String) -> void:
	var notify := Notification.new(text)
	notify.icon = ITCH_ICON
	notification_manager.show(notify)
