extends SceneTree
## Startup and viewport evidence for a project without a dedicated scenario.

func _initialize() -> void:
	run.call_deferred()

func run() -> void:
	var scene := OS.get_environment("GODOT_PLAYTEST_SCENE")
	if scene.is_empty():
		scene = ProjectSettings.get_setting("application/run/main_scene", "")
	if scene.is_empty() or change_scene_to_file(scene) != OK:
		push_error("Could not start requested scene: " + scene)
		quit(1)
		return
	for frame in maxi(1, OS.get_environment("GODOT_PLAYTEST_FRAMES").to_int()):
		await process_frame
	if not is_instance_valid(current_scene):
		push_error("No active scene after startup")
		quit(1)
		return
	var result := {"scene": current_scene.scene_file_path, "display": DisplayServer.get_name(),
		"engine": Engine.get_version_info().string, "user_dir": OS.get_user_data_dir()}
	var capture := OS.get_environment("GODOT_PLAYTEST_CAPTURE")
	if not capture.is_empty():
		await RenderingServer.frame_post_draw
		var image := root.get_texture().get_image()
		if image == null or image.is_empty() or image.save_png(capture) != OK:
			push_error("Viewport readback or PNG write failed")
			quit(1)
			return
		result.width = image.get_width()
		result.height = image.get_height()
	print("GODOT_PLAYTEST_READY ", JSON.stringify(result))
	quit(0)
