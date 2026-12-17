class_name CivSelect
extends CanvasLayer
## Issue #297 (RTS F5, spec §5): standalone civ selection screen.
## At match setup each player picks a civ from a detailed breakdown
## (bonuses, unique unit, unique techs, unique building, playstyle).
## Fit-to-screen, no scrolling (ruled §9.6: one panel; tabs are
## Jesse's call if it ever outgrows the panel). The pick travels the
## class handshake seam in WarlordMatch; civ pick is always free in
## standalone, even with ported builds (ruled).

signal civ_picked(civ_id: String)

var _cards: Dictionary = {}
var _detail: Label = null
var _confirm_btn: Button = null
var _selected := ""
var _panel: PanelContainer = null
var _primary_card: Button = null

const PANEL_SIZE := Vector2(1120, 620)


func panel_min_size() -> Vector2:
	return PANEL_SIZE


func _ready() -> void:
	layer = 40
	_build()
	_sync_menu_group()
	_seed_focus()


## FCP Phase 5 (G9): the shared "ui_menu_open" lifetime
## (the warlord_pause pattern): this layer is a group
## member exactly while it is visible, so shared
## censuses — the player's re-capture guard and the
## Steam adapter's menu-set context, which reads
## membership with NO visibility check — see one
## record. Every show/hide routes through here.
func _sync_menu_group() -> void:
	var want := visible
	if want and not is_in_group("ui_menu_open"):
		add_to_group("ui_menu_open")
	elif not want and is_in_group("ui_menu_open"):
		remove_from_group("ui_menu_open")


## FCP Phase 5 (G9): pad focus seeding, the house
## FocusChain pattern — chain the cards + Confirm and
## seed the primary: the first civ card, which is the
## default selection (select_civ(ALL_CIV_IDS[0]) at
## build). There is deliberately NO back-out here:
## this surface has no cancel on any device (no Esc
## handler, no Back button), so B stays a no-op —
## parity, not a gap.
func _seed_focus() -> void:
	if visible and _panel != null:
		FocusChain.apply(_panel, _primary_card)


func show_surface() -> void:
	visible = true
	_sync_menu_group()
	_seed_focus()


func hide_surface() -> void:
	visible = false
	_sync_menu_group()


func _build() -> void:
	var dim := ColorRect.new()
	dim.color = Color(0.02, 0.02, 0.05, 0.88)
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(dim)
	_panel = PanelContainer.new()
	_panel.set_anchors_preset(Control.PRESET_CENTER)
	_panel.custom_minimum_size = PANEL_SIZE
	_panel.position = -PANEL_SIZE / 2.0
	_panel.size = PANEL_SIZE
	add_child(_panel)
	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 10)
	_panel.add_child(vb)
	var title := Label.new()
	title.text = "Choose Your Civilization"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.add_theme_font_size_override("font_size", 30)
	vb.add_child(title)
	var sub := Label.new()
	sub.text = "Standalone Warlord — your pick is always free, whatever class or build you bring."
	sub.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	sub.add_theme_font_size_override("font_size", 14)
	vb.add_child(sub)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 10)
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	vb.add_child(row)
	for civ_id in CivData.ALL_CIV_IDS:
		var civ := CivData.for_civ_id(civ_id)
		var btn := Button.new()
		btn.custom_minimum_size = Vector2(262, 210)
		btn.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		btn.text = "%s\n\n%s\n\nUnique: %s\nBuilding: %s" % [
			civ.display_name, civ.description,
			CivData.type_display_name(CivData.unique_unit_for(civ_id)),
			CivData.type_display_name(CivData.unique_building_for(civ_id))]
		btn.add_theme_font_size_override("font_size", 15)
		btn.pressed.connect(select_civ.bind(civ_id))
		row.add_child(btn)
		_cards[civ_id] = btn
	_primary_card = _cards[CivData.ALL_CIV_IDS[0]]
	_detail = Label.new()
	_detail.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_detail.custom_minimum_size = Vector2(1080, 190)
	_detail.add_theme_font_size_override("font_size", 16)
	vb.add_child(_detail)
	_confirm_btn = Button.new()
	_confirm_btn.text = "Confirm Civilization"
	_confirm_btn.custom_minimum_size = Vector2(360, 48)
	_confirm_btn.add_theme_font_size_override("font_size", 20)
	_confirm_btn.pressed.connect(_on_confirm)
	var center := CenterContainer.new()
	center.add_child(_confirm_btn)
	vb.add_child(center)
	select_civ(CivData.ALL_CIV_IDS[0])


## Select a civ card: highlight it and show the full breakdown.
func select_civ(civ_id: String) -> void:
	if not CivData.ALL_CIV_IDS.has(civ_id):
		return
	_selected = civ_id
	for id in _cards:
		var btn: Button = _cards[id]
		btn.modulate = Color(1.25, 1.15, 0.8) if id == civ_id else Color.WHITE
	if _detail != null:
		_detail.text = breakdown_text(civ_id)


func _on_confirm() -> void:
	if _selected == "":
		return
	civ_picked.emit(_selected)
	hide_surface()


## The detailed breakdown for one civ (bonuses, unique unit,
## unique techs, unique building, playstyle).
static func breakdown_text(civ_id: String) -> String:
	var civ := CivData.for_civ_id(civ_id)
	var lines: Array = []
	lines.append("%s — %s" % [civ.display_name, civ.playstyle])
	lines.append("Bonuses: %s" % _bonus_text(civ))
	lines.append("Unique unit: %s (replaces %s) — %s" % [
		CivData.type_display_name(CivData.unique_unit_for(civ_id)),
		CivData.type_display_name(CivData.replaced_slot_for(civ_id)),
		_unique_unit_text(civ_id)])
	lines.append("Unique building: %s — %s" % [
		CivData.type_display_name(CivData.unique_building_for(civ_id)),
		_unique_building_text(civ_id)])
	var tech_parts: Array = []
	for tech_id in CivData.tech_ids_for(civ_id):
		var def := CivData.tech_def(tech_id)
		tech_parts.append("%s (%s)" % [str(def.get("name", tech_id)),
			str(def.get("desc", ""))])
	lines.append("Unique techs (researched in the %s): %s" % [
		CivData.type_display_name(CivData.unique_building_for(civ_id)),
		"  |  ".join(tech_parts)])
	return "\n".join(lines)


static func _bonus_text(civ: CivData) -> String:
	var parts: Array = []
	if civ.spearman_hp_mult != 1.0:
		parts.append("infantry +%d%% HP" % int((civ.spearman_hp_mult - 1.0) * 100.0))
	if civ.spearman_dmg_mult != 1.0:
		parts.append("infantry +%d%% damage" % int((civ.spearman_dmg_mult - 1.0) * 100.0))
	if civ.archer_dmg_mult != 1.0:
		parts.append("archers +%d%% damage" % int((civ.archer_dmg_mult - 1.0) * 100.0))
	if civ.archer_range_mult != 1.0:
		parts.append("archers +%d%% range" % int((civ.archer_range_mult - 1.0) * 100.0))
	if civ.knight_dmg_mult != 1.0:
		parts.append("knights +%d%% damage" % int((civ.knight_dmg_mult - 1.0) * 100.0))
	if civ.knight_hp_mult != 1.0:
		parts.append("knights +%d%% HP" % int((civ.knight_hp_mult - 1.0) * 100.0))
	if civ.train_time_mult != 1.0:
		parts.append("training %d%% faster" % roundi((1.0 - civ.train_time_mult) * 100.0))
	if civ.move_speed_mult != 1.0:
		parts.append("units +%d%% speed" % int((civ.move_speed_mult - 1.0) * 100.0))
	if civ.gather_rate_mult != 1.0:
		parts.append("gathering +%d%%" % int((civ.gather_rate_mult - 1.0) * 100.0))
	if civ.age_cost_mult != 1.0:
		parts.append("ages %d%% cheaper" % roundi((1.0 - civ.age_cost_mult) * 100.0))
	if civ.townhall_hp_mult != 1.0:
		parts.append("town hall +%d%% HP" % int((civ.townhall_hp_mult - 1.0) * 100.0))
	if civ.building_cost_mult != 1.0:
		parts.append("buildings %d%% cheaper" % roundi((1.0 - civ.building_cost_mult) * 100.0))
	if civ.build_speed_mult != 1.0:
		parts.append("construction +%d%% speed" % int((civ.build_speed_mult - 1.0) * 100.0))
	if civ.tower_dmg_mult != 1.0:
		parts.append("towers +%d%% damage" % int((civ.tower_dmg_mult - 1.0) * 100.0))
	if civ.siege_dmg_mult != 1.0:
		parts.append("siege +%d%% vs buildings" % int((civ.siege_dmg_mult - 1.0) * 100.0))
	if civ.start_wood > 0:
		parts.append("+%d starting resources" % civ.start_wood)
	if civ.start_stone > 0:
		parts.append("+%d starting stone" % civ.start_stone)
	return ", ".join(parts) if not parts.is_empty() else "none"


static func _unique_unit_text(civ_id: String) -> String:
	match civ_id:
		"iron_vanguard":
			return "shield-wall infantry, frontal damage reduction, slow."
		"shadow_covenant":
			return "long-range archer, stealth when stationary, bonus vs villagers."
		"arcane_dominion":
			return "knight with a periodic magic burst around its target."
		"architect":
			return "tanky golem, bonus vs buildings, repairs nearby buildings."
	return ""


static func _unique_building_text(civ_id: String) -> String:
	match civ_id:
		"iron_vanguard":
			return "fortified tower; nearby allies take reduced damage."
		"shadow_covenant":
			return "cheap outpost that trains Rangers and hides nearby units."
		"arcane_dominion":
			return "monks train faster and convert from range."
		"architect":
			return "construction-speed and repair aura."
	return ""
