extends Node

## Catches itch.io games that die before opening a window.
##
## OpenGamepadUI never marks such a game as stopped, so the user is left on a
## black in-game screen. This watcher finds them, works out why they failed
## (missing shared library, missing binary, ...), stops them so OpenGamepadUI
## returns to the library, and explains the failure in a dialog.

const LaunchResolver := preload("res://plugins/itch/core/launch_resolver.gd")
const ModalDialog := preload("res://plugins/itch/core/modal_dialog.gd")
const ProgramSearch := preload("res://plugins/itch/core/program_search.gd")
const WindowsRunners := preload("res://plugins/itch/core/windows_runners.gd")

const CHECK_INTERVAL_SEC := 2.0
## How long a game may run without a window before it counts as failed.
const STARTUP_GRACE_PERIOD_MS := 5000

var launch_manager := load("res://core/global/launch_manager.tres") as LaunchManager
var logger: Logger
var library_id: String

## pid -> Time.get_ticks_msec() when the game was first seen without a window.
var _windowless_since_by_pid := {}
var _reported_pids := {}


func _ready() -> void:
	var check_timer := Timer.new()
	check_timer.wait_time = CHECK_INTERVAL_SEC
	check_timer.autostart = true
	check_timer.timeout.connect(_on_check_timer_timeout)
	add_child(check_timer)


func _on_check_timer_timeout() -> void:
	var now_ms := Time.get_ticks_msec()
	var running_pids := {}
	for app in launch_manager.get_running():
		# _provider_id is the only record of which library launched an app.
		if app.launch_item == null or app.launch_item._provider_id != library_id:
			continue
		running_pids[app.pid] = true
		if _has_failed_to_start(app, now_ms):
			_reported_pids[app.pid] = true
			_handle_failed_start(app)
	_forget_pids_not_in(running_pids)


func _has_failed_to_start(app: RunningApp, now_ms: int) -> bool:
	if app.created_window:
		_windowless_since_by_pid.erase(app.pid)
		return false
	if not _windowless_since_by_pid.has(app.pid):
		_windowless_since_by_pid[app.pid] = now_ms
		return false
	if app.is_running() or app.pid in _reported_pids:
		return false
	return now_ms - int(_windowless_since_by_pid[app.pid]) >= STARTUP_GRACE_PERIOD_MS


func _forget_pids_not_in(running_pids: Dictionary) -> void:
	for pid in _windowless_since_by_pid.keys():
		if not running_pids.has(pid):
			_windowless_since_by_pid.erase(pid)
	for pid in _reported_pids.keys():
		if not running_pids.has(pid):
			_reported_pids.erase(pid)


func _handle_failed_start(app: RunningApp) -> void:
	var item: LibraryLaunchItem = app.launch_item
	var reason := _diagnose_failed_start(item)
	logger.warn("Game '" + item.name + "' failed to start: " + reason)
	# A stopped app makes OpenGamepadUI leave the black in-game screen.
	app.state = app.STATE.STOPPED
	_show_failure_message.call_deferred("Failed to start: " + item.name + "\n\n" + reason)


func _show_failure_message(message: String) -> void:
	ModalDialog.show_message(get_tree(), message, logger)


func _diagnose_failed_start(item: LibraryLaunchItem) -> String:
	var command := item.command
	if command == "":
		return "No launch command was set for this game. Reinstall it to repair the install."
	if not FileAccess.file_exists(command):
		return "Executable not found: " + command + ". Reinstall the game to repair the install."
	if not ProgramSearch.is_runnable_file(command):
		return "Executable is missing the execute permission: " + command
	var windows_runner := WindowsRunners.runner_named(item.metadata.get(LaunchResolver.WINDOWS_RUNNER_METADATA_KEY, ""))
	if not windows_runner.is_empty():
		return _diagnose_failed_windows_start(item, windows_runner)
	var missing_libraries := _missing_shared_libraries(command)
	if missing_libraries != "":
		return "Missing shared libraries: " + missing_libraries + ". Drop the .so files into " + LaunchResolver.user_library_dir() + " and launch again."
	var game_file := _game_file_argument(item)
	if game_file != "" and not FileAccess.file_exists(game_file):
		return "Game file not found: " + game_file + ". Reinstall the game."
	return "The game exited before opening a window. Command was: " + command


## Windows builds fail inside the runner, which `ldd` can't look into: the
## runner's log says why.
func _diagnose_failed_windows_start(item: LibraryLaunchItem, windows_runner: Dictionary) -> String:
	var game_file := _windows_game_file(item)
	if not FileAccess.file_exists(game_file):
		return "Game file not found: " + game_file + ". Reinstall the game."
	var reason: String = "The Windows build exited before opening a window. It ran through " + windows_runner["label"] + "."
	var log_dir := WindowsRunners.log_dir_for(windows_runner)
	if log_dir != "":
		reason += " Its logs are in " + log_dir
	return reason


## The .exe a runner runs: its first argument, relative to the game's folder
## for runners that need it that way.
func _windows_game_file(item: LibraryLaunchItem) -> String:
	if item.args.is_empty():
		return ""
	var game_file: String = item.args[0]
	return game_file if game_file.is_absolute_path() else "/".join([item.cwd, game_file])


## The file a runtime runs, e.g. the .jar in `java -jar game.jar`: its first
## argument that isn't an option. "" for native games.
func _game_file_argument(item: LibraryLaunchItem) -> String:
	if not item.command.get_file() in LaunchResolver.runtime_commands():
		return ""
	for arg in item.args:
		if not arg.begins_with("-"):
			return arg
	return ""


## The libraries `ldd` reports as "libfoo.so => not found", comma separated.
func _missing_shared_libraries(binary_path: String) -> String:
	var output := []
	OS.execute("ldd", [binary_path], output)
	if output.is_empty():
		return ""
	var missing := []
	for line in (output[0] as String).split("\n", false):
		if line.contains("=>") and line.contains("not found"):
			missing.append(line.get_slice("=>", 0).strip_edges())
	return ", ".join(missing)
