extends RefCounted

## Shows a message in OpenGamepadUI's modal Dialog component, which stays up
## until dismissed, unlike a notification toast.

const DIALOG_SCENE_PATH := "res://core/ui/components/dialog.tscn"
const CONFIRM_TEXT := "OK"
const FALLBACK_SCREEN_SIZE := Vector2(1920, 1080)


static func show_message(tree: SceneTree, message: String, logger: Logger) -> void:
	var dialog_scene := load(DIALOG_SCENE_PATH) as PackedScene
	if dialog_scene == null:
		logger.warn("Dialog component unavailable. Message not shown: " + message)
		return
	var main_ui: Node = tree.get_first_node_in_group("main")
	if main_ui == null:
		main_ui = tree.root
	var dialog: Control = dialog_scene.instantiate()
	main_ui.add_child(dialog)
	# The Dialog scene has zero-size anchors. Fill the screen so the panel is
	# centered over whatever is showing.
	dialog.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	dialog.size = (main_ui as Control).size if main_ui is Control else FALLBACK_SCREEN_SIZE
	(dialog.get_node("Spacer") as Control).set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	dialog.cancel_visible = false
	dialog.closed.connect(dialog.queue_free)
	# Without a node to return focus to, the Dialog leaves nothing focused on
	# close and gamepad navigation stops working.
	var focused_control := tree.root.gui_get_focus_owner()
	dialog.open(focused_control, message, CONFIRM_TEXT)
