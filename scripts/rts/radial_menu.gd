class_name RTSRadialMenu
extends Control
## Issue #295 (RTS F2, spec §2.2): cursor-anchored adaptive
## radial wheel. Slices derive from selection + cursor target;
## the camera owns issuing. Fit-to-screen, no scroll.

const RADIUS := 110.0
const INNER := 34.0
# Issue #316: slice labels render OUTSIDE the wheel on the
# wedge bisector (Jesse: 9-slice in-wedge text failed his
# eye — "Train golem_engineer" at wheel font is ~150 px
# wide in a ~49 px wedge chord, so neighbours overlapped
# and clipped). Anchored at LABEL_R with side-aware
# alignment on a dark backing pill: every label fully
# readable at the full 9-slice count, zero overlap.
const LABEL_R := RADIUS + 16.0
const LABEL_FONT := 14
const LABEL_H := 18.0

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
		# Issue #310: read PRODUCTION itself instead of a
		# hardcoded mirror — the mirror omitted the four civ
		# uniques (spellblade, legionary, golem_engineer,
		# ranger) and could drift again on the next type.
		for t in RTSBuilding.PRODUCTION.get(btype, []):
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


## FCP Phase 4 (F4(a)): control-group slices for the group
## wheel — the same wheel machinery, fed group occupancy
## instead of a selection. counts[i] is group (i + 1)'s live
## member count; the bracket key carries the occupancy, so
## the #316 pill reads "Group 3 [2]" / "Group 4 [empty]".
## Pure derivation, like derive_slices.
static func derive_group_slices(counts: Array) -> Array:
	var out: Array = []
	for i in 9:
		var c := int(counts[i]) if i < counts.size() else 0
		out.append({"id": "group:%d" % (i + 1),
			"label": "Group %d" % (i + 1),
			"key": str(c) if c > 0 else "empty"})
	return out


## Issue #316: the full text drawn for a slice (label +
## hotkey), shared by the draw pass, the label layout and
## the open clamp so all three measure the same string.
func _slice_text(s: Dictionary) -> String:
	var text := str(s.get("label", ""))
	var key := str(s.get("key", ""))
	if key != "":
		text += " [" + key + "]"
	return text


## Issue #316: label boxes in wheel order. Each box sits
## on its wedge bisector at LABEL_R, aligned away from
## the wheel (left/right by bisector sign, centred when
## near-vertical), so boxes can never overlap each other
## or clip into a neighbour's wedge text — there is no
## in-wedge text anymore.
func _label_rects() -> Array:
	var out: Array = []
	if _slices.is_empty():
		return out
	var font := get_theme_default_font()
	var n := _slices.size()
	var step := TAU / float(n)
	for i in n:
		var mid := -PI / 2.0 + step * (float(i) + 0.5)
		var dir := Vector2(cos(mid), sin(mid))
		var anchor := _center + dir * LABEL_R
		var ts := font.get_string_size(_slice_text(_slices[i]),
			HORIZONTAL_ALIGNMENT_LEFT, -1, LABEL_FONT)
		var x := anchor.x - ts.x / 2.0
		if dir.x > 0.01:
			x = anchor.x
		elif dir.x < -0.01:
			x = anchor.x - ts.x
		out.append(Rect2(x, anchor.y - LABEL_H / 2.0,
			ts.x, LABEL_H))
	return out


func open_at(pos: Vector2, slices: Array, queue_count: int) -> void:
	_slices = slices
	_queue_count = queue_count
	var vp := get_viewport_rect().size
	# Fit-to-screen: clamp the wheel fully inside, with
	# room for the external labels (Issue #316) — the
	# widest label sets the horizontal margin.
	var font := get_theme_default_font()
	var max_w := 170.0
	if font != null:
		max_w = 0.0
		for s in _slices:
			max_w = maxf(max_w, font.get_string_size(
				_slice_text(s), HORIZONTAL_ALIGNMENT_LEFT,
				-1, LABEL_FONT).x)
	var mx := LABEL_R + max_w + 8.0
	var my := LABEL_R + LABEL_H / 2.0 + 8.0
	_center = Vector2(
		clampf(pos.x, mx, maxf(mx, vp.x - mx)),
		clampf(pos.y, my, maxf(my, vp.y - my)))
	_hover = -1
	visible = true
	queue_redraw()


## The slice the aim currently rests on (-1 = none) —
## the mouse's hover, driven by the pad cursor on pad
## (FCP Phase 4 reads it for the group wheel's gestures).
func hovered_slice() -> int:
	return _hover


func close() -> void:
	visible = false
	_slices = []


func is_open() -> bool:
	return visible and not _slices.is_empty()


## Slice index for a screen position, -1 = center/outside.
## The +SEAM_EPS on the angle is load-bearing (FCP Phase 4
## found it; the ability wheel's SEAM_EPS lesson one level
## down): Vector2.angle() is float32, so a point exactly
## above the centre sums angle + PI/2 to a hair BELOW zero
## and the wrap below would read the LAST slice — a
## resting pad cursor sits exactly on that line, and a
## mouse can too. The epsilon moves the seam a hair
## clockwise for every caller, mouse and pad alike.
const SEAM_EPS := 0.001

func slice_at(pos: Vector2) -> int:
	if _slices.is_empty():
		return -1
	var d := pos.distance_to(_center)
	if d < INNER or d > RADIUS + 24.0:
		return -1
	var ang := (pos - _center).angle() + PI / 2.0 + SEAM_EPS
	if ang < 0.0:
		ang += TAU
	var step := TAU / float(_slices.size())
	return int(ang / step) % _slices.size()


## FCP Phase 4 (F3(a)): the pad aim — the virtual cursor
## aims the wheel exactly where mouse motion does (hover =
## aim, through the same slice_at; its SEAM_EPS covers the
## resting-cursor-on-the-seam case for both families).
func aim_at(pos: Vector2) -> void:
	if not is_open():
		return
	var h := slice_at(pos)
	if h != _hover:
		_hover = h
		queue_redraw()


## FCP Phase 4 (F3(a)): the pad pick — the click branch of
## _gui_input with the queued flag supplied by the caller
## (the pad's modifier state, where the mouse reads Shift):
## a slice under the cursor emits slice_picked, anywhere
## else dismisses.
func pick_at(pos: Vector2, queued: bool) -> void:
	if not is_open():
		return
	var idx := slice_at(pos)
	if idx >= 0:
		slice_picked.emit(
			str((_slices[idx] as Dictionary).get("id", "")), queued)
	else:
		dismissed.emit()


## FCP Phase 4: the pad dismiss (B) — the same signal a
## click outside the slices emits.
func dismiss() -> void:
	if is_open():
		dismissed.emit()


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
	# Center: queue state.
	draw_circle(_center, INNER - 2.0, Color(0.08, 0.1, 0.14, 0.92))
	var font := get_theme_default_font()
	if _queue_count > 0:
		var text := "Q:" + str(_queue_count)
		var ts := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT,
			-1, 16)
		draw_string(font, _center - Vector2(ts.x / 2.0, -6.0), text,
			HORIZONTAL_ALIGNMENT_LEFT, -1, 16,
			Color(0.5, 1.0, 0.6))
	# Issue #316: external labels (see _label_rects) — a
	# dark pill behind each full label keeps it legible
	# over the 3D world; the hovered slice's label warms.
	var rects := _label_rects()
	for i in _slices.size():
		var r: Rect2 = rects[i]
		var bg := Color(0.05, 0.07, 0.1, 0.78)
		var col := Color.WHITE
		if i == _hover:
			bg = Color(0.16, 0.3, 0.5, 0.92)
			col = Color(1.0, 0.95, 0.6)
		draw_rect(r.grow(4.0), bg)
		draw_string(font, Vector2(r.position.x,
			r.position.y + LABEL_H / 2.0 + 5.0),
			_slice_text(_slices[i]),
			HORIZONTAL_ALIGNMENT_LEFT, -1, LABEL_FONT, col)
