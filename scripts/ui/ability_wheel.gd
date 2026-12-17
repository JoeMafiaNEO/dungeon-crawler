class_name AbilityWheel
extends Control
## FCP Phase 2 (F1(a)): the player's hold-Y ability wheel —
## centre-screen, stick-aimed, release-to-cast. The RTS
## radial (scripts/rts/radial_menu.gd, #295/#310/#316) is a
## mouse surface: cursor-anchored, hover + click through
## _gui_input, slices derived from an RTS selection. Its
## INPUT model does not transfer to a captured-mouse FPS
## context, so this control is new — but its PRESENTATION
## is reused by construction: the same wedge geometry
## (slices from twelve o'clock, clockwise), the same radii,
## and the #316 external full-text pill labels on the wedge
## bisectors (the presentation Jesse passed by eye in #316:
## "Radial labels pass"). Nothing here reads the mouse;
## the owning player feeds it the right-stick vector and
## consumes the release.

const RADIUS := 110.0
const INNER := 34.0
const LABEL_R := RADIUS + 16.0
const LABEL_FONT := 14
const LABEL_H := 18.0
## Stick deflection below this reads as centred (release
## cancels). Above the InputMap look deadzone so a resting
## stick never picks a slice by drift.
const AIM_DEADZONE := 0.35
## Seam guard, in radians. The layout is the radial's
## (slice 0 starts at twelve o'clock), so a stick flicked
## exactly UP lands on the wrap seam: (0,-1).angle() is a
## float32 -PI/2 whose sum with PI/2 comes out a hair
## NEGATIVE, wraps to just under TAU, and would read as
## the LAST slice. A mouse never sits exactly on the seam;
## a stick's cardinal directions always do. The epsilon
## nudges the seam a fraction of a degree clockwise —
## far below stick resolution, decisive only at the seam.
const SEAM_EPS := 0.001

var _slices: Array = []  # [{id, label, signature}]
var _center := Vector2.ZERO
var _aimed := -1


## Open centred on the viewport, clamped so the wheel and
## its widest external label stay on screen (the #316
## clamp, same math as the radial's open_at).
func open_wheel(slices: Array) -> void:
	_slices = slices
	_aimed = -1
	var vp := get_viewport_rect().size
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
		clampf(vp.x / 2.0, mx, maxf(mx, vp.x - mx)),
		clampf(vp.y / 2.0, my, maxf(my, vp.y - my)))
	visible = true
	queue_redraw()


func close_wheel() -> void:
	visible = false
	_slices = []
	_aimed = -1


func is_open() -> bool:
	return visible and not _slices.is_empty()


## Aim the wheel with a stick vector. Returns the aimed
## slice index (-1 = centred / no slice). Slice i spans
## [-PI/2 + i*step, -PI/2 + (i+1)*step) — the radial's
## slice_at angle math, vector form.
func aim_at(vec: Vector2) -> int:
	if _slices.is_empty():
		_aimed = -1
		return -1
	var idx := -1
	if vec.length() >= AIM_DEADZONE:
		var ang := vec.angle() + PI / 2.0
		if ang < 0.0:
			ang += TAU
		ang += SEAM_EPS
		var step := TAU / float(_slices.size())
		idx = int(ang / step) % _slices.size()
	if idx != _aimed:
		_aimed = idx
		queue_redraw()
	return _aimed


func aimed_index() -> int:
	return _aimed


func slice_count() -> int:
	return _slices.size()


## The full text drawn for a slice, shared by the draw
## pass and the layout so both measure the same string
## (#316's rule). The signature slice distinguishes
## itself by colour (gold edge, gold label), not by a
## glyph suffix — the theme font's coverage is not
## guaranteed for ornaments.
func _slice_text(s: Dictionary) -> String:
	return str(s.get("label", ""))


## Label boxes in wheel order, on the wedge bisectors at
## LABEL_R, aligned away from the wheel (#316's layout,
## unchanged): boxes can never overlap each other or clip
## into a neighbour's wedge text.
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
		if i == _aimed:
			col = Color(0.25, 0.45, 0.75, 0.95)
		draw_colored_polygon(pts, col)
		var edge := Color(0.6, 0.75, 0.9, 0.9)
		if bool((_slices[i] as Dictionary).get("signature", false)):
			edge = Color(1.0, 0.85, 0.3, 0.95)
		draw_polyline(pts + PackedVector2Array([pts[0]]), edge, 1.5)
	draw_circle(_center, INNER - 2.0, Color(0.08, 0.1, 0.14, 0.92))
	var font := get_theme_default_font()
	# External labels (#316): a dark pill behind each full
	# label keeps it legible over the 3D world; the aimed
	# slice's label warms (gold for the signature).
	var rects := _label_rects()
	for i in _slices.size():
		var r: Rect2 = rects[i]
		var bg := Color(0.05, 0.07, 0.1, 0.78)
		var col := Color.WHITE
		if bool((_slices[i] as Dictionary).get("signature", false)):
			col = Color(1.0, 0.9, 0.55)
		if i == _aimed:
			bg = Color(0.16, 0.3, 0.5, 0.92)
			col = Color(1.0, 0.95, 0.6)
		draw_rect(r.grow(4.0), bg)
		draw_string(font, Vector2(r.position.x,
			r.position.y + LABEL_H / 2.0 + 5.0),
			_slice_text(_slices[i]),
			HORIZONTAL_ALIGNMENT_LEFT, -1, LABEL_FONT, col)
