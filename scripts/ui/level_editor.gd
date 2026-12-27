class_name LevelEditor
extends Control
## Issue #313 P2: the level designer (spec §5) — shell, 2D
## canvas, categorized palette, budget meters, spawn tools,
## reserved-footprint overlay, live validation with the
## unreachable highlight, local save/load/delete, and the
## test-play gate + harness. The Warlord editor's shape
## throughout: working data is a plain Dictionary, every tool
## mutates then _after_edit() revalidates and refreshes.
##
## Jesse's ruling (2026-12-23) shapes the palette: the author
## paints WHERE — layout, player spawn, exit, keys, props,
## mob spawn areas and the boss spawn area. There is NO mob
## palette and NO loot palette: mob cap/type/tier and loot
## distribution are the Director's, exactly as on generated
## floors. The budget readout shows the one cap that still
## gates authored content (props) plus the Director's
## PROPOSED budget parameters, display-only.
##
## Publish (§5.5, P3) opens the publish panel: the
## LevelPublisher flow (create + update-existing on the
## stored file_id, real preview render, TOS agreement path,
## failure reasons, the hintergald-level tag) behind the
## same validation gate as save and test-play. Test-play
## (§5.4) stashes the working level, sets DesignedLevel's
## pending seam, and stamps the dungeon's building context
## (the Warlord playtest shape) — returning to this scene
## restores the stash byte for byte, and no run save is ever
## written (no run vars are stamped).

const DL := preload("res://scripts/dungeon/designed_level.gd")
const PUB := preload("res://scripts/ui/level_publisher.gd")
const DUNGEON_SCENE := "res://scenes/dungeon/dungeon.tscn"
const MENU_SCENE := "res://scenes/ui/main_menu.tscn"
const SIZES: Array[int] = [24, 32, 40, 48, 64]
const TOOL_CHARS := {"floor": ".", "solid": "#", "pillar": "P",
	"rubble": "R", "crate": "C", "mob_zone": "m",
	"boss_area": "b"}
const TOOL_CATEGORY := {"floor": "walls", "solid": "walls",
	"pillar": "walls", "rubble": "walls", "crate": "walls",
	"mob_zone": "zones", "boss_area": "zones", "prop": "props",
	"spawn_zone": "spawns", "spawn_point": "spawns",
	"exit": "special", "key": "special", "erase": "special"}

static var _test_stash: Dictionary = {}
static var _test_stash_active: bool = false

var _level: Dictionary = {}
var _tool: String = "floor"
var _prop_type: String = "rock"
var _restored_from_test: bool = false

var _name_edit: LineEdit
var _role_opt: OptionButton
var _theme_opt: OptionButton
var _size_opt: OptionButton
var _load_opt: OptionButton
var _canvas: LevelEditorCanvas
var _readout: Label
var _status: Label
var _meters: Label
var _pages: Dictionary = {}
var _tool_buttons: Dictionary = {}
var _cat_buttons: Dictionary = {}
var _confirm: ConfirmationDialog
var _pending_save_name: String = ""
var _confirm_action: String = ""
var _publisher: LevelPublisher
var _saved_path: String = ""
var _pub_panel: PanelContainer
var _pub_preview: TextureRect
var _pub_item_label: Label
var _pub_tags_label: Label
var _pub_status: Label
var _pub_go_btn: Button
var _pub_agree_btn: Button
var _pub_retry_btn: Button
var _pub_page_btn: Button


func _ready() -> void:
	_build_ui()
	if _test_stash_active:
		_level = _test_stash.duplicate(true)
		_test_stash = {}
		_test_stash_active = false
		_restored_from_test = true
		_sync_top_bar()
		_after_edit()
		_note("Returned from test-play — the level is unchanged.")
	else:
		new_level(24, "top", "city")
	_canvas.call_deferred("fit_view")


# --- Working-level state (the suite drives these) ---

func level_dict() -> Dictionary:
	return _level.duplicate(true)


func level_hash() -> String:
	return DL.content_hash(_level)


func validation_error() -> String:
	return DL.validate(_level)


func validation_errors() -> Array:
	return DL.validate_all(_level)


func unreachable_cells() -> Array:
	return DL.unreachable_floor_cells(_level)


func current_tool() -> String:
	return _tool


func new_level(size: int, role: String, theme: String) -> void:
	var rows: Array = []
	for cz in size:
		var r := ""
		for cx in size:
			r += "#" if (cx == 0 or cz == 0 or cx == size - 1
				or cz == size - 1) else "."
		rows.append(r)
	_level = {
		"format_version": DL.FORMAT_VERSION,
		"title": "Untitled Level",
		"author_name": "",
		"theme_family": theme,
		"floor_role": role,
		"grid_size": size,
		"cell_size": 2.0,
		"grid": rows,
		"keys": [],
		"placements": {"props": []},
	}
	_saved_path = ""
	_sync_top_bar()
	_after_edit()
	if _canvas != null:
		_canvas.call_deferred("fit_view")


func set_level_title(t: String) -> void:
	_level["title"] = t
	if _name_edit != null and _name_edit.text != t:
		_name_edit.text = t
	_after_edit()


func set_role(role: String) -> void:
	_level["floor_role"] = role
	if role != "ground":
		_level.erase("exit")
	_after_edit()


func set_theme_family(theme: String) -> void:
	_level["theme_family"] = theme
	_after_edit()


func set_tool(tool: String) -> void:
	_tool = tool
	if _tool_buttons.has(tool):
		(_tool_buttons[tool] as Button).button_pressed = true
	_select_category(str(TOOL_CATEGORY.get(tool, "walls")))


func set_prop_type(t: String) -> void:
	_prop_type = t
	set_tool("prop")


# --- Geometry sets the tools answer to ---

## Reserved = unpaintable: the border ring, the annex row,
## the transfer footprints, and the spawn capacity cells
## (§5.3 — rendered as the locked overlay by the canvas).
func reserved_cells() -> Dictionary:
	var out: Dictionary = {}
	var n := int(_level.get("grid_size", 0))
	if n <= 0:
		return out
	for c in n:
		out[Vector2i(c, 0)] = "border"
		out[Vector2i(c, n - 1)] = "border"
		out[Vector2i(0, c)] = "border"
		out[Vector2i(n - 1, c)] = "border"
	for cx in range(1, n - 1):
		out[Vector2i(cx, 1)] = "annex"
	for spot in DL.transfer_spots(_level):
		out[spot["cell"]] = "transfer"
	for c in DL.capacity_cells(_level):
		out[c] = "spawn"
	return out


func _claimed_cells() -> Dictionary:
	var out: Dictionary = {}
	var ec := DL.exit_cell(_level)
	if ec.x >= 0:
		out[ec] = "the exit"
	for kc in DL.key_cells(_level):
		out[kc] = "a key"
	for pp in DL.prop_placements(_level):
		out[pp["cell"]] = "a prop placement"
	return out


func _placement_block(cell: Vector2i, reserved: Dictionary,
		claimed: Dictionary) -> String:
	var n := int(_level.get("grid_size", 0))
	if cell.x < 0 or cell.y < 0 or cell.x >= n or cell.y >= n:
		return "outside the grid"
	if reserved.has(cell):
		return "reserved (%s)" % str(reserved[cell])
	if DL.cell_char(_level, cell.x, cell.y) != ".":
		return "not on floor"
	if claimed.has(cell):
		return "already claimed by %s" % str(claimed[cell])
	return ""


# --- Tools (every committed edit lands in _after_edit) ---

func paint_cell(cell: Vector2i) -> void:
	if TOOL_CHARS.has(_tool):
		_paint_char(cell, str(TOOL_CHARS[_tool]))
	elif _tool == "prop":
		_place_prop(cell)
	elif _tool == "exit":
		_place_exit(cell)
	elif _tool == "key":
		_place_key(cell)
	elif _tool == "spawn_point":
		add_spawn_point(cell)
	elif _tool == "erase":
		erase_at(cell)


func _paint_char(cell: Vector2i, ch: String) -> void:
	var n := int(_level.get("grid_size", 0))
	if cell.x < 0 or cell.y < 0 or cell.x >= n or cell.y >= n:
		return
	var reserved := reserved_cells()
	if reserved.has(cell):
		_note("Cell %d,%d is reserved (%s) — it cannot be painted."
			% [cell.x, cell.y, str(reserved[cell])])
		return
	if ch == "b" and str(_level.get("floor_role", "")) != "top":
		_note("The boss spawn area is top-floor only.")
		return
	_set_char(cell, ch)
	_after_edit()


func _set_char(cell: Vector2i, ch: String) -> void:
	var rows: Array = (_level["grid"] as Array).duplicate()
	var row := str(rows[cell.y])
	rows[cell.y] = row.substr(0, cell.x) + ch + row.substr(cell.x + 1)
	_level["grid"] = rows


## The live props array of the working level, creating the
## placements structure when a fix-up-loaded level lacks it.
func _props_array(create: bool) -> Array:
	var pl: Variant = _level.get("placements", {})
	if not (pl is Dictionary):
		if not create:
			return []
		pl = {}
		_level["placements"] = pl
	var props: Variant = (pl as Dictionary).get("props", [])
	if not (props is Array):
		if not create:
			return []
		props = []
		(pl as Dictionary)["props"] = props
	return props


func _place_prop(cell: Vector2i) -> void:
	if _prop_type not in DL.PROP_TYPES:
		_note("Unknown prop type %s." % _prop_type)
		return
	var block := _placement_block(cell, reserved_cells(),
		_claimed_cells())
	if block != "":
		_note("Cannot place a prop at %d,%d: %s."
			% [cell.x, cell.y, block])
		return
	if DL.prop_placements(_level).size() + 1 > DL.PROP_COUNT_CAP:
		_note("Prop cap reached (%d) — the placement is refused."
			% DL.PROP_COUNT_CAP)
		return
	_props_array(true).append(
		{"type": _prop_type, "cell": [cell.x, cell.y], "rot": 0.0})
	_after_edit()


func _place_exit(cell: Vector2i) -> void:
	if str(_level.get("floor_role", "")) != "ground":
		_note("The exit is ground-floor only.")
		return
	var claimed := _claimed_cells()
	claimed.erase(DL.exit_cell(_level))
	var block := _placement_block(cell, reserved_cells(), claimed)
	if block != "":
		_note("Cannot place the exit at %d,%d: %s."
			% [cell.x, cell.y, block])
		return
	_level["exit"] = [cell.x, cell.y]
	_after_edit()


func _place_key(cell: Vector2i) -> void:
	var keys: Array = _level.get("keys", [])
	if keys.size() >= 2:
		_note("A design carries exactly 2 keys — erase one first.")
		return
	var block := _placement_block(cell, reserved_cells(),
		_claimed_cells())
	if block != "":
		_note("Cannot place a key at %d,%d: %s."
			% [cell.x, cell.y, block])
		return
	var nk: Array = keys.duplicate()
	nk.append([cell.x, cell.y])
	_level["keys"] = nk
	_after_edit()


func erase_at(cell: Vector2i) -> void:
	var changed := false
	if _level.has("exit") and DL.exit_cell(_level) == cell:
		_level.erase("exit")
		changed = true
	elif DL.key_cells(_level).has(cell):
		var nk: Array = []
		for kc in DL.key_cells(_level):
			if kc != cell:
				nk.append([kc.x, kc.y])
		_level["keys"] = nk
		changed = true
	else:
		var props: Array = _props_array(false)
		var pi := -1
		for i in props.size():
			if (props[i] as Dictionary).get("cell", []) == [cell.x, cell.y]:
				pi = i
				break
		if pi >= 0:
			props.remove_at(pi)
			changed = true
		elif _level.has("spawn_points"):
			var pts: Array = (_level["spawn_points"] as Array).duplicate()
			var si := pts.find([cell.x, cell.y])
			if si >= 0:
				pts.remove_at(si)
				_level["spawn_points"] = pts
				changed = true
		if not changed:
			var reserved := reserved_cells()
			if reserved.has(cell):
				_note("Cell %d,%d is reserved (%s) — it cannot be erased."
					% [cell.x, cell.y, str(reserved[cell])])
				return
			if DL.cell_char(_level, cell.x, cell.y) != ".":
				_set_char(cell, ".")
				changed = true
	if changed:
		_after_edit()


## Spawn-zone tool commit: the dragged rectangle becomes the
## player spawn zone; explicit points are cleared (mode
## switch — the zone and the points are two shapes of one
## spec, §5.2).
func commit_spawn_zone(a: Vector2i, b: Vector2i) -> void:
	var n := int(_level.get("grid_size", 0))
	var x0 := clampi(mini(a.x, b.x), 0, n - 1)
	var z0 := clampi(mini(a.y, b.y), 0, n - 1)
	var x1 := clampi(maxi(a.x, b.x), 0, n - 1)
	var z1 := clampi(maxi(a.y, b.y), 0, n - 1)
	_level["spawn_zone"] = {"x": x0, "z": z0,
		"w": x1 - x0 + 1, "h": z1 - z0 + 1}
	_level.erase("spawn_points")
	_after_edit()


## Spawn-point tool: at most 12 points — the 13th is refused
## (the Warlord place_start precedent). The first point
## switches the spec from zone mode to points mode.
func add_spawn_point(cell: Vector2i) -> void:
	var pts: Array = []
	if _level.has("spawn_points"):
		pts = (_level["spawn_points"] as Array).duplicate()
	elif _level.has("spawn_zone"):
		_level.erase("spawn_zone")
		_note("Switched to individual spawn points (zone cleared).")
	if pts.size() >= DL.SPAWN_CAPACITY:
		_note("Spawn capacity is %d points — the 13th is refused."
			% DL.SPAWN_CAPACITY)
		return
	if pts.has([cell.x, cell.y]):
		_note("A spawn point already stands at %d,%d."
			% [cell.x, cell.y])
		return
	var block := _placement_block(cell, reserved_cells(),
		_claimed_cells())
	if block != "":
		_note("Cannot place a spawn point at %d,%d: %s."
			% [cell.x, cell.y, block])
		return
	pts.append([cell.x, cell.y])
	_level["spawn_points"] = pts
	_after_edit()


# --- Save / load / delete (local files; Workshop publish is
# the publish panel's flow — #313 P3/P4/P5 all landed) ---

## Filename-safe form of a player-chosen name (Warlord shape).
static func sanitize_name(raw: String) -> String:
	var out := ""
	for i in raw.length():
		var ch := raw[i]
		if (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z") \
				or (ch >= "0" and ch <= "9") or ch == "_" or ch == "-":
			out += ch
		elif ch == " ":
			out += "_"
	return out


## "" = saved. An invalid level refuses with the validator's
## named rule; an existing file refuses with "exists" unless
## overwrite (the UI confirms — no silent overwrite).
func save_level(display_name: String, overwrite: bool) -> String:
	var err := DL.validate(_level)
	if err != "":
		return err
	var fname := sanitize_name(display_name)
	if fname == "":
		return "name must contain a letter or digit"
	var path := DL.USER_DIR + "/" + fname + ".json"
	if FileAccess.file_exists(path) and not overwrite:
		return "exists"
	if not DirAccess.dir_exists_absolute(DL.USER_DIR):
		DirAccess.make_dir_recursive_absolute(DL.USER_DIR)
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return "could not write " + path
	f.store_string(DL.canonical_json(_level))
	f.close()
	_saved_path = path
	_refresh_load_list()
	return ""


## Load a level file into the editor. Parseable levels load
## even when invalid (the fix-up path — the readout names the
## failures); unparseable files are refused. The runtime's
## validated path stays DesignedLevel.load_local. "" = loaded.
func load_level(path: String) -> String:
	if not FileAccess.file_exists(path):
		return "level file not found: %s" % path
	var parsed := DL.parse_level(FileAccess.get_file_as_string(path))
	if not bool(parsed.get("ok", false)):
		return str(parsed.get("error", "unparseable"))
	_level = (parsed["data"] as Dictionary).duplicate(true)
	_saved_path = path
	_sync_top_bar()
	_after_edit()
	if _canvas != null:
		_canvas.call_deferred("fit_view")
	return ""


## Delete a saved level file. "" = deleted.
func delete_level(path: String) -> String:
	if not FileAccess.file_exists(path):
		return "no such file"
	var r := "" if DirAccess.remove_absolute(path) == OK \
		else "delete failed"
	if r == "":
		_refresh_load_list()
	return r


func list_local_levels() -> Array:
	var out: Array = []
	var dir := DirAccess.open(DL.USER_DIR)
	if dir != null:
		for fname in dir.get_files():
			if fname.ends_with(".json"):
				out.append(DL.USER_DIR + "/" + fname)
	out.sort()
	return out


# --- Test-play (§5.4: gate + harness) ---

## Gate + stash + stamp, no scene change (launch_test_play
## does that, so the suite can drive the preparation). An
## invalid level cannot test-play: the gate fires with the
## validator's named rule. A valid level stashes its bytes,
## sets the pending seam, and stamps a deterministic playable
## building's context at the floor the design's role serves.
func prepare_test_play() -> String:
	var err := DL.validate(_level)
	if err != "":
		return err
	var found := _find_test_building()
	if str(found.get("key", "")) == "":
		return "no playable building found for test-play"
	_test_stash = _level.duplicate(true)
	_test_stash_active = true
	DL.set_pending(_level)
	var ds = load("res://scripts/dungeon/dungeon.gd")
	ds.set("revealed", true)
	ds.set("act1_step", 5)
	ds.set("floor_key", str(found["key"]))
	ds.set("floor_index", int(found["floor_index"]))
	ds.set("act2_context", "building")
	ds.set("home_anchor", {})
	return ""


func launch_test_play() -> String:
	var err := prepare_test_play()
	if err != "":
		return err
	get_tree().change_scene_to_file(DUNGEON_SCENE)
	return ""


# --- Publish (§5.5: gate + flow, from the same screen) ---

## The local identity the stored Workshop file_id hangs on:
## the level's saved file when it has one, else the filename
## Save would write for its title (the editor's own save
## identity — sanitize_name of the name edit, which the title
## drives).
func publish_key() -> String:
	if _saved_path != "":
		return _saved_path.get_file()
	return sanitize_name(str(_level.get("title", ""))) + ".json"


## The publish entry point (the panel's button calls this;
## the suite drives it directly). "" = the flow started —
## the LevelPublisher gate refuses an invalid level with the
## validator's named rule, exactly as save and test-play.
func publish_level() -> String:
	if _publisher == null:
		return "the publisher is not ready"
	return _publisher.publish(_level, publish_key())


func publish_state() -> String:
	return _publisher.state if _publisher != null else "idle"


func publish_status() -> String:
	return _publisher.status_message if _publisher != null else ""


func publish_retry() -> String:
	if _publisher == null:
		return "the publisher is not ready"
	return _publisher.retry_publish()


func publish_open_agreement() -> void:
	if _publisher != null:
		_publisher.open_agreement()


## Inject the UGC surface (the suite's fake; production
## leaves the publisher on its Steam adapter).
func set_publish_surface(s: Object) -> void:
	if _publisher != null:
		_publisher.set_surface(s)


func open_publish_panel() -> void:
	if _pub_panel == null:
		return
	var stored := PUB.stored_file_id(publish_key())
	_pub_item_label.text = str(_level.get("title", "")) \
		+ ("\nWorkshop item %d — re-publish updates it."
			% stored if stored > 0
			else "\nNot yet published — this creates the Workshop item.")
	_pub_go_btn.text = "Update Workshop Item" if stored > 0 \
		else "Publish to Workshop"
	# The tags line names what will actually be submitted
	# for THIS level: the family tag plus its Amendment 3
	# claim tags (the publisher's own builder).
	_pub_tags_label.text = "Tags: " \
		+ ", ".join(PackedStringArray(PUB.tags_for(_level))) \
		+ "\nVisibility: Public"
	var img := PUB.render_preview(_level)
	if img != null:
		_pub_preview.texture = ImageTexture.create_from_image(img)
	if _publisher.state != "idle":
		_pub_status.text = _publisher.status_message
	elif validation_error() == "":
		_pub_status.text = "Ready to publish."
	else:
		_pub_status.text = "This level is invalid — publishing is gated on the same validation as Save and Test-Play. Fix the problems in the readout first."
	_refresh_publish_buttons()
	_pub_panel.visible = true


func _refresh_publish_buttons() -> void:
	if _pub_panel == null or _publisher == null:
		return
	var st := _publisher.state
	_pub_go_btn.disabled = st == "creating" or st == "submitting"
	_pub_agree_btn.visible = st == "agreement"
	_pub_retry_btn.visible = (st == "agreement" or st == "failed") \
		and _publisher.active_file_id > 0
	_pub_page_btn.visible = _publisher.active_file_id > 0 \
		and (st == "published" or st == "agreement")


func _on_publish_state(st: String, msg: String) -> void:
	if _pub_status != null:
		_pub_status.text = msg
	_refresh_publish_buttons()
	_note(msg)


func _on_publish_go() -> void:
	var r := publish_level()
	if r != "":
		_pub_status.text = "Publish refused: " + r
		_note("Publish refused: " + r)


## The P1 fixture's building search, mirrored: the first
## playable city building (WorldGen/Act2FloorGen derivation)
## with enough floors for the design's role.
func _find_test_building() -> Dictionary:
	var wg = load("res://scripts/world/world_gen.gd")
	var fg = load("res://scripts/world/floor_gen.gd")
	var wseed: int = wg.WORLD_SEED
	var role := str(_level.get("floor_role", ""))
	var need := 1
	if role == "top":
		need = 2
	elif role == "middle":
		need = 3
	var city: Dictionary = {}
	for gx in range(-6, 7):
		for gz in range(-6, 7):
			var st: Dictionary = wg.settlement_in_cell(wseed, gx, gz)
			if not st.is_empty() and str(st["kind"]) == "city":
				city = st
				break
		if not city.is_empty():
			break
	if city.is_empty():
		return {}
	var ccen: Vector2 = city.get("center", Vector2.ZERO)
	var ccx := int(floor(ccen.x / float(wg.CHUNK_SIZE)))
	var ccz := int(floor(ccen.y / float(wg.CHUNK_SIZE)))
	for cx in range(ccx - 1, ccx + 2):
		for cz in range(ccz - 1, ccz + 2):
			var chunk = wg.generate_chunk(cx, cz, wseed)
			for b in chunk.buildings:
				var k := "%d,%d" % [cx * 16 + int(b[0]),
					cz * 16 + int(b[1])]
				var r: Dictionary = fg.record_for(k)
				if not r.is_empty() and bool(r["playable"]) \
						and int(r["floors"]) >= need:
					var floors := int(r["floors"])
					var fi := 0
					if role == "top":
						fi = floors - 1
					elif role == "middle":
						fi = 1
					return {"key": k, "floor_index": fi}
	return {}


# --- UI ---

func _after_edit() -> void:
	if _canvas == null:
		return
	var errs := DL.validate_all(_level)
	if errs.is_empty():
		_readout.text = "Valid — ready to save and test-play."
		_readout.add_theme_color_override("font_color",
			Color(0.45, 0.95, 0.5))
	else:
		var lines: Array = []
		for e in errs:
			lines.append("• " + str(e))
		_readout.text = "Invalid — %d problem(s):\n%s" \
			% [errs.size(), "\n".join(lines)]
		_readout.add_theme_color_override("font_color",
			Color(1.0, 0.55, 0.45))
	var usage := DL.budget_usage(_level)
	_meters.text = "Props: %d / %d\n" \
		% [int(usage["prop_count"]), DL.PROP_COUNT_CAP] \
		+ "Spawn areas: %d mob cells, %d boss cells\n" \
		% [DL.mob_zone_cells(_level).size(),
			DL.boss_area_cells(_level).size()] \
		+ "Director budget (PROPOSED, display only —\n" \
		+ "the Director's, not an author control):\n" \
		+ "credits %d · mobs %d · elites %d · champions %d" \
		% [DL.DIRECTOR_CREDIT_CAP, DL.DIRECTOR_MOB_CAP,
			DL.DIRECTOR_ELITE_CAP, DL.DIRECTOR_CHAMPION_CAP]
	_canvas.bind(_level, DL.unreachable_floor_cells(_level),
		reserved_cells())


func _note(msg: String) -> void:
	if _status != null:
		_status.text = msg


func _sync_top_bar() -> void:
	if _name_edit != null:
		_name_edit.text = str(_level.get("title", ""))
	if _role_opt != null:
		for i in _role_opt.item_count:
			if str(_role_opt.get_item_metadata(i)) \
					== str(_level.get("floor_role", "")):
				_role_opt.select(i)
	if _theme_opt != null:
		for i in _theme_opt.item_count:
			if str(_theme_opt.get_item_metadata(i)) \
					== str(_level.get("theme_family", "")):
				_theme_opt.select(i)


func _build_ui() -> void:
	_publisher = PUB.new()
	add_child(_publisher)
	_publisher.publish_state_changed.connect(_on_publish_state)

	var bg := ColorRect.new()
	bg.color = Color(0.10, 0.10, 0.11)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)

	var top := PanelContainer.new()
	top.set_anchors_preset(Control.PRESET_TOP_WIDE)
	top.offset_bottom = 42
	add_child(top)
	var trow := HBoxContainer.new()
	trow.add_theme_constant_override("separation", 6)
	top.add_child(trow)
	var title := Label.new()
	title.text = "Level Designer"
	trow.add_child(title)
	_name_edit = LineEdit.new()
	_name_edit.custom_minimum_size = Vector2(170, 0)
	_name_edit.placeholder_text = "Level name"
	_name_edit.text_changed.connect(
		func(t: String) -> void: set_level_title(t))
	trow.add_child(_name_edit)
	_role_opt = OptionButton.new()
	for r in DL.FLOOR_ROLES:
		_role_opt.add_item(r.capitalize())
		_role_opt.set_item_metadata(_role_opt.item_count - 1, r)
	_role_opt.item_selected.connect(func(i: int) -> void:
		set_role(str(_role_opt.get_item_metadata(i))))
	trow.add_child(_role_opt)
	_theme_opt = OptionButton.new()
	for f in DL.THEME_FAMILIES:
		_theme_opt.add_item(f.capitalize())
		_theme_opt.set_item_metadata(_theme_opt.item_count - 1, f)
	_theme_opt.item_selected.connect(func(i: int) -> void:
		set_theme_family(str(_theme_opt.get_item_metadata(i))))
	trow.add_child(_theme_opt)
	_size_opt = OptionButton.new()
	for s in SIZES:
		_size_opt.add_item("%d × %d" % [s, s])
		_size_opt.set_item_metadata(_size_opt.item_count - 1, s)
	trow.add_child(_size_opt)
	var new_btn := Button.new()
	new_btn.text = "New"
	new_btn.pressed.connect(func() -> void:
		new_level(int(_size_opt.get_selected_metadata()),
			str(_role_opt.get_selected_metadata()),
			str(_theme_opt.get_selected_metadata())))
	trow.add_child(new_btn)
	var save_btn := Button.new()
	save_btn.text = "Save"
	save_btn.pressed.connect(_on_save_pressed)
	trow.add_child(save_btn)
	_load_opt = OptionButton.new()
	_load_opt.custom_minimum_size = Vector2(150, 0)
	trow.add_child(_load_opt)
	var load_btn := Button.new()
	load_btn.text = "Load"
	load_btn.pressed.connect(_on_load_pressed)
	trow.add_child(load_btn)
	var del_btn := Button.new()
	del_btn.text = "Delete"
	del_btn.pressed.connect(_on_delete_pressed)
	trow.add_child(del_btn)
	var test_btn := Button.new()
	test_btn.text = "Test-Play"
	test_btn.pressed.connect(func() -> void:
		var r := launch_test_play()
		if r != "":
			_note("Test-play refused: " + r))
	trow.add_child(test_btn)
	var pub_btn := Button.new()
	pub_btn.text = "Publish"
	pub_btn.pressed.connect(open_publish_panel)
	trow.add_child(pub_btn)
	var back_btn := Button.new()
	back_btn.text = "Back"
	back_btn.pressed.connect(func() -> void:
		get_tree().change_scene_to_file(MENU_SCENE))
	trow.add_child(back_btn)

	# Palette (left, fit-to-screen — no scroll).
	var pal := PanelContainer.new()
	pal.set_anchors_preset(Control.PRESET_LEFT_WIDE)
	pal.offset_left = 0
	pal.offset_top = 44
	pal.offset_right = 302
	pal.offset_bottom = -104
	add_child(pal)
	var pv := VBoxContainer.new()
	pv.add_theme_constant_override("separation", 4)
	pal.add_child(pv)
	var cat_row := HBoxContainer.new()
	cat_row.add_theme_constant_override("separation", 2)
	pv.add_child(cat_row)
	var cat_group := ButtonGroup.new()
	for cat in ["walls", "zones", "props", "spawns", "special"]:
		var cb := Button.new()
		cb.text = cat.capitalize()
		cb.toggle_mode = true
		cb.button_group = cat_group
		cb.custom_minimum_size = Vector2(56, 0)
		cb.pressed.connect(_select_category.bind(cat))
		cat_row.add_child(cb)
		_cat_buttons[cat] = cb
		if cat == "walls":
			cb.button_pressed = true
	var tool_group := ButtonGroup.new()
	_pages["walls"] = _page(pv, [
		["Floor", "floor"], ["Solid Wall", "solid"],
		["Pillar", "pillar"], ["Rubble", "rubble"],
		["Crate", "crate"]], tool_group)
	_pages["zones"] = _page(pv, [
		["Mob Spawn Area", "mob_zone"],
		["Boss Spawn Area", "boss_area"]], tool_group)
	var zones_hint := Label.new()
	zones_hint.text = "Paint where mobs / the boss may appear.\n" \
		+ "Composition stays the Director's."
	zones_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	(_pages["zones"] as VBoxContainer).add_child(zones_hint)
	var props_page := VBoxContainer.new()
	props_page.add_theme_constant_override("separation", 2)
	pv.add_child(props_page)
	_pages["props"] = props_page
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override("h_separation", 2)
	grid.add_theme_constant_override("v_separation", 2)
	props_page.add_child(grid)
	for t in DL.PROP_TYPES:
		var pb := Button.new()
		pb.text = t.capitalize()
		pb.toggle_mode = true
		pb.button_group = tool_group
		pb.pressed.connect(set_prop_type.bind(t))
		grid.add_child(pb)
		_tool_buttons["prop:" + t] = pb
	_pages["spawns"] = _page(pv, [
		["Player Spawn Zone (drag)", "spawn_zone"],
		["Spawn Point", "spawn_point"]], tool_group)
	var spawn_hint := Label.new()
	spawn_hint.text = "Drag a rectangle for the zone, or place\n" \
		+ "exactly 12 individual points."
	spawn_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	(_pages["spawns"] as VBoxContainer).add_child(spawn_hint)
	_pages["special"] = _page(pv, [
		["Exit (ground)", "exit"], ["Key", "key"],
		["Erase", "erase"]], tool_group)
	for cat in _pages:
		(_pages[cat] as Control).visible = cat == "walls"
	_meters = Label.new()
	_meters.add_theme_font_size_override("font_size", 12)
	pv.add_child(_meters)
	# The default tool button reflects the starting tool.
	if _tool_buttons.has("floor"):
		(_tool_buttons["floor"] as Button).button_pressed = true

	# Canvas.
	_canvas = LevelEditorCanvas.new()
	_canvas.set_anchors_preset(Control.PRESET_FULL_RECT)
	_canvas.offset_left = 306
	_canvas.offset_top = 44
	_canvas.offset_bottom = -104
	add_child(_canvas)
	_canvas.cell_painted.connect(paint_cell)
	_canvas.zone_rect_committed.connect(commit_spawn_zone)

	# Readout + status (bottom).
	var bottom := PanelContainer.new()
	bottom.set_anchors_preset(Control.PRESET_BOTTOM_WIDE)
	bottom.offset_top = -100
	add_child(bottom)
	var bv := VBoxContainer.new()
	bottom.add_child(bv)
	_readout = Label.new()
	_readout.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_readout.add_theme_font_size_override("font_size", 13)
	bv.add_child(_readout)
	_status = Label.new()
	_status.add_theme_font_size_override("font_size", 12)
	bv.add_child(_status)

	# Publish panel (§5.5): overlays the canvas area,
	# fit-to-screen, hidden until the Publish button opens it.
	_pub_panel = PanelContainer.new()
	_pub_panel.set_anchors_preset(Control.PRESET_FULL_RECT)
	_pub_panel.offset_left = 306
	_pub_panel.offset_top = 44
	_pub_panel.offset_bottom = -104
	_pub_panel.visible = false
	# The project's PanelContainer stylebox is transparent
	# (the other panels sit over the flat bg) — over the
	# drawn canvas this panel needs its own opaque ground.
	var pub_bg := StyleBoxFlat.new()
	pub_bg.bg_color = Color(0.10, 0.10, 0.11)
	pub_bg.border_color = Color(0.45, 0.42, 0.38)
	pub_bg.set_border_width_all(1)
	pub_bg.content_margin_left = 12
	pub_bg.content_margin_right = 12
	pub_bg.content_margin_top = 10
	pub_bg.content_margin_bottom = 10
	_pub_panel.add_theme_stylebox_override("panel", pub_bg)
	add_child(_pub_panel)
	var pv2 := VBoxContainer.new()
	pv2.add_theme_constant_override("separation", 6)
	_pub_panel.add_child(pv2)
	var pub_title := Label.new()
	pub_title.text = "Publish to Steam Workshop"
	pub_title.add_theme_font_size_override("font_size", 18)
	pv2.add_child(pub_title)
	var prow := HBoxContainer.new()
	prow.add_theme_constant_override("separation", 10)
	pv2.add_child(prow)
	_pub_preview = TextureRect.new()
	_pub_preview.custom_minimum_size = Vector2(300, 300)
	_pub_preview.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_pub_preview.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	prow.add_child(_pub_preview)
	var pcol := VBoxContainer.new()
	pcol.add_theme_constant_override("separation", 6)
	pcol.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	prow.add_child(pcol)
	_pub_item_label = Label.new()
	_pub_item_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	pcol.add_child(_pub_item_label)
	_pub_tags_label = Label.new()
	_pub_tags_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_pub_tags_label.text = "Tags: hintergald-level\nVisibility: Public"
	pcol.add_child(_pub_tags_label)
	var desc_label := Label.new()
	desc_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	desc_label.text = "The preview is a real render of this level. Publishing does not add the level to the scatter pool — the pool harvest does that."
	pcol.add_child(desc_label)
	var terms_label := Label.new()
	terms_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	terms_label.text = "By submitting this item, you agree to the workshop terms of service."
	pcol.add_child(terms_label)
	_pub_status = Label.new()
	_pub_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	pv2.add_child(_pub_status)
	var btn_row := HBoxContainer.new()
	btn_row.add_theme_constant_override("separation", 6)
	pv2.add_child(btn_row)
	_pub_go_btn = Button.new()
	_pub_go_btn.text = "Publish to Workshop"
	_pub_go_btn.pressed.connect(_on_publish_go)
	btn_row.add_child(_pub_go_btn)
	_pub_agree_btn = Button.new()
	_pub_agree_btn.text = "Open Workshop Agreement"
	_pub_agree_btn.pressed.connect(publish_open_agreement)
	btn_row.add_child(_pub_agree_btn)
	_pub_retry_btn = Button.new()
	_pub_retry_btn.text = "Retry"
	_pub_retry_btn.pressed.connect(func() -> void:
		var r := publish_retry()
		if r != "":
			_pub_status.text = "Retry refused: " + r)
	btn_row.add_child(_pub_retry_btn)
	_pub_page_btn = Button.new()
	_pub_page_btn.text = "Open Workshop Page"
	_pub_page_btn.pressed.connect(func() -> void:
		if _publisher != null:
			_publisher.open_item_page())
	btn_row.add_child(_pub_page_btn)
	var close_btn := Button.new()
	close_btn.text = "Close"
	close_btn.pressed.connect(func() -> void:
		_pub_panel.visible = false)
	btn_row.add_child(close_btn)

	_confirm = ConfirmationDialog.new()
	_confirm.confirmed.connect(_on_confirmed)
	add_child(_confirm)
	_refresh_load_list()


func _page(parent: VBoxContainer, tools: Array,
		group: ButtonGroup) -> VBoxContainer:
	var page := VBoxContainer.new()
	page.add_theme_constant_override("separation", 2)
	parent.add_child(page)
	for pair in tools:
		var b := Button.new()
		b.text = str(pair[0])
		b.toggle_mode = true
		b.button_group = group
		b.pressed.connect(set_tool.bind(str(pair[1])))
		page.add_child(b)
		_tool_buttons[str(pair[1])] = b
	return page


func _select_category(cat: String) -> void:
	for c in _pages:
		(_pages[c] as Control).visible = c == cat
	if _cat_buttons.has(cat):
		(_cat_buttons[cat] as Button).set_pressed_no_signal(true)


func _selected_load_path() -> String:
	if _load_opt == null or _load_opt.item_count == 0:
		return ""
	return str(_load_opt.get_selected_metadata())


func _refresh_load_list() -> void:
	if _load_opt == null:
		return
	_load_opt.clear()
	for p in list_local_levels():
		_load_opt.add_item(str(p).get_file().get_basename())
		_load_opt.set_item_metadata(_load_opt.item_count - 1, p)


func _on_save_pressed() -> void:
	var r := save_level(_name_edit.text, false)
	if r == "exists":
		_pending_save_name = _name_edit.text
		_confirm_action = "save"
		_confirm.dialog_text = "A level named '%s' already exists. Overwrite it?" \
			% _pending_save_name
		_confirm.popup_centered()
	elif r != "":
		_note("Save refused: " + r)
	else:
		_note("Saved '%s'." % _name_edit.text)


func _on_load_pressed() -> void:
	var path := _selected_load_path()
	if path == "":
		_note("No saved level to load.")
		return
	var r := load_level(path)
	_note("Loaded '%s'." % path.get_file() if r == "" else r)


func _on_delete_pressed() -> void:
	var path := _selected_load_path()
	if path == "":
		_note("No saved level to delete.")
		return
	_confirm_action = "delete:" + path
	_confirm.dialog_text = "Delete '%s' permanently?" % path.get_file()
	_confirm.popup_centered()


func _on_confirmed() -> void:
	if _confirm_action == "save":
		var r := save_level(_pending_save_name, true)
		_note("Saved '%s'." % _pending_save_name if r == "" else r)
	elif _confirm_action.begins_with("delete:"):
		var path := _confirm_action.trim_prefix("delete:")
		var r := delete_level(path)
		_note("Deleted '%s'." % path.get_file() if r == "" else r)
	_confirm_action = ""
