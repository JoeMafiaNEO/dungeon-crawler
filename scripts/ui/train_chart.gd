extends Control
## Issue #244 T4 (spec §5): the GPS node chart. A 2D
## canvas over the derived train network — discovered
## nodes only, at their relative world positions — with
## course plotting (tap to append, tap again to remove,
## clear), the routed path drawn over the edges it will
## traverse, pass-throughs marked, and a ride-time
## estimate at TRAIN_SPEED. Confirm departs through
## NetworkManager's server validation (T3); while the
## train moves, the chart is view-only.
##
## Navigation is the F1 ruling: pan + zoom on the Deep
## Tree canvas precedent (cam_offset + zoom-at-cursor +
## drag pan), NOT a scroll surface. The chart opens
## centered on the train's node at the tightest zoom that
## keeps the plotted course (or home) in frame.
##
## Faces: "car" (the in-train terminal — the primary
## surface) and "station" (a station terminal, which also
## carries the summon). The draft is shared (Dungeon
## statics via NetworkManager.publish, last editor wins);
## this control is a consumer of T1's derivation + T3's
## state, never an authority.

const WorldGen := preload("res://scripts/world/world_gen.gd")
const TrainNetwork := preload("res://scripts/world/train_network.gd")

const ZOOM_MIN := 0.04
const ZOOM_MAX := 4.0
const NODE_HIT_PX := 16.0

var _face := "car"
var _station_key := ""
var _cam := Vector2.ZERO
var _zoom := 0.3
var _dragging := false
var _press_travel := 0.0
var _press_moved := false
var _poll := 0.0
var _sig := ""
var _fitted := false

var _status_lbl: Label
var _estimate_lbl: Label
var _confirm_btn: Button
var _summon_btn: Button
var _clear_btn: Button
var _refresh_btn: Button
var _close_btn: Button
## Issue #264: the GPS plotting loading bar — visible
## while the current set's threaded derivation is
## unpublished; the chart never derives synchronously.
var _plot_bar: ProgressBar
var _pending := false
## Issue #255: the last Refresh press's outcome, held
## in the status line until the next chart action.
var _refresh_note := ""
## Item A (Jesse's carried-items commission): the pad
## node cursor — the key of the node the canvas cursor
## highlights while the canvas holds focus. "" until the
## cursor first rests (see cursor_default).
var _cursor_key := ""


## Opens the chart over the current scene (or focuses the
## one already open). Called by the terminals.
static func open_chart(face: String, station_key: String) -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or tree.current_scene == null:
		return
	for n in tree.get_nodes_in_group("train_chart"):
		if is_instance_valid(n):
			# Fix-all-12 item #2: re-seed the chart's pad focus
			# story (grab_focus on the old FOCUS_NONE root could
			# never seed anything). Item A: the root is focusable
			# now — it is the chain's canvas member — but the
			# seed still targets Close, never the canvas.
			(n as Control).call("_apply_focus")
			return
	var layer := CanvasLayer.new()
	layer.layer = 60
	var chart: Control = (load(
		"res://scripts/ui/train_chart.gd") as GDScript).new()
	chart.add_to_group("train_chart")
	# Issue #260: the chart also holds the shared
	# ui_menu_open membership while open — the player's
	# re-capture guard consults that one group now
	# (#254's chart-specific check, generalized).
	chart.add_to_group("ui_menu_open")
	chart.set("chart_face", face)
	chart.set("chart_station", station_key)
	layer.add_child(chart)
	tree.current_scene.add_child(layer)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


## The face/station handed in by the opener (set before
## the node enters the tree).
var chart_face: String:
	set(v):
		_face = v
	get:
		return _face
var chart_station: String:
	set(v):
		_station_key = v
	get:
		return _station_key


## --- Pure chart logic (suite-driven) ---

## Tap semantics on the draft: appended when absent,
## removed when present (§5).
static func draft_toggle(draft: Array, key: String) -> Array:
	var out := draft.duplicate()
	if out.has(key):
		out.erase(key)
	else:
		out.append(key)
	return out


## The confirm payload: the train's node is the course
## head; the draft's destinations follow, with the origin
## and consecutive duplicates folded out (T3 validates
## the rest server-side).
static func confirm_course(at_key: String,
		draft: Array) -> Array:
	var out: Array = [at_key]
	for k in draft:
		if String(k) != String(out[out.size() - 1]):
			out.append(String(k))
	return out


## Default view (§5): centered on the train's position,
## at the tightest zoom that also keeps every must-see
## point in frame.
static func fit_view(center: Vector2, must_see: Array,
		viewport: Vector2) -> Dictionary:
	var hx := 60.0
	var hy := 60.0
	for p in must_see:
		var d := (p as Vector2) - center
		hx = maxf(hx, absf(d.x) + 60.0)
		hy = maxf(hy, absf(d.y) + 60.0)
	var zx := viewport.x * 0.46 / hx
	var zy := viewport.y * 0.42 / hy
	return {"center": center,
		"zoom": clampf(minf(zx, zy), ZOOM_MIN, ZOOM_MAX)}


## Ride-time text at TRAIN_SPEED: "2:13".
static func ride_time_text(length_m: float) -> String:
	var secs := int(round(length_m
		/ TrainNetwork.TRAIN_SPEED))
	return "%d:%02d" % [secs / 60, secs % 60]


## Item A: the pad cursor's spatial step — the Deep Tree
## choose_neighbor shape (its spec 6.2): among the nodes
## lying in the input direction's cone (dot > 0.35), the
## winner is the one whose direction best matches; ties
## break by distance, then by key (candidates are visited
## in sorted key order), so the walk is deterministic.
## Returns from_key when nothing lies in the cone.
static func cursor_neighbor(nodes: Dictionary,
		from_key: String, dir: Vector2) -> String:
	if not nodes.has(from_key) or dir.length() < 0.01:
		return from_key
	var origin: Vector2 = nodes[from_key]
	var best := from_key
	var best_score := 0.35
	var keys := nodes.keys()
	keys.sort()
	for k in keys:
		var key := String(k)
		if key == from_key:
			continue
		var delta: Vector2 = nodes[key] - origin
		if delta.length() < 1.0:
			continue
		var score := dir.normalized().dot(
			delta.normalized())
		if score > best_score + 0.0001 \
				or (is_equal_approx(score, best_score)
					and best != from_key
					and delta.length() < (nodes[best]
						as Vector2).distance_to(origin)):
			best = key
			best_score = score
	return best


## Item A: the cursor's resting node — the plottable node
## nearest the train's node (the origin itself is never
## plotted), ties broken by key. "" when no node is
## plottable.
static func cursor_default(nodes: Dictionary,
		at_key: String) -> String:
	var origin: Vector2 = nodes.get(at_key, Vector2.ZERO)
	var best := ""
	var best_d := INF
	var keys := nodes.keys()
	keys.sort()
	for k in keys:
		var key := String(k)
		if key == at_key:
			continue
		var d := (nodes[key] as Vector2).distance_to(
			origin)
		if d < best_d - 0.001:
			best_d = d
			best = key
	return best


func _ready() -> void:
	# Anchors AND offsets (the Deep Tree canvas's lesson):
	# anchors alone leave a code-built root control at
	# (0, 0) size.
	set_anchors_preset(PRESET_FULL_RECT)
	set_offsets_preset(PRESET_FULL_RECT)
	mouse_filter = MOUSE_FILTER_STOP
	# Item A: the canvas itself is a focusable member of
	# its own FocusChain — the pad/keyboard user walks the
	# chain onto the canvas and plots nodes from there (see
	# _gui_input). The seed still targets Close (the
	# non-destructive primary); the canvas is a destination
	# in the walk, never the opening focus.
	focus_mode = Control.FOCUS_ALL
	_build_chrome()
	_apply_focus()
	# Deferred so the full-rect layout has run before the
	# default view fits itself to the real size.
	call_deferred("_refresh", true)


func _build_chrome() -> void:
	var top := PanelContainer.new()
	top.set_anchors_preset(PRESET_TOP_WIDE)
	top.set_offsets_preset(PRESET_TOP_WIDE)
	top.add_theme_stylebox_override("panel",
		_bar_style())
	add_child(top)
	var trow := HBoxContainer.new()
	trow.add_theme_constant_override("separation", 12)
	top.add_child(trow)
	var title := Label.new()
	title.text = "GPS — TRAIN NETWORK"
	title.add_theme_color_override("font_color",
		Color(0.95, 0.85, 0.55))
	trow.add_child(title)
	_status_lbl = Label.new()
	_status_lbl.add_theme_color_override("font_color",
		Color(0.85, 0.88, 0.95))
	trow.add_child(_status_lbl)
	# Issue #264: the plotting bar, directly under the
	# title bar; hidden unless a derivation is pending.
	_plot_bar = ProgressBar.new()
	_plot_bar.name = "PlotBar"
	_plot_bar.anchor_left = 0.0
	_plot_bar.anchor_right = 1.0
	_plot_bar.anchor_top = 0.0
	_plot_bar.anchor_bottom = 0.0
	_plot_bar.offset_left = 12.0
	_plot_bar.offset_right = -12.0
	_plot_bar.offset_top = 40.0
	_plot_bar.offset_bottom = 54.0
	_plot_bar.visible = false
	add_child(_plot_bar)
	var bottom := PanelContainer.new()
	# Bottom-wide with EXPLICIT offsets: the offsets
	# preset parks the bar below the viewport's edge
	# (its minimum size grows off-screen).
	bottom.anchor_left = 0.0
	bottom.anchor_right = 1.0
	bottom.anchor_top = 1.0
	bottom.anchor_bottom = 1.0
	bottom.offset_left = 0.0
	bottom.offset_right = 0.0
	bottom.offset_top = -46.0
	bottom.offset_bottom = 0.0
	bottom.add_theme_stylebox_override("panel",
		_bar_style())
	add_child(bottom)
	var brow := HBoxContainer.new()
	brow.add_theme_constant_override("separation", 12)
	bottom.add_child(brow)
	_estimate_lbl = Label.new()
	_estimate_lbl.add_theme_color_override("font_color",
		Color(0.85, 0.88, 0.95))
	brow.add_child(_estimate_lbl)
	var spacer := Control.new()
	spacer.size_flags_horizontal = SIZE_EXPAND_FILL
	brow.add_child(spacer)
	_summon_btn = Button.new()
	_summon_btn.text = "Summon train here"
	_summon_btn.pressed.connect(_on_summon)
	brow.add_child(_summon_btn)
	_clear_btn = Button.new()
	_clear_btn.text = "Clear course"
	_clear_btn.pressed.connect(_on_clear)
	brow.add_child(_clear_btn)
	_confirm_btn = Button.new()
	_confirm_btn.text = "Confirm — depart"
	_confirm_btn.pressed.connect(_on_confirm)
	brow.add_child(_confirm_btn)
	_refresh_btn = Button.new()
	_refresh_btn.text = "Refresh"
	_refresh_btn.pressed.connect(_on_refresh)
	brow.add_child(_refresh_btn)
	_close_btn = Button.new()
	_close_btn.text = "Close"
	_close_btn.pressed.connect(_close)
	brow.add_child(_close_btn)


func _bar_style() -> StyleBoxFlat:
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.05, 0.06, 0.09, 0.92)
	sb.content_margin_left = 12
	sb.content_margin_right = 12
	sb.content_margin_top = 6
	sb.content_margin_bottom = 6
	return sb


func _close() -> void:
	remove_from_group("ui_menu_open")
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	var layer := get_parent() as CanvasLayer
	if layer != null:
		layer.queue_free()
	else:
		queue_free()


## Fix-all-12 item #2: the chart's pad focus story — chain the
## chrome buttons and seed focus to Close (the non-destructive
## primary, the overlay convention) whenever the surface appears
## or its focusable set changes. FocusChain.apply never steals a
## live in-surface focus, so re-applying on every refresh also
## covers the #156 disable-under-focus case (a refresh disabling
## the focused button re-seeds instead of stranding focus).
## Item A: the canvas root collects as the chain's first member
## (tree order); the seed still targets Close, and a live canvas
## focus — a user mid-plotting — is an in-surface focus, so a
## refresh after a plot never steals it back to the chrome row.
func _apply_focus() -> void:
	FocusChain.apply(self, _close_btn)


func _unhandled_input(event: InputEvent) -> void:
	# Fix-all-12 item #2: route the close through the `ui_cancel`
	# action (Esc key + joypad B) instead of a raw Esc keycode
	# read, so pad users can close the chart exactly as keyboard
	# users do. The action's bound events are pinned from the
	# InputMap in the suite (#196 doctrine); is_action_pressed
	# ignores echo presses by default. _unhandled_input (not the
	# key-only hook) so the joypad event reaches it too.
	if event.is_action_pressed("ui_cancel"):
		_close()
		get_viewport().set_input_as_handled()


## --- State ---

func _model() -> Dictionary:
	# Issue #254 (amendment): heal at the chart's own
	# consumption point. Jesse's session had the set
	# populated at world begin — tracks ran out from
	# home — yet empty by chart-open time, and the
	# chart showed home alone. Whenever a revealed
	# world entry finds the set empty, re-derive the
	# ring before modeling; train_init_discovery is
	# idempotent and pure, so this costs a guard test
	# in the normal case.
	if Dungeon.revealed and Dungeon.act2_context == "world" \
			and Dungeon.act2_train_cities.is_empty():
		Dungeon.train_init_discovery()
	var hb: Dictionary = Dungeon.home_building()
	var hc := Vector2((hb["origin"] as Vector3).x,
		(hb["origin"] as Vector3).z)
	var hs := Vector2((hb["doorstep"] as Vector3).x,
		(hb["doorstep"] as Vector3).z)
	return TrainNetwork.chart_model(WorldGen.WORLD_SEED,
		Dungeon.act2_train_cities, hc, hs,
		Dungeon.train_state,
		NetworkManager.train_local_elapsed_msec())


func _signature() -> String:
	var st: Dictionary = Dungeon.train_state
	return "%s|%s|%d|%d|%s" % [
		String(st.get("status", "idle")),
		String(st.get("at", "")),
		Dungeon.act2_train_cities.size(),
		Dungeon.train_draft.size(),
		",".join(Dungeon.train_draft)]


## Issue #264: is the current set's record published?
## While it is not, the chart shows the plotting bar
## instead of modeling — chart_model's moving-train
## leg and every route_path read the bundle, and the
## chart never derives it synchronously. The request
## is kicked here so publication is on its way.
func _net_ready() -> bool:
	var hb: Dictionary = Dungeon.home_building()
	if hb.is_empty():
		return true
	var hc := Vector2((hb["origin"] as Vector3).x,
		(hb["origin"] as Vector3).z)
	var hs := Vector2((hb["doorstep"] as Vector3).x,
		(hb["doorstep"] as Vector3).z)
	if TrainNetwork.bundle_ready(WorldGen.WORLD_SEED,
			Dungeon.act2_train_cities, hc, hs):
		return true
	TrainNetwork.request_bundle(WorldGen.WORLD_SEED,
		Dungeon.act2_train_cities, hc, hs)
	return false


func _process(delta: float) -> void:
	# Issue #264: the chart pumps the derivation layer
	# itself (it can be open where no WorldRoot _process
	# runs — the train car's interior scene).
	TrainNetwork.pump_bundle()
	if _pending:
		var pr := TrainNetwork.bundle_progress()
		_plot_bar.max_value = maxi(int(pr[1]), 1)
		_plot_bar.value = int(pr[0])
		if _net_ready():
			_pending = false
			_plot_bar.visible = false
			_refresh(not _fitted)
	_poll += delta
	if _poll >= 0.4:
		_poll = 0.0
		if _signature() != _sig:
			_refresh(false)
		# Issue #265: while the train is travelling,
		# the marker is re-drawn on the poll cadence —
		# _draw re-reads the live parametric position
		# from the model, so a bare redraw moves the
		# marker without a model rebuild or a chrome
		# pass. An idle chart keeps its no-churn
		# behavior: this fires only while moving, and
		# never over the plotting state.
		if _moving() and not _pending:
			queue_redraw()


func _refresh(refit: bool) -> void:
	_sig = _signature()
	# Issue #264: pending state — bar up, actions
	# inert, no model work (the model and the estimate
	# both read the unpublished bundle).
	if not _net_ready():
		_pending = true
		_plot_bar.visible = true
		_status_lbl.text = "Plotting network…"
		_estimate_lbl.text = ""
		_confirm_btn.disabled = true
		_summon_btn.visible = false
		_clear_btn.disabled = true
		_apply_focus()
		queue_redraw()
		return
	_pending = false
	_plot_bar.visible = false
	if refit or not _fitted:
		_fit_default()
		_fitted = size.x > 10.0
	_update_chrome()
	_apply_focus()
	queue_redraw()


func _fit_default() -> void:
	var m := _model()
	var nodes: Dictionary = m["nodes"]
	var train: Dictionary = m["train"]
	var center: Vector2 = nodes.get(
		String(train.get("at", "home")), Vector2.ZERO)
	var must: Array = []
	var draft: Array = Dungeon.train_draft
	if draft.is_empty():
		if nodes.has(TrainNetwork.HOME_KEY):
			must.append(nodes[TrainNetwork.HOME_KEY])
	else:
		for k in draft:
			if nodes.has(String(k)):
				must.append(nodes[String(k)])
	# Degenerate case (train at home, nothing plotted):
	# the §5 fit collapses to a single point — fall back
	# to framing the whole discovered network so the
	# chart never opens as a microscope on one node.
	var span := 0.0
	for p in must:
		span = maxf(span, (p as Vector2).distance_to(center))
	if span < 1.0 and nodes.size() > 1:
		must.clear()
		for k in nodes:
			must.append(nodes[k])
	var fit := fit_view(center, must, size)
	_cam = fit["center"]
	_zoom = float(fit["zoom"])


func _moving() -> bool:
	return String(Dungeon.train_state.get("status",
		"idle")) == "moving"


## Issue #244 T6: a course is underway while the train
## moves AND while it stands at an intermediate stop —
## confirms and summons refuse in both (the server's
## idle checks say the same); the draft may still be
## edited at the stop for the NEXT course.
func _underway() -> bool:
	var s := String(Dungeon.train_state.get("status",
		"idle"))
	return s == "moving" or s == "stopped"


func _update_chrome() -> void:
	var st: Dictionary = Dungeon.train_state
	var moving := _moving()
	if moving:
		var path: Array = st.get("path", [])
		_status_lbl.text = "En route %s → %s — view only" % [
			String(path[0]) if not path.is_empty() else "?",
			String(path[path.size() - 1])
			if not path.is_empty() else "?"]
	elif String(st.get("status", "idle")) == "stopped":
		var course: Array = st.get("course", [])
		_status_lbl.text = "Stopped at %s — course to %s underway" % [
			String(st.get("at", "home")),
			String(course[course.size() - 1])
			if not course.is_empty() else "?"]
	else:
		_status_lbl.text = "At %s — %s" % [
			String(st.get("at", "home")),
			"plot a course" if _face == "car"
			else "plot a course, or summon"]
	if _refresh_note != "":
		_status_lbl.text = _refresh_note
	var draft: Array = Dungeon.train_draft
	var stopped := String(st.get("status", "idle")) \
		== "stopped"
	_confirm_btn.disabled = moving or (not stopped \
		and draft.is_empty())
	_confirm_btn.text = "Depart — next leg" if stopped \
		else "Confirm — depart"
	_clear_btn.disabled = moving or draft.is_empty()
	var can_summon := _face == "station" and not _underway() \
		and String(st.get("at", "")) != _station_key \
		and (_station_key == TrainNetwork.HOME_KEY
			or Dungeon.act2_train_cities.has(_station_key))
	_summon_btn.visible = can_summon
	# Estimate over the plotted draft.
	if draft.is_empty():
		_estimate_lbl.text = "Tap a node to plot a course" \
			if not moving else "Riding the plotted course"
		# Item A: while the canvas holds focus, the line
		# names the cursor verbs instead (family-following,
		# the CM5 mode-hint shape).
		if has_focus() and not moving:
			_estimate_lbl.text = ("D-Pad / stick: move marker"
				+ " · A: plot node") if InputSource.is_pad() \
				else ("Arrows: move marker"
					+ " · Enter: plot node")
	else:
		var hb: Dictionary = Dungeon.home_building()
		var hc := Vector2((hb["origin"] as Vector3).x,
			(hb["origin"] as Vector3).z)
		var hs := Vector2((hb["doorstep"] as Vector3).x,
			(hb["doorstep"] as Vector3).z)
		var course := confirm_course(
			String(st.get("at", "home")), draft)
		var rp := TrainNetwork.route_path(
			WorldGen.WORLD_SEED, Dungeon.act2_train_cities,
			hc, hs, course)
		if float(rp["length"]) > 0.0:
			_estimate_lbl.text = \
				"Course: %s · %d m · ≈ %s at %d m/s" % [
				" → ".join(course),
				int(round(float(rp["length"]))),
				ride_time_text(float(rp["length"])),
				int(TrainNetwork.TRAIN_SPEED)]
		else:
			_estimate_lbl.text = "Course not routable"


## --- Actions ---

func _on_clear() -> void:
	if _moving() or _pending:
		return
	_refresh_note = ""
	NetworkManager.train_publish_draft([])
	_refresh(false)


func _on_confirm() -> void:
	if _moving() or _pending:
		return
	_refresh_note = ""
	# Issue #244 T6: while stopped mid-course, Confirm
	# is the dwell ruling's departure — a rider confirms
	# and the next leg departs (no re-plot; the server
	# gates on the sender being aboard).
	if String(Dungeon.train_state.get("status", "idle")) \
			== "stopped":
		NetworkManager.train_continue()
		_refresh(false)
		return
	var course := confirm_course(
		String(Dungeon.train_state.get("at", "home")),
		Dungeon.train_draft)
	if course.size() >= 2:
		NetworkManager.train_confirm(course)
	_refresh(false)


func _on_summon() -> void:
	if _moving() or _pending or _face != "station":
		return
	_refresh_note = ""
	NetworkManager.train_summon(_station_key)
	_refresh(false)


## Issue #255: Refresh — a repair action, not a course
## edit, so it stays available while the chart is open,
## moving or not (the rescan restores only what the
## discovery rules already granted). The rescan is
## server-owned: locally it returns the added keys; a
## client's press is a request the server answers
## through the discovery sync, and this chart's model
## grows when the sync lands.
func _on_refresh() -> void:
	var added: Array = NetworkManager.train_refresh()
	if not added.is_empty():
		_refresh_note = "Network refreshed — %d new %s mapped" % [
			added.size(),
			"city" if added.size() == 1 else "cities"]
	elif multiplayer.is_server():
		_refresh_note = "Network up to date"
	else:
		_refresh_note = "Network refresh requested"
	_refresh(false)


## --- Canvas ---

func _to_screen(p: Vector2) -> Vector2:
	return (p - _cam) * _zoom + size * 0.5


func _to_chart(p: Vector2) -> Vector2:
	return (p - size * 0.5) / _zoom + _cam


func _zoom_at(screen: Vector2, factor: float) -> void:
	var before := _to_chart(screen)
	_zoom = clampf(_zoom * factor, ZOOM_MIN, ZOOM_MAX)
	_cam += before - _to_chart(screen)
	queue_redraw()


func _notification(what: int) -> void:
	if what == NOTIFICATION_FOCUS_ENTER:
		_ensure_cursor()
		queue_redraw()
		_refresh_estimate_hint()
	elif what == NOTIFICATION_FOCUS_EXIT:
		queue_redraw()
		_refresh_estimate_hint()


## The estimate line's focus-dependent half ONLY (item A):
## while the canvas holds focus and no course is plotted,
## the line names the cursor verbs; on focus exit it
## reverts to the tap line. Deliberately label-only — a
## focus notification must never rewrite button state
## (that is _update_chrome's job, on refresh cadence).
func _refresh_estimate_hint() -> void:
	if not is_instance_valid(_estimate_lbl):
		return
	if _moving() or not Dungeon.train_draft.is_empty():
		return
	if has_focus():
		_estimate_lbl.text = ("D-Pad / stick: move marker"
			+ " · A: plot node") if InputSource.is_pad() \
			else ("Arrows: move marker"
				+ " · Enter: plot node")
	else:
		_estimate_lbl.text = "Tap a node to plot a course"


func _gui_input(event: InputEvent) -> void:
	# Item A: while the canvas itself holds focus (it is a
	# member of its own FocusChain), the directional verbs
	# walk the node cursor and ui_accept plots the
	# highlighted node. These events are delivered to the
	# focused control's _gui_input FIRST and accept_event()
	# keeps them from the viewport's focus-navigation
	# fallback, so the cursor and the chrome row can never
	# double-fire — the two failure shapes the Phase 2
	# record named for a poll (inert: the GUI path consumes
	# the verbs before any poll) and for an _input handler
	# (double-fire: it runs before the GUI path). What is
	# NOT accepted here matters just as much: ui_focus_next
	# / ui_focus_prev still traverse the chain out of the
	# canvas to the chrome row, and ui_cancel still reaches
	# _unhandled_input and closes.
	if has_focus() and (event is InputEventKey
			or event is InputEventJoypadButton
			or event is InputEventJoypadMotion):
		if event.is_action_pressed("ui_accept"):
			_cursor_toggle()
			accept_event()
			return
		var dir := Vector2.ZERO
		if event.is_action_pressed("ui_right"):
			dir = Vector2.RIGHT
		elif event.is_action_pressed("ui_left"):
			dir = Vector2.LEFT
		elif event.is_action_pressed("ui_down"):
			dir = Vector2.DOWN
		elif event.is_action_pressed("ui_up"):
			dir = Vector2.UP
		if dir != Vector2.ZERO:
			_cursor_step(dir)
			accept_event()
			return
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP \
				and mb.pressed:
			_zoom_at(mb.position, 1.12)
			accept_event()
		elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN \
				and mb.pressed:
			_zoom_at(mb.position, 1.0 / 1.12)
			accept_event()
		elif mb.button_index == MOUSE_BUTTON_LEFT:
			if mb.pressed:
				_dragging = true
				_press_moved = false
				_press_travel = 0.0
			elif _dragging:
				_dragging = false
				if not _press_moved:
					_tap(mb.position)
			accept_event()
	elif event is InputEventMouseMotion and _dragging:
		var mm := event as InputEventMouseMotion
		if mm.relative.length() > 0.0:
			_press_travel += mm.relative.length()
			if _press_travel > 6.0:
				_press_moved = true
			_cam -= mm.relative / _zoom
			queue_redraw()


func _tap(screen: Vector2) -> void:
	if _moving():
		return
	var m := _model()
	var nodes: Dictionary = m["nodes"]
	var cp := _to_chart(screen)
	var best := ""
	var best_d := NODE_HIT_PX / _zoom
	for k in nodes:
		var d := cp.distance_to(nodes[k])
		if d < best_d:
			best_d = d
			best = String(k)
	_plot_toggle(best)


## The one plotting core, shared by the mouse tap and the
## pad cursor (item A): toggles a node in the draft. The
## origin is implicit, never plotted.
func _plot_toggle(key: String) -> void:
	if key == "" or key == String(
			Dungeon.train_state.get("at", "")):
		return
	NetworkManager.train_publish_draft(
		draft_toggle(Dungeon.train_draft, key))
	_refresh(false)


## --- Item A: the pad node cursor ---

## Rest the cursor on a valid node: the current key while
## it still names a node, else the default (nearest
## plottable node to the train's node).
func _ensure_cursor() -> void:
	var nodes: Dictionary = _model()["nodes"]
	if _cursor_key == "" or not nodes.has(_cursor_key):
		_cursor_key = cursor_default(nodes, String(
			Dungeon.train_state.get("at", "home")))


func _cursor_step(dir: Vector2) -> void:
	_ensure_cursor()
	if _cursor_key == "":
		return
	var nodes: Dictionary = _model()["nodes"]
	var next := cursor_neighbor(nodes, _cursor_key, dir)
	if next != _cursor_key:
		_cursor_key = next
		queue_redraw()


## Plot/unplot the highlighted node — the same effect as
## a mouse tap on it, through the shared core. Inert
## while the train moves (view-only, the tap's rule; the
## tap plots during the plotting state, so the cursor
## does too — parity, not a stricter pad gate).
func _cursor_toggle() -> void:
	if _moving():
		return
	_ensure_cursor()
	if _cursor_key == "":
		return
	_plot_toggle(_cursor_key)


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size),
		Color(0.03, 0.04, 0.07))
	# Issue #264: while the derivation is pending the
	# chart draws its chrome and the plotting bar only.
	if _pending:
		return
	var m := _model()
	var nodes: Dictionary = m["nodes"]
	var font := get_theme_default_font()
	# Routed path first (under the edges' emphasis):
	# the expanded route over the draft, pass-throughs
	# hollow, stops numbered.
	var draft: Array = Dungeon.train_draft
	var pass_through: Dictionary = {}
	var path_pts: Array = []
	if not draft.is_empty() or _underway():
		var st: Dictionary = Dungeon.train_state
		var stops: Array = st.get("course", []) \
			if _underway() else draft
		var course: Array = st.get("path", []) if _moving() \
			else (st.get("course", []) if _underway()
				else confirm_course(
					String(st.get("at", "home")), draft))
		var hb: Dictionary = Dungeon.home_building()
		var hc := Vector2((hb["origin"] as Vector3).x,
			(hb["origin"] as Vector3).z)
		var hs := Vector2((hb["doorstep"] as Vector3).x,
			(hb["doorstep"] as Vector3).z)
		var rp := TrainNetwork.route_path(
			WorldGen.WORLD_SEED, Dungeon.act2_train_cities,
			hc, hs, course)
		for k in rp["nodes"]:
			path_pts.append(nodes.get(String(k),
				Vector2.ZERO))
			if not stops.has(String(k)) and String(k) \
					!= String(st.get("at", "")):
				pass_through[String(k)] = true
	# Edges.
	for e in m["edges"]:
		var ea: Array = e
		draw_line(_to_screen(nodes[ea[0]]),
			_to_screen(nodes[ea[1]]),
			Color(0.35, 0.42, 0.55), 1.5)
	# Path polyline.
	for i in path_pts.size() - 1:
		draw_line(_to_screen(path_pts[i]),
			_to_screen(path_pts[i + 1]),
			Color(0.95, 0.78, 0.30), 3.0)
	# Nodes.
	var at_key := String(Dungeon.train_state.get("at",
		"home"))
	for k in nodes:
		var sp := _to_screen(nodes[k])
		if sp.x < -60 or sp.y < -60 or sp.x > size.x + 60 \
				or sp.y > size.y + 60:
			continue
		var key := String(k)
		var is_home := key == TrainNetwork.HOME_KEY
		var plotted := draft.has(key)
		var r := 9.0 if not pass_through.has(key) else 5.0
		var fill := Color(0.55, 0.65, 0.85)
		if is_home:
			fill = Color(0.95, 0.78, 0.30)
		if plotted:
			fill = Color(0.98, 0.85, 0.35)
		if pass_through.has(key):
			draw_arc(sp, r, 0, TAU, 24,
				Color(0.75, 0.80, 0.90), 1.5)
		else:
			draw_circle(sp, r, fill)
			draw_arc(sp, r, 0, TAU, 32,
				Color(0.08, 0.09, 0.12), 2.0)
		if key == at_key and not _moving():
			draw_arc(sp, r + 5.0, 0, TAU, 32,
				Color(0.4, 0.95, 0.55), 2.0)
		var label := "HOME" if is_home else key
		if plotted:
			label += " (%d)" % (draft.find(key) + 1)
		draw_string(font, sp + Vector2(-34, r + 16),
			label, HORIZONTAL_ALIGNMENT_LEFT, 140, 13,
			Color(0.88, 0.90, 0.96))
	# Item A: the pad cursor ring — drawn only while the
	# canvas holds focus, in a hue no other chart element
	# uses (gold = home/plotted, green = the train's node),
	# so it can never be misread as a plot state.
	if has_focus() and _cursor_key != "" \
			and nodes.has(_cursor_key):
		var csp := _to_screen(nodes[_cursor_key])
		draw_arc(csp, 15.0, 0, TAU, 40,
			Color(0.55, 0.95, 1.0), 2.5)
		draw_arc(csp, 19.0, 0, TAU, 40,
			Color(0.55, 0.95, 1.0, 0.45), 1.5)
	# Train marker.
	var train: Dictionary = m["train"]
	var tp := Vector2.ZERO
	var have_train := false
	if String(train["mode"]) == "at":
		if nodes.has(String(train["at"])):
			tp = _to_screen(nodes[String(train["at"])])
			have_train = true
	elif nodes.has(String(train["a"])) \
			and nodes.has(String(train["b"])):
		tp = _to_screen((nodes[String(train["a"])] as Vector2).lerp(
			nodes[String(train["b"])], float(train["t"])))
		have_train = true
	if have_train:
		var pts := PackedVector2Array([
			tp + Vector2(0, -13), tp + Vector2(9, 4),
			tp + Vector2(-9, 4)])
		draw_colored_polygon(pts, Color(0.95, 0.35, 0.30))
		# At a node the label drops below the node's own
		# label; on a leg it rides just under the marker.
		var ly := 42.0 if String(train["mode"]) == "at" \
			else 24.0
		draw_string(font, tp + Vector2(-16, ly), "TRAIN",
			HORIZONTAL_ALIGNMENT_LEFT, 60, 12,
			Color(0.98, 0.75, 0.70))
