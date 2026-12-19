class_name RTSCamera
extends Camera3D
## Top-down RTS camera. command_view (Tab / pad R3) toggles between FPS and command view.
## Left-click/drag to select, right-click to order.
## FCP Phase 3 (G5; F2/F5/F6): on pad, the right stick drives
## a virtual cursor — A selects (hold + move drags the box),
## X orders, LT/RT flicks step the zoom, and while placing,
## A confirms / B cancels at the cursor. Left stick pans.
## FCP Phase 4 (G6/G7/G8; F3(a)/F4(a)): the shoulders join
## the pad layer — RB (command_radial) taps open the orders
## radial at the cursor, LB (command_groups) taps open the
## control-group wheel; either shoulder HELD is the pad's
## Shift (additive select / recall, queued picks); the
## build menu reads the build_menu action (B / D-Pad Right).

var active := false
## Issue #302: standalone Warlord matches have no FPS player
## to toggle from — command_view centers the camera instead.
var standalone_mode := false
var faction_id := 0
var _manager: RTSManager = null
var _selected: Array = []
var _drag_start := Vector2.INF
var _drag_box: Panel = null
var _pan_speed := 20.0
var _zoom := 40.0
# Building placement mode.
var _placing_type := ""
var _ghost: MeshInstance3D = null
var _ghost_valid := false
# Issue #295 (RTS F2): adaptive radial menu + its context.
var _radial: RTSRadialMenu = null
var _radial_ctx: Dictionary = {}
# Issue #296 (RTS F3): control groups (units and buildings
# in one group) + rally markers for the selected buildings.
var _control_groups: Dictionary = {}
var _rally_markers: Array = []
# FCP Phase 3: the pad commanding layer. The cursor is a
# screen-space point (INF = not seeded yet; seeds at the
# viewport centre on first use and keeps its place across
# view toggles). Every pad verb acts at this point through
# the same _screen_to_ground projection the mouse uses —
# one projection model, both devices.
const PAD_CURSOR_SPEED := 620.0 # px/s — the Deep Tree cursor precedent
const PAD_STICK_DEADZONE := 0.15 # get_axis is raw — this length gate IS the stick deadzone
const PAD_ZOOM_COOLDOWN_MS := 220 # the Deep Tree trigger-flick cooldown
var _pad_cursor := Vector2.INF
var _pad_cursor_panel: Panel = null
var _pad_drag_start := Vector2.INF
var _pad_zoom_ready_msec := 0
# FCP Phase 4: the two wheels share the one radial control;
# the mode says which vocabulary its picks speak ("orders"
# = the #295 slices, "groups" = control groups 1-9). The
# shoulders pend on press and resolve on release (see
# _pad_wheel_input): a tap opens/dismisses, a hold spent
# on an A press is the additive modifier instead.
var _radial_mode := ""
const GROUP_ASSIGN_HOLD_MS := 250 # the ability wheel's hold, lengthened a notch: assign overwrites
var _lb_held := false
var _rb_held := false
var _lb_pend := "" # "", "open", "dismiss"
var _rb_pend := ""
var _lb_used := false
var _rb_used := false
var _pad_a_held := false
var _group_press_armed := false
var _group_press_msec := 0
var _group_press_idx := -1


func _ready() -> void:
	# Start disabled; enabled when entering warlord level.
	current = false
	set_process_input(false)
	set_process(false)


func setup(manager: RTSManager, p_faction: int) -> void:
	_manager = manager
	faction_id = p_faction
	set_process_input(true)
	set_process(true)
	# Create drag box UI: translucent fill with a bright border so the
	# selection area reads clearly while dragging.
	_drag_box = Panel.new()
	var dstyle := StyleBoxFlat.new()
	dstyle.bg_color = Color(0.3, 0.7, 1.0, 0.15)
	dstyle.border_color = Color(0.45, 0.85, 1.0, 0.95)
	dstyle.set_border_width_all(2)
	dstyle.set_corner_radius_all(2)
	_drag_box.add_theme_stylebox_override("panel", dstyle)
	_drag_box.visible = false
	_drag_box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var hud := get_tree().get_first_node_in_group("hud")
	if hud:
		hud.add_child(_drag_box)
	# FCP Phase 3: the pad cursor reticle — a screen-space
	# panel in the drag box's style, so its size (and
	# legibility) is constant at every zoom step.
	_pad_cursor_panel = Panel.new()
	var pstyle := StyleBoxFlat.new()
	pstyle.bg_color = Color(0.45, 0.9, 1.0, 0.10)
	pstyle.border_color = Color(0.55, 0.95, 1.0, 0.95)
	pstyle.set_border_width_all(2)
	pstyle.set_corner_radius_all(3)
	_pad_cursor_panel.add_theme_stylebox_override("panel", pstyle)
	_pad_cursor_panel.size = Vector2(20, 20)
	_pad_cursor_panel.visible = false
	_pad_cursor_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	if hud:
		hud.add_child(_pad_cursor_panel)
	# Issue #295: radial wheel, full-rect overlay.
	_radial = RTSRadialMenu.new()
	_radial.set_anchors_preset(Control.PRESET_FULL_RECT)
	_radial.mouse_filter = Control.MOUSE_FILTER_STOP
	_radial.visible = false
	_radial.slice_picked.connect(_on_radial_slice)
	_radial.dismissed.connect(_close_radial)
	if hud:
		hud.add_child(_radial)


func _process(delta: float) -> void:
	_refresh_pad_cursor()
	if not active:
		return
	# Jesse 2026-12-17: while a menu surface owns the
	# screen (the _menu_open census), every poll below is
	# inert — no keyboard/stick/edge pan, no cursor
	# integration. The reticle refresh above still runs:
	# the cursor freezes where it was, rendered, rather
	# than vanishing behind the menu.
	if _menu_open():
		return
	# WASD pan. Fix-all-12 item #5: PHYSICAL key positions, the
	# InputMap gameplay convention — is_key_pressed follows key
	# LABELS, so on a non-QWERTY layout the pan keys sat on
	# different physical keys than the player's movement.
	var dir := Vector2.ZERO
	if Input.is_physical_key_pressed(KEY_W):
		dir.y -= 1
	if Input.is_physical_key_pressed(KEY_S):
		dir.y += 1
	if Input.is_physical_key_pressed(KEY_A):
		dir.x -= 1
	if Input.is_physical_key_pressed(KEY_D):
		dir.x += 1
	# FCP Phase 3: left-stick pan, pad family only. The move
	# actions carry the stick (axes 0/1) beside the WASD/arrow
	# keys; merged per axis by the stronger deflection, so a
	# pushed stick never stacks past the shipped pan speed
	# (the result is normalized below either way). The family
	# gate is load-bearing, not cosmetic: action strength
	# matches key LABELS, the poll above reads POSITIONS
	# (the CM4 #5 convention) — ungated, a key labeled W at
	# the Z position would masquerade as stick input.
	if _pad_family():
		var stick := Vector2(
			Input.get_axis("move_left", "move_right"),
			-Input.get_axis("move_back", "move_forward"))
		if stick.length() > PAD_STICK_DEADZONE:
			if absf(stick.x) > absf(dir.x):
				dir.x = stick.x
			if absf(stick.y) > absf(dir.y):
				dir.y = stick.y
	# Edge scroll (mouse at screen border pans). FCP Phase 3:
	# only while the mouse owns the pointer — with the pad
	# family live, the OS mouse sits wherever it was left
	# (often at an edge) and must not pan the pad player's
	# view.
	if not _pad_family():
		var vp := get_viewport().get_visible_rect().size
		var mp := get_viewport().get_mouse_position()
		var margin := 12.0
		if mp.x < margin:
			dir.x -= 1
		elif mp.x > vp.x - margin:
			dir.x += 1
		if mp.y < margin:
			dir.y -= 1
		elif mp.y > vp.y - margin:
			dir.y += 1
	if dir != Vector2.ZERO:
		position += Vector3(dir.x, 0, dir.y).normalized() * _pan_speed * delta
	# FCP Phase 3: the pad cursor (right stick, the look
	# actions — the Deep Tree cursor model's speed and
	# deadzone). While the pad family is live the cursor is
	# the pointer: the placement ghost and an in-flight drag
	# box follow it exactly as they follow the mouse.
	if _pad_family():
		var look := Vector2(
			Input.get_axis("look_left", "look_right"),
			Input.get_axis("look_up", "look_down"))
		if look.length() > PAD_STICK_DEADZONE:
			_pad_cursor = _pad_cursor_pos() \
				+ look * PAD_CURSOR_SPEED * delta
			_pad_cursor = _pad_cursor.clamp(Vector2.ZERO,
				get_viewport().get_visible_rect().size)
		if _placing_type != "" and _ghost != null \
				and is_instance_valid(_ghost):
			_update_ghost(_pad_cursor_pos())
		if _pad_drag_start != Vector2.INF:
			_update_drag_box(_pad_drag_start, _pad_cursor_pos())
		# FCP Phase 4 (F3(a)): an open wheel aims where the
		# cursor is — hover = aim, the mouse's own model.
		if _radial != null and _radial.is_open():
			_radial.aim_at(_pad_cursor_pos())
		# FCP Phase 4 (F4(a)): the group wheel's assign
		# long-press — A held on one slice past the
		# threshold assigns the current selection to that
		# group and closes (the tap that stays under the
		# threshold recalls on release instead).
		if _group_press_armed:
			if not _pad_a_held or _radial_mode != "groups":
				_group_press_armed = false
			elif Time.get_ticks_msec() - _group_press_msec \
					>= GROUP_ASSIGN_HOLD_MS \
					and _radial != null \
					and _group_press_idx >= 0 \
					and _radial.hovered_slice() \
						== _group_press_idx:
				_group_press_armed = false
				assign_control_group(_group_press_idx + 1)
				_close_radial()
		_refresh_pad_cursor()


func _input(event: InputEvent) -> void:
	if _manager == null:
		return
	# Jesse 2026-12-17: while a menu surface owns the
	# screen (the _menu_open census), no camera leg fires
	# — no view toggle, no build menu, no selection,
	# order or zoom behind the Match Menu. In-flight pad
	# gestures and drags are dropped (the toggle()
	# doctrine: a state change voids a drag in flight, or
	# its release would land on the other side of it).
	# The menu's own verbs never route through here — its
	# layer reads _unhandled_input and GUI focus — so its
	# operation is untouched. The gate is NOT the tree
	# pause: the menu itself must stay live.
	if _menu_open():
		_reset_pad_gestures()
		_pad_drag_start = Vector2.INF
		_drag_start = Vector2.INF
		if _drag_box != null:
			_drag_box.visible = false
		return
	# FCP Phase 1 (F7): the view toggle reads the command_view
	# ACTION (Tab on keyboard, R3 on pad) instead of the raw
	# Tab key — one binding, both devices, and the keybinds
	# panel / prompt layer can name it. is_action_pressed
	# rejects echo by default, matching the old key gate.
	if event.is_action_pressed("command_view"):
		toggle()
		get_viewport().set_input_as_handled()
		return
	# FCP Phase 4 (G8): the build menu reads the build_menu
	# ACTION (physical B on keyboard, D-Pad Right on pad) —
	# the Phase 1 command_view pattern. The action already
	# carried both bindings, so the keyboard key is the same
	# key through the action and the pad button gains the
	# route it never had. A pad press yields while a UI
	# control holds focus: D-Pad Right is also ui_right, and
	# an open panel owns it for navigation (the Phase 3
	# focus doctrine) — the panel's close verb there is
	# ui_cancel (rts_hud's own handler).
	if active and event.is_action_pressed("build_menu"):
		if not (event is InputEventJoypadButton) \
				or get_viewport().gui_get_focus_owner() == null:
			var bhud := _find_rts_hud()
			if bhud != null and bhud.has_method("toggle_build_menu"):
				bhud.call("toggle_build_menu")
			get_viewport().set_input_as_handled()
			return
	# Fix-all-12 item #5: every key read below is PHYSICAL
	# (key positions), matching the InputMap gameplay
	# convention and the control-group read below. The logical
	# keycode follows key LABELS — on a non-QWERTY layout these
	# hotkeys used to sit on different physical keys than the
	# control groups in this same file. (The Shift polls in this
	# file and radial_menu.gd stay as-is: Shift is a modifier
	# STATE, layout-invariant, not a key identity.)
	if event is InputEventKey and event.pressed and not event.echo:
		# (The build-menu toggle reads the build_menu action
		# above since FCP Phase 4 — B and D-Pad Right alike.)
		# Esc cancels placement.
		if event.physical_keycode == KEY_ESCAPE and _placing_type != "":
			cancel_placement()
			get_viewport().set_input_as_handled()
			return
		# Issue #295: Esc dismisses the radial; F opens it at
		# the cursor; slice hotkeys issue directly. (Dict keys
		# are physical positions, like every read above.)
		if active and event.physical_keycode == KEY_ESCAPE \
				and _radial != null and _radial.is_open():
			_close_radial()
			get_viewport().set_input_as_handled()
			return
		if active and _placing_type == "" \
				and not _selected.is_empty():
			if event.physical_keycode == KEY_F:
				_open_radial(get_viewport().get_mouse_position())
				get_viewport().set_input_as_handled()
				return
			var hot := {KEY_A: "attack_move", KEY_H: "hold",
				KEY_M: "move", KEY_G: "gather", KEY_C: "convert",
				KEY_R: "repair", KEY_T: "attack", KEY_Y: "rally"}
			if hot.has(event.physical_keycode):
				_radial_ctx = _cursor_context(
					get_viewport().get_mouse_position())
				_issue_slice(str(hot[event.physical_keycode]),
					Input.is_key_pressed(KEY_SHIFT))
				get_viewport().set_input_as_handled()
				return
	if not active:
		return
	# Issue #180: a mouse-button event over ANY UI control belongs
	# to the UI. _input runs BEFORE the GUI stage, so without this
	# guard a build-button click's release reached the selection
	# branch first and deselected the villager (_select_single ->
	# _clear_selection) before the Button's pressed ever fired;
	# start_placement then found no builders and every top-down
	# menu build softlocked. The buttons cannot fix this from
	# their side: accept_event()/set_input_as_handled() act in the
	# GUI stage, after this handler has already run. Keyboard
	# handling above is deliberately outside the guard.
	if event is InputEventMouseButton \
			and get_viewport().gui_get_hovered_control() != null:
		return
	# FCP Phase 3 (G5; F2/F5/F6): pad commanding. Every verb
	# below arrives as a joypad-shaped event matched through
	# an InputMap action — never a raw button poll — so the
	# Steam adapter's injected shapes land on the same reads
	# (jump -> A for ui_accept, deep_tree_open -> B for
	# ui_cancel, interact -> X, the attack trigger axes for
	# zoom), and keyboard events can never enter this block:
	# keyboard behaviour is untouched. Two standing guards:
	# while the pad cursor is over the focus owner's
	# panel, pad buttons belong to the UI (the spatial
	# focus form of the #180 doctrine above —
	# _pad_ui_owned); while the radial is open, its pad
	# verbs belong to Phase 4, so the core verbs stay out
	# of its way.
	var focus_owned := _pad_ui_owned()
	var radial_open := _radial != null and _radial.is_open()
	if event is InputEventJoypadMotion:
		# F5: LT/RT flicks step the zoom ladder — the Deep
		# Tree trigger precedent (axis past 0.5 on a shared
		# cooldown). RT steps in, LT steps out: the same
		# steps the wheel takes. While placing, the mouse
		# wheel cannot zoom either (the placement branch
		# below returns first), so the flicks yield there.
		var jm := event as InputEventJoypadMotion
		if _placing_type == "" \
				and (jm.axis == JOY_AXIS_TRIGGER_LEFT \
					or jm.axis == JOY_AXIS_TRIGGER_RIGHT) \
				and jm.axis_value > 0.5 \
				and Time.get_ticks_msec() >= _pad_zoom_ready_msec:
			_pad_zoom_ready_msec = Time.get_ticks_msec() \
				+ PAD_ZOOM_COOLDOWN_MS
			_apply_zoom_step(-5.0 if jm.axis \
				== JOY_AXIS_TRIGGER_RIGHT else 5.0)
	if event is InputEventJoypadButton:
		var jbp := event as InputEventJoypadButton
		# FCP Phase 4: the shoulder gestures + the open
		# wheel's verbs run ahead of the core verbs (which
		# keep yielding while a wheel is open, as shipped).
		if _pad_wheel_input(jbp, focus_owned):
			return
		if jbp.pressed and not focus_owned and not radial_open:
			if _placing_type != "":
				# F6: A confirms at the cursor, B cancels
				# — ui_accept / ui_cancel, the game's
				# universal pair. The handled mark claims
				# the press: this camera's _input runs
				# ahead of the HUD's, so B's other reader
				# (deep_tree_open) never sees a placement
				# cancel.
				if event.is_action_pressed("ui_accept"):
					_confirm_placement(_pad_cursor_pos())
					get_viewport().set_input_as_handled()
					return
				elif event.is_action_pressed("ui_cancel"):
					cancel_placement()
					get_viewport().set_input_as_handled()
					return
			elif event.is_action_pressed("ui_accept"):
				# Select: the press arms a possible drag
				# at the cursor; the release decides
				# click vs box by travel, exactly like
				# the mouse below. The handled mark
				# claims the press (Jesse 2026-12-18):
				# with the spatial gate, a panel can hold
				# focus while the cursor is on the field,
				# and an unclaimed press would ALSO
				# activate the focused button in the GUI
				# stage — a field drag must not train a
				# unit on the side.
				_pad_drag_start = _pad_cursor_pos()
				get_viewport().set_input_as_handled()
			elif event.is_action_pressed("interact"):
				# Order: the right-click handler, at the
				# cursor.
				_issue_order(_pad_cursor_pos())
				get_viewport().set_input_as_handled()
		elif not jbp.pressed \
				and event.is_action_released("ui_accept") \
				and _pad_drag_start != Vector2.INF:
			var drag_from := _pad_drag_start
			_pad_drag_start = Vector2.INF
			_drag_box.visible = false
			if not focus_owned and not radial_open \
					and _placing_type == "":
				# The release is the camera's too (the
				# press was claimed at arming): a focused
				# button fires on release by default, so
				# an unclaimed release would still
				# activate it after a field tap.
				get_viewport().set_input_as_handled()
				# FCP Phase 4 pays Phase 3's named debt:
				# the pad modifier is a held shoulder —
				# either one down at the release makes
				# the select additive, matching Shift
				# (which the pad read also honours, the
				# mouse's own poll).
				var additive := _lb_held or _rb_held \
					or Input.is_key_pressed(KEY_SHIFT)
				if _pad_cursor_pos().distance_to(drag_from) < 10.0:
					_select_single(_pad_cursor_pos(), additive)
				else:
					_select_box(drag_from,
						_pad_cursor_pos(), additive)
	# Placement mode: ghost follows mouse, left-click places, right-click cancels.
	if _placing_type != "":
		if event is InputEventMouseMotion:
			_update_ghost(event.position)
		if event is InputEventMouseButton and event.pressed:
			if event.button_index == MOUSE_BUTTON_LEFT:
				_confirm_placement(event.position)
			elif event.button_index == MOUSE_BUTTON_RIGHT:
				cancel_placement()
		return
	# Issue #296 (RTS F3): control groups — Ctrl+N assigns
	# the selection (units and buildings together), N
	# recalls it, Shift+N adds it to the selection.
	if event is InputEventKey and event.pressed and not event.echo \
			and event.physical_keycode >= KEY_1 \
			and event.physical_keycode <= KEY_9:
		var slot := int(event.physical_keycode - KEY_1) + 1
		if event.ctrl_pressed:
			assign_control_group(slot)
		else:
			recall_control_group(slot, event.shift_pressed)
		get_viewport().set_input_as_handled()
		return
	# Left click/drag: selection. Shift adds to the
	# selection instead of replacing it (issue #296).
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT:
		if event.pressed:
			_drag_start = event.position
		else:
			if _drag_start != Vector2.INF:
				var drag_dist: float = event.position.distance_to(_drag_start)
				var additive := Input.is_key_pressed(KEY_SHIFT)
				if drag_dist < 10.0:
					_select_single(event.position, additive)
				else:
					_select_box(_drag_start, event.position, additive)
				_drag_start = Vector2.INF
				_drag_box.visible = false
	# Right click: order.
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_RIGHT and event.pressed:
		_issue_order(event.position)
	# Issue #295: middle-click opens the radial at the cursor.
	if event is InputEventMouseButton \
			and event.button_index == MOUSE_BUTTON_MIDDLE \
			and event.pressed and not _selected.is_empty():
		_open_radial(event.position)
	# Mouse wheel: zoom (Jesse 2026-10-11: 6m close-up to 40m wide).
	if event is InputEventMouseButton and event.pressed:
		if event.button_index == MOUSE_BUTTON_WHEEL_UP:
			_apply_zoom_step(-5.0)
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_apply_zoom_step(5.0)
	# Drag box visual.
	if event is InputEventMouseMotion and _drag_start != Vector2.INF:
		_update_drag_box(_drag_start, event.position)


func toggle() -> void:
	if standalone_mode:
		# Issue #302: no FPS view to toggle to — Tab centers
		# the command camera on the player's town hall and
		# command view stays active. No town hall falls back
		# to map centre (the standalone start position).
		active = true
		current = true
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		var th := _find_my_townhall()
		if th:
			position = th.global_position + Vector3(0, _zoom, 0)
		else:
			position = Vector3(0, _zoom, 0)
		rotation = Vector3(-PI / 2, 0, 0)
		return
	active = not active
	current = active
	# Jesse 2026-10-11: units reorient their sprites for the active view
	# (flat in command view, upright in FPS view).
	get_tree().call_group("rts_units", "_on_command_view_toggled", active)
	# Free the mouse for click/drag orders in command view; recapture for FPS.
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if active else Input.MOUSE_MODE_CAPTURED
	# Hide the FPS viewmodel (sword/dagger/staff) in top-down view.
	var player := _find_local_player()
	if player:
		var vm = player.get("_viewmodel")
		if vm and vm is Node3D:
			(vm as Node3D).visible = not active
		# Also disable the FPS camera so it doesn't fight for control.
		var fps_cam = player.get("_camera")
		if fps_cam and fps_cam is Camera3D:
			(fps_cam as Camera3D).current = not active
		# Hide FPS-specific HUD in command view (keep health/XP).
		var hud = player.get("hud")
		if hud != null and hud.has_method("set_command_view"):
			hud.call("set_command_view", active)
		# Update the RTS HUD hints for the new view mode.
		var rhud2 := _find_rts_hud()
		if rhud2 != null and rhud2.has_method("set_command_view"):
			rhud2.call("set_command_view", active)
		# Hide RTS panels when leaving command view.
		if not active:
			var rhud := _find_rts_hud()
			if rhud != null:
				if rhud.has_method("hide_build_menu"):
					rhud.call("hide_build_menu")
				if rhud.has_method("hide_train_menu"):
					rhud.call("hide_train_menu")
			cancel_placement()
			# FCP Phase 3: a view change drops a pad drag
			# in flight — the pad drag is state, so unlike
			# the event-scoped mouse drag it must be reset
			# explicitly or its release would land in the
			# other view.
			_pad_drag_start = Vector2.INF
			# FCP Phase 4: the same for the shoulder
			# gestures — a pend must never resolve in
			# the other view.
			_reset_pad_gestures()
			if _drag_box != null:
				_drag_box.visible = false
	if active:
		# Position above player's town hall.
		var th := _find_my_townhall()
		if th:
			position = th.global_position + Vector3(0, _zoom, 0)
		rotation = Vector3(-PI / 2, 0, 0)


func _find_local_player() -> Node3D:
	for p in get_tree().get_nodes_in_group("players"):
		if p.get_multiplayer_authority() == multiplayer.get_unique_id():
			return p
	return null


func _find_my_townhall() -> Node3D:
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) == faction_id and str(b.get("building_type")) == "town_hall":
			return b
	return null


func _screen_to_ground(screen_pos: Vector2) -> Vector3:
	var from := project_ray_origin(screen_pos)
	var dir := project_ray_normal(screen_pos)
	var plane := Plane(Vector3.UP, 0)
	var hit = plane.intersects_ray(from, dir)
	return hit if hit else Vector3.ZERO


## The zoom ladder (Jesse 2026-10-11: 6 m close-up to 40 m
## wide, 5 m steps) — one step function for the mouse wheel
## and the pad trigger flicks (FCP Phase 3, F5).
func _apply_zoom_step(step: float) -> void:
	_zoom = clampf(_zoom + step, 6.0, 40.0)
	position.y = _zoom


## FCP Phase 3: is the pad the live input family? The
## pointer belongs to whichever family acted last
## (InputSource): any mouse motion hands it back to the
## mouse and the pad cursor hides; any pad input takes it
## over again where the cursor left off.
func _pad_family() -> bool:
	return InputSource.is_pad()


## Jesse 2026-12-17: a menu surface owns the screen
## while it is up — the Match Menu above all (his
## report: the map panned behind the open menu). The
## census is the shared "ui_menu_open" group, the
## fishing controller's _polls_gated precedent: the
## Warlord pause layer is a member for exactly its
## open lifetime, vote banner included (as are the civ
## select, the train chart and the door/transfer
## panels). A live read on every poll and event, never
## a latched flag — Resume/close vacates the group and
## the camera is live again at once.
func _menu_open() -> bool:
	return not get_tree().get_nodes_in_group(
		"ui_menu_open").is_empty()


## Jesse 2026-12-18 (real-pad feel test): the pad form
## of the #180 doctrine. The mouse guard in _input is
## spatial — an event over a control belongs to the UI,
## an event anywhere else belongs to the camera. The pad
## focus gate used to be blanket: while ANY control held
## focus, every pad commanding verb yielded. The train
## panel seeds pad focus when it opens and stays open
## for as long as a building is selected, so after one
## building tap the pad player's field drags, taps and
## orders were silently focus-gated while the mouse
## dragged freely beside the same panel. Now focus owns
## pad presses only while the pad cursor lies within
## the focus owner's panel: climb the owner's Control
## ancestors (bounded by the RTS HUD) and ask whether
## any of their rects holds the cursor. The panel keeps
## its own rect; the field belongs to the camera —
## exactly the mouse rule, with the pad cursor standing
## in for the pointer. A hidden owner owns nothing; with
## no HUD to bound the climb, keep the blanket
## behaviour rather than strand a real panel.
func _pad_ui_owned() -> bool:
	var owner := get_viewport().gui_get_focus_owner()
	if owner == null:
		return false
	if not owner.is_visible_in_tree():
		return false
	var hud := _find_rts_hud()
	if hud == null:
		return true
	var cursor := _pad_cursor_pos()
	var node: Node = owner
	while node != null and node != hud:
		if node is Control \
				and (node as Control).get_global_rect() \
					.has_point(cursor):
			return true
		node = node.get_parent()
	return false


## The pad cursor's screen position, seeding at the
## viewport centre on first use.
func _pad_cursor_pos() -> Vector2:
	if _pad_cursor == Vector2.INF:
		_pad_cursor = get_viewport().get_visible_rect().size * 0.5
	return _pad_cursor


## The HUD surface the camera's overlays parent to (the
## "hud" group, else the host's RTSHUD — the drag box's
## lazy-parent fallback, shared).
func _hud_parent() -> Node:
	var hud := get_tree().get_first_node_in_group("hud")
	if hud == null:
		var dungeon := get_tree().get_first_node_in_group("dungeon")
		hud = dungeon.get_node_or_null("RTSHUD") if dungeon else null
	return hud


## Keep the pad cursor reticle where the cursor is, visible
## only while this camera is the active view and the pad
## owns the pointer.
func _refresh_pad_cursor() -> void:
	if _pad_cursor_panel == null:
		return
	# Lazy-parent: the HUD may not have existed when
	# setup() ran.
	if _pad_cursor_panel.get_parent() == null:
		var hud := _hud_parent()
		if hud != null:
			hud.add_child(_pad_cursor_panel)
		else:
			return
	var show := active and _pad_family() \
		and _pad_cursor != Vector2.INF
	_pad_cursor_panel.visible = show
	if show:
		_pad_cursor_panel.position = _pad_cursor \
			- _pad_cursor_panel.size * 0.5


## Issue #296 (RTS F3, spec §3): the selection model is
## units+buildings. Shift-click adds (additive); mixed
## selections are allowed — unit orders apply to the
## units, building orders (train/rally) to the buildings.
func selected_buildings() -> Array:
	var out: Array = []
	for n in _selected:
		if is_instance_valid(n) and n.is_in_group("rts_buildings"):
			out.append(n)
	return out


func selected_units() -> Array:
	var out: Array = []
	for n in _selected:
		if is_instance_valid(n) and not n.is_in_group("rts_buildings"):
			out.append(n)
	return out


func _add_to_selection(n: Node3D) -> void:
	if n in _selected:
		return
	_selected.append(n)
	_show_selection_ring(n)


## Train panel + rally markers follow the building subset
## of the selection (single or group).
func _refresh_selection_ui() -> void:
	var rhud := _find_rts_hud()
	var blds := selected_buildings()
	if rhud != null:
		if blds.size() == 1 and rhud.has_method("show_train_menu"):
			rhud.call("show_train_menu", blds[0])
		elif blds.size() > 1 and rhud.has_method("show_train_menu_group"):
			rhud.call("show_train_menu_group", blds)
		elif rhud.has_method("hide_train_menu"):
			rhud.call("hide_train_menu")
	_refresh_rally_markers(blds)


## Rally display: a cyan ring at each selected building's
## rally point (the acceptance frame surface).
func _refresh_rally_markers(blds: Array) -> void:
	for m in _rally_markers:
		if is_instance_valid(m):
			(m as Node).queue_free()
	_rally_markers.clear()
	var host := _host()
	if host == null:
		host = get_tree().current_scene
	if host == null:
		return
	for b in blds:
		var ring := MeshInstance3D.new()
		var tm := TorusMesh.new()
		tm.inner_radius = 0.55
		tm.outer_radius = 0.8
		ring.mesh = tm
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color(0.3, 0.85, 1.0)
		mat.emission_enabled = true
		mat.emission = Color(0.3, 0.85, 1.0)
		mat.emission_energy_multiplier = 1.5
		mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		ring.material_override = mat
		host.add_child(ring)
		var rp: Vector3 = b.get("rally_point")
		ring.global_position = rp + Vector3(0, 0.12, 0)
		_rally_markers.append(ring)


## Issue #296: control groups hold units and buildings
## together; recall prunes freed members.
func assign_control_group(slot: int) -> void:
	_control_groups[slot] = _selected.duplicate()


func recall_control_group(slot: int, additive: bool) -> void:
	var group: Array = _control_groups.get(slot, [])
	if group.is_empty():
		return
	if not additive:
		_clear_selection()
	for n in group:
		if is_instance_valid(n):
			_add_to_selection(n)
	_refresh_selection_ui()


func _select_single(screen_pos: Vector2,
		additive: bool = false) -> void:
	if not additive:
		_clear_selection()
	var ground := _screen_to_ground(screen_pos)
	# Jesse 2026-12-18 (real-pad feel test): the pick is
	# the NEAREST candidate across both classes, each in
	# its own tightened tolerance. Buildings used to win
	# outright within 3.5 m — a tap on a villager standing
	# at the 3.0 m spawn distance from the town hall
	# selected the hall — and the 2.0 m unit radius
	# grabbed units well off the cursor. Buildings:
	# 3.5 -> 2.5 m (centres sit >= 5 m apart by the build
	# spacing rule, so 2.5 m can never straddle two, and
	# it still covers the widest shipped footprint's
	# half-extent). Units: 2.0 -> 1.0 m, about one
	# body-width of slack around the sprite. A tie goes
	# to the building, so a tap dead on a hall still
	# opens the train panel as before.
	var bbest: Node3D = null
	var bbest_d := 2.5
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) != faction_id:
			continue
		if bool(b.get("under_construction")):
			continue
		var d := ground.distance_to(b.global_position)
		if d < bbest_d:
			bbest_d = d
			bbest = b
	var best: Node3D = null
	var best_d := 1.0
	for n in get_tree().get_nodes_in_group("rts_units"):
		if int(n.get("faction")) != faction_id:
			continue
		var d := ground.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	if bbest != null and (best == null or bbest_d <= best_d):
		_add_to_selection(bbest)
	elif best != null:
		_add_to_selection(best)
	_refresh_selection_ui()


func _select_box(p1: Vector2, p2: Vector2,
		additive: bool = false) -> void:
	if not additive:
		_clear_selection()
	var rect := Rect2(p1, p2 - p1).abs()
	for n in get_tree().get_nodes_in_group("rts_units"):
		if int(n.get("faction")) != faction_id:
			continue
		var sp := unproject_position(n.global_position)
		if rect.has_point(sp):
			_add_to_selection(n)
	# Issue #296 (ruled §9.4): the drag-box includes
	# buildings BY DEFAULT — selecting several barracks
	# fast is the point. Under-construction sites stay
	# out, matching single-click.
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) != faction_id:
			continue
		if bool(b.get("under_construction")):
			continue
		var sp := unproject_position(b.global_position)
		if rect.has_point(sp):
			_add_to_selection(b)
	_refresh_selection_ui()


func _issue_order(screen_pos: Vector2) -> void:
	if _selected.is_empty():
		return
	# Issue #296 (RTS F3): right-click with a buildings-only
	# selection sets the rally point for the whole group
	# (synced building state). With units in the selection
	# the click is a unit order and buildings are skipped
	# (pin v) — rally never moves under a unit order.
	var blds := selected_buildings()
	if not blds.is_empty() and selected_units().is_empty():
		var rally_ground := _screen_to_ground(screen_pos)
		for b in blds:
			if multiplayer.is_server():
				b.rpc_set_rally(rally_ground)
			else:
				b.rpc_id(_server_id(), "rpc_set_rally",
					rally_ground)
		_refresh_rally_markers(blds)
		return
	# Issue #294 (spec §2.3): shift appends to each unit's
	# order queue instead of replacing it.
	var queued := Input.is_key_pressed(KEY_SHIFT)
	var ground := _screen_to_ground(screen_pos)
	# Check if clicked on enemy, resource, market, or friendly construction.
	var target_unit := _pick_enemy_at(ground)
	var target_node := _pick_resource_at(ground)
	var target_market := _pick_market_at(ground)
	var target_construction := _pick_construction_at(ground)
	var target_friendly := _pick_friendly_at(ground)
	var target_repair := _pick_repair_at(ground)
	var target_farm := _pick_farm_at(ground)
	# Jesse 2026-10-11: adaptive squads — large move orders go through
	# the manager's batch path, which partitions into squads.
	if target_unit == null and target_node == null and target_market == null \
			and target_construction == null and target_friendly == null \
			and target_repair == null and target_farm == null:
		var unit_ids: Array = []
		for n in _selected:
			if is_instance_valid(n) and not n.is_in_group("rts_buildings"):
				unit_ids.append(int(n.get("unit_id")))
		if RTSSquad.squad_size_for(unit_ids.size()) > 0:
			var mgr := get_tree().get_first_node_in_group("rts_manager") as RTSManager
			if mgr != null:
				# Issue #165 (D1/F1): the house direct-call pattern —
				# a Steam peer cannot rpc_id its own peer ID, so when
				# this peer IS the server the handler is called
				# directly; clients rpc_id the server as before.
				if queued:
					if multiplayer.is_server():
						mgr.rpc_queue_move_squad(unit_ids, ground)
					else:
						mgr.rpc_id(_server_id(), "rpc_queue_move_squad", unit_ids, ground)
				elif multiplayer.is_server():
					mgr.rpc_order_move_squad(unit_ids, ground)
				else:
					mgr.rpc_id(_server_id(), "rpc_order_move_squad", unit_ids, ground)
				return
	# Issue #305 F2: a full farm refuses the whole posting
	# with one toast (the per-unit branch below would
	# otherwise fail silently, one villager at a time).
	if target_farm != null:
		var has_villager := false
		for n in _selected:
			if is_instance_valid(n) \
					and str(n.get("unit_type")) == "villager":
				has_villager = true
				break
		if has_villager:
			var mgr := get_tree().get_first_node_in_group("rts_manager") as RTSManager
			if mgr != null and mgr.has_method("farm_workers") \
					and mgr.farm_workers(faction_id, target_farm) >= 3:
				var rhud0 := _find_rts_hud()
				if rhud0 != null and rhud0.has_method("show_toast"):
					rhud0.show_toast("Farm is full")
				return
	for n in _selected:
		if not is_instance_valid(n):
			continue
		# Issue #54: buildings don't have unit order RPCs — skip them.
		# Right-click with a building selected should not fire unit RPCs.
		if n.is_in_group("rts_buildings"):
			continue
		# Issue #165 (D1/F1): every order below travels the house
		# direct-call pattern (see the squad branch) — direct when
		# this peer is the server, rpc_id otherwise; the literal
		# arguments are identical in both branches.
		# Trade first for carts (issue #165 pin finding): the enemy
		# pick also returns buildings, so a clicked foreign market
		# always arrived as target_unit and the cart attacked it —
		# the trade order could never be issued from this camera.
		# A cart with a market under the click trades; every other
		# unit type keeps the old precedence exactly.
		if target_market and str(n.get("unit_type")) == "trade_cart":
			if multiplayer.is_server():
				n.rpc_order_trade(target_market.get_path())
			else:
				n.rpc_id(_server_id(), "rpc_order_trade", target_market.get_path())
		elif target_unit:
			if queued:
				var qkind := "convert" if str(n.get("unit_type")) == "monk" \
						and target_unit.is_in_group("rts_units") else "attack"
				if multiplayer.is_server():
					n.rpc_queue_order(qkind, Vector3.ZERO, target_unit.get_path())
				else:
					n.rpc_id(_server_id(), "rpc_queue_order", qkind, Vector3.ZERO, target_unit.get_path())
			elif str(n.get("unit_type")) == "monk" and target_unit.is_in_group("rts_units"):
				if multiplayer.is_server():
					n.order_convert(target_unit.get_path())
				else:
					n.rpc_id(_server_id(), "order_convert", target_unit.get_path())
			else:
				if multiplayer.is_server():
					n.rpc_order_attack(target_unit.get_path())
				else:
					n.rpc_id(_server_id(), "rpc_order_attack", target_unit.get_path())
		elif target_friendly and str(n.get("unit_type")) == "medic":
			# Issue #298 (F6): right-click a friendly unit with
			# a Medic selected heals it.
			if queued:
				_send_unit(n, "rpc_queue_order",
					["heal", Vector3.ZERO, target_friendly.get_path()])
			else:
				_send_unit(n, "rpc_order_heal",
					[target_friendly.get_path()])
		elif target_friendly and target_friendly.has_method("is_carrier") \
				and bool(target_friendly.call("is_carrier")):
			# Issue #298: right-click a carrier boards infantry.
			if queued:
				_send_unit(n, "rpc_queue_order",
					["board", Vector3.ZERO, target_friendly.get_path()])
			else:
				_send_unit(n, "rpc_order_board",
					[target_friendly.get_path()])
		elif target_farm and str(n.get("unit_type")) == "villager":
			# Issue #305 F2: right-click a friendly farm with
			# villagers selected posts them (the fast path).
			# The cap is enforced in order_farm too; this
			# pre-check is what toasts the refusal once.
			_send_unit(n, "rpc_order_farm",
				[target_farm.get_path()])
		elif target_node and str(n.get("unit_type")) == "villager":
			if queued:
				if multiplayer.is_server():
					n.rpc_queue_order("gather", Vector3.ZERO, target_node.get_path())
				else:
					n.rpc_id(_server_id(), "rpc_queue_order", "gather", Vector3.ZERO, target_node.get_path())
			elif multiplayer.is_server():
				n.rpc_order_gather(target_node.get_path())
			else:
				n.rpc_id(_server_id(), "rpc_order_gather", target_node.get_path())
		elif target_repair and str(n.get("unit_type")) in ["villager", "engineer"]:
			# Issue #296: group repair — villagers (and F6
			# engineers) channel building.repair().
			if queued:
				if multiplayer.is_server():
					n.rpc_queue_order("repair", Vector3.ZERO, target_repair.get_path())
				else:
					n.rpc_id(_server_id(), "rpc_queue_order", "repair", Vector3.ZERO, target_repair.get_path())
			elif multiplayer.is_server():
				n.rpc_order_repair(target_repair.get_path())
			else:
				n.rpc_id(_server_id(), "rpc_order_repair", target_repair.get_path())
		elif target_construction and str(n.get("unit_type")) in ["villager", "engineer"]:
			# Jesse 2026-10-11: more villagers on a building = faster construction.
			if queued:
				if multiplayer.is_server():
					n.rpc_queue_order("build", Vector3.ZERO, target_construction.get_path())
				else:
					n.rpc_id(_server_id(), "rpc_queue_order", "build", Vector3.ZERO, target_construction.get_path())
			elif multiplayer.is_server():
				n.rpc_order_build(target_construction.get_path())
			else:
				n.rpc_id(_server_id(), "rpc_order_build", target_construction.get_path())
		else:
			# Spread move targets slightly.
			var offset := Vector3(randf_range(-1, 1), 0, randf_range(-1, 1))
			if queued:
				if multiplayer.is_server():
					n.rpc_queue_order("move", ground + offset, NodePath(""))
				else:
					n.rpc_id(_server_id(), "rpc_queue_order", "move", ground + offset, NodePath(""))
			elif multiplayer.is_server():
				n.rpc_order_move(ground + offset)
			else:
				n.rpc_id(_server_id(), "rpc_order_move", ground + offset)


## Issue #298 (F6): nearest friendly unit under the click
## (Medic heal / carrier boarding targets).
func _pick_friendly_at(ground: Vector3) -> Node3D:
	var best: Node3D = null
	var best_d := 2.0
	for n in get_tree().get_nodes_in_group("rts_units"):
		if int(n.get("faction")) != faction_id:
			continue
		if n in _selected:
			continue
		var d := ground.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best


func _pick_enemy_at(ground: Vector3) -> Node3D:
	var best: Node3D = null
	var best_d := 2.0
	for n in get_tree().get_nodes_in_group("rts_units"):
		if int(n.get("faction")) == faction_id:
			continue
		var d := ground.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	for n in get_tree().get_nodes_in_group("rts_buildings"):
		if int(n.get("faction")) == faction_id:
			continue
		var d := ground.distance_to(n.global_position)
		if d < best_d + 1.0:
			best_d = d
			best = n
	# Jesse 2026-10-11: RTS units can be ordered to attack players.
	# Issue #181: but never the clicker's OWN character — this loop
	# mirrors its sibling loops above and skips players of the
	# camera's faction, so a right-click at the player's own feet
	# falls through to the move-order path. Enemy players stay
	# pickable (designed PvP).
	for n in get_tree().get_nodes_in_group("players"):
		if int(n.get("rts_faction")) == faction_id:
			continue
		var d := ground.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best


## Jesse 2026-10-11: find a friendly building under construction near the click.
## Right-clicking it with villagers selected orders them to build (speeds up).
func _pick_construction_at(ground: Vector3) -> Node3D:
	var best: Node3D = null
	var best_d := 3.0
	for n in get_tree().get_nodes_in_group("rts_buildings"):
		if int(n.get("faction")) != faction_id:
			continue
		if not bool(n.get("under_construction")):
			continue
		var d := ground.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best


## Issue #296: a damaged friendly completed building
## under the click — the group-repair target. Construction
## sites keep their build pick (precedence in _issue_order
## checks construction first via its own branch order:
## repair is checked before build only for completed
## buildings, which the construction pick never returns).
func _pick_repair_at(ground: Vector3) -> Node3D:
	var best: Node3D = null
	var best_d := 3.5
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) != faction_id:
			continue
		if bool(b.get("under_construction")) \
				or bool(b.get("destroyed")):
			continue
		if float(b.get("hp")) >= float(b.get("max_hp")):
			continue
		var d := ground.distance_to(b.global_position)
		if d < best_d:
			best_d = d
			best = b
	return best


func _pick_resource_at(ground: Vector3) -> RTSResourceNode:
	var best: RTSResourceNode = null
	var best_d := 2.0
	for n in get_tree().get_nodes_in_group("rts_resources"):
		var d := ground.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best


func _pick_market_at(ground: Vector3) -> Node3D:
	var best: Node3D = null
	var best_d := 3.0
	for n in get_tree().get_nodes_in_group("rts_buildings"):
		if str(n.get("building_type")) != "market":
			continue
		var d := ground.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best


## Issue #305 F2: nearest friendly completed farm under
## the click (farm footprints are ~4 m, so the pick
## radius is wider than the 2 m resource pick).
func _pick_farm_at(ground: Vector3) -> Node3D:
	var best: Node3D = null
	var best_d := 3.0
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) != faction_id:
			continue
		if bool(b.get("under_construction")) \
				or bool(b.get("destroyed")):
			continue
		if not CivData.is_farm_type(str(b.get("building_type"))):
			continue
		var d := ground.distance_to(b.global_position)
		if d < best_d:
			best_d = d
			best = b
	return best


func _clear_selection() -> void:
	for n in _selected:
		if is_instance_valid(n) and n.has_method("set_selected"):
			n.rpc("set_selected", false)
	_selected.clear()
	_refresh_rally_markers([])
	var rhud := _find_rts_hud()
	if rhud != null and rhud.has_method("hide_train_menu"):
		rhud.call("hide_train_menu")


func _show_selection_ring(unit: Node3D) -> void:
	if unit.has_method("set_selected"):
		unit.rpc("set_selected", true)


func _update_drag_box(p1: Vector2, p2: Vector2) -> void:
	if _drag_box == null:
		return
	# Lazy-parent: the HUD may not have existed when setup() ran.
	if _drag_box.get_parent() == null:
		var hud := _hud_parent()
		if hud != null:
			hud.add_child(_drag_box)
		else:
			return
	_drag_box.visible = true
	var rect := Rect2(p1, p2 - p1).abs()
	_drag_box.position = rect.position
	_drag_box.size = rect.size


## Issue #266: the scene node that owns this camera's manager (dungeon
## or match controller). Resolves through the manager's match_host seam;
## falls back to the legacy dungeon-group lookup when there is no manager.
func _host() -> Node:
	if _manager != null:
		var h := _manager.host_node()
		if h != null:
			return h
	return get_tree().get_first_node_in_group("dungeon")


## Issue #266: ground height at a position from the host terrain
## (0.0 when there is no manager — the flat dungeon floor).
func _ground_height_at(pos: Vector3) -> float:
	if _manager != null:
		return _manager.host_ground_height(pos)
	return 0.0


func _update_ghost(screen_pos: Vector2) -> void:
	if _ghost == null or not is_instance_valid(_ghost):
		return
	var ground := _screen_to_ground(screen_pos)
	_ghost.position = Vector3(ground.x, _ground_height_at(ground) + 1.0, ground.z)
	# Green if buildable here, red if not.
	_ghost_valid = _is_valid_build_spot(ground)
	var mat := _ghost.material_override as StandardMaterial3D
	if mat != null:
		mat.albedo_color = Color(0.2, 0.9, 0.3, 0.4) if _ghost_valid else Color(0.9, 0.2, 0.2, 0.4)


func _is_valid_build_spot(ground: Vector3) -> bool:
	# Not too close to other buildings.
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if ground.distance_to(b.global_position) < 5.0:
			return false
	# Not on water — the host's test (map ponds in a standalone match).
	# The old static Dungeon.is_on_water hardcodes the |x|<4 river band,
	# which is wrong on a riverless map.
	var on_water := false
	if _manager != null:
		on_water = _manager.host_is_on_water(ground)
	else:
		on_water = Dungeon.is_on_water(ground)
	if on_water:
		return false
	return true


func _confirm_placement(screen_pos: Vector2) -> void:
	if _placing_type == "" or not _ghost_valid:
		return
	# Jesse 2026-10-11: must have at least one villager selected to place a building.
	# No more server auto-find — the player assigns builders explicitly.
	var builders: Array[NodePath] = []
	for n in _selected:
		if is_instance_valid(n) and str(n.get("unit_type")) == "villager":
			builders.append(n.get_path())
	if builders.is_empty():
		cancel_placement()
		var rhud := _find_rts_hud()
		if rhud != null and rhud.has_method("show_toast"):
			rhud.show_toast("Please select villager/s before building")
		return
	var ground := _screen_to_ground(screen_pos)
	ground.y = _ground_height_at(ground)
	var btype := _placing_type
	cancel_placement()
	var host := _host()
	if host != null and host.has_method("rpc_start_construction"):
		# Issue #165 (D1/F1): the house direct-call pattern.
		if multiplayer.is_server():
			host.rpc_start_construction(faction_id, btype, ground, builders)
		else:
			host.rpc_id(_server_id(), "rpc_start_construction", faction_id, btype, ground, builders)


func _server_id() -> int:
	return NetworkManager.server_peer_id


func _find_rts_hud() -> Node:
	var host := _host()
	if host != null:
		return host.get_node_or_null("RTSHUD")
	return null


## Enter building placement mode (from the build menu).
func start_placement(btype: String) -> void:
	cancel_placement()
	# FCP Phase 4: placement owns the pad from here — any
	# shoulder pend in flight is void.
	_reset_pad_gestures()
	_placing_type = btype
	# Issue #165 pin finding: do NOT clear the selection here —
	# _confirm_placement takes its builders FROM the selection
	# (Jesse's explicit-assignment rule), so clearing made every
	# top-down placement toast "select villager/s" and die. The
	# FPS surface (command_start_placement) never cleared either.
	_ghost = MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = Vector3(3.0, 2.0, 3.0)
	_ghost.mesh = bm
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.2, 0.9, 0.3, 0.4)
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_ghost.material_override = mat
	_ghost.position = Vector3(0, 1.0, 0)
	# Issue #266: the ghost lives under the host's "RTS" holder.
	var host := _host()
	if host != null:
		host.get_node("RTS").add_child(_ghost)


func cancel_placement() -> void:
	_placing_type = ""
	if _ghost != null and is_instance_valid(_ghost):
		_ghost.queue_free()
	_ghost = null


## Issue #295 (RTS F2, spec §2.2): cursor context from the
## same picks right-click uses (pin (ii) agreement).
func _cursor_context(screen_pos: Vector2) -> Dictionary:
	var ground := _screen_to_ground(screen_pos)
	var enemy := _pick_enemy_at(ground)
	var node := _pick_resource_at(ground)
	var market := _pick_market_at(ground)
	var construction := _pick_construction_at(ground)
	var building: Node3D = null
	var bd := 3.5
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) != faction_id:
			continue
		if bool(b.get("under_construction")):
			continue
		var d := ground.distance_to(b.global_position)
		if d < bd:
			bd = d
			building = b
	var friendly := _pick_friendly_at(ground)
	var cursor := "ground"
	if enemy != null:
		cursor = "enemy"
	elif friendly != null:
		cursor = "friendly"
	elif node != null:
		cursor = "node"
	elif construction != null:
		cursor = "construction"
	elif market != null:
		cursor = "market"
	elif building != null:
		cursor = "building"
	return {"ground": ground, "enemy": enemy, "node": node,
		"market": market, "construction": construction,
		"building": building, "friendly": friendly,
		"cursor": cursor}


func _open_radial(screen_pos: Vector2) -> void:
	if _radial == null or _selected.is_empty():
		return
	_radial_ctx = _cursor_context(screen_pos)
	var kinds: Array = []
	var queue_count := 0
	for n in _selected:
		if not is_instance_valid(n):
			continue
		if n.is_in_group("rts_buildings"):
			kinds.append("building:" + str(n.get("building_type")))
		else:
			kinds.append(str(n.get("unit_type")))
			var q = n.get("_order_queue")
			if q is Array:
				queue_count = maxi(queue_count, (q as Array).size())
	var slices := RTSRadialMenu.derive_slices(kinds,
		str(_radial_ctx.get("cursor", "ground")))
	if slices.is_empty():
		return
	_radial_mode = "orders"
	_radial.open_at(screen_pos, slices, queue_count)


## FCP Phase 4 (F4(a)): the control-group wheel — the same
## radial control over group slices derived from the LIVE
## group state (occupancy counted over valid members, so a
## group whose units died reads empty, like recall finds
## it). Opens at the pad cursor; see _pad_wheel_open_input
## for its gestures.
func _open_group_wheel() -> void:
	if _radial == null:
		return
	var counts: Array = []
	for slot in range(1, 10):
		var c := 0
		for n in (_control_groups.get(slot, []) as Array):
			if is_instance_valid(n):
				c += 1
		counts.append(c)
	_radial_mode = "groups"
	_radial.open_at(_pad_cursor_pos(),
		RTSRadialMenu.derive_group_slices(counts), 0)


func _close_radial() -> void:
	_radial_mode = ""
	_lb_pend = ""
	_rb_pend = ""
	_group_press_armed = false
	if _radial != null:
		_radial.close()


func _on_radial_slice(id: String, queued: bool) -> void:
	var mode := _radial_mode
	_close_radial()
	if mode == "groups":
		# A mouse click on the group wheel lands here too:
		# recall, Shift-additive like the keyboard.
		if id.begins_with("group:"):
			recall_control_group(int(id.substr(6)), queued)
		return
	_issue_slice(id, queued)


## FCP Phase 4: drop every in-flight pad gesture (view
## toggles and placement starts land here) so no pend can
## resolve against a state that no longer exists.
func _reset_pad_gestures() -> void:
	_lb_held = false
	_rb_held = false
	_lb_pend = ""
	_rb_pend = ""
	_lb_used = false
	_rb_used = false
	_pad_a_held = false
	_group_press_armed = false


## FCP Phase 4 (G6/G7): the shoulder gesture machine + the
## open wheel's verbs. Returns true when the event was
## consumed. Shoulders are read through the command_radial
## (RB) / command_groups (LB) actions — one binding each —
## never raw polls, so the Steam adapter's injected shapes
## land on the same reads. A shoulder press PENDS: the
## press is claimed (kept from the player's cycle_ability)
## only when its wheel could open or dismiss; the release
## resolves — open, dismiss, or nothing when the hold was
## spent as the modifier (a commanding press landed while
## the shoulder was down). A press that cannot pend is
## never claimed and falls through to cycle_ability
## exactly as before Phase 4.
func _pad_wheel_input(jbp: InputEventJoypadButton,
		focus_owned: bool) -> bool:
	# Held state tracks every shoulder / A event first, so
	# no release ever resolves against a stale flag.
	if jbp.button_index == JOY_BUTTON_LEFT_SHOULDER:
		_lb_held = jbp.pressed
	elif jbp.button_index == JOY_BUTTON_RIGHT_SHOULDER:
		_rb_held = jbp.pressed
	elif jbp.button_index == JOY_BUTTON_A:
		_pad_a_held = jbp.pressed
	if _placing_type != "":
		# Placement owns A/B — no pend is set or resolved.
		return false
	if _radial_mode != "":
		# An open wheel owns its verbs outright — even
		# with panel focus live (the spatial gate now lets
		# a wheel open beside an open panel; the shipped
		# order starved its verbs behind the focus return).
		return _pad_wheel_open_input(jbp)
	if focus_owned:
		# Panels own the shoulders (focus navigation) —
		# no pend is set or resolved.
		return false
	if jbp.pressed:
		if jbp.is_action_pressed("command_radial"):
			if not _selected.is_empty():
				_rb_pend = "open"
				_rb_used = false
				get_viewport().set_input_as_handled()
				return true
		elif jbp.is_action_pressed("command_groups"):
			_lb_pend = "open"
			_lb_used = false
			get_viewport().set_input_as_handled()
			return true
		elif jbp.is_action_pressed("ui_accept") \
				or jbp.is_action_pressed("interact"):
			# A commanding press while a shoulder is down
			# spends the hold as the additive modifier.
			if _lb_held:
				_lb_used = true
			if _rb_held:
				_rb_used = true
		return false
	if jbp.is_action_released("command_radial"):
		var rpend := _rb_pend
		_rb_pend = ""
		if rpend == "open" and not _rb_used \
				and not _selected.is_empty():
			_open_radial(_pad_cursor_pos())
			get_viewport().set_input_as_handled()
			return true
	elif jbp.is_action_released("command_groups"):
		var lpend := _lb_pend
		_lb_pend = ""
		if lpend == "open" and not _lb_used:
			_open_group_wheel()
			get_viewport().set_input_as_handled()
			return true
	return false


## FCP Phase 4: the pad verbs while a wheel is open.
## Orders (F3(a)): A picks the aimed slice — the held
## opposite shoulder (or Shift) queues, like Shift+click —
## B dismisses, an RB tap dismisses. Groups (F4(a)): A
## tap recalls on release (RB held = additive, Shift's
## semantics), A held past GROUP_ASSIGN_HOLD_MS on one
## slice assigns (the _process tick fires it), B or an LB
## tap dismisses; RB held is the recall modifier.
func _pad_wheel_open_input(jbp: InputEventJoypadButton) -> bool:
	if jbp.pressed:
		if jbp.is_action_pressed("ui_accept"):
			if _radial_mode == "orders":
				if _lb_held:
					_lb_used = true
				_radial.pick_at(_pad_cursor_pos(),
					_lb_held or Input.is_key_pressed(KEY_SHIFT))
			else:
				_group_press_armed = true
				_group_press_msec = Time.get_ticks_msec()
				_group_press_idx = _radial.hovered_slice()
			get_viewport().set_input_as_handled()
			return true
		if jbp.is_action_pressed("ui_cancel"):
			_radial.dismiss()
			get_viewport().set_input_as_handled()
			return true
		if jbp.is_action_pressed("command_radial") \
				and _radial_mode == "orders":
			_rb_pend = "dismiss"
			get_viewport().set_input_as_handled()
			return true
		if jbp.is_action_pressed("command_groups") \
				and _radial_mode == "groups":
			_lb_pend = "dismiss"
			get_viewport().set_input_as_handled()
			return true
		return false
	if jbp.is_action_released("ui_accept") \
			and _radial_mode == "groups" and _group_press_armed:
		_group_press_armed = false
		var idx := _radial.hovered_slice()
		if idx >= 0:
			recall_control_group(idx + 1,
				_rb_held or Input.is_key_pressed(KEY_SHIFT))
			_close_radial()
		else:
			_radial.dismiss()
		get_viewport().set_input_as_handled()
		return true
	if jbp.is_action_released("command_radial") \
			and _rb_pend == "dismiss":
		_rb_pend = ""
		if _radial_mode == "orders":
			_close_radial()
			get_viewport().set_input_as_handled()
			return true
	if jbp.is_action_released("command_groups") \
			and _lb_pend == "dismiss":
		_lb_pend = ""
		if _radial_mode == "groups":
			_close_radial()
			get_viewport().set_input_as_handled()
			return true
	return false


## Issue one radial slice / hotkey order through the same
## RPCs as right-click (house direct-call pattern).
func _issue_slice(id: String, queued: bool) -> void:
	var ground: Vector3 = _radial_ctx.get("ground", Vector3.ZERO)
	for n in _selected:
		if not is_instance_valid(n):
			continue
		if n.is_in_group("rts_buildings"):
			if id.begins_with("train:"):
				var utype := id.substr(6)
				if multiplayer.is_server():
					n.rpc_queue_unit(utype)
				else:
					n.rpc_id(_server_id(), "rpc_queue_unit", utype)
			elif id == "rally":
				if multiplayer.is_server():
					n.rpc_set_rally(ground)
				else:
					n.rpc_id(_server_id(), "rpc_set_rally", ground)
			continue
		var utype := str(n.get("unit_type"))
		match id:
			"move":
				var offset := Vector3(randf_range(-1, 1), 0,
					randf_range(-1, 1))
				if queued:
					_send_unit(n, "rpc_queue_order",
						["move", ground + offset, NodePath("")])
				else:
					_send_unit(n, "rpc_order_move", [ground + offset])
			"attack_move":
				if queued:
					_send_unit(n, "rpc_queue_order",
						["attack_move", ground, NodePath("")])
				else:
					_send_unit(n, "rpc_order_attack_move", [ground])
			"hold":
				if queued:
					_send_unit(n, "rpc_queue_order",
						["hold", Vector3.ZERO, NodePath("")])
				else:
					_send_unit(n, "rpc_order_hold", [])
			"attack":
				var enemy = _radial_ctx.get("enemy")
				if enemy != null and is_instance_valid(enemy):
					if queued:
						_send_unit(n, "rpc_queue_order",
							["attack", Vector3.ZERO, enemy.get_path()])
					else:
						_send_unit(n, "rpc_order_attack",
							[enemy.get_path()])
			"convert":
				var enemy2 = _radial_ctx.get("enemy")
				if utype == "monk" and enemy2 != null \
						and is_instance_valid(enemy2) \
						and enemy2.is_in_group("rts_units"):
					if queued:
						_send_unit(n, "rpc_queue_order",
							["convert", Vector3.ZERO,
							enemy2.get_path()])
					else:
						_send_unit(n, "order_convert",
							[enemy2.get_path()])
			"gather":
				var node = _radial_ctx.get("node")
				if utype == "villager" and node != null \
						and is_instance_valid(node):
					if queued:
						_send_unit(n, "rpc_queue_order",
							["gather", Vector3.ZERO, node.get_path()])
					else:
						_send_unit(n, "rpc_order_gather",
							[node.get_path()])
			"heal":
				var fr = _radial_ctx.get("friendly")
				if utype == "medic" and fr != null \
						and is_instance_valid(fr):
					if queued:
						_send_unit(n, "rpc_queue_order",
							["heal", Vector3.ZERO, fr.get_path()])
					else:
						_send_unit(n, "rpc_order_heal",
							[fr.get_path()])
			"board":
				var fr2 = _radial_ctx.get("friendly")
				if fr2 != null and is_instance_valid(fr2):
					if queued:
						_send_unit(n, "rpc_queue_order",
							["board", Vector3.ZERO, fr2.get_path()])
					else:
						_send_unit(n, "rpc_order_board",
							[fr2.get_path()])
			"unload":
				_send_unit(n, "rpc_order_unload", [])
			"build":
				var con = _radial_ctx.get("construction")
				if utype in ["villager", "engineer"] and con != null \
						and is_instance_valid(con):
					if queued:
						_send_unit(n, "rpc_queue_order",
							["build", Vector3.ZERO, con.get_path()])
					else:
						_send_unit(n, "rpc_order_build",
							[con.get_path()])
			"repair":
				var bld = _radial_ctx.get("building")
				if utype in ["villager", "engineer"] and bld != null \
						and is_instance_valid(bld):
					if queued:
						_send_unit(n, "rpc_queue_order",
							["repair", Vector3.ZERO, bld.get_path()])
					else:
						_send_unit(n, "rpc_order_repair",
							[bld.get_path()])
			"trade":
				var mkt = _radial_ctx.get("market")
				if utype == "trade_cart" and mkt != null \
						and is_instance_valid(mkt):
					_send_unit(n, "rpc_order_trade", [mkt.get_path()])


func _send_unit(n: Node, method: String, args: Array) -> void:
	if multiplayer.is_server():
		n.callv(method, args)
		return
	match args.size():
		0:
			n.rpc_id(_server_id(), method)
		1:
			n.rpc_id(_server_id(), method, args[0])
		2:
			n.rpc_id(_server_id(), method, args[0], args[1])
		_:
			n.rpc_id(_server_id(), method, args[0], args[1], args[2])
