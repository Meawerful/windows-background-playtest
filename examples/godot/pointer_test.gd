extends SceneTree

var clicks := 0

func _initialize() -> void:
	run.call_deferred()

func move_pointer(point: Vector2) -> void:
	var motion := InputEventMouseMotion.new()
	motion.position = point
	motion.global_position = point
	root.push_input(motion, true)

func run() -> void:
	root.size = Vector2i(640, 360)
	if change_scene_to_file("res://main.tscn") != OK:
		push_error("Cannot open the example scene")
		quit(1)
		return
	await process_frame
	await process_frame
	var button: Button = current_scene.get_node("Button")
	button.pressed.connect(func(): clicks += 1)
	root.notify_mouse_entered()
	var center := button.get_global_rect().get_center()
	move_pointer(center)
	if root.gui_get_hovered_control() != button:
		push_error("Synthetic motion did not hover the button")
		quit(1)
		return
	for down in [true, false]:
		var event := InputEventMouseButton.new()
		event.position = center
		event.global_position = center
		event.button_index = MOUSE_BUTTON_LEFT
		event.pressed = down
		root.push_input(event, true)
	move_pointer(Vector2(320, 240))
	if clicks != 1 or root.gui_get_hovered_control() == button:
		push_error("Expected one click and a pointer exit")
		quit(1)
		return
	if DisplayServer.get_name() != "headless":
		await RenderingServer.frame_post_draw
		var path := OS.get_environment("GODOT_PLAYTEST_ARTIFACTS").path_join("pointer.png")
		var image := root.get_texture().get_image()
		if image == null or image.is_empty() or image.save_png(path) != OK:
			push_error("Cannot save the rendered viewport")
			quit(1)
			return
	print("POINTER_CHECK passed")
	quit(0)
