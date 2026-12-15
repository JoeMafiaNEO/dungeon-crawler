extends Node
## Issue #314 validation driver + photo proof: boots the REAL main
## menu (instanced by the check scene, host_lobby_prefill_check
## pattern), opens the Mode phase on the new carousel, and captures
## two frames at 1280x720: the carousel at rest (Solo centered) and
## after one real pad page-right (Multiplayer centered). Also asserts
## the selection state behind each frame.
##
## Run under Xvfb (real display driver, like the other menu checks):
##   xvfb-run godot --path . --resolution 1280x720 res://scenes/ui/carousel_check.tscn
## Frames land in ~/workspace/carousel_shots/.
##
## This is a test harness only. Nothing here ships in gameplay.

var _pass := 0
var _fail := 0
var _menu: Control = null
var _shot_dir := "/home/hatch/workspace/carousel_shots"


func _ready() -> void:
	var crt_mgr = get_node_or_null("/root/CRTManager")
	if crt_mgr != null and crt_mgr.has_method("set_crt_enabled"):
		crt_mgr.set_crt_enabled(false)
	_menu = get_node("MainMenu") as Control
	await get_tree().process_frame
	await get_tree().process_frame
	await _run_checks()
	print("[CAROUSEL] SUMMARY: %d passed, %d failed" % [_pass, _fail])
	get_tree().quit(1 if _fail > 0 else 0)


func _check(cond: bool, label: String) -> void:
	if cond:
		_pass += 1
		print("[CAROUSEL] PASS: ", label)
	else:
		_fail += 1
		print("[CAROUSEL] FAIL: ", label)


func _shot(name: String) -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	var img := get_viewport().get_texture().get_image()
	DirAccess.make_dir_recursive_absolute(_shot_dir)
	var err := img.save_png(_shot_dir + "/" + name)
	print("[CAROUSEL] shot ", name, " err=", err, " size=", img.get_size())


func _joy(btn: int) -> void:
	var dn := InputEventJoypadButton.new()
	dn.button_index = btn
	dn.pressed = true
	Input.parse_input_event(dn)
	Input.flush_buffered_events()
	var up := InputEventJoypadButton.new()
	up.button_index = btn
	up.pressed = false
	Input.parse_input_event(up)
	Input.flush_buffered_events()


func _run_checks() -> void:
	# The check env is Steam-less like the suite: enable the Multi
	# cart so the paged frame shows the production (Steam-up) state.
	var multi_cart := _menu.get_node("%CarouselStage/CartMulti") as Button
	_check(multi_cart != null, "Multi cart exists under the carousel stage")
	if multi_cart != null:
		multi_cart.disabled = false
	_menu.call("_show_phase", "ModePhase")
	await get_tree().process_frame
	_check(int(_menu.get("_carousel_index")) == 0, "carousel opens with Solo centered")
	await get_tree().create_timer(0.4).timeout
	await _shot("carousel_rest.png")
	_joy(JOY_BUTTON_DPAD_RIGHT)
	await get_tree().create_timer(0.45).timeout
	_check(int(_menu.get("_carousel_index")) == 1, "one page-right centers Multiplayer")
	await _shot("carousel_paged.png")
	_joy(JOY_BUTTON_DPAD_RIGHT)
	await get_tree().create_timer(0.45).timeout
	_joy(JOY_BUTTON_DPAD_RIGHT)
	await get_tree().create_timer(0.45).timeout
	_check(int(_menu.get("_carousel_index")) == 3, "two more pages center the Designer cart")
	await _shot("carousel_designer.png")
	_joy(JOY_BUTTON_DPAD_LEFT)
	await get_tree().create_timer(0.45).timeout
	_check(int(_menu.get("_carousel_index")) == 2, "page-left centers Warlord")
	_joy(JOY_BUTTON_A)
	await get_tree().create_timer(0.5).timeout
	var nm := get_node("/root/NetworkManager")
	_check((_menu.get_node("%HostPhase") as Control).visible
		and str(nm.get("host_mode")) == "warlord",
		"A on Warlord lands in Host with host_mode pre-set to warlord")
	await _shot("carousel_host.png")
	nm.set("host_mode", "dungeon")
