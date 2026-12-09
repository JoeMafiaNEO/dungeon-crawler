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
## and re-render on binding/source changes. TAB stays
## literal throughout: the command-view toggle is a raw
## KEY_TAB in code, with no InputMap action to tokenize.
var _guide_rows: Array = []
var _guide_dismiss: Label = null
var _in_command_view := false

const GUIDE_LINES := [
	"[TAB]  Toggle top-down command view",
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
# Issue #297 (F5): tech buttons in the unique building's panel.
var _tech_buttons: Dictionary = {}
# Issue #296 (RTS F3): the selected building group behind
# the train panel (size 1 = the classic single menu).
var _train_group: Array = []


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
	_hint_label.text = "TAB — Command View"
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
	for btype in ["town_hall", "house", "barracks", "archery_range", "market", "siege_workshop", "monastery", "dock", "tower", "bastion", "hideout", "spire", "guild_hall"]:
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
	var tgrid := GridContainer.new()
	tgrid.columns = 2
	tgrid.add_theme_constant_override("h_separation", 8)
	tgrid.add_theme_constant_override("v_separation", 4)
	tvb.add_child(tgrid)
	tgrid.name = "TrainGrid"
	add_child(_train_panel)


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
		_refresh_build_buttons()
		call_deferred("_pin_build_panel")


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
	_build_panel.visible = false
	_train_panel.visible = true
	call_deferred("_pin_train_panel")
	_train_title.text = "%s — train units" % CivData.type_display_name(btype)
	var grid := _train_panel.get_node("VBoxContainer/TrainGrid")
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


func hide_train_menu() -> void:
	_train_panel.visible = false
	_train_building = null
	_train_group = []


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
	var grid := _train_panel.get_node("VBoxContainer/TrainGrid")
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
func _build_guide() -> void:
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
	for line in GUIDE_LINES:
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


## (Re)render the guide card from its templates: tokens
## resolve against the CURRENT binding picture, then the
## "[KEY]" split + colorizing runs as it always has.
func _render_guide() -> void:
	for entry in _guide_rows:
		var row := entry[0] as RichTextLabel
		var line := PromptText.resolve(str(entry[1]))
		# Split "[KEY]" (gold) from the description (white).
		var brk: int = line.find("]  ")
		var key_part: String = line.substr(0, brk + 1)
		var desc_part: String = line.substr(brk + 3)
		row.text = "[color=#ffd966]%s[/color]  [color=#e8e8e8]%s[/color]" % [key_part, desc_part]
	if _guide_dismiss != null:
		_guide_dismiss.text = "Press TAB to start commanding — this card will fade."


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
		_hint_label.text = PromptText.resolve("{build_menu} — Build | {attack} — Select / Train / Gather | {alt_attack} — Order | Drag — Multi-select | TAB — Exit")
	else:
		_hint_label.text = "TAB — Command View"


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
	var ename: String = _season_manager.event_display_name(event_id) if _season_manager != null else event_id
	# 30s warning banner via the main HUD announce (if available).
	var hud := get_tree().get_first_node_in_group("hud")
	if hud != null and hud.has_method("announce"):
		hud.announce("%s incoming in %ds!" % [ename, int(seconds)], Color(1.0, 0.85, 0.4))


func _on_season_started(event_id: String) -> void:
	var ename: String = _season_manager.event_display_name(event_id) if _season_manager != null else event_id
	var hud := get_tree().get_first_node_in_group("hud")
	if hud != null and hud.has_method("announce"):
		hud.announce("SEASON: %s!" % ename, Color(1.0, 0.6, 0.2))


func _on_season_ended(event_id: String) -> void:
	# Countdown line will update to the next event automatically.
	pass
