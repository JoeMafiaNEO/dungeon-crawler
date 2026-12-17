extends Node
## Issue #150 (#144 Phase 5A): the Steam Input adapter. The ONLY
## place game code touches Steam Input APIs (via the backend below).
## When — and only when — a valid Steam session offers the full
## gameplay action set, this adapter becomes THE pad source: Steam
## action state is translated into the existing Phase 0/1 InputMap
## verb layer as joypad events on a reserved device, so every
## downstream read site (event dispatch, held-state polls, analog
## vectors, the gameplay_focused gate) consumes Steam input exactly
## like native pad input, with no second read sites and no Steam
## branches in gameplay code. While inactive, native pad input is
## byte-for-byte untouched.
##
## Fail-closed: activation requires Steam initialized, input init
## success, a connected controller, the gameplay action-set handle,
## and EVERY required action handle nonzero. Any failure leaves
## native in sole control (today, with no HinterGald configuration
## published in Steamworks, handles do not resolve — a Steam player
## still gets the working native path, never a dead pad).
##
## Arbitration: on activation, every joypad binding in the verb
## vocabulary is swapped for a copy on SENTINEL_DEVICE (the
## adapter's own injected events); native joypad events then match
## nothing and cannot double-fire a verb. On deactivation the
## original binding objects are restored exactly.
##
## runFrame ownership: the adapter initializes Steam Input with
## explicitly_call_runframe = true and calls run_frame() itself at
## the top of every active physics tick (this autoload runs at
## physics priority -100, ahead of gameplay nodes), so Steam state
## is refreshed before the player's dispatch and polls consume it
## in the same tick. SteamManager's run_callbacks keeps serving
## everything else.
##
## Menu set (fix-all-12 item #3): the manifest also carries a
## "menu" action set holding the ui_* verbs. While a menu surface
## is open, the adapter activates that set instead of the gameplay
## set, so menu navigation (and quitting, which lives on menu
## buttons) has an in-game basis under Steam Input instead of
## riding Steam's default emulation. The context census is the
## game's own menu-open record: the shared "ui_menu_open" group
## (chart, door panels, the Warlord pause), the main-menu scene,
## and the local HUD's pause / inventory / deep-tree surfaces.
## Switching releases the outgoing set's held verbs first — no
## stuck input across a set change. The menu half is fail-SOFT,
## unlike the gameplay half: a published configuration that
## predates the menu set still activates gameplay-only (its menus
## ride emulation exactly as they did before this set existed),
## while a missing gameplay piece still fails the whole adapter
## closed to native. What remains Steamworks-side — registering
## the manifest and publishing an official configuration that
## includes the menu set — is Jesse's step (README 5B); until
## then, handles do not resolve and native serves, as before.
##
## Carried item B: deep_tree_open, voice_ptt, and voice_mute —
## the verbs fix-all-12 Phase 5 gave native pad bindings and
## PromptText tokens — join the gameplay set here, so a
## Steam-virtualized pad has an in-game basis for them too
## (before this, their prompt tokens failed closed to the
## native labels while Steam owned the pad). They are ordinary
## gameplay-set digitals, so they take the gameplay half's
## discipline, NOT the menu half's: their handles are REQUIRED
## at activation (fail-closed, like every other gameplay
## digital — the manifest and this adapter ship in the same
## build, so a manifest missing them pairs with an adapter
## that never asks). The INJECT shapes mirror the Phase 5
## native pad map: B for the tree, Share (MISC1) for push-to-
## talk, Guide for mute. Guide and Share are system-adjacent —
## on some platforms the OS or the Steam overlay may claim
## them first (the caveat Phase 5 recorded for the native
## map); the sentinel injection reproduces the native
## bindings' shapes regardless, and no existing verb moves.
##
## FCP Phase 1 (F7): command_view — the RTS view toggle —
## joins the gameplay set the same way: a required digital
## handle mirroring its native pad binding, the right-stick
## click it shares with ping (in game, the toggle claims the
## press wherever an RTS camera stands and the ping yields —
## see player.gd's ping branch).
##
## FCP Phase 4 (G6/G7): command_radial / command_groups —
## the top-down wheels' open verbs — join the same way.
## They exist as actions precisely because the shoulders
## needed distinct Steam shapes: natively LB and RB both
## feed cycle_ability (whose INJECT mirrors LB only), so a
## Steam pad could never tell the shoulders apart in the
## top-down view — the wheel verbs read these two actions
## instead, each with its own required handle and INJECT
## shape (RB / LB). cycle_ability keeps its shipped shape;
## outside the top-down view the shoulders cycle as ever.

const SET_NAME := "gameplay"
const MENU_SET_NAME := "menu"
const ANALOG_ACTIONS: Array[String] = ["move", "look"]
const DIGITAL_ACTIONS: Array[String] = [
	"jump", "attack", "alt_attack", "interact", "dash", "cycle_ability",
	"ability", "start_wave", "potion", "inventory", "pause", "ping",
	"command_view", "command_radial", "command_groups",
	"toggle_rod", "build_menu",
	"deep_tree_open", "voice_ptt", "voice_mute",
]
## Every action whose joypad bindings the arbitration swap covers
## (the full Phase 0/1 vocabulary; ability_1..7 and signature_ability
## carry no joypad bindings and are no-ops here). FCP Phase 2
## assessed giving them Steam digitals and deliberately did
## NOT: the Q6 reversal gives pad players the slots through the
## hold-Y ability wheel, which rides `ability` + the `look`
## analog — both already in this set with handles, vocabulary
## and INJECT shapes — so a Steam pad gets the wheel identically
## with no new verb. The eight slot actions have no native pad
## shape for INJECT to mirror (their bindings are keyboard
## digits), and as REQUIRED digital handles they would
## fail-close activation for any published config that omits
## them, buying zero function. They stay vocabulary-only: the
## swap leaves their keyboard bindings untouched, and no handle
## is ever requested for them.
const VOCABULARY: Array[String] = [
	"move_left", "move_right", "move_forward", "move_back",
	"look_left", "look_right", "look_up", "look_down",
	"jump", "attack", "alt_attack", "interact", "dash", "cycle_ability",
	"ability", "start_wave", "potion", "inventory", "pause", "ping",
	"command_view", "command_radial", "command_groups",
	"toggle_rod", "build_menu",
	"deep_tree_open", "voice_ptt", "voice_mute",
	"ability_1", "ability_2", "ability_3", "ability_4", "ability_5",
	"ability_6", "ability_7", "signature_ability",
]
## Reserved joypad device id for adapter-injected events. Physical
## pads report small indices; bindings copied onto this device can
## only ever be matched by the adapter.
const SENTINEL_DEVICE := 7
## Steam analog Y -> Godot axis Y conversion, applied to both stick
## vectors at injection. Both Steam's analog data and Godot's native
## joypad axes descend from the HID convention (push up = -1), so
## verbatim (1.0) is the principled default — but this has NOT been
## observed against live Steam hardware. The 5B checklist in
## steam_input/README.md makes the push-up observation a publish
## gate: if up reads inverted there, flip this one constant to -1.0.
const STEAM_ANALOG_Y_SIGN := 1.0
## Injection shapes for the digital actions, mirroring the Phase 1
## pad map (and the manifest's default-bindings table); the three
## carried-item-B verbs mirror the Phase 5 pad map instead (B /
## Share / Guide): "btn" = joypad button, "trig" = trigger axis
## treated as a button.
const INJECT := {
	"jump": ["btn", JOY_BUTTON_A],
	"attack": ["trig", JOY_AXIS_TRIGGER_RIGHT],
	"alt_attack": ["trig", JOY_AXIS_TRIGGER_LEFT],
	"interact": ["btn", JOY_BUTTON_X],
	"dash": ["btn", JOY_BUTTON_LEFT_STICK],
	"cycle_ability": ["btn", JOY_BUTTON_LEFT_SHOULDER],
	"ability": ["btn", JOY_BUTTON_Y],
	"start_wave": ["btn", JOY_BUTTON_DPAD_UP],
	"potion": ["btn", JOY_BUTTON_DPAD_DOWN],
	"inventory": ["btn", JOY_BUTTON_BACK],
	"pause": ["btn", JOY_BUTTON_START],
	"ping": ["btn", JOY_BUTTON_RIGHT_STICK],
	"command_view": ["btn", JOY_BUTTON_RIGHT_STICK],
	"command_radial": ["btn", JOY_BUTTON_RIGHT_SHOULDER],
	"command_groups": ["btn", JOY_BUTTON_LEFT_SHOULDER],
	"toggle_rod": ["btn", JOY_BUTTON_DPAD_LEFT],
	"build_menu": ["btn", JOY_BUTTON_DPAD_RIGHT],
	"deep_tree_open": ["btn", JOY_BUTTON_B],
	"voice_ptt": ["btn", JOY_BUTTON_MISC1],
	"voice_mute": ["btn", JOY_BUTTON_GUIDE],
}
## The menu set's digital actions (fix-all-12 item #3): the ui_*
## verbs the menus consume, named 1:1 after the InputMap actions.
## Deliberately NOT folded into VOCABULARY above — that constant
## is the Phase 0/1 gameplay vocabulary, pinned exactly by the
## suite — so the swap list carries the menu vocabulary as its
## own constant and _swap_bindings walks both.
const MENU_DIGITAL_ACTIONS: Array[String] = [
	"ui_accept", "ui_cancel", "ui_up", "ui_down",
	"ui_left", "ui_right", "ui_focus_next", "ui_focus_prev",
]
const MENU_VOCABULARY: Array[String] = [
	"ui_accept", "ui_cancel", "ui_up", "ui_down",
	"ui_left", "ui_right", "ui_focus_next", "ui_focus_prev",
]
## Injection shapes for the menu actions: a LIST of shapes per
## action, mirroring the native ui_* pad bindings one-for-one
## (the #152 table): "btn" = joypad button, "axis" = joypad
## motion at a fixed deflection. The directional verbs carry
## both their D-pad button and their left-stick axis, exactly as
## the native bindings do; one Steam action edge injects every
## shape, and the release edge returns the axes to zero.
const MENU_INJECT := {
	"ui_accept": [["btn", JOY_BUTTON_A]],
	"ui_cancel": [["btn", JOY_BUTTON_B]],
	"ui_up": [["btn", JOY_BUTTON_DPAD_UP], ["axis", JOY_AXIS_LEFT_Y, -1.0]],
	"ui_down": [["btn", JOY_BUTTON_DPAD_DOWN], ["axis", JOY_AXIS_LEFT_Y, 1.0]],
	"ui_left": [["btn", JOY_BUTTON_DPAD_LEFT], ["axis", JOY_AXIS_LEFT_X, -1.0]],
	"ui_right": [["btn", JOY_BUTTON_DPAD_RIGHT], ["axis", JOY_AXIS_LEFT_X, 1.0]],
	"ui_focus_next": [["btn", JOY_BUTTON_RIGHT_SHOULDER]],
	"ui_focus_prev": [["btn", JOY_BUTTON_LEFT_SHOULDER]],
}

## Issue #190 (section 5): the binding picture changed —
## activation, deactivation, or a fingerprint diff on the
## poll (an overlay rebind sends the game no event; the poll
## is how it is seen). Prompt surfaces connect and re-render.
signal bindings_changed

var backend: RefCounted
var active := false
var _last_fingerprint := ""
## Diagnostic record of injected digital edges ([action, pressed]),
## newest last, capped. The suite asserts exactly-once edges here;
## the Input action states prove the edges land.
var emitted: Array = []

var _controller := 0
var _set_handle := 0
var _input_inited := false
var _handles: Dictionary = {}
var _digital_state: Dictionary = {}
## Menu-set state (item #3): resolved alongside the gameplay
## handles at activation; menu_available is false when the
## published configuration predates the menu set (gameplay-only
## activation, menus on emulation). _active_set names the set
## Steam is currently told to serve: "gameplay" or "menu".
var menu_available := false
var _menu_set_handle := 0
var _menu_handles: Dictionary = {}
var _menu_digital_state: Dictionary = {}
var _active_set := "gameplay"
var _saved_bindings: Dictionary = {}
var _sentinel_bindings: Dictionary = {}
var _retry_t := 0.0
var _retry_interval := 0.5


## The real Steam backend: every Steam Input call in the game goes
## through this class (and only here). Each call guards on the Steam
## singleton existing; session_ready additionally requires
## SteamManager's initialized flag, the codebase pattern. Absent
## Steam = safe defaults, zero errors.
class SteamBackend:
	extends RefCounted

	func _steam() -> Object:
		return Engine.get_singleton("Steam")

	func session_ready() -> bool:
		if _steam() == null:
			return false
		var tree := Engine.get_main_loop() as SceneTree
		if tree == null:
			return false
		var sm := tree.root.get_node_or_null("SteamManager")
		return sm != null and bool(sm.get("initialized"))

	func set_manifest_path(path: String) -> bool:
		var s := _steam()
		return s != null and bool(s.setInputActionManifestFilePath(path))

	func input_init() -> bool:
		var s := _steam()
		return s != null and bool(s.inputInit(true))

	func input_shutdown() -> void:
		var s := _steam()
		if s != null:
			s.inputShutdown()

	func run_frame() -> void:
		var s := _steam()
		if s != null:
			s.runFrame()

	func connected_controllers() -> Array:
		var s := _steam()
		return s.getConnectedControllers() if s != null else []

	func action_set_handle(set_name: String) -> int:
		var s := _steam()
		return int(s.getActionSetHandle(set_name)) if s != null else 0

	func digital_handle(action_name: String) -> int:
		var s := _steam()
		return int(s.getDigitalActionHandle(action_name)) if s != null else 0

	func analog_handle(action_name: String) -> int:
		var s := _steam()
		return int(s.getAnalogActionHandle(action_name)) if s != null else 0

	func activate_action_set(controller: int, set_handle: int) -> void:
		var s := _steam()
		if s != null:
			s.activateActionSet(controller, set_handle)

	func digital_data(controller: int, handle: int) -> Dictionary:
		var s := _steam()
		if s == null:
			return {}
		var d = s.getDigitalActionData(controller, handle)
		return d if d is Dictionary else {}

	func analog_data(controller: int, handle: int) -> Dictionary:
		var s := _steam()
		if s == null:
			return {}
		var d = s.getAnalogActionData(controller, handle)
		return d if d is Dictionary else {}

	func digital_origins(controller: int, set_handle: int, handle: int) -> Array:
		var s := _steam()
		return s.getDigitalActionOrigins(controller, set_handle, handle) if s != null else []

	func analog_origins(controller: int, set_handle: int, handle: int) -> Array:
		var s := _steam()
		return s.getAnalogActionOrigins(controller, set_handle, handle) if s != null else []

	func glyph_for_origin(origin: int) -> String:
		var s := _steam()
		return str(s.getGlyphForActionOrigin(origin)) if s != null else ""

	func string_for_origin(origin: int) -> String:
		var s := _steam()
		return str(s.getStringForActionOrigin(origin)) if s != null else ""

	func show_binding_panel(controller: int) -> bool:
		var s := _steam()
		return s != null and bool(s.showBindingPanel(controller))


func _ready() -> void:
	process_physics_priority = -100
	if backend == null:
		backend = SteamBackend.new()


## Test seam: swap the backend (the suite drives a fake). An active
## session is wound down first so no state leaks across the swap.
func set_backend(b: RefCounted) -> void:
	if active:
		deactivate("backend swap")
	backend = b


func _process(delta: float) -> void:
	if active:
		# Issue #190 (section 5): while active, the existing
		# 0.5s cadence polls the binding fingerprint — an
		# overlay rebind reflects within one interval (~0.5s);
		# no API offers better, and none is pretended.
		_retry_t += delta
		if _retry_t >= 0.5:
			_retry_t = 0.0
			_poll_bindings()
		return
	_retry_t += delta
	if _retry_t >= _retry_interval:
		_retry_t = 0.0
		try_activate()


## The binding picture as one comparable string: the
## controller handle + the first origin of every vocabulary
## action, read through the backend's origins calls.
func _bindings_fingerprint() -> String:
	var parts: Array = [str(_controller)]
	for name in DIGITAL_ACTIONS:
		parts.append(str(binding_origin_for(name)))
	for name in ANALOG_ACTIONS:
		parts.append(str(binding_origin_for(name)))
	return ",".join(parts)


func _poll_bindings() -> void:
	var fp := _bindings_fingerprint()
	if fp != _last_fingerprint:
		_last_fingerprint = fp
		bindings_changed.emit()


func _physics_process(_delta: float) -> void:
	if active:
		tick()


## Attempt activation. Fails closed at every step; returns whether
## the adapter is active afterwards.
func try_activate() -> bool:
	if active:
		return true
	if backend == null or not backend.session_ready():
		return false
	if not _input_inited:
		# Dev override: point Steam at the loose manifest before init
		# (editor/dev runs, or the depot file beside the build).
		var mp := _dev_manifest_path()
		if mp != "":
			backend.set_manifest_path(mp)
		if not backend.input_init():
			return false
		_input_inited = true
	var ctrls: Array = backend.connected_controllers()
	if ctrls.is_empty():
		return false # input stays initialized; waiting on a pad
	var set_h: int = backend.action_set_handle(SET_NAME)
	if set_h == 0:
		return _fail_handles()
	var handles: Dictionary = {}
	for name in DIGITAL_ACTIONS:
		var h: int = backend.digital_handle(name)
		if h == 0:
			return _fail_handles()
		handles[name] = h
	for name in ANALOG_ACTIONS:
		var h: int = backend.analog_handle(name)
		if h == 0:
			return _fail_handles()
		handles[name] = h
	# The menu set resolves best-effort (item #3): a configuration
	# that predates it leaves menu_available false and the adapter
	# gameplay-only — never a reason to fail the activation closed.
	var menu_h: int = backend.action_set_handle(MENU_SET_NAME)
	var menu_handles: Dictionary = {}
	if menu_h != 0:
		var complete := true
		for name in MENU_DIGITAL_ACTIONS:
			var mh: int = backend.digital_handle(name)
			if mh == 0:
				complete = false
				break
			menu_handles[name] = mh
		if not complete:
			menu_h = 0
			menu_handles.clear()
	_controller = int(ctrls[0]) # FIRST connected controller only
	_set_handle = set_h
	_menu_set_handle = menu_h
	_menu_handles = menu_handles
	menu_available = menu_h != 0
	_handles = handles
	_swap_bindings()
	# Activate whichever set the current context calls for, so a
	# session that starts with a menu already up (the main menu)
	# serves menu verbs from the first tick.
	_active_set = "menu" if (menu_available and _menu_context()) else "gameplay"
	backend.activate_action_set(_controller,
		_menu_set_handle if _active_set == "menu" else _set_handle)
	active = true
	_retry_interval = 0.5
	_last_fingerprint = _bindings_fingerprint()
	bindings_changed.emit()
	print("[SteamInputAdapter] Steam Input active (controller %d) — pad source: Steam, menu set: %s"
		% [_controller, "live" if menu_available else "absent (emulation)"])
	return true


func _fail_handles() -> bool:
	# No (or partial) configuration published: shut input back down
	# and retry slowly. Native stays in sole control throughout.
	backend.input_shutdown()
	_input_inited = false
	_retry_interval = 10.0
	return false


## Wind the Steam session down: release every held action, zero the
## axes, restore the native bindings exactly. Input stays
## initialized so a reconnecting pad re-activates without churn.
func deactivate(reason: String) -> void:
	if not active:
		return
	for name in DIGITAL_ACTIONS:
		if bool(_digital_state.get(name, false)):
			_inject_digital(name, false)
	_digital_state.clear()
	for name in MENU_DIGITAL_ACTIONS:
		if bool(_menu_digital_state.get(name, false)):
			_inject_menu_digital(name, false)
	_menu_digital_state.clear()
	_inject_axis(JOY_AXIS_LEFT_X, 0.0)
	_inject_axis(JOY_AXIS_LEFT_Y, 0.0)
	_inject_axis(JOY_AXIS_RIGHT_X, 0.0)
	_inject_axis(JOY_AXIS_RIGHT_Y, 0.0)
	Input.flush_buffered_events()
	_restore_bindings()
	active = false
	_controller = 0
	_set_handle = 0
	_handles.clear()
	_menu_set_handle = 0
	_menu_handles.clear()
	menu_available = false
	_active_set = "gameplay"
	_last_fingerprint = ""
	bindings_changed.emit()
	print("[SteamInputAdapter] Steam Input inactive (%s) — pad source: native" % reason)


## One refresh-and-translate step (the ordering contract: run_frame
## first, then reads, then injected events flushed — all before any
## gameplay physics in the same tick via priority -100).
func tick() -> void:
	if not active:
		return
	backend.run_frame()
	if not backend.connected_controllers().has(_controller):
		deactivate("controller disconnected")
		return
	# Item #3: serve the set the current context calls for. Only
	# the active set is polled — Steam reports the inactive set's
	# actions as released anyway, and _switch_set reaps the held
	# edges itself, so nothing sticks across a switch.
	var want_menu := menu_available and _menu_context()
	if want_menu != (_active_set == "menu"):
		_switch_set(want_menu)
	if _active_set == "menu":
		for name in MENU_DIGITAL_ACTIONS:
			var md: Dictionary = backend.digital_data(_controller, int(_menu_handles[name]))
			var mst := bool(md.get("state", false))
			if mst != bool(_menu_digital_state.get(name, false)):
				_menu_digital_state[name] = mst
				_inject_menu_digital(name, mst)
		Input.flush_buffered_events()
		return
	for name in DIGITAL_ACTIONS:
		var d: Dictionary = backend.digital_data(_controller, int(_handles[name]))
		var st := bool(d.get("state", false))
		if st != bool(_digital_state.get(name, false)):
			_digital_state[name] = st
			_inject_digital(name, st)
	var mv: Dictionary = backend.analog_data(_controller, int(_handles["move"]))
	_inject_axis(JOY_AXIS_LEFT_X, float(mv.get("x", 0.0)))
	_inject_axis(JOY_AXIS_LEFT_Y, float(mv.get("y", 0.0)) * STEAM_ANALOG_Y_SIGN)
	var lk: Dictionary = backend.analog_data(_controller, int(_handles["look"]))
	_inject_axis(JOY_AXIS_RIGHT_X, float(lk.get("x", 0.0)))
	_inject_axis(JOY_AXIS_RIGHT_Y, float(lk.get("y", 0.0)) * STEAM_ANALOG_Y_SIGN)
	Input.flush_buffered_events()


## Whether a menu surface is open right now — the game's own
## menu-open record (item #3): the shared "ui_menu_open" group
## (train chart, door panels, the Warlord pause — each a member
## for exactly its open lifetime), the main-menu scene, and the
## local HUD's pause / inventory / deep-tree surfaces, read off
## the players' HUDs. Pure census, no game-side wiring.
func _menu_context() -> bool:
	var tree := get_tree()
	if tree == null:
		return false
	if not tree.get_nodes_in_group("ui_menu_open").is_empty():
		return true
	var cs := tree.current_scene
	if cs != null and cs.scene_file_path.get_file() == "main_menu.tscn":
		return true
	for p in tree.get_nodes_in_group("players"):
		var hud = p.get("hud")
		if hud == null:
			continue
		if bool(hud.get("is_paused")) or bool(hud.get("inventory_open")):
			return true
		var surface = hud.get("_tree_surface")
		if surface != null and bool(surface.get("visible")):
			return true
	return false


## Change the served action set: release everything the outgoing
## set holds (digital edges, and the stick axes when leaving
## gameplay — the menu verbs' own axis shapes are edge-driven and
## release through their state), then tell Steam the new set.
func _switch_set(to_menu: bool) -> void:
	if to_menu:
		for name in DIGITAL_ACTIONS:
			if bool(_digital_state.get(name, false)):
				_inject_digital(name, false)
		_digital_state.clear()
		_inject_axis(JOY_AXIS_LEFT_X, 0.0)
		_inject_axis(JOY_AXIS_LEFT_Y, 0.0)
		_inject_axis(JOY_AXIS_RIGHT_X, 0.0)
		_inject_axis(JOY_AXIS_RIGHT_Y, 0.0)
		_active_set = "menu"
		backend.activate_action_set(_controller, _menu_set_handle)
	else:
		for name in MENU_DIGITAL_ACTIONS:
			if bool(_menu_digital_state.get(name, false)):
				_inject_menu_digital(name, false)
		_menu_digital_state.clear()
		_active_set = "gameplay"
		backend.activate_action_set(_controller, _set_handle)


func _inject_digital(action_name: String, pressed: bool) -> void:
	var spec: Array = INJECT[action_name]
	if spec[0] == "btn":
		var ev := InputEventJoypadButton.new()
		ev.button_index = int(spec[1])
		ev.pressed = pressed
		ev.device = SENTINEL_DEVICE
		Input.parse_input_event(ev)
	else:
		var ev := InputEventJoypadMotion.new()
		ev.axis = int(spec[1])
		ev.axis_value = 1.0 if pressed else 0.0
		ev.device = SENTINEL_DEVICE
		Input.parse_input_event(ev)
	emitted.append([action_name, pressed])
	if emitted.size() > 128:
		emitted.pop_front()


## Menu-set counterpart of _inject_digital: one action edge
## injects EVERY shape in its MENU_INJECT list (the directional
## verbs carry a button and a stick axis, as natively bound); a
## release returns the buttons and zeroes the axes.
func _inject_menu_digital(action_name: String, pressed: bool) -> void:
	for spec in (MENU_INJECT[action_name] as Array):
		var shape: Array = spec
		if str(shape[0]) == "btn":
			var ev := InputEventJoypadButton.new()
			ev.button_index = int(shape[1])
			ev.pressed = pressed
			ev.device = SENTINEL_DEVICE
			Input.parse_input_event(ev)
		else:
			var ev := InputEventJoypadMotion.new()
			ev.axis = int(shape[1])
			ev.axis_value = float(shape[2]) if pressed else 0.0
			ev.device = SENTINEL_DEVICE
			Input.parse_input_event(ev)
	emitted.append([action_name, pressed])
	if emitted.size() > 128:
		emitted.pop_front()


func _inject_axis(axis: int, value: float) -> void:
	var ev := InputEventJoypadMotion.new()
	ev.axis = axis
	ev.axis_value = value
	ev.device = SENTINEL_DEVICE
	Input.parse_input_event(ev)


func _swap_bindings() -> void:
	_saved_bindings.clear()
	_sentinel_bindings.clear()
	# The gameplay vocabulary plus the menu vocabulary (item #3):
	# the ui_* joypad bindings swap too, or a virtualized pad's
	# native ui_* events would match nothing while the injected
	# sentinel events had no binding to land on.
	for action_name in VOCABULARY + MENU_VOCABULARY:
		var joy: Array = []
		for e in InputMap.action_get_events(action_name):
			if e is InputEventJoypadButton or e is InputEventJoypadMotion:
				joy.append(e)
		if joy.is_empty():
			continue
		_saved_bindings[action_name] = joy
		var sent: Array = []
		for e in joy:
			InputMap.action_erase_event(action_name, e)
			var d: InputEvent = e.duplicate()
			d.device = SENTINEL_DEVICE
			InputMap.action_add_event(action_name, d)
			sent.append(d)
		_sentinel_bindings[action_name] = sent


func _restore_bindings() -> void:
	for action_name in _sentinel_bindings.keys():
		for d in _sentinel_bindings[action_name]:
			InputMap.action_erase_event(action_name, d)
		for e in _saved_bindings[action_name]:
			InputMap.action_add_event(action_name, e)
	_sentinel_bindings.clear()
	_saved_bindings.clear()


func _dev_manifest_path() -> String:
	var candidates := [
		ProjectSettings.globalize_path("res://steam_input/hintergald_actions.vdf"),
		OS.get_executable_path().get_base_dir().path_join("steam_input/hintergald_actions.vdf"),
	]
	for c in candidates:
		if FileAccess.file_exists(c):
			return c
	return ""


# --- Glyph / binding interface (API only — Phase 3 owns prompts) ---

## The controller origin currently bound to an action (0 = none).
## Origins are a per-set record in Steam Input, so each action is
## read against its OWN set's handle (item #3): menu actions
## against the menu set, gameplay actions against the gameplay
## set — whichever set is active at the time.
func binding_origin_for(action_name: String) -> int:
	if not active:
		return 0
	var origins: Array
	if MENU_DIGITAL_ACTIONS.has(action_name):
		if not _menu_handles.has(action_name):
			return 0
		origins = backend.digital_origins(_controller, _menu_set_handle, int(_menu_handles[action_name]))
	elif DIGITAL_ACTIONS.has(action_name):
		if not _handles.has(action_name):
			return 0
		origins = backend.digital_origins(_controller, _set_handle, int(_handles[action_name]))
	elif ANALOG_ACTIONS.has(action_name):
		if not _handles.has(action_name):
			return 0
		origins = backend.analog_origins(_controller, _set_handle, int(_handles[action_name]))
	else:
		return 0
	return int(origins[0]) if not origins.is_empty() else 0


## Steam's glyph asset path for the action's current binding.
func glyph_path_for(action_name: String) -> String:
	var origin := binding_origin_for(action_name)
	return backend.glyph_for_origin(origin) if origin != 0 else ""


## Steam's short label for the action's current binding origin.
func origin_label_for(action_name: String) -> String:
	var origin := binding_origin_for(action_name)
	return backend.string_for_origin(origin) if origin != 0 else ""


## Open Steam's binding panel for the active controller.
func show_binding_panel() -> bool:
	return backend.show_binding_panel(_controller) if active else false
