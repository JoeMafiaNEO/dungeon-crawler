extends CanvasLayer
## RTS HUD: resource bar, age display, build menu, selection info.
## Only visible in the Warlord's Domain level.

class_name RTSHUD

var _manager: RTSManager = null
var _faction_id := 0
var _res_label: Label = null
var _age_label: Label = null
var _pop_label: Label
## Issue #10: Warlord Seasons countdown line.
var _season_label: Label = null
var _season_manager: Node = null
var _age_up_btn: Button = null
var _hint_label: Label = null
var _toast_label: Label = null
var _toast_timer := 0.0
var _guide_panel: PanelContainer = null
var _guide_timer := 0.0
## Issue #190 (section 3): the guide card's lines are
## TEMPLATES (action tokens); they resolve at display time
## and re-render on binding/source changes. The view toggle
## rode a literal TAB until FCP Phase 1 (F7) gave it the
## command_view action; its lines tokenize like the rest.
var _guide_rows: Array = []
var _guide_dismiss: Label = null
var _in_command_view := false
## Issue #302: standalone has no FPS view to toggle to —
## the guide card's Tab line says "Center on your town hall".
var _standalone := false

const GUIDE_LINES := [
	"[{command_view}]  Toggle top-down command view",
	"[{build_menu}]  Build menu (in command view)",
	"[{attack_phrase}]  Select units · {attack} building to train · {attack} resource to gather",
	"[{alt_attack}]  Order selected units (move / attack / gather)",
	"[Drag]  Select multiple units",
]

## Issue #302: standalone guide card — current RTS controls
## (dungeon card keeps GUIDE_LINES unchanged).
const STANDALONE_GUIDE_LINES := [
	"[{command_view}]  Center on your town hall",
	"[F / Middle-click]  Radial orders menu",
	"[Shift + order]  Queue orders (max 10)",
	"[T] Attack · [M] Move · [A] Attack-move · [H] Hold",
	"[G] Gather · [R] Repair · [C] Convert · [Y] Rally",
	"[Ctrl+1-9]  Assign control group · [1-9]  Recall group",
	"[{build_menu}]  Build menu (in command view)",
	"[{attack_phrase}]  Select units · {attack} building to train · {attack} resource to gather",
	"[{alt_attack}]  Order selected units (move / attack / gather)",
	"[Drag]  Select multiple units",
]
# Build menu (B key): pick a building to place.
var _build_panel: PanelContainer = null
var _build_buttons: Dictionary = {}
# Training panel: queue units from a selected production building.
var _train_panel: PanelContainer = null
var _train_title: Label = null
var _train_buttons: Dictionary = {}
var _train_building: Node3D = null
## FCP Phase 4 (G8): the train panel's gear button, kept as
## the focus chain's fallback primary (a tech-only panel has
## no train buttons).
var _train_gear_btn: Button = null
# Issue #303: scroll caps (px) for the two queue
# screens. 720p is the verified resolution: the queue
# popup cap leaves room for its panel frame, the train
# grid cap leaves room for title + gear + bottom pin.
var _train_scroll: ScrollContainer = null
const TRAIN_GRID_MAX_H := 260.0
const QUEUE_POPUP_MAX_H := 480.0


## Issue #303: cap the train grid's visible height at
## TRAIN_GRID_MAX_H; short lists show at natural height.
## Plain method so pins drive it without a frame wait.
## Rows are queue_free'd (deferred), so the height
## counts only children not queued for deletion —
## otherwise a rebuilt short list still measures tall.
func _cap_train_grid() -> void:
	if _train_scroll == null:
		return
	var grid := _train_panel.get_node("VBoxContainer/TrainScroll/TrainGrid")
	_train_scroll.custom_minimum_size = Vector2(0, minf(_live_content_height(grid), TRAIN_GRID_MAX_H))


## Live-children content height of a container
## (skips rows queue_free'd but not yet deleted).
func _live_content_height(box: Control) -> float:
	var total := 0.0
	var live := 0
	for c in box.get_children():
		if c is Control and not (c as Node).is_queued_for_deletion():
			total += (c as Control).get_combined_minimum_size().y
			live += 1
	if live > 1 and box is BoxContainer:
		total += float(live - 1) * float((box as BoxContainer).get_theme_constant("separation"))
	if live > 1 and box is GridContainer:
		var cols := maxi(1, (box as GridContainer).columns)
		var rows_n := int(ceil(float(live) / float(cols)))
		total += float(rows_n - 1) * float((box as GridContainer).get_theme_constant("v_separation"))
	return total
# Issue #297 (F5): tech buttons in the unique building's panel.
var _tech_buttons: Dictionary = {}
# Issue #296 (RTS F3): the selected building group behind
# the train panel (size 1 = the classic single menu).
var _train_group: Array = []
# Issue #305 F2: the farm panel — the farm behind it and
# its posted-count label. A farm has no production types,
# so show_train_menu would hide the panel (spec §1.5a);
# the farm gets this panel instead of the train panel.
var _farm_panel: PanelContainer = null
var _farm_building: Node3D = null
var _farm_count_label: Label = null
var _farm_plus_btn: Button = null


func _ready() -> void:
	layer = 10
	visible = false
	_build_ui()
	# Issue #190 (sections 3+5): prompt text here re-renders
	# when the binding picture or the input source changes.
	InputSource.changed.connect(_on_prompt_bindings_changed)
	SteamInputAdapter.bindings_changed.connect(_on_prompt_bindings_changed)


func _on_prompt_bindings_changed(_source: int = 0) -> void:
	set_command_view(_in_command_view)
	if _guide_panel != null and _guide_panel.visible:
		_render_guide()


func _build_ui() -> void:
	# Top bar: resources.
	var top := HBoxContainer.new()
	top.set_anchors_preset(Control.PRESET_TOP_WIDE)
	top.add_theme_constant_override("separation", 20)
	top.alignment = BoxContainer.ALIGNMENT_CENTER
	add_child(top)

	_res_label = Label.new()
	_res_label.add_theme_font_size_override("font_size", 18)
	top.add_child(_res_label)

	_age_label = Label.new()
	_age_label.add_theme_font_size_override("font_size", 18)
	top.add_child(_age_label)

	_pop_label = Label.new()
	_pop_label.add_theme_font_size_override("font_size", 18)
	top.add_child(_pop_label)

	_age_up_btn = Button.new()
	_age_up_btn.text = "Age Up"
	_age_up_btn.add_theme_font_size_override("font_size", 16)
	_age_up_btn.pressed.connect(_on_age_up_pressed)
	top.add_child(_age_up_btn)

	# Issue #10: Warlord Seasons countdown (top-right, under resources).
	_season_label = Label.new()
	_season_label.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_season_label.offset_left = -320.0
	_season_label.offset_top = 8.0
	_season_label.offset_right = -16.0
	_season_label.offset_bottom = 32.0
	_season_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_season_label.add_theme_font_size_override("font_size", 16)
	_season_label.add_theme_color_override("font_color", Color(1.0, 0.85, 0.4))
	_season_label.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.9))
	_season_label.add_theme_constant_override("outline_size", 4)
	_season_label.visible = false
	add_child(_season_label)

	# Bottom hint (contextual: changes with command view).
	_hint_label = Label.new()
	_hint_label.set_anchors_preset(Control.PRESET_BOTTOM_WIDE)
	_hint_label.offset_top = -36.0
	_hint_label.offset_bottom = -8.0
	_hint_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_hint_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_hint_label.add_theme_font_size_override("font_size", 14)
	_hint_label.text = PromptText.resolve("{command_view} — Command View")
	add_child(_hint_label)
	# Small transient toast (e.g. "select villagers before building").
	_toast_label = Label.new()
	_toast_label.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_toast_label.offset_top = 64.0
	_toast_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_toast_label.add_theme_font_size_override("font_size", 16)
	_toast_label.add_theme_color_override("font_color", Color(1.0, 0.9, 0.6))
	_toast_label.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.9))
	_toast_label.add_theme_constant_override("shadow_offset_x", 2)
	_toast_label.add_theme_constant_override("shadow_offset_y", 2)
	_toast_label.visible = false
	add_child(_toast_label)
	_build_panels()
	_build_guide()


func _build_panels() -> void:
	# Build menu: hidden until B is pressed in command view.
	_build_panel = PanelContainer.new()
	_build_panel.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_build_panel.position = Vector2(-260, -220)
	_build_panel.custom_minimum_size = Vector2(520, 0)
	_build_panel.visible = false
	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 4)
	_build_panel.add_child(vb)
	var title := Label.new()
	title.text = "Build (click to place, right-click to cancel)"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vb.add_child(title)
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override("h_separation", 8)
	grid.add_theme_constant_override("v_separation", 4)
	vb.add_child(grid)
	# Issue #297: the four unique buildings ride the menu too;
	# _refresh_build_buttons shows only the faction civ's own.
	# Issue #305 F1: the four farms ride the menu too;
	# _refresh_build_buttons shows only the faction civ's own.
	for btype in ["town_hall", "house", "barracks", "archery_range", "market", "siege_workshop", "monastery", "dock", "tower", "bastion", "hideout", "spire", "guild_hall", "legion_fields", "bloodroot_hollow", "aether_orchard", "granary_engine"]:
		var btn := Button.new()
		btn.text = _building_button_text(btype)
		btn.pressed.connect(_on_build_button.bind(btype))
		grid.add_child(btn)
		_build_buttons[btype] = btn
	add_child(_build_panel)

	# Training panel: shown when a production building is selected.
	_train_panel = PanelContainer.new()
	_train_panel.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_train_panel.position = Vector2(-260, -220)
	_train_panel.custom_minimum_size = Vector2(520, 0)
	_train_panel.visible = false
	var tvb := VBoxContainer.new()
	tvb.name = "VBoxContainer"
	tvb.add_theme_constant_override("separation", 4)
	_train_panel.add_child(tvb)
	_train_title = Label.new()
	_train_title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	tvb.add_child(_train_title)
	# Issue #303 (Jesse's ruling): the production popup
	# scrolls — a group union over 17 troop types is 9
	# grid rows. The scroll caps the grid; the gear
	# button below it stays outside the scroll and
	# reachable. No other UI surface scrolls.
	_train_scroll = ScrollContainer.new()
	_train_scroll.name = "TrainScroll"
	_train_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_train_scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_AUTO
	tvb.add_child(_train_scroll)
	var tgrid := GridContainer.new()
	tgrid.columns = 2
	tgrid.add_theme_constant_override("h_separation", 8)
	tgrid.add_theme_constant_override("v_separation", 4)
	_train_scroll.add_child(tgrid)
	tgrid.name = "TrainGrid"
	# Issue #299 (RTS F4): gear opens the queue popup.
	var gear := Button.new()
	gear.text = "⚙ Queue"
	gear.pressed.connect(_toggle_queue_popup)
	tvb.add_child(gear)
	_train_gear_btn = gear
	call_deferred("_cap_train_grid")
	add_child(_train_panel)
	_build_queue_popup()
	_build_farm_panel()


func _building_button_text(btype: String) -> String:
	# Issue #297: discounted cost surface (Architect).
	var cost: Dictionary = RTSManager.BUILDING_COSTS.get(btype, {})
	if _manager != null and _manager.has_method("building_cost_for"):
		cost = _manager.building_cost_for(_faction_id, btype)
	var parts: Array = []
	for k in ["wood", "food", "gold", "stone"]:
		if int(cost.get(k, 0)) > 0:
			parts.append("%d %s" % [int(cost[k]), k.capitalize()])
	var disp := CivData.type_display_name(btype)
	var age_req := _building_age_req(btype)
	if age_req > 0:
		disp += " (%s+)" % RTSManager.AGES[age_req]
	return "%s\n%s" % [disp, ", ".join(parts)]


func _building_age_req(btype: String) -> int:
	# Fortress (1): siege workshop, monastery. Empire (2): nothing extra yet.
	if btype in ["siege_workshop", "monastery"]:
		return 1
	return 0


func toggle_build_menu() -> void:
	_build_panel.visible = not _build_panel.visible
	if _build_panel.visible:
		_train_panel.visible = false
		_release_focus_within(_train_panel)
		_refresh_build_buttons()
		call_deferred("_pin_build_panel")
		# FCP Phase 4 (G8): seed pad focus on open — the
		# panel is an explicit-verb surface, so it seeds
		# for every family (the train-chart precedent);
		# the primary is the first build button the
		# player can actually press.
		FocusChain.apply(_build_panel, _build_primary())


## FCP Phase 4: the build menu's focus primary — the
## first focusable build button in menu order.
func _build_primary() -> Control:
	for btype in _build_buttons:
		var btn: Button = _build_buttons[btype]
		if FocusChain.is_focusable(btn):
			return btn
	return null


## FCP Phase 4: the train panel's focus primary — the
## first focusable train button, else a tech button, else
## the gear.
func _train_primary() -> Control:
	for utype in _train_buttons:
		var btn: Button = _train_buttons[utype]
		if FocusChain.is_focusable(btn):
			return btn
	for tech_id in _tech_buttons:
		var tbtn: Button = _tech_buttons[tech_id]
		if FocusChain.is_focusable(tbtn):
			return tbtn
	return _train_gear_btn


## FCP Phase 4: if the pad focus owner lives inside a
## panel that is going away, release it — a hidden owner
## still reads as focus-owned to the camera's pad layer
## and would strand every pad verb there.
func _release_focus_within(panel: Control) -> void:
	if panel == null or not is_inside_tree():
		return
	var vp := get_viewport()
	if vp == null:
		return
	var owner := vp.gui_get_focus_owner()
	if owner != null and is_instance_valid(owner) \
			and panel.is_ancestor_of(owner):
		vp.gui_release_focus()


## Pin the build panel so its bottom sits 16px above the screen bottom,
## regardless of content height (fixes clipping on small screens).
func _pin_build_panel() -> void:
	_pin_panel_bottom(_build_panel)


func _pin_train_panel() -> void:
	_pin_panel_bottom(_train_panel)


func _pin_panel_bottom(panel: Control) -> void:
	# Explicitly set anchors + all four offsets. Setting only `position`
	# leaves stale offset_right/bottom values that break centering.
	panel.anchor_left = 0.5
	panel.anchor_right = 0.5
	panel.anchor_top = 1.0
	panel.anchor_bottom = 1.0
	panel.reset_size()
	var sz := panel.size
	panel.offset_left = -sz.x / 2.0
	panel.offset_right = sz.x / 2.0
	panel.offset_top = -sz.y - 16.0
	panel.offset_bottom = -16.0


func hide_build_menu() -> void:
	_release_focus_within(_build_panel)
	_build_panel.visible = false


func is_build_menu_open() -> bool:
	return _build_panel.visible


func _refresh_build_buttons() -> void:
	if _manager == null:
		return
	var age := _manager.get_age(_faction_id)
	for btype in _build_buttons:
		var btn: Button = _build_buttons[btype]
		# Issue #297: unique buildings show only for their civ.
		btn.visible = _manager.can_construct(_faction_id, btype)
		var req := _building_age_req(btype)
		var cost: Dictionary = _manager.building_cost_for(_faction_id, btype)
		btn.disabled = age < req or not _manager.can_afford(_faction_id, cost)
		btn.text = _building_button_text(btype)


func _on_build_button(btype: String) -> void:
	# Jesse 2026-10-11: in FPS command mode, the player handles placement
	# via camera raycast; otherwise the RTS camera does.
	for p in get_tree().get_nodes_in_group("players"):
		if bool(p.get("_command_mode")) and p.has_method("command_start_placement"):
			p.call("command_start_placement", btype)
			hide_build_menu()
			return
	# Tell the camera to enter placement mode.
	var cam := get_tree().get_first_node_in_group("rts_camera")
	if cam != null and cam.has_method("start_placement"):
		cam.call("start_placement", btype)
	hide_build_menu()


## Show trainable units for a selected production building.
func show_train_menu(building: Node3D) -> void:
	var btype := str(building.get("building_type"))
	# Issue #305 F2: a farm has no production types, so the
	# train panel would hide (spec §1.5a) — it gets the
	# farm panel instead.
	if CivData.is_farm_type(btype):
		_release_focus_within(_train_panel)
		_train_panel.visible = false
		_train_building = null
		_train_group = []
		_farm_building = building
		_farm_panel.visible = true
		_refresh_farm_panel()
		_seed_farm_focus()
		return
	if _farm_panel != null:
		_release_focus_within(_farm_panel)
		_farm_panel.visible = false
		_farm_building = null
	# Issue #297: civ-filtered production (unique replaces slot).
	var allowed: Array = building.call("production_types") \
		if building.has_method("production_types") \
		else RTSBuilding.PRODUCTION.get(btype, [])
	var civ := _manager.get_civ(_faction_id) if _manager != null else null
	var is_unique_home := civ != null \
		and btype == CivData.unique_building_for(civ.civ_id)
	if allowed.is_empty() and not is_unique_home:
		hide_train_menu()
		return
	_train_building = building
	_train_group = [building]
	_release_focus_within(_build_panel)
	_build_panel.visible = false
	_train_panel.visible = true
	call_deferred("_pin_train_panel")
	_train_title.text = "%s — train units" % CivData.type_display_name(btype)
	var grid := _train_panel.get_node("VBoxContainer/TrainScroll/TrainGrid")
	for c in grid.get_children():
		c.queue_free()
	_train_buttons.clear()
	for utype in allowed:
		# Issue #298 (F6): per-type age gates (knight/spellblade
		# Fortress as before, trebuchet Empire, etc.).
		if _manager.get_age(_faction_id) < RTSBuilding.age_req_for(utype):
			continue
		var btn := Button.new()
		btn.text = _unit_button_text(utype)
		btn.pressed.connect(_on_train_button.bind(utype))
		grid.add_child(btn)
		_train_buttons[utype] = btn
	# Issue #297: techs live in the unique building's panel.
	_tech_buttons.clear()
	if is_unique_home:
		for tech_id in CivData.tech_ids_for(civ.civ_id):
			var tbtn := Button.new()
			tbtn.text = _tech_button_text(tech_id)
			tbtn.pressed.connect(_on_tech_button.bind(tech_id))
			grid.add_child(tbtn)
			_tech_buttons[tech_id] = tbtn
	_refresh_train_buttons()
	call_deferred("_cap_train_grid")
	_seed_train_focus()


## FCP Phase 4 (G8): seed pad focus on the train panel.
## The panel opens implicitly on selection, so it seeds
## ONLY while the pad family is live — a mouse selection
## must not grow a focus frame or hand the commanding
## layer over mid-flow. Re-applied on every show:
## FocusChain never steals a live in-surface focus, so a
## re-show keeps the player's place in the panel.
func _seed_train_focus() -> void:
	if InputSource.is_pad():
		FocusChain.apply(_train_panel, _train_primary())


## FCP Phase 5 (carried B): the farm panel gets the
## train panel's seeding treatment — pad-only, primary
## = the + button (posting a worker is the panel's
## main verb). FocusChain never steals a live
## in-surface focus, so a re-show keeps the player's
## place in the panel.
func _seed_farm_focus() -> void:
	if InputSource.is_pad() and _farm_panel != null:
		FocusChain.apply(_farm_panel, _farm_plus_btn)


func hide_train_menu() -> void:
	_release_focus_within(_train_panel)
	_train_panel.visible = false
	_train_building = null
	_train_group = []
	if _farm_panel != null:
		_release_focus_within(_farm_panel)
		_farm_panel.visible = false
		_farm_building = null


## FCP Phase 4 (G8): the panels' pad close — ui_cancel
## (pad B / Esc), the train-chart pattern. The topmost
## open surface closes back to the commanding view; the
## hide paths release its focus with it, so the camera's
## pad verbs own the next press. Camera-claimed
## ui_cancels (placement cancel, wheel dismiss) are
## marked handled in the camera's _input and never
## reach here.
func _unhandled_input(event: InputEvent) -> void:
	if not event.is_action_pressed("ui_cancel"):
		return
	if _queue_popup != null and _queue_popup.visible:
		_close_queue_popup()
	elif _build_panel != null and _build_panel.visible:
		hide_build_menu()
	elif (_train_panel != null and _train_panel.visible) \
			or (_farm_panel != null and _farm_panel.visible):
		hide_train_menu()
	else:
		return
	get_viewport().set_input_as_handled()


## Issue #296 (RTS F3): train panel for a building group.
## Buttons are the union of the group's production; each
## click distributes server-side to the shortest queue
## (rpc_queue_unit_group — pin iii).
func show_train_menu_group(buildings: Array) -> void:
	var group: Array = []
	var allowed: Array = []
	for b in buildings:
		if not is_instance_valid(b):
			continue
		var prod: Array = RTSBuilding.PRODUCTION.get(
			str(b.get("building_type")), [])
		if prod.is_empty():
			continue
		group.append(b)
		for utype in prod:
			if not utype in allowed:
				allowed.append(utype)
	if group.is_empty() or allowed.is_empty():
		hide_train_menu()
		return
	_train_building = group[0]
	_train_group = group
	_release_focus_within(_build_panel)
	_build_panel.visible = false
	_train_panel.visible = true
	call_deferred("_pin_train_panel")
	var btype := str(group[0].get("building_type"))
	var same_type := true
	for b in group:
		if str(b.get("building_type")) != btype:
			same_type = false
	_train_title.text = ("%s x%d — train units" % [
		btype.replace("_", " ").capitalize(), group.size()]) \
		if same_type else ("Buildings x%d — train units"
			% group.size())
	var grid := _train_panel.get_node("VBoxContainer/TrainScroll/TrainGrid")
	for c in grid.get_children():
		c.queue_free()
	_train_buttons.clear()
	for utype in allowed:
		if utype == "knight" and _manager.get_age(_faction_id) < 1:
			continue
		var btn := Button.new()
		btn.text = _unit_button_text(utype)
		btn.pressed.connect(_on_train_button.bind(utype))
		grid.add_child(btn)
		_train_buttons[utype] = btn
	_refresh_train_buttons()
	call_deferred("_cap_train_grid")
	_seed_train_focus()


func _unit_button_text(utype: String) -> String:
	var cost: Dictionary = RTSManager.UNIT_COSTS.get(utype, {})
	var parts: Array = []
	for k in ["wood", "food", "gold", "stone"]:
		if int(cost.get(k, 0)) > 0:
			parts.append("%d %s" % [int(cost[k]), k.capitalize()])
	return "%s\n%s" % [CivData.type_display_name(utype), ", ".join(parts)]


func _refresh_train_buttons() -> void:
	if _manager == null or _train_building == null or not is_instance_valid(_train_building):
		hide_train_menu()
		return
	for utype in _train_buttons:
		var btn: Button = _train_buttons[utype]
		btn.disabled = not _manager.can_train(_faction_id, utype)
		btn.text = _unit_button_text(utype)
	for tech_id in _tech_buttons:
		var tbtn: Button = _tech_buttons[tech_id]
		var state := _manager.tech_state(_faction_id, tech_id)
		var def := CivData.tech_def(tech_id)
		tbtn.disabled = state != "" \
			or not _manager.can_afford(_faction_id, def.get("cost", {}))
		tbtn.text = _tech_button_text(tech_id)
	# FCP Phase 4: a refresh that disables the focused
	# button re-seeds (#156's disable-under-focus case);
	# rescue never steals a live focus.
	if _train_panel.visible and InputSource.is_pad():
		FocusChain.rescue(_train_panel, _train_primary())


## Issue #297: tech button label — name, cost, state.
func _tech_button_text(tech_id: String) -> String:
	var def := CivData.tech_def(tech_id)
	var state := ""
	if _manager != null:
		state = _manager.tech_state(_faction_id, tech_id)
	if state == "done":
		return "%s\nResearched" % str(def.get("name", tech_id))
	if state == "researching":
		return "%s\nResearching..." % str(def.get("name", tech_id))
	var cost: Dictionary = def.get("cost", {})
	var parts: Array = []
	for k in ["wood", "food", "gold", "stone"]:
		if int(cost.get(k, 0)) > 0:
			parts.append("%d %s" % [int(cost[k]), k.capitalize()])
	return "Research %s\n%s" % [str(def.get("name", tech_id)),
		", ".join(parts)]


func _on_tech_button(tech_id: String) -> void:
	if _train_building == null or not is_instance_valid(_train_building):
		hide_train_menu()
		return
	if multiplayer.is_server():
		_train_building.rpc_research(tech_id)
	else:
		_train_building.rpc_id(NetworkManager.server_peer_id,
			"rpc_research", tech_id)
	_refresh_train_buttons()


func _on_train_button(utype: String) -> void:
	if _train_building == null or not is_instance_valid(_train_building):
		hide_train_menu()
		return
	# Issue #296: a group click distributes to the
	# shortest queue, decided on the server.
	var group: Array = []
	for b in _train_group:
		if is_instance_valid(b):
			group.append(b)
	if group.size() > 1 and _manager != null:
		var ids: Array = []
		for b in group:
			ids.append(int(b.get("building_id")))
		if multiplayer.is_server():
			_manager.rpc_queue_unit_group(ids, utype)
		else:
			_manager.rpc_id(NetworkManager.server_peer_id,
				"rpc_queue_unit_group", ids, utype)
		_refresh_train_buttons()
		return
	# Server validates cost/pop via building.queue_unit.
	# (SteamMultiplayerPeer can't rpc_id its own peer ID: call directly as server.)
	if multiplayer.is_server():
		_train_building.rpc_queue_unit(utype)
	else:
		_train_building.rpc_id(NetworkManager.server_peer_id, "rpc_queue_unit", utype)
	_refresh_train_buttons()


func setup(manager: RTSManager, faction_id: int) -> void:
	_manager = manager
	_faction_id = faction_id
	_manager.resources_changed.connect(_on_resources_changed)
	_manager.age_changed.connect(_on_age_changed)
	visible = true
	_refresh()


func _on_resources_changed(faction: int) -> void:
	if faction == _faction_id:
		_refresh()


func _on_age_changed(faction: int, _new_age: int) -> void:
	if faction == _faction_id:
		_refresh()


func _refresh() -> void:
	if _manager == null:
		return
	var res := _manager.get_resources(_faction_id)
	_res_label.text = "Wood: %d  Food: %d  Gold: %d  Stone: %d" % [res["wood"], res["food"], res["gold"], res["stone"]]
	_age_label.text = "Age: %s" % RTSManager.AGES[_manager.get_age(_faction_id)]
	_pop_label.text = "Pop: %d/%d" % [_manager.get_population(_faction_id), _manager.get_pop_cap(_faction_id)]
	if _build_panel.visible:
		_refresh_build_buttons()
	if _train_panel.visible:
		_refresh_train_buttons()
	_refresh_age_button()


func _on_age_up_pressed() -> void:
	if _manager == null:
		return
	if multiplayer.is_server():
		_manager.rpc_age_up(_faction_id)
	else:
		_manager.rpc_id(NetworkManager.server_peer_id, "rpc_age_up", _faction_id)


func _refresh_age_button() -> void:
	if _age_up_btn == null or _manager == null:
		return
	var age := _manager.get_age(_faction_id)
	if age >= 2:
		_age_up_btn.visible = false
		return
	_age_up_btn.visible = true
	var next_cost: Dictionary = RTSManager.AGE_COSTS[age + 1]
	var parts: Array = []
	for k in ["wood", "food", "gold", "stone"]:
		if int(next_cost.get(k, 0)) > 0:
			parts.append("%d %s" % [int(next_cost[k]), k.capitalize()])
	_age_up_btn.text = "Age Up: %s" % ", ".join(parts)
	_age_up_btn.disabled = not _manager.can_afford(_faction_id, next_cost)


## Command guide card: shows on Warlord entry, dismisses on Tab/click/timeout.
func _guide_lines() -> Array:
	return STANDALONE_GUIDE_LINES if _standalone else GUIDE_LINES


func _build_guide() -> void:
	# Issue #302: rebuild-safe — set_standalone re-builds
	# the card when the mode flips after _ready.
	var was_visible := false
	if _guide_panel != null:
		was_visible = _guide_panel.visible
		_guide_panel.queue_free()
		_guide_panel = null
		_guide_rows.clear()
	_guide_panel = PanelContainer.new()
	_guide_panel.set_anchors_preset(Control.PRESET_CENTER)
	_guide_panel.custom_minimum_size = Vector2(460, 0)
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.08, 0.09, 0.12, 0.94)
	style.border_color = Color(0.85, 0.65, 0.25)
	style.set_border_width_all(2)
	style.set_corner_radius_all(8)
	style.content_margin_left = 24
	style.content_margin_right = 24
	style.content_margin_top = 18
	style.content_margin_bottom = 18
	_guide_panel.add_theme_stylebox_override("panel", style)
	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 8)
	_guide_panel.add_child(vb)
	var title := Label.new()
	title.text = "WARLORD'S DOMAIN"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 22)
	title.add_theme_color_override("font_color", Color(0.95, 0.8, 0.4))
	vb.add_child(title)
	var sub := Label.new()
	sub.text = "Command your faction — last one standing wins."
	sub.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	sub.add_theme_font_size_override("font_size", 14)
	sub.add_theme_color_override("font_color", Color(0.75, 0.78, 0.82))
	vb.add_child(sub)
	for line in _guide_lines():
		var row := RichTextLabel.new()
		row.bbcode_enabled = true
		row.fit_content = true
		row.scroll_active = false
		row.add_theme_font_size_override("normal_font_size", 14)
		vb.add_child(row)
		_guide_rows.append([row, line])
	var dismiss := Label.new()
	dismiss.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	dismiss.add_theme_font_size_override("font_size", 13)
	dismiss.add_theme_color_override("font_color", Color(0.6, 0.65, 0.7))
	vb.add_child(dismiss)
	_guide_dismiss = dismiss
	_render_guide()
	_guide_panel.visible = false
	add_child(_guide_panel)
	if was_visible:
		_guide_panel.visible = true


## (Re)render the guide card from its templates: tokens
## resolve against the CURRENT binding picture, then the
## "[KEY]" split + colorizing runs as it always has.
func _render_guide() -> void:
	if _guide_panel == null:
		return
	for entry in _guide_rows:
		var row := entry[0] as RichTextLabel
		var line := PromptText.resolve(str(entry[1]))
		# Split "[KEY]" (gold) from the description (white).
		var brk: int = line.find("]  ")
		if brk < 0:
			row.text = "[color=#e8e8e8]%s[/color]" % line
			continue
		var key_part: String = line.substr(0, brk + 1)
		var desc_part: String = line.substr(brk + 3)
		row.text = "[color=#ffd966]%s[/color]  [color=#e8e8e8]%s[/color]" % [key_part, desc_part]
	if _guide_dismiss != null:
		# Issue #302: standalone is already commanding —
		# Tab centers, it does not start commanding.
		_guide_dismiss.text = PromptText.resolve("This card will fade — press {command_view} to center on your town hall.") \
			if _standalone else PromptText.resolve("Press {command_view} to start commanding — this card will fade.")


## Issue #302: standalone guide card.
func set_standalone(standalone: bool) -> void:
	if _standalone == standalone:
		return
	_standalone = standalone
	if _guide_panel != null:
		_build_guide()


func show_guide() -> void:
	if _guide_panel != null:
		_render_guide()
		_guide_panel.visible = true
		_guide_timer = 15.0


## Small transient message at the top of the screen (auto-hides).
func show_toast(text: String, duration: float = 3.0) -> void:
	if _toast_label == null:
		return
	_toast_label.text = text
	_toast_label.visible = true
	_toast_timer = duration


func hide_guide() -> void:
	if _guide_panel != null:
		_guide_panel.visible = false
		_guide_timer = 0.0


## Called when the command view toggles: updates hints, hides the guide.
func set_command_view(active: bool) -> void:
	_in_command_view = active
	if active:
		hide_guide()
		_hint_label.text = PromptText.resolve("{build_menu} — Build | {command_select} — Select / Train / Gather | {command_order} — Order | {command_drag} — Multi-select | {command_view} — Exit")
	else:
		_hint_label.text = PromptText.resolve("{command_view} — Command View")


func _process(delta: float) -> void:
	if _toast_timer > 0.0:
		_toast_timer -= delta
		if _toast_timer <= 0.0 and _toast_label != null:
			_toast_label.visible = false
	if _guide_timer > 0.0:
		_guide_timer -= delta
		if _guide_timer <= 0.0:
			hide_guide()
	# Issue #10: Warlord Seasons countdown line.
	_update_season_line()

## Issue #10: connect the SeasonManager for countdown + banners.
func set_season_manager(sm: Node) -> void:
	_season_manager = sm
	if _season_manager != null:
		_season_manager.season_warning.connect(_on_season_warning)
		_season_manager.season_started.connect(_on_season_started)
		_season_manager.season_ended.connect(_on_season_ended)
		_season_label.visible = true


func _update_season_line() -> void:
	if _season_label == null or not _season_label.visible:
		return
	if _season_manager == null:
		_season_label.visible = false
		return
	var t: float = _season_manager.time_until_next()
	if t < 0:
		_season_label.visible = false
		return
	var eid: String = _season_manager.current_event_id()
	var ename: String = _season_manager.event_display_name(eid)
	var mins: int = int(t) / 60
	var secs: int = int(t) % 60
	_season_label.text = "Next: %s in %d:%02d" % [ename, mins, secs]


func _on_season_warning(event_id: String, seconds: float) -> void:
	# 30s warning banner via the main HUD announce (if available).
	var hud := get_tree().get_first_node_in_group("hud")
	if hud != null and hud.has_method("announce"):
		hud.announce(_season_warning_text(event_id, seconds), Color(1.0, 0.85, 0.4))


## Issue #306 P1 (§2.6): the announce line for a season warning.
## Plague only, and only when this player owns a completed
## monastery, the warning names the safe place: "Get your units
## to the monastery". Every other event, and a player with no
## completed monastery, sees the standard warning without it.
## Pure (no HUD lookup) so pins drive it directly.
func _season_warning_text(event_id: String, seconds: float) -> String:
	var ename: String = _season_manager.event_display_name(event_id) if _season_manager != null else event_id
	var line := "%s incoming in %ds!" % [ename, int(seconds)]
	if event_id == "plague" and _owns_completed_monastery():
		line += "\nGet your units to the monastery"
	return line


## Does this HUD's faction own a completed monastery (not under
## construction, not destroyed)? The subtext is only actionable then.
func _owns_completed_monastery() -> bool:
	if not is_inside_tree():
		return false
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b == null or not is_instance_valid(b):
			continue
		if str(b.get("building_type")) != "monastery":
			continue
		if int(b.get("faction")) != _faction_id:
			continue
		if bool(b.get("under_construction")) or bool(b.get("destroyed")):
			continue
		return true
	return false


func _on_season_started(event_id: String) -> void:
	var ename: String = _season_manager.event_display_name(event_id) if _season_manager != null else event_id
	var hud := get_tree().get_first_node_in_group("hud")
	if hud != null and hud.has_method("announce"):
		hud.announce("SEASON: %s!" % ename, Color(1.0, 0.6, 0.2))


func _on_season_ended(event_id: String) -> void:
	# Countdown line will update to the next event automatically.
	pass


# Issue #299 (RTS F4, spec §4): gear popup — production
# queue management + villager assignment. Plain Control
# overlay, never pauses. Issue #303 (Jesse's ruling):
# the popup SCROLLS — a 3-barracks group at max queue
# is ~25 rows, taller than a 720p screen. The rows
# live in a ScrollContainer capped at QUEUE_POPUP_MAX_H;
# totals + villager controls stay inside the scroll, so
# they are reachable by scrolling, never clipped away.
var _queue_popup: PanelContainer = null
var _queue_rows: VBoxContainer = null
var _queue_scroll: ScrollContainer = null


func _build_queue_popup() -> void:
	_queue_popup = PanelContainer.new()
	_queue_popup.set_anchors_preset(Control.PRESET_CENTER)
	_queue_popup.custom_minimum_size = Vector2(460, 0)
	_queue_popup.visible = false
	_queue_scroll = ScrollContainer.new()
	_queue_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_queue_scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_AUTO
	_queue_popup.add_child(_queue_scroll)
	_queue_rows = VBoxContainer.new()
	_queue_rows.add_theme_constant_override("separation", 3)
	_queue_scroll.add_child(_queue_rows)
	add_child(_queue_popup)


## Issue #305 F2: the farm panel — posted count with
## -/+ posting buttons (idle-first, then longest-gathering,
## via allocate_farm). Plain methods so pins drive them
## directly.
func _build_farm_panel() -> void:
	_farm_panel = PanelContainer.new()
	_farm_panel.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_farm_panel.position = Vector2(-230, -220)
	_farm_panel.custom_minimum_size = Vector2(460, 0)
	_farm_panel.visible = false
	var vb := VBoxContainer.new()
	vb.name = "VBoxContainer"
	vb.add_theme_constant_override("separation", 4)
	_farm_panel.add_child(vb)
	var title := Label.new()
	title.name = "FarmTitle"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vb.add_child(title)
	_farm_count_label = Label.new()
	_farm_count_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vb.add_child(_farm_count_label)
	var row := HBoxContainer.new()
	var minus := Button.new()
	minus.text = "\u2212"
	minus.pressed.connect(_on_farm_allocate.bind(-1))
	row.add_child(minus)
	var plus := Button.new()
	plus.text = "+"
	plus.pressed.connect(_on_farm_allocate.bind(1))
	row.add_child(plus)
	_farm_plus_btn = plus
	vb.add_child(row)
	var close := Button.new()
	close.text = "Close"
	close.pressed.connect(func() -> void:
		_release_focus_within(_farm_panel)
		_farm_panel.visible = false
		_farm_building = null)
	vb.add_child(close)
	add_child(_farm_panel)


func _refresh_farm_panel() -> void:
	if _farm_panel == null:
		return
	# FCP Phase 5 (carried B): the hide must key on
	# validity, not on the null check — a freed building
	# reads == null in this engine, so the shipped
	# guard order (null-return first) made this hide
	# unreachable and a destroyed farm left its panel
	# (and any pad focus resting in it) standing.
	if not is_instance_valid(_farm_building):
		if _farm_panel.visible:
			_release_focus_within(_farm_panel)
			_farm_panel.visible = false
		_farm_building = null
		return
	var title := _farm_panel.get_node("VBoxContainer/FarmTitle") as Label
	if title != null:
		title.text = "%s — farm" % CivData.type_display_name(
			str(_farm_building.get("building_type")))
	var posted := 0
	if _manager != null and _manager.has_method("farm_workers"):
		posted = _manager.farm_workers(_faction_id, _farm_building)
	_farm_count_label.text = "Posted: %d / 3" % posted


func _on_farm_allocate(delta: int) -> void:
	if _manager == null or _farm_building == null:
		return
	if not is_instance_valid(_farm_building):
		return
	if delta > 0 and _manager.has_method("farm_workers") \
			and _manager.farm_workers(_faction_id, _farm_building) >= 3:
		show_toast("Farm is full")
		return
	if multiplayer.is_server():
		_manager.rpc_allocate_farm(_faction_id,
			_farm_building.get_path(), delta)
	else:
		_manager.rpc_id(1, "rpc_allocate_farm", _faction_id,
			_farm_building.get_path(), delta)
	_refresh_farm_panel()


## Issue #303: cap the queue popup's visible height at
## QUEUE_POPUP_MAX_H; short queues show at natural
## height. Plain method so pins drive it directly.
func _cap_queue_popup() -> void:
	if _queue_scroll == null:
		return
	_queue_scroll.custom_minimum_size = Vector2(460,
		minf(_live_content_height(_queue_rows), QUEUE_POPUP_MAX_H))


func _toggle_queue_popup() -> void:
	if _queue_popup.visible:
		_close_queue_popup()
		return
	_queue_popup.visible = true
	_refresh_queue_popup()
	_seed_queue_focus()


## FCP Phase 5 (carried B): the queue popup gets the
## panels' seeding treatment — pad-only, primary = the
## first focusable row control. FocusChain.apply never
## steals a live in-surface focus, so the refresh
## re-seed below only lands when the focus is dead
## (e.g. the refresh freed the row that held it).
func _seed_queue_focus() -> void:
	if InputSource.is_pad() and _queue_popup != null \
			and _queue_popup.visible:
		FocusChain.apply(_queue_popup, null)


## FCP Phase 5 (carried B): the popup's one close
## path — release its focus with it, and hand focus
## back to the train panel's gear button (the control
## that opened it) when the train panel is still up.
func _close_queue_popup() -> void:
	if _queue_popup == null:
		return
	_release_focus_within(_queue_popup)
	_queue_popup.visible = false
	if _train_panel != null and _train_panel.visible \
			and InputSource.is_pad():
		FocusChain.apply(_train_panel, _train_gear_btn)


func _queue_of(b: Node) -> Array:
	# Server reads the live queue; clients the synced replica.
	if multiplayer.is_server():
		return (b.get("production_queue") as Array).duplicate()
	return (b.get("_synced_queue") as Array).duplicate()


func _refresh_queue_popup() -> void:
	for c in _queue_rows.get_children():
		c.queue_free()
	var title := Label.new()
	title.text = "Production queue"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_queue_rows.add_child(title)
	var total_cost := {}
	var total_time := 0.0
	for b in _train_group:
		if not is_instance_valid(b):
			continue
		var queue := _queue_of(b)
		var head := Label.new()
		head.text = "%s — rally %s" % [
			CivData.type_display_name(str(b.get("building_type"))),
			str(b.get("rally_point"))]
		_queue_rows.add_child(head)
		for i in queue.size():
			var utype := str(queue[i])
			var cost: Dictionary = RTSManager.UNIT_COSTS.get(utype, {})
			for k in cost:
				total_cost[k] = int(total_cost.get(k, 0)) + int(cost[k])
			var ttime := float(RTSBuilding.TRAIN_TIMES.get(utype, 10.0))
			total_time += ttime
			var row := HBoxContainer.new()
			var lbl := Label.new()
			lbl.text = "%d. %s (%s, %ds)" % [i + 1,
				CivData.type_display_name(utype),
				_cost_text(cost), int(ttime)]
			lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
			row.add_child(lbl)
			var up := Button.new()
			up.text = "↑"
			up.pressed.connect(_on_queue_reorder.bind(b, i, -1))
			row.add_child(up)
			var down := Button.new()
			down.text = "↓"
			down.pressed.connect(_on_queue_reorder.bind(b, i, 1))
			row.add_child(down)
			var cancel := Button.new()
			cancel.text = "✕"
			cancel.pressed.connect(_on_queue_cancel.bind(b, i))
			row.add_child(cancel)
			_queue_rows.add_child(row)
		var repeat_btn := CheckBox.new()
		repeat_btn.text = "Repeat production"
		repeat_btn.button_pressed = bool(b.get("repeat_queue")) \
			if multiplayer.is_server() \
			else bool(b.get("_synced_repeat"))
		repeat_btn.toggled.connect(_on_repeat_toggled.bind(b))
		_queue_rows.add_child(repeat_btn)
	var totals := Label.new()
	totals.text = "Total: %s · %ds" % [_cost_text(total_cost),
		int(total_time)]
	_queue_rows.add_child(totals)
	# Villager assignment (derived counts, +/- allocation).
	var vtitle := Label.new()
	vtitle.text = "Villagers"
	vtitle.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_queue_rows.add_child(vtitle)
	var counts: Dictionary = _manager.villager_counts(_faction_id) \
		if _manager != null else {}
	for res in ["wood", "food", "gold", "stone"]:
		var row := HBoxContainer.new()
		var lbl := Label.new()
		lbl.text = "%s: %d" % [res.capitalize(),
			int(counts.get(res, 0))]
		lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		row.add_child(lbl)
		var minus := Button.new()
		minus.text = "−"
		minus.pressed.connect(_on_allocate.bind(res, -1))
		row.add_child(minus)
		var plus := Button.new()
		plus.text = "+"
		plus.pressed.connect(_on_allocate.bind(res, 1))
		row.add_child(plus)
		_queue_rows.add_child(row)
	# Issue #305 F2: Farms row — total farm-posted count
	# with -/+ (nearest farm with a free slot on +).
	var farm_row := HBoxContainer.new()
	var farm_lbl := Label.new()
	farm_lbl.text = "Farms: %d" % int(counts.get("farm", 0))
	farm_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	farm_row.add_child(farm_lbl)
	var farm_minus := Button.new()
	farm_minus.text = "\u2212"
	farm_minus.pressed.connect(_on_allocate_farm.bind(-1))
	farm_row.add_child(farm_minus)
	var farm_plus := Button.new()
	farm_plus.text = "+"
	farm_plus.pressed.connect(_on_allocate_farm.bind(1))
	farm_row.add_child(farm_plus)
	_queue_rows.add_child(farm_row)
	var idle := Label.new()
	idle.text = "Idle: %d" % int(counts.get("idle", 0))
	_queue_rows.add_child(idle)
	var close := Button.new()
	close.text = "Close"
	close.pressed.connect(func() -> void:
		_close_queue_popup())
	_queue_rows.add_child(close)
	# Fit-to-screen: cap the scroll height, then recenter
	# once rows have sized.
	call_deferred("_cap_queue_popup")
	call_deferred("_recenter_queue_popup")
	# FCP Phase 5 (carried B): a refresh rebuilds the
	# rows — if the row that held pad focus was freed
	# with them, re-seed inside the popup.
	_seed_queue_focus()


func _recenter_queue_popup() -> void:
	if _queue_popup == null:
		return
	_queue_popup.reset_size()
	var vp := get_viewport().get_visible_rect().size
	var sz := _queue_popup.size
	_queue_popup.position = Vector2(
		clampf((vp.x - sz.x) / 2.0, 4.0, maxf(4.0, vp.x - sz.x - 4.0)),
		clampf((vp.y - sz.y) / 2.0, 4.0, maxf(4.0, vp.y - sz.y - 4.0)))


func _cost_text(cost: Dictionary) -> String:
	var parts: Array = []
	for k in ["wood", "food", "gold", "stone"]:
		if int(cost.get(k, 0)) > 0:
			parts.append("%d %s" % [int(cost[k]), k.capitalize()])
	return ", ".join(parts) if not parts.is_empty() else "free"


func _send_building(b: Node, method: String, args: Array) -> void:
	if multiplayer.is_server():
		b.callv(method, args)
	elif args.size() == 1:
		b.rpc_id(1, method, args[0])
	elif args.size() == 2:
		b.rpc_id(1, method, args[0], args[1])


func _on_queue_cancel(b: Node, index: int) -> void:
	_send_building(b, "rpc_cancel_queue_item", [index])
	_refresh_queue_popup()


func _on_queue_reorder(b: Node, index: int, dir: int) -> void:
	_send_building(b, "rpc_reorder_queue_item", [index, dir])
	_refresh_queue_popup()


func _on_repeat_toggled(on: bool, b: Node) -> void:
	_send_building(b, "rpc_set_repeat", [on])


func _on_allocate(resource: String, delta: int) -> void:
	if _manager == null:
		return
	if multiplayer.is_server():
		_manager.rpc_allocate_villagers(_faction_id, resource, delta)
	else:
		_manager.rpc_id(1, "rpc_allocate_villagers", _faction_id,
			resource, delta)
	_refresh_queue_popup()


## Issue #305 F2: gear popup Farms row — empty path means
## the nearest farm with a free slot (delta > 0) or the
## newest-posted across all farms (delta < 0).
func _on_allocate_farm(delta: int) -> void:
	if _manager == null:
		return
	if delta > 0 and _manager.has_method("faction_farms"):
		var room := false
		for f in _manager.faction_farms(_faction_id):
			if _manager.farm_workers(_faction_id, f) < 3:
				room = true
				break
		if not room:
			show_toast("Farm is full")
			return
	if multiplayer.is_server():
		_manager.rpc_allocate_farm(_faction_id, NodePath(""), delta)
	else:
		_manager.rpc_id(1, "rpc_allocate_farm", _faction_id,
			NodePath(""), delta)
	_refresh_queue_popup()
