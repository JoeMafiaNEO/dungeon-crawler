class_name RTSRadialMenu
extends Control
## Issue #295 (RTS F2, spec §2.2): cursor-anchored adaptive
## radial wheel. Slices derive from selection + cursor target;
## the camera owns issuing. Fit-to-screen, no scroll.

const RADIUS := 110.0
const INNER := 34.0

var _slices: Array = []  # [{id, label, key}]
var _center := Vector2.ZERO
var _queue_count := 0
var _hover := -1

signal slice_picked(id: String, queued: bool)
signal dismissed


## Pure derivation. kinds: unit types in the selection
## (or ["building:<type>"]); cursor: enemy/node/building/
## ground/market/construction. Returns slice dictionaries
## in wheel order, context slice first.
static func derive_slices(kinds: Array, cursor: String) -> Array:
	var out: Array = []
	var add := func(id: String, label: String, key: String) -> void:
		for s in out:
			if str((s as Dictionary).get("id", "")) == id:
				return
		out.append({"id": id, "label": label, "key": key})
	# Single-building selection (group slices land with F3).
	if kinds.size() == 1 and str(kinds[0]).begins_with("building:"):
		var btype := str(kinds[0]).substr(9)
		# Issue #298 (F6): production mirrors RTSBuilding.
		# PRODUCTION (queue_unit enforces civ/age gates).
		var production := {
			"town_hall": ["villager", "knight", "scout_cavalry",
				"lancer", "engineer"],
			"barracks": ["spearman", "swordsman", "pikeman",
				"berserker", "standard_bearer", "war_hound"],
			"archery_range": ["archer", "crossbowman",
				"javelin_thrower"],
			"market": ["trade_cart"],
			"siege_workshop": ["catapult", "ram", "ballista",
				"trebuchet", "siege_tower"],
			"monastery": ["monk", "medic", "battle_mage"],
			"dock": ["fishing_ship", "war_galley",
				"transport_ship", "fire_ship"],
			"hideout": ["ranger", "berserker"],
			"spire": ["monk", "medic", "battle_mage"],
		}
		for t in production.get(btype, []):
			add.call("train:" + str(t), "Train " + str(t), "")
		add.call("rally", "Rally", "Y")
		return out
	var has_villager := kinds.has("villager")
	var has_monk := kinds.has("monk")
	var has_cart := kinds.has("trade_cart")
	# Issue #298 (F6): support/carrier slices.
	var has_medic := kinds.has("medic")
	var has_engineer := kinds.has("engineer")
	var has_carrier := kinds.has("siege_tower") \
		or kinds.has("transport_ship")
	var has_military := false
	for k in kinds:
		if not str(k) in ["villager", "monk", "trade_cart",
				"fishing_ship", "medic", "engineer",
				"siege_tower", "transport_ship"]:
			has_military = true
	# Cursor-context slice first (matches right-click
	# precedence outcomes, pin (ii)).
	match cursor:
		"enemy":
			if has_monk and not has_military and not has_villager:
				add.call("convert", "Convert", "C")
			else:
				add.call("attack", "Attack", "T")
		"node":
			if has_villager:
				add.call("gather", "Gather", "G")
		"construction":
			if has_villager or has_engineer:
				add.call("build", "Build", "U")
		"building":
			if has_villager or has_engineer:
				add.call("repair", "Repair", "R")
		"friendly":
			if has_medic:
				add.call("heal", "Heal", "E")
			elif has_military:
				add.call("board", "Board", "B")
		"market":
			if has_cart:
				add.call("trade", "Trade", "E")
		"ground":
			add.call("move", "Move", "M")
			if has_military:
				add.call("attack_move", "Attack-Move", "A")
	# Selection set (common subset for mixed).
	add.call("move", "Move", "M")
	if has_military and not has_villager and not has_monk:
		add.call("attack_move", "Attack-Move", "A")
		add.call("attack", "Attack", "T")
	if has_villager and not has_military and not has_monk:
		add.call("gather", "Gather", "G")
		add.call("build", "Build", "U")
		add.call("repair", "Repair", "R")
	if has_engineer and not has_military:
		add.call("repair", "Repair", "R")
		add.call("build", "Build", "U")
	if has_medic and not has_military:
		add.call("heal", "Heal", "E")
	if has_carrier:
		add.call("unload", "Unload", "U")
	if has_monk and not has_military and not has_villager:
		add.call("convert", "Convert", "C")
	add.call("hold", "Hold", "H")
	return out


func open_at(pos: Vector2, slices: Array, queue_count: int) -> void:
	_slices = slices
	_queue_count = queue_count
	var vp := get_viewport_rect().size
	# Fit-to-screen: clamp the wheel fully inside.
	_center = Vector2(
		clampf(pos.x, RADIUS + 4.0, maxf(RADIUS + 4.0, vp.x - RADIUS - 4.0)),
		clampf(pos.y, RADIUS + 4.0, maxf(RADIUS + 4.0, vp.y - RADIUS - 4.0)))
	_hover = -1
	visible = true
	queue_redraw()


func close() -> void:
	visible = false
	_slices = []


func is_open() -> bool:
	return visible and not _slices.is_empty()


## Slice index for a screen position, -1 = center/outside.
func slice_at(pos: Vector2) -> int:
	if _slices.is_empty():
		return -1
	var d := pos.distance_to(_center)
	if d < INNER or d > RADIUS + 24.0:
		return -1
	var ang := (pos - _center).angle() + PI / 2.0
	if ang < 0.0:
		ang += TAU
	var step := TAU / float(_slices.size())
	return int(ang / step) % _slices.size()


func _gui_input(event: InputEvent) -> void:
	if not is_open():
		return
	if event is InputEventMouseMotion:
		var h := slice_at(event.position)
		if h != _hover:
			_hover = h
			queue_redraw()
	if event is InputEventMouseButton and event.pressed:
		var idx := slice_at(event.position)
		if idx >= 0:
			slice_picked.emit(
				str((_slices[idx] as Dictionary).get("id", "")),
				Input.is_key_pressed(KEY_SHIFT))
		else:
			dismissed.emit()
		accept_event()


func _draw() -> void:
	if _slices.is_empty():
		return
	var n := _slices.size()
	var step := TAU / float(n)
	for i in n:
		var a0 := -PI / 2.0 + step * float(i)
		var a1 := a0 + step
		var pts := PackedVector2Array()
		var seg := 12
		for j in seg + 1:
			var a := lerpf(a0, a1, float(j) / float(seg))
			pts.append(_center + Vector2(cos(a), sin(a)) * RADIUS)
		for j in seg + 1:
			var a := lerpf(a1, a0, float(j) / float(seg))
			pts.append(_center + Vector2(cos(a), sin(a)) * INNER)
		var col := Color(0.12, 0.16, 0.22, 0.88)
		if i == _hover:
			col = Color(0.25, 0.45, 0.75, 0.95)
		draw_colored_polygon(pts, col)
		draw_polyline(pts + PackedVector2Array([pts[0]]),
			Color(0.6, 0.75, 0.9, 0.9), 1.5)
		var mid := (a0 + a1) / 2.0
		var lp := _center + Vector2(cos(mid), sin(mid)) \
			* ((RADIUS + INNER) / 2.0)
		var s: Dictionary = _slices[i]
		var text := str(s.get("label", ""))
		var key := str(s.get("key", ""))
		if key != "":
			text += " [" + key + "]"
		var font := get_theme_default_font()
		var ts := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT,
			-1, 14)
		draw_string(font, lp - Vector2(ts.x / 2.0, -5.0), text,
			HORIZONTAL_ALIGNMENT_LEFT, -1, 14, Color.WHITE)
	# Center: queue state.
	draw_circle(_center, INNER - 2.0, Color(0.08, 0.1, 0.14, 0.92))
	if _queue_count > 0:
		var font := get_theme_default_font()
		var text := "Q:" + str(_queue_count)
		var ts := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT,
			-1, 16)
		draw_string(font, _center - Vector2(ts.x / 2.0, -6.0), text,
			HORIZONTAL_ALIGNMENT_LEFT, -1, 16,
			Color(0.5, 1.0, 0.6))
