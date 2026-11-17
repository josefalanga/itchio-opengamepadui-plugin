extends Node

## Tracks which installed itch.io games have an update, using butlerd's
## CheckUpdate. Every game is checked in the background, and a single game is
## checked again when its page opens, so a freshly pushed build shows up soon.

const ItchClient := preload("res://plugins/itch/core/itch_client.gd")

const CHECK_INTERVAL_SEC := 600.0
## Indirect updates are new uploads that butlerd isn't sure replace the
## installed one, scored by how close their name is to it. Only a re-upload
## under the same name (confidence 1.0) is offered. Anything else could be a
## soundtrack, a demo or another platform's build.
const SAME_UPLOAD_CONFIDENCE := 1.0

var itch: ItchClient
var logger: Logger

## caveId -> the GameUpdateChoice (upload + build) to install for that game.
var _update_choices_by_cave_id := {}
## caveId -> how many times its update state changed. A check whose cave
## changed while it ran (checked again, updated, uninstalled) is outdated.
var _change_count_by_cave_id := {}
var _full_check_running := false


func _ready() -> void:
	var check_timer := Timer.new()
	check_timer.wait_time = CHECK_INTERVAL_SEC
	check_timer.autostart = true
	check_timer.timeout.connect(_on_check_timer_timeout)
	add_child(check_timer)


func _on_check_timer_timeout() -> void:
	check_all()


func has_update(cave_id: String) -> bool:
	return _update_choices_by_cave_id.has(cave_id)


## The upload and build to install for the cave's update, or {} for none.
func update_choice_for(cave_id: String) -> Dictionary:
	return _update_choices_by_cave_id.get(cave_id, {})


## Drops what's known about a cave, after it was updated or uninstalled.
func forget(cave_id: String) -> void:
	_update_choices_by_cave_id.erase(cave_id)
	_mark_changed(cave_id)


func check_all() -> void:
	if not itch.is_logged_in or _full_check_running:
		return
	_full_check_running = true
	var change_counts_at_start := _change_count_by_cave_id.duplicate()
	var updates: Variant = await itch.check_updates()
	if updates == null:
		_full_check_running = false
		logger.warn("Update check failed. Keeping the updates found earlier.")
		return
	var cave_ids_with_builds := await _cave_ids_with_builds()
	_full_check_running = false
	var update_choices := {}
	for game_update in updates:
		var cave_id: String = game_update.get("caveId", "")
		if not _changed_since(cave_id, change_counts_at_start):
			_add_installable_choice(update_choices, game_update, cave_ids_with_builds)
	for cave_id in _update_choices_by_cave_id:
		if _changed_since(cave_id, change_counts_at_start):
			update_choices[cave_id] = _update_choices_by_cave_id[cave_id]
	_update_choices_by_cave_id = update_choices
	logger.info("Update check done: " + str(update_choices.size()) + " game(s) can be updated")


func check_one(cave_id: String) -> void:
	if cave_id == "" or not itch.is_logged_in:
		return
	var change_count_at_start := _change_count(cave_id)
	var updates: Variant = await itch.check_updates([cave_id])
	if updates == null:
		logger.warn("Update check for cave " + cave_id + " failed. Keeping what was known.")
		return
	var cave_ids_with_builds := await _cave_ids_with_builds()
	if _change_count(cave_id) != change_count_at_start:
		return
	_mark_changed(cave_id)
	_update_choices_by_cave_id.erase(cave_id)
	for game_update in updates:
		if game_update.get("caveId", "") == cave_id:
			_add_installable_choice(_update_choices_by_cave_id, game_update, cave_ids_with_builds)
	if not has_update(cave_id):
		logger.info("No update available for cave " + cave_id)


func _add_installable_choice(update_choices: Dictionary, game_update: Dictionary, cave_ids_with_builds: Dictionary) -> void:
	var title: String = game_update.get("game", {}).get("title", ItchClient.UNKNOWN_GAME_TITLE)
	var best_choice := _best_choice(game_update)
	if best_choice.is_empty():
		return
	var is_direct: bool = game_update.get("direct", false)
	var upload_id := str(best_choice.get("upload", {}).get("id", ""))
	var build: Variant = best_choice.get("build", null)
	if not is_direct and float(best_choice.get("confidence", 0.0)) < SAME_UPLOAD_CONFIDENCE:
		logger.info("Ignoring a possible update for '" + title + "': upload " + upload_id + " may not replace the installed one.")
		return
	# butlerd can only update a game installed from a build to another build.
	if build == null and cave_ids_with_builds.has(game_update.get("caveId", "")):
		logger.info("Ignoring an update for '" + title + "': upload " + upload_id + " has no build, so it needs a reinstall.")
		return
	var build_id := str(build.get("id", "")) if build is Dictionary else "none"
	logger.info("Update available for '" + title + "' (direct: " + str(is_direct) + "): upload " + upload_id + ", build " + build_id)
	update_choices[game_update.get("caveId", "")] = best_choice


## Cave id -> true for installed games that came from a butler build. An
## empty result when butlerd can't answer only means fewer updates get skipped.
func _cave_ids_with_builds() -> Dictionary:
	var cave_ids_with_builds := {}
	var caves: Variant = await itch.get_caves()
	if not caves is Array:
		return cave_ids_with_builds
	for cave in caves:
		if cave.get("build") is Dictionary:
			cave_ids_with_builds[cave.get("id", "")] = true
	return cave_ids_with_builds


## butlerd sorts the choices by confidence, best first.
func _best_choice(game_update: Dictionary) -> Dictionary:
	var choices: Array = game_update.get("choices", [])
	if choices.is_empty():
		return {}
	return choices[0]


func _change_count(cave_id: String) -> int:
	return _change_count_by_cave_id.get(cave_id, 0)


func _mark_changed(cave_id: String) -> void:
	_change_count_by_cave_id[cave_id] = _change_count(cave_id) + 1


func _changed_since(cave_id: String, change_counts: Dictionary) -> bool:
	return _change_count(cave_id) != change_counts.get(cave_id, 0)
