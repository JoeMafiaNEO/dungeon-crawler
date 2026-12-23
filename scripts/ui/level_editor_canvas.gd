class_name LevelEditorCanvas
extends Control
## Issue #313 P2: the level designer's 2D grid canvas — one
## Control, _draw rendering, geometric cell picking, on the
## Deep Tree canvas pattern (cell-space transform: world =
## cell coordinates, zoom = px per cell, wheel zoom-at-cursor,
## drag pan). The editor owns all level state and mutation;
## the canvas renders what it is bound and reports gestures.
##
## Left press/drag paints (the editor applies its current
## tool); with the spawn-zone tool a left drag previews a
## rectangle and commits it on release. Middle/right drag
## pans; the wheel zooms at the cursor.

signal cell_painted(cell: Vector2i)
signal zone_rect_committed(a: Vector2i, b: Vector2i)

var _data: Dictionary = {}
var _unreachable: Array = []
var _reserved: Dictionary = {}
var _cam := Vector2(12, 12)
var _zoom := 24.0
var _painting := false
var _last_paint_cell := Vector2i(-1, -1)
var _panning := false
var _zone_anchor := Vector2i(-1, -1)
var _zone_cursor := Vector2i(-1, -1)
var _fitted := false


func _ready() -> void:
	resized.connect(func() -> void:
		if not _fitted:
			_fitted = true
			fit_view())


func bind(data: Dictionary, unreachable: Array,
		reserved: Dictionary) -> void:
	_data = data
	_unreachable = unreachable
	_reserved = reserved
	queue_redraw()


func grid_size() -> int:
	return int(_data.get("grid_size", 0))


func fit_view() -> void:
	var n := grid_size()
	if n <= 0 or size.x <= 0.0:
		return
	_fitted = true
	_zoom = minf(size.x, size.y) / float(n) * 0.96
	_cam = Vector2(n, n) * 0.5
	queue_redraw()


func _c2s(c: Vector2) -> Vector2:
	return (c - _cam) * _zoom + size * 0.5


func _s2c(p: Vector2) -> Vector2:
	return (p - size * 0.5) / _zoom + _cam


func cell_at_screen(p: Vector2) -> Vector2i:
	var c := _s2c(p)
	return Vector2i(int(floor(c.x)), int(floor(c.y)))


func _gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP and mb.pressed:
			_zoom_at(mb.position, 1.12)
			accept_event()
		elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN and mb.pressed:
			_zoom_at(mb.position, 1.0 / 1.12)
			accept_event()
		elif mb.button_index == MOUSE_BUTTON_LEFT:
			var cell := cell_at_screen(mb.position)
			if mb.pressed:
				if _zone_tool_active():
					_zone_anchor = cell
					_zone_cursor = cell
					queue_redraw()
				else:
					_painting = true
					_last_paint_cell = cell
					cell_painted.emit(cell)
			else:
				if _zone_anchor.x >= 0:
					zone_rect_committed.emit(_zone_anchor, cell)
					_zone_anchor = Vector2i(-1, -1)
					_zone_cursor = Vector2i(-1, -1)
					queue_redraw()
				_painting = false
			accept_event()
		elif mb.button_index in [MOUSE_BUTTON_MIDDLE, MOUSE_BUTTON_RIGHT]:
			_panning = mb.pressed
			accept_event()
	elif event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		if _panning:
			_cam -= mm.relative / _zoom
			queue_redraw()
			accept_event()
		elif _zone_anchor.x >= 0:
			_zone_cursor = cell_at_screen(mm.position)
			queue_redraw()
			accept_event()
		elif _painting:
			var cell := cell_at_screen(mm.position)
			if cell != _last_paint_cell:
				_last_paint_cell = cell
				cell_painted.emit(cell)
			accept_event()


func _zone_tool_active() -> bool:
	var ed := get_parent()
	return ed != null and ed.has_method("current_tool") \
		and str(ed.call("current_tool")) == "spawn_zone"


func _zoom_at(screen: Vector2, factor: float) -> void:
	var before := _s2c(screen)
	_zoom = clampf(_zoom * factor, 4.0, 72.0)
	_cam += before - _s2c(screen)
	queue_redraw()


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, size), Color(0.07, 0.07, 0.08))
	var n := grid_size()
	if n <= 0:
		return
	var font := get_theme_default_font()
	# Cells.
	for cz in n:
		for cx in n:
			var ch := DesignedLevel.cell_char(_data, cx, cz)
			var col := Color(0.23, 0.25, 0.20)
			match ch:
				"#":
					col = Color(0.42, 0.38, 0.33)
				"P", "R", "C":
					col = Color(0.36, 0.30, 0.22)
				"m":
					col = Color(0.45, 0.22, 0.16)
				"b":
					col = Color(0.38, 0.18, 0.42)
			var tl := _c2s(Vector2(cx, cz))
			draw_rect(Rect2(tl, Vector2(_zoom, _zoom)), col)
			if ch in ["P", "R", "C"]:
				draw_string(font, tl + Vector2(3, _zoom - 4), ch,
					HORIZONTAL_ALIGNMENT_LEFT, -1, 12,
					Color(0.9, 0.85, 0.7))
	# Spawn-safety tint: cells inside the 8 m radius of a
	# capacity point (display only — the validator owns the rule).
	var cap := DesignedLevel.capacity_points(_data)
	if not cap.is_empty():
		var half := float(n) * 2.0 * 0.5
		for cz in n:
			for cx in n:
				var w := Vector3((float(cx) + 0.5) * 2.0 - half, 0,
					(float(cz) + 0.5) * 2.0 - half)
				for cp in cap:
					if w.distance_to(cp) \
							< DesignedLevel.MOB_SAFETY_RADIUS:
						var tl := _c2s(Vector2(cx, cz))
						draw_rect(Rect2(tl, Vector2(_zoom, _zoom)),
							Color(0.3, 0.5, 0.8, 0.16))
						break
	# Reserved footprints: locked overlay (unpaintable).
	for cell in _reserved:
		var c: Vector2i = cell
		var tl := _c2s(Vector2(c))
		var kind := str(_reserved[cell])
		var col := Color(1.0, 0.75, 0.2, 0.30) \
			if kind == "annex" else Color(0.2, 0.8, 0.9, 0.30)
		draw_rect(Rect2(tl, Vector2(_zoom, _zoom)), col)
		draw_rect(Rect2(tl, Vector2(_zoom, _zoom)),
			Color(0.2, 0.8, 0.9, 0.7) if kind == "transfer"
			else Color(1.0, 0.75, 0.2, 0.5), false, 1.0)
	# Unreachable highlight (the validator's own flood set).
	for cell in _unreachable:
		var c: Vector2i = cell
		var tl := _c2s(Vector2(c))
		draw_rect(Rect2(tl, Vector2(_zoom, _zoom)),
			Color(1.0, 0.15, 0.1, 0.38))
		draw_line(tl + Vector2(2, 2),
			tl + Vector2(_zoom - 2, _zoom - 2),
			Color(1, 0.2, 0.15), 1.5)
		draw_line(tl + Vector2(_zoom - 2, 2),
			tl + Vector2(2, _zoom - 2), Color(1, 0.2, 0.15), 1.5)
	# Spawn zone outline + capacity points.
	var zone: Variant = _data.get("spawn_zone", {})
	if zone is Dictionary and not (zone as Dictionary).is_empty():
		var z := zone as Dictionary
		var tl := _c2s(Vector2(int(z.get("x", 0)), int(z.get("z", 0))))
		var br := _c2s(Vector2(int(z.get("x", 0)) + int(z.get("w", 0)),
			int(z.get("z", 0)) + int(z.get("h", 0))))
		draw_rect(Rect2(tl, br - tl), Color(1, 0.9, 0.2), false, 2.0)
	for i in cap.size():
		var wp: Vector3 = cap[i]
		var half2 := float(n) * 2.0 * 0.5
		var cellf := Vector2((wp.x + half2) / 2.0,
			(wp.z + half2) / 2.0)
		var ctr := _c2s(cellf)
		draw_circle(ctr, 4.0, Color(1, 0.9, 0.2))
		draw_string(font, ctr + Vector2(6, -4), str(i + 1),
			HORIZONTAL_ALIGNMENT_LEFT, -1, 11, Color(1, 0.9, 0.2))
	# Zone-drag preview.
	if _zone_anchor.x >= 0:
		var a := Vector2(mini(_zone_anchor.x, _zone_cursor.x),
			mini(_zone_anchor.y, _zone_cursor.y))
		var b := Vector2(maxi(_zone_anchor.x, _zone_cursor.x) + 1,
			maxi(_zone_anchor.y, _zone_cursor.y) + 1)
		draw_rect(Rect2(_c2s(a), _c2s(b) - _c2s(a)),
			Color(1, 0.9, 0.2, 0.8), false, 2.0)
	# Markers: exit, keys, props.
	var ec := DesignedLevel.exit_cell(_data)
	if ec.x >= 0:
		_marker(ec, "EXIT", Color(0.3, 1.0, 0.4), font)
	for kc in DesignedLevel.key_cells(_data):
		_marker(kc, "KEY", Color(1.0, 0.85, 0.2), font)
	for pp in DesignedLevel.prop_placements(_data):
		var pc: Vector2i = pp["cell"]
		_marker(pc, str(pp["type"]).substr(0, 2).to_upper(),
			Color(0.75, 0.75, 0.8), font)


func _marker(cell: Vector2i, text: String, col: Color,
		font: Font) -> void:
	var tl := _c2s(Vector2(cell))
	draw_rect(Rect2(tl + Vector2(1, 1), Vector2(_zoom - 2, _zoom - 2)),
		col, false, 2.0)
	var fs := 10 if _zoom >= 18.0 else 8
	draw_string(font, tl + Vector2(2, _zoom - 3), text,
		HORIZONTAL_ALIGNMENT_LEFT, -1, fs, col)
