extends Node

## Tells the user when an itch.io game starts as a Windows build, and what
## runs it (umu, wine), so a slow first start or a problem in the game isn't
## a mystery. Native games start without a notice.

const LaunchResolver := preload("res://plugins/itch/core/launch_resolver.gd")
const WindowsRunners := preload("res://plugins/itch/core/windows_runners.gd")
const ITCH_ICON := preload("res://plugins/itch/assets/itch.svg")

var launch_manager := load("res://core/global/launch_manager.tres") as LaunchManager
var notification_manager := load("res://core/global/notification_manager.tres") as NotificationManager
var logger := Log.get_logger("ItchWindowsLaunchNotice", Log.LEVEL.INFO)
var library_id: String


func _ready() -> void:
	launch_manager.app_launched.connect(_on_launch_manager_app_launched)


func _on_launch_manager_app_launched(app: RunningApp) -> void:
	var item := app.launch_item
	# _provider_id is the only record of which library launched an app.
	if item == null or item._provider_id != library_id:
		return
	var runner := WindowsRunners.runner_named(item.metadata.get(LaunchResolver.WINDOWS_RUNNER_METADATA_KEY, ""))
	if runner.is_empty():
		return
	_show_notification(_notice_text(item, runner))


func _notice_text(item: LibraryLaunchItem, runner: Dictionary) -> String:
	var text: String = "Starting " + item.name + " (Windows build) through " + runner["label"] + "."
	var game_id := int(item.metadata.get("game", {}).get("id", 0))
	# The runner was only just started, and sets its prefix up after its own
	# start-up, so the prefix being missing still means a first start.
	if not DirAccess.dir_exists_absolute(WindowsRunners.prefix_dir_for(runner, game_id)):
		text += " " + runner["first_start_note"]
	return text


func _show_notification(text: String) -> void:
	logger.info(text)
	var launch_notification := Notification.new(text)
	launch_notification.icon = ITCH_ICON
	notification_manager.show(launch_notification)
