extends RefCounted

## The programs that run Windows builds on Linux, and how to start a game
## through them.
##
## umu runs them with Proton inside the Steam Runtime, without Steam
## (Open Wine Components, https://openwinecomponents.org). It's preferred
## over plain wine, the way butler's own runner list prefers it
## (manager/runner.go, after butler v15.32.0).
##
## Each runner is described by data:
## - `name`: how logs and the launch item's metadata refer to it.
## - `command`: the program, found through ProgramSearch.
## - `label`: how the user is told what runs the game.
## - `env`: extra environment it needs.
## - `prefix_env`: the variable naming the folder it keeps a game's Windows
##   files in (a "prefix": registry, C: drive, and the saves of many games).
## - `prefix_per_game`: each game gets a prefix of its own, or all share one.
## - `log_dir_env`: the variable naming where it writes its logs, "" when it
##   has no such setting.
## - `needs_relative_target`: start it from the game's folder with the bare
##   file name. wine can't find the game's DLLs when given the full path.
## - `first_start_note`: told to the user while the prefix doesn't exist yet,
##   because the first start takes longer.
const RUNNERS: Array[Dictionary] = [
	{
		"name": "umu",
		"command": "umu-run",
		"label": "umu (Proton)",
		# umu-database has no itch.io entries, so no game gets specific
		# fixes. Older umu versions refuse to start without a GAMEID.
		"env": {"GAMEID": "umu-default", "UMU_LOG": "1", "PROTON_LOG": "1"},
		"prefix_env": "WINEPREFIX",
		"prefix_per_game": true,
		"log_dir_env": "PROTON_LOG_DIR",
		"needs_relative_target": false,
		"first_start_note": "The first start downloads Proton and the Steam Runtime, which can take a few minutes.",
	},
	{
		"name": "wine",
		"command": "wine",
		"label": "wine",
		# wine's Mono and Gecko installers would ask for confirmation while
		# a new prefix is created.
		"env": {"WINEDLLOVERRIDES": "mscoree,mshtml="},
		"prefix_env": "WINEPREFIX",
		"prefix_per_game": false,
		"log_dir_env": "",
		"needs_relative_target": true,
		"first_start_note": "The first start sets up wine, which takes a moment.",
	},
]
## dash's flavor for Windows executables. Windows scripts (.bat) aren't run:
## umu and wine don't start them the same way.
const WINDOWS_EXECUTABLE_FLAVOR := "windows"
## Next to butler.db, because OpenGamepadUI trashes the plugin directory on
## every plugin update. Named for when runners were butlerd "wrappers": wine
## prefixes made then are kept, with the saves in them.
const RUNNER_STATE_DIR := "user://butler/wrappers"
const PER_GAME_PREFIXES_DIR := "prefixes"
const LOGS_DIR := "logs"

const ProgramSearch := preload("res://plugins/itch/core/program_search.gd")


## The first runner installed here, with its full path under "path". {}
## when there's none.
static func find_preferred() -> Dictionary:
	for runner in RUNNERS:
		var runner_path := ProgramSearch.find_program(runner["command"])
		if runner_path != "":
			var found_runner := runner.duplicate()
			found_runner["path"] = runner_path
			return found_runner
	return {}


## The runner called `runner_name`, {} when there's none.
static func runner_named(runner_name: String) -> Dictionary:
	for runner in RUNNERS:
		if runner["name"] == runner_name:
			return runner
	return {}


## How to start the Windows file `target_path` through `runner` (one from
## find_preferred): {"command", "args", "cwd", "env"}.
static func launch_through(runner: Dictionary, target_path: String, extra_args: Array, game_id: int) -> Dictionary:
	var target_arg := target_path.get_file() if runner["needs_relative_target"] else target_path
	var env: Dictionary = runner["env"].duplicate()
	var prefix_dir := prefix_dir_for(runner, game_id)
	# The runner creates the prefix itself, only its parent has to exist.
	DirAccess.make_dir_recursive_absolute(prefix_dir.get_base_dir())
	env[runner["prefix_env"]] = prefix_dir
	if runner["log_dir_env"] != "":
		var log_dir := log_dir_for(runner)
		DirAccess.make_dir_recursive_absolute(log_dir)
		env[runner["log_dir_env"]] = log_dir
	return {"command": runner["path"], "args": [target_arg] + extra_args, "cwd": target_path.get_base_dir(), "env": env}


## Game ids, not install ids, name the per-game prefixes: a reinstall gets a
## new install id, and must find its saves again.
static func prefix_dir_for(runner: Dictionary, game_id: int) -> String:
	var runner_dir := "/".join([RUNNER_STATE_DIR, runner["name"]])
	if runner["prefix_per_game"]:
		return ProjectSettings.globalize_path("/".join([runner_dir, PER_GAME_PREFIXES_DIR, str(game_id)]))
	return ProjectSettings.globalize_path(runner_dir)


## "" when the runner has no log setting.
static func log_dir_for(runner: Dictionary) -> String:
	if runner["log_dir_env"] == "":
		return ""
	return ProjectSettings.globalize_path("/".join([RUNNER_STATE_DIR, runner["name"], LOGS_DIR]))
