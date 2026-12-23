class_name DesignedLevel
extends RefCounted
## Issue #313 P1 — the DesignedLevel format, the shared validator,
## and the designed-floor loader (local files only; Workshop/UGC
## wiring is P3).
##
## The format (spec §2): versioned canonical JSON mirroring
## WarlordMap — recursively key-sorted, SHA-256 over the canonical
## bytes is the content identity (the version pin, §3.2).
##
##   format_version (1), title, author_name (self-declared display
##   fallback only — the entry credit comes from the manifest, §2),
##   theme_family (closed palette: the BuildingTheme families),
##   floor_role ("ground" | "middle" | "top"),
##   grid_size (24-64), cell_size = 2.0,
##   grid: grid_size row strings over the cell alphabet:
##     "." floor, "#" solid (wall semantics — built by the arena
##     builder extension, §1.2 trap 1), "P" pillar obstacle,
##     "R" rubble obstacle, "C" crate obstacle,
##   spawn_zone {x, z, w, h} (cells) and/or spawn_points [[x, z] x12],
##   exit [x, z] (ground designs, exactly one),
##   boss {"id", "cell": [x, z]} (top designs, exactly one),
##   keys [[x, z], [x, z]] (exactly 2, §4.3),
##   placements: {"mobs": [{"id", "cell", "tier"}],
##                "loot": [{"id", "cell"}],
##                "props": [{"type", "cell", "rot"}]}
##
## Refused keys (§4.2, Warlord precedent — budget/exploit caps by
## refusal): tuning, difficulty, loot_multiplier, seed, danger,
## host_settings, replay_rules, economy.
##
## Reservations (§4.1): the border ring is solid by contract; row 1
## is the annex doorway row (all floor — StationAnnex.plan's doorway
## scan then always finds a clear spot for a designed layout, so
## annex carving never fires on authored cells); the transfer
## footprint (cab / stair offsets from the spawn anchor, the
## _spawn_floor_transfers offsets) must be authored floor, claimed
## by no placement. The authored exit stands on its own cell (the
## designed branch of _spawn_floor_transfers places it there); the
## cab/stairs keep their fixed offsets — the stairs contract.
##
## Spawn capacity (§5.2 correction): a valid design yields exactly
## 12 capacity points — the zone auto-distributes them on a 4x3
## grid (the annex lobby precedent), or the author lists exactly
## 12 points (both present: the points win and must lie inside the
## zone). Points are ordered once (distribution / placement order);
## smaller parties take a deterministic prefix (sorted-peer
## assignment is the scatter runtime's concern, P5).
##
## Caps marked PROPOSED are new balance numbers (§4.3: Jesse's,
## proposed in the build, not invented silently): mob count 40,
## mob credit-equivalent 625 (the AI Director's full 5-wave solo
## budget: sum of (50 + 25*wave) for wave 1..5), elites 8,
## champions 2, loot count 20, loot sell-value 2000, props 200.
##
## Validation cannot prove (§4.5): fun/fairness, mob nav behavior,
## crowd behavior, performance, Workshop availability. Stated,
## not hidden.

const FORMAT_VERSION := 1
const SUPPORTED_VERSIONS: Array[int] = [1]
const BYTE_CAP := 65536
const GRID_MIN := 24
const GRID_MAX := 64
const CELL_SIZE := 2.0
const TITLE_MAX := 48
const AUTHOR_MAX := 24

const REFUSED_KEYS: Array[String] = ["tuning", "difficulty",
	"loot_multiplier", "seed", "danger", "host_settings",
	"replay_rules", "economy"]
## The closed theme palette (BuildingTheme.FAMILIES keys).
const THEME_FAMILIES: Array[String] = ["city", "village",
	"wilderness", "fire", "frost", "storm"]
const FLOOR_ROLES: Array[String] = ["ground", "middle", "top"]

const CELL_FLOOR := "."
const CELL_SOLID := "#"
const ALPHABET: Array[String] = [".", "#", "P", "R", "C"]
## Obstacle alphabet char -> PropBuilder visual type.
const OBSTACLE_VISUALS := {"P": "pillar", "R": "rubble", "C": "crate"}
## The validator's own prop whitelist (§4.3): every type
## PropBuilder can build at this tip, minus the obstacle visuals
## (those live in the grid alphabet / solid cells) and minus the
## feature surfaces (pond, pier, checkout — gameplay surfaces in
## their own right, not dressing).
const PROP_TYPES: Array[String] = ["barrel", "bones", "bush",
	"cart", "crystal", "display", "dock_lantern", "fence",
	"flowers", "grass", "haybale", "house", "lamp", "mushroom",
	"pine", "reed", "rock", "shelf", "stalagmite", "tent",
	"torch", "tree", "waterwheel", "well"]

## Spawn capacity (§5.2): 12 players, zone distribution 4x3.
const SPAWN_CAPACITY := 12
const ZONE_COLS := 4
const ZONE_ROWS := 3
## Minimum spacing between distributed capacity points: the 0.8 m
## capsule diameter plus margin (§5.2).
const MIN_POINT_SPACING := 1.2
## Authored mobs/boss keep this far from every capacity point —
## the runtime's own mob-spawn precedent (§5.2: >= 8 m).
const MOB_SAFETY_RADIUS := 8.0

## PROPOSED caps (§4.3 — Jesse's numbers, proposed in this build).
const MOB_COUNT_CAP := 40
const MOB_CREDIT_CAP := 625
const ELITE_CAP := 8
const CHAMPION_CAP := 2
const LOOT_COUNT_CAP := 20
const LOOT_VALUE_CAP := 2000
const PROP_COUNT_CAP := 200
## Yardstick for mobs the Director menu does not price
## (stone_sentry, slime_small): the menu's priciest entry.
const DEFAULT_MOB_COST := 30

## Transfer offsets from the spawn anchor — mirrored from
## Dungeon._spawn_floor_transfers (the reservation is computed
## from the same numbers the runtime places at).
const TRANSFER_OFFSETS := {
	"cab": Vector3(-3.4, 0, -2.5),
	"stair_up": Vector3(3.4, 0, -2.5),
	"stair_down": Vector3(6.2, 0, -2.5),
}

const USER_DIR := "user://designed_levels"

static var _pending: Dictionary = {}
static var _mob_cache: Dictionary = {}
static var _item_cache: Dictionary = {}
static var _cost_cache: Dictionary = {}


# --- Canonical JSON + SHA-256 (mirrors WarlordMap) ---

static func canonical_json(data: Dictionary) -> String:
	return JSON.stringify(_canonicalized(data))


static func _canonicalized(value: Variant) -> Variant:
	if value is Dictionary:
		var keys: Array = (value as Dictionary).keys()
		keys.sort()
		var out := {}
		for k in keys:
			out[str(k)] = _canonicalized(value[k])
		return out
	if value is Array:
		var arr: Array = []
		for v in value:
			arr.append(_canonicalized(v))
		return arr
	if value is float:
		# JSON has one number type: Godot parses 1 back as 1.0,
		# so integral floats canonicalize as ints — otherwise a
		# re-parsed level would hash differently from the
		# authored dict (the hash-stability pin).
		var f := float(value)
		if f == floorf(f) and absf(f) < 9007199254740992.0:
			return int(f)
		return f
	return value


## SHA-256 hex of the canonical JSON bytes — the content identity.
static func content_hash(data: Dictionary) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(canonical_json(data).to_utf8_buffer())
	return ctx.finish().hex_encode()


# --- Parse + local file loading (no Workshop — P3) ---

## Parse level JSON. Never crashes on malformed input.
static func parse_level(text: String) -> Dictionary:
	var parsed: Variant = JSON.parse_string(text)
	if parsed == null or not (parsed is Dictionary):
		return {"ok": false, "data": {},
			"error": "level is not valid JSON object"}
	return {"ok": true, "data": parsed, "error": ""}


## Load + validate a designed level from a local file path.
## Returns {"ok", "data", "error", "sha"} — on a validation
## failure ok is false and error is the validator's named refusal.
static func load_local(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {"ok": false, "data": {}, "sha": "",
			"error": "level file not found: %s" % path}
	var parsed := parse_level(FileAccess.get_file_as_string(path))
	if not bool(parsed.get("ok", false)):
		return {"ok": false, "data": {}, "sha": "",
			"error": str(parsed.get("error", "?"))}
	var data: Dictionary = parsed["data"]
	var err := validate(data)
	if err != "":
		return {"ok": false, "data": {}, "sha": "",
			"error": err}
	return {"ok": true, "data": data, "error": "",
		"sha": content_hash(data)}


# --- The pending seam (the Warlord playtest stash pattern) ---
## A validated design is stashed here; Dungeon._ready consumes it
## for a building floor whose position matches the design's role.
## P5's scatter runtime writes the same seam from its ledger.

static func set_pending(data: Dictionary) -> void:
	_pending = data.duplicate(true)


static func pending_data() -> Dictionary:
	return _pending


static func has_pending() -> bool:
	return not _pending.is_empty()


static func clear_pending() -> void:
	_pending = {}


## Does this design's role serve this runtime floor position?
static func role_matches(role: String, floor_index: int,
		floors: int) -> bool:
	match role:
		"ground":
			return floor_index == 0
		"top":
			return floors > 1 and floor_index == floors - 1
		"middle":
			return floor_index > 0 and floor_index < floors - 1
	return false


# --- Data sources (validator-side, no autoloads: the same
# directory scans ItemDB and the mob loader perform) ---

## id -> {"is_boss": bool} for every res://data/mobs/*.tres.
static func _mob_table() -> Dictionary:
	if not _mob_cache.is_empty():
		return _mob_cache
	var dir := DirAccess.open("res://data/mobs")
	if dir != null:
		for fname in dir.get_files():
			if fname.ends_with(".remap"):
				fname = fname.get_basename()
			if not fname.ends_with(".tres"):
				continue
			var md := load("res://data/mobs/" + fname) as MobData
			if md != null and not md.id.is_empty():
				_mob_cache[md.id] = {"is_boss": md.is_boss}
	return _mob_cache


## id -> {"sell_value", "starting_gear", "supermarket_loot"} for
## every res://data/items/*.tres (ItemDB's own scan, §4.2/§4.3).
static func _item_table() -> Dictionary:
	if not _item_cache.is_empty():
		return _item_cache
	var dir := DirAccess.open("res://data/items")
	if dir != null:
		for fname in dir.get_files():
			if fname.ends_with(".remap"):
				fname = fname.get_basename()
			if not fname.ends_with(".tres"):
				continue
			var it := load("res://data/items/" + fname) as ItemData
			if it != null and not it.id.is_empty():
				_item_cache[it.id] = {
					"sell_value": it.sell_value,
					"starting_gear": it.starting_gear,
					"supermarket_loot": it.supermarket_loot}
	return _item_cache


## The AI Director's price menu + upgrade step (the §4.3
## yardstick), read from the Director script's own constants.
static func _director_costs() -> Dictionary:
	if not _cost_cache.is_empty():
		return _cost_cache
	var script := load("res://scripts/systems/ai_director.gd")
	if script != null:
		var consts: Dictionary = script.get_script_constant_map()
		_cost_cache = {
			"costs": consts.get("ENEMY_COSTS", {}),
			"step": int(consts.get("UPGRADE_STEP_COST", 40))}
	return _cost_cache


static func mob_cost(mob_id: String, tier: int) -> int:
	var dc := _director_costs()
	var costs: Dictionary = dc.get("costs", {})
	var base := int(costs.get(mob_id, DEFAULT_MOB_COST))
	return base + tier * int(dc.get("step", 40))


# --- Geometry helpers (shared by validator + loader) ---

## A LevelLayout used purely for cell math (never built from).
static func _math_layout(data: Dictionary) -> LevelLayout:
	var l := LevelLayout.new()
	l.grid_size = int(data.get("grid_size", 0))
	l.cell_size = CELL_SIZE
	return l


static func grid_rows(data: Dictionary) -> Array:
	var g: Variant = data.get("grid", [])
	return g if g is Array else []


static func cell_char(data: Dictionary, cx: int, cz: int) -> String:
	var rows := grid_rows(data)
	if cz < 0 or cz >= rows.size():
		return ""
	var row := str(rows[cz])
	if cx < 0 or cx >= row.length():
		return ""
	return row.substr(cx, 1)


## The 12 spawn capacity points, world positions (y = 0), in
## their one deterministic order. Assumes the spawn spec shape
## validated; returns [] when the spec is absent/broken.
static func capacity_points(data: Dictionary) -> Array:
	var out: Array = []
	var pts := _arr(data.get("spawn_points", []))
	if not pts.is_empty():
		var l := _math_layout(data)
		for p in pts:
			var c := _cell_of(p)
			if c.x < 0:
				return []
			out.append(l.cell_to_world(c.x, c.y))
		return out
	var zone := _dict(data.get("spawn_zone", {}))
	if zone.is_empty():
		return []
	var n := int(data.get("grid_size", 0))
	var half := float(n) * CELL_SIZE * 0.5
	var zx := float(int(zone.get("x", 0)))
	var zz := float(int(zone.get("z", 0)))
	var zw := float(int(zone.get("w", 0)))
	var zh := float(int(zone.get("h", 0)))
	for j in ZONE_ROWS:
		for i in ZONE_COLS:
			var fx := (zx + (float(i) + 0.5) * zw / float(ZONE_COLS)) \
				* CELL_SIZE - half
			var fz := (zz + (float(j) + 0.5) * zh / float(ZONE_ROWS)) \
				* CELL_SIZE - half
			out.append(Vector3(fx, 0.0, fz))
	return out


## Capacity points as grid cells (same order).
static func capacity_cells(data: Dictionary) -> Array:
	var l := _math_layout(data)
	var out: Array = []
	for wp in capacity_points(data):
		out.append(l.world_to_cell(wp))
	return out


## The spawn anchor: capacity point 0 (world).
static func spawn_anchor(data: Dictionary) -> Vector3:
	var pts := capacity_points(data)
	return pts[0] if not pts.is_empty() else Vector3.INF


## The reserved transfer spots for this design's role:
## [{name, cell}] — cab always; stairs per floor position (§4.1).
static func transfer_spots(data: Dictionary) -> Array:
	var out: Array = []
	var anchor := spawn_anchor(data)
	if anchor == Vector3.INF:
		return out
	var l := _math_layout(data)
	var role := str(data.get("floor_role", ""))
	var names: Array = ["cab"]
	if role in ["ground", "middle"]:
		names.append("stair_up")
	if role in ["middle", "top"]:
		names.append("stair_down")
	for nm in names:
		var off: Vector3 = TRANSFER_OFFSETS[nm]
		out.append({"name": nm, "cell": l.world_to_cell(anchor + off)})
	return out


static func exit_cell(data: Dictionary) -> Vector2i:
	return _cell_of(data.get("exit", []))


static func boss_placement(data: Dictionary) -> Dictionary:
	var b := _dict(data.get("boss", {}))
	if b.is_empty():
		return {}
	return {"id": str(b.get("id", "")),
		"cell": _cell_of(b.get("cell", []))}


static func key_cells(data: Dictionary) -> Array:
	var out: Array = []
	for k in _arr(data.get("keys", [])):
		out.append(_cell_of(k))
	return out


## Normalized placement lists (typed cells, spec order).
static func mob_placements(data: Dictionary) -> Array:
	var out: Array = []
	for m in _arr(_dict(data.get("placements", {})).get("mobs", [])):
		var md := _dict(m)
		out.append({"id": str(md.get("id", "")),
			"cell": _cell_of(md.get("cell", [])),
			"tier": int(md.get("tier", 0))})
	return out


static func loot_placements(data: Dictionary) -> Array:
	var out: Array = []
	for m in _arr(_dict(data.get("placements", {})).get("loot", [])):
		var md := _dict(m)
		out.append({"id": str(md.get("id", "")),
			"cell": _cell_of(md.get("cell", []))})
	return out


static func prop_placements(data: Dictionary) -> Array:
	var out: Array = []
	for m in _arr(_dict(data.get("placements", {})).get("props", [])):
		var md := _dict(m)
		out.append({"type": str(md.get("type", "")),
			"cell": _cell_of(md.get("cell", [])),
			"rot": float(md.get("rot", 0.0))})
	return out


# --- The shared validator (§4: one ruleset, four call sites) ---
## validate(bytes_or_data) -> String: "" = valid, else the FIRST
## failing rule's named refusal. Runs on UNTRUSTED input (editor
## gate, harvest, floor-entry on host + every client), so every
## check is null-safe: malformed data yields a refusal, never a
## crash — WarlordMap.validate's discipline.

static func validate(data_in: Variant,
		expected_sha: String = "") -> String:
	var data: Dictionary = {}
	if data_in is String:
		var parsed := parse_level(data_in)
		if not bool(parsed.get("ok", false)):
			return str(parsed.get("error",
				"level is not valid JSON object"))
		data = parsed["data"]
		if (data_in as String).to_utf8_buffer().size() > BYTE_CAP:
			return "level exceeds the 64 KB byte cap"
	elif data_in is Dictionary:
		data = data_in
	else:
		return "level is not valid JSON object"
	if data.is_empty():
		return "level is empty"
	if canonical_json(data).to_utf8_buffer().size() > BYTE_CAP:
		return "level exceeds the 64 KB byte cap"
	if expected_sha != "" and content_hash(data) != expected_sha:
		return "content hash mismatch (pinned %s)" % expected_sha
	# §4.1 structure: version, refused keys.
	var ver := int(data.get("format_version", -1))
	if ver not in SUPPORTED_VERSIONS:
		return "unsupported format_version %d" % ver
	for key in REFUSED_KEYS:
		if data.has(key):
			return "level carries %s — refused in format v1" % key
	# §4.2 strings: length-capped + sanitized.
	var title := str(data.get("title", ""))
	if title.strip_edges() != title or title.length() < 1 \
			or title.length() > TITLE_MAX:
		return "title must be 1-%d characters" % TITLE_MAX
	if _has_control_chars(title):
		return "title contains control characters"
	var author := str(data.get("author_name", ""))
	if author.length() > AUTHOR_MAX:
		return "author_name must be at most %d characters" % AUTHOR_MAX
	if _has_control_chars(author):
		return "author_name contains control characters"
	if str(data.get("theme_family", "")) not in THEME_FAMILIES:
		return "theme_family must be one of %s" \
			% ", ".join(THEME_FAMILIES)
	if str(data.get("floor_role", "")) not in FLOOR_ROLES:
		return "floor_role must be ground, middle, or top"
	if float(data.get("cell_size", 0.0)) != CELL_SIZE:
		return "cell_size must be 2.0"
	var n := int(data.get("grid_size", 0))
	if n < GRID_MIN or n > GRID_MAX:
		return "grid_size must be %d-%d" % [GRID_MIN, GRID_MAX]
	# Grid shape + alphabet.
	var rows := grid_rows(data)
	if rows.size() != n:
		return "grid must be %d rows" % n
	for cz in n:
		var row := str(rows[cz])
		if row.length() != n:
			return "grid row %d must be %d cells" % [cz, n]
		for cx in n:
			var ch := row.substr(cx, 1)
			if ch not in ALPHABET:
				return "unknown cell '%s' at %d,%d" % [ch, cx, cz]
	# Border contract: the ring is solid.
	for c in n:
		if cell_char(data, c, 0) != CELL_SOLID:
			return "border must be solid (first breach at %d,0)" % c
		if cell_char(data, c, n - 1) != CELL_SOLID:
			return "border must be solid (first breach at %d,%d)" \
				% [c, n - 1]
		if cell_char(data, 0, c) != CELL_SOLID:
			return "border must be solid (first breach at 0,%d)" % c
		if cell_char(data, n - 1, c) != CELL_SOLID:
			return "border must be solid (first breach at %d,%d)" \
				% [n - 1, c]
	# Annex reservation: row 1 is the doorway row (all floor), so
	# StationAnnex.plan never carves a designed layout.
	for cx in range(1, n - 1):
		if cell_char(data, cx, 1) != CELL_FLOOR:
			return "row 1 is reserved for the annex doorway " \
				+ "(must be floor; breach at %d,1)" % cx
	# Spawn (§5.2): shape, then the 12-capacity derivation.
	var spawn_err := _validate_spawn(data, n)
	if spawn_err != "":
		return spawn_err
	# Transfer reservation: the runtime's spots land on floor.
	for spot in transfer_spots(data):
		var cell: Vector2i = spot["cell"]
		if cell.x < 0 or cell.y < 0 or cell.x >= n or cell.y >= n:
			return "the %s transfer spot falls outside the grid" \
				% str(spot["name"])
		if cell_char(data, cell.x, cell.y) != CELL_FLOOR:
			return "the %s transfer spot is not on floor " \
				% str(spot["name"]) + "(reserved footprint)"
	# Exit / boss by role (§4.1: exactly-one, position-bound).
	var role := str(data.get("floor_role", ""))
	var has_exit := data.has("exit")
	var has_boss := data.has("boss")
	if role == "ground":
		if not has_exit:
			return "ground designs need exactly one exit"
		if has_boss:
			return "boss is top-floor only"
	elif role == "top":
		if not has_boss:
			return "top designs need exactly one boss"
		if has_exit:
			return "exit is ground-floor only"
	else:
		if has_exit:
			return "exit is ground-floor only"
		if has_boss:
			return "boss is top-floor only"
	if has_exit:
		var ec := exit_cell(data)
		if ec.x < 0:
			return "exit must be [x, z]"
		if cell_char(data, ec.x, ec.y) != CELL_FLOOR:
			return "exit is not on floor"
	var boss := boss_placement(data)
	if has_boss:
		if boss.is_empty() or str(boss.get("id", "")) == "":
			return "boss must be {id, cell}"
		var bid := str(boss["id"])
		var mobs := _mob_table()
		if not mobs.has(bid):
			return "unknown mob id %s" % bid
		if not bool((mobs[bid] as Dictionary).get("is_boss", false)):
			return "boss id %s is not a boss" % bid
		var bc: Vector2i = boss["cell"]
		if bc.x < 0:
			return "boss cell must be [x, z]"
		if cell_char(data, bc.x, bc.y) != CELL_FLOOR:
			return "boss is not on floor"
	# Keys (§4.3): exactly 2, authored, on floor.
	var keys := key_cells(data)
	if keys.size() != 2:
		return "keys must number exactly 2"
	for i in keys.size():
		var kc: Vector2i = keys[i]
		if kc.x < 0:
			return "key %d must be [x, z]" % i
		if cell_char(data, kc.x, kc.y) != CELL_FLOOR:
			return "key %d is not on floor" % i
	if keys[0] == keys[1]:
		return "keys must be on distinct cells"
	# Placements: shape + per-class rules (§4.2/§4.3).
	var pl_err := _validate_placements(data)
	if pl_err != "":
		return pl_err
	# Occupancy: every claimed cell is claimed once.
	var occ_err := _validate_occupancy(data)
	if occ_err != "":
		return occ_err
	# Spawn safety (§5.2): authored mobs/boss keep off the spawn.
	var cap := capacity_points(data)
	var l := _math_layout(data)
	for mp in mob_placements(data):
		var mc: Vector2i = mp["cell"]
		var mw := l.cell_to_world(mc.x, mc.y)
		for cp in cap:
			if mw.distance_to(cp) < MOB_SAFETY_RADIUS:
				return "mob placement is inside the spawn " \
					+ "safety radius"
	if has_boss:
		var bc2: Vector2i = boss["cell"]
		var bw := l.cell_to_world(bc2.x, bc2.y)
		for cp in cap:
			if bw.distance_to(cp) < MOB_SAFETY_RADIUS:
				return "boss is inside the spawn safety radius"
	# Reachability (§4.4): flood-fill from the capacity points;
	# every required target — and every floor cell — reachable.
	# (P1 has no decorative-enclosure marker in the format, so an
	# unreachable floor cell is refused, not exempted.)
	var reached := _flood_reach(data)
	for spot in transfer_spots(data):
		if not reached.has(spot["cell"]):
			return "the %s transfer spot is unreachable from spawn" \
				% str(spot["name"])
	if has_exit and not reached.has(exit_cell(data)):
		return "exit is unreachable from spawn"
	if has_boss and not reached.has(boss["cell"]):
		return "boss is unreachable from spawn"
	for i in keys.size():
		if not reached.has(keys[i]):
			return "key %d is unreachable from spawn" % i
	for mp in mob_placements(data):
		if not reached.has(mp["cell"]):
			return "mob placement is unreachable from spawn"
	for lp in loot_placements(data):
		if not reached.has(lp["cell"]):
			return "loot placement is unreachable from spawn"
	for pp in prop_placements(data):
		if not reached.has(pp["cell"]):
			return "prop placement is unreachable from spawn"
	for cz in n:
		for cx in n:
			if cell_char(data, cx, cz) == CELL_FLOOR \
					and not reached.has(Vector2i(cx, cz)):
				return "floor cell %d,%d is unreachable from spawn" \
					% [cx, cz]
	return ""


static func _validate_spawn(data: Dictionary, n: int) -> String:
	var has_zone := data.has("spawn_zone")
	var has_points := data.has("spawn_points")
	if not has_zone and not has_points:
		return "level has no spawn_zone or spawn_points"
	var zone := _dict(data.get("spawn_zone", {}))
	if has_zone:
		if zone.is_empty():
			return "spawn_zone must be {x, z, w, h}"
		var zx := int(zone.get("x", -1))
		var zz := int(zone.get("z", -1))
		var zw := int(zone.get("w", 0))
		var zh := int(zone.get("h", 0))
		if zx < 0 or zz < 0 or zw < 1 or zh < 1 \
				or zx + zw > n or zz + zh > n:
			return "spawn_zone must lie inside the grid"
		if float(zw) * CELL_SIZE / float(ZONE_COLS) \
				< MIN_POINT_SPACING \
				or float(zh) * CELL_SIZE / float(ZONE_ROWS) \
				< MIN_POINT_SPACING:
			return "spawn zone too small for 12 capacity points"
	var pts := _arr(data.get("spawn_points", []))
	if has_points:
		if pts.size() != SPAWN_CAPACITY:
			return "spawn_points must number exactly %d " \
				% SPAWN_CAPACITY + "(12-player capacity)"
		for i in pts.size():
			var c := _cell_of(pts[i])
			if c.x < 0 or c.x >= n or c.y >= n:
				return "spawn point %d is outside the grid" % i
			if has_zone:
				var zx2 := int(zone.get("x", 0))
				var zz2 := int(zone.get("z", 0))
				if c.x < zx2 or c.x >= zx2 + int(zone.get("w", 0)) \
						or c.y < zz2 \
						or c.y >= zz2 + int(zone.get("h", 0)):
					return "spawn point %d lies outside the spawn zone" % i
	# The derivation itself: 12 points, each on floor.
	var cap := capacity_points(data)
	if cap.size() != SPAWN_CAPACITY:
		return "spawn spec does not yield 12 capacity points"
	var cells := capacity_cells(data)
	for i in cells.size():
		var c: Vector2i = cells[i]
		if cell_char(data, c.x, c.y) != CELL_FLOOR:
			return "spawn capacity point %d is not on floor" % i
	return ""


static func _validate_placements(data: Dictionary) -> String:
	var pl: Variant = data.get("placements", {})
	if not (pl is Dictionary):
		return "placements must be an object"
	var mobs := mob_placements(data)
	var mob_table := _mob_table()
	if mobs.size() > MOB_COUNT_CAP:
		return "mob placements exceed the cap of %d" % MOB_COUNT_CAP
	var credits := 0
	var elites := 0
	var champions := 0
	for mp in mobs:
		var mid := str(mp["id"])
		var mc: Vector2i = mp["cell"]
		if mc.x < 0:
			return "mob placement cell must be [x, z]"
		if not mob_table.has(mid):
			return "unknown mob id %s" % mid
		if bool((mob_table[mid] as Dictionary).get("is_boss", false)):
			return "mob id %s is a boss — bosses belong " % mid \
				+ "in the boss slot"
		var tier := int(mp["tier"])
		if tier < 0 or tier > 2:
			return "mob tier must be 0, 1, or 2"
		if cell_char(data, mc.x, mc.y) != CELL_FLOOR:
			return "mob placement is not on floor"
		credits += mob_cost(mid, tier)
		if tier == 1:
			elites += 1
		elif tier == 2:
			champions += 1
	if credits > MOB_CREDIT_CAP:
		return "mob credit cost %d exceeds the cap of %d" \
			% [credits, MOB_CREDIT_CAP]
	if elites > ELITE_CAP:
		return "elite placements exceed the cap of %d" % ELITE_CAP
	if champions > CHAMPION_CAP:
		return "champion placements exceed the cap of %d" \
			% CHAMPION_CAP
	var loot := loot_placements(data)
	var item_table := _item_table()
	if loot.size() > LOOT_COUNT_CAP:
		return "loot placements exceed the cap of %d" % LOOT_COUNT_CAP
	var value := 0
	for lp in loot:
		var iid := str(lp["id"])
		var lc: Vector2i = lp["cell"]
		if lc.x < 0:
			return "loot placement cell must be [x, z]"
		if not item_table.has(iid):
			return "unknown item id %s" % iid
		var it: Dictionary = item_table[iid]
		if bool(it.get("starting_gear", false)) \
				or bool(it.get("supermarket_loot", false)):
			return "item %s may not be placed as loot " % iid \
				+ "(starting gear / supermarket-only)"
		if cell_char(data, lc.x, lc.y) != CELL_FLOOR:
			return "loot placement is not on floor"
		value += int(it.get("sell_value", 0))
	if value > LOOT_VALUE_CAP:
		return "loot value %d exceeds the cap of %d" \
			% [value, LOOT_VALUE_CAP]
	var props := prop_placements(data)
	if props.size() > PROP_COUNT_CAP:
		return "prop placements exceed the cap of %d" % PROP_COUNT_CAP
	for pp in props:
		var pc: Vector2i = pp["cell"]
		if pc.x < 0:
			return "prop placement cell must be [x, z]"
		if str(pp["type"]) not in PROP_TYPES:
			return "unknown prop type %s" % str(pp["type"])
		if cell_char(data, pc.x, pc.y) != CELL_FLOOR:
			return "prop placement is not on floor"
	return ""


static func _validate_occupancy(data: Dictionary) -> String:
	var claimed := {}
	var claim := func(cell: Vector2i, who: String) -> String:
		if claimed.has(cell):
			return "%s and %s overlap at %d,%d" \
				% [str(claimed[cell]), who, cell.x, cell.y]
		claimed[cell] = who
		return ""
	for c in capacity_cells(data):
		var e1: String = claim.call(c, "a spawn point")
		if e1 != "":
			return e1
	for spot in transfer_spots(data):
		var e2: String = claim.call(spot["cell"],
			"the %s transfer" % str(spot["name"]))
		if e2 != "":
			return e2
	if data.has("exit"):
		var e3: String = claim.call(exit_cell(data), "the exit")
		if e3 != "":
			return e3
	if data.has("boss"):
		var e4: String = claim.call(boss_placement(data)["cell"],
			"the boss")
		if e4 != "":
			return e4
	for kc in key_cells(data):
		var e5: String = claim.call(kc, "a key")
		if e5 != "":
			return e5
	for mp in mob_placements(data):
		var e6: String = claim.call(mp["cell"], "a mob placement")
		if e6 != "":
			return e6
	for lp in loot_placements(data):
		var e7: String = claim.call(lp["cell"], "a loot placement")
		if e7 != "":
			return e7
	for pp in prop_placements(data):
		var e8: String = claim.call(pp["cell"], "a prop placement")
		if e8 != "":
			return e8
	return ""


## Flood-fill over floor cells from every capacity point's cell
## (§4.4 — the inversion of ProcGen._enforce_connectivity).
static func _flood_reach(data: Dictionary) -> Dictionary:
	var n := int(data.get("grid_size", 0))
	var reached := {}
	var stack: Array = []
	for c in capacity_cells(data):
		if cell_char(data, c.x, c.y) == CELL_FLOOR \
				and not reached.has(c):
			reached[c] = true
			stack.append(c)
	var dirs: Array[Vector2i] = [Vector2i(1, 0), Vector2i(-1, 0),
		Vector2i(0, 1), Vector2i(0, -1)]
	while not stack.is_empty():
		var cell: Vector2i = stack.pop_back()
		for d in dirs:
			var nb := cell + d
			if nb.x < 0 or nb.y < 0 or nb.x >= n or nb.y >= n:
				continue
			if reached.has(nb):
				continue
			if cell_char(data, nb.x, nb.y) != CELL_FLOOR:
				continue
			reached[nb] = true
			stack.append(nb)
	return reached


static func _has_control_chars(s: String) -> bool:
	for i in s.length():
		var c := s.unicode_at(i)
		if c < 32 or c == 127:
			return true
	return false


# --- The loader ---

## Build the LevelLayout for a validated design. Assumes
## validate(data) == "" (Dungeon validates at consumption; the
## harvest/entry paths validate before they ever build).
static func build_layout(data: Dictionary) -> LevelLayout:
	var l := LevelLayout.new()
	var n := int(data.get("grid_size", 0))
	l.grid_size = n
	l.cell_size = CELL_SIZE
	l.grid = PackedByteArray()
	l.grid.resize(n * n)
	for cz in n:
		for cx in n:
			var ch := cell_char(data, cx, cz)
			var v := LevelLayout.FLOOR
			if ch == CELL_SOLID:
				v = LevelLayout.WALL
			elif OBSTACLE_VISUALS.has(ch):
				v = LevelLayout.OBSTACLE
			l.grid[l.idx(cx, cz)] = v
	# Visuals: obstacle cells carry their alphabet visual; interior
	# solid cells carry a mazewall visual (the perimeter bodies
	# dress the border ring). Row-major, deterministic.
	for cz in n:
		for cx in n:
			var ch := cell_char(data, cx, cz)
			if OBSTACLE_VISUALS.has(ch):
				l.props.append({"type": OBSTACLE_VISUALS[ch],
					"pos": l.cell_to_world(cx, cz), "rot": 0.0,
					"scl": 1.0, "obstacle_visual": true})
			elif ch == CELL_SOLID and cx > 0 and cz > 0 \
					and cx < n - 1 and cz < n - 1:
				l.props.append({"type": "mazewall",
					"pos": l.cell_to_world(cx, cz), "rot": 0.0,
					"scl": 1.0, "obstacle_visual": true})
	for pp in prop_placements(data):
		var pc: Vector2i = pp["cell"]
		l.props.append({"type": str(pp["type"]),
			"pos": l.cell_to_world(pc.x, pc.y),
			"rot": float(pp["rot"]), "scl": 1.0,
			"obstacle_visual": false})
	l.player_spawns.assign(capacity_points(data))
	for mp in mob_placements(data):
		var mc: Vector2i = mp["cell"]
		l.mob_spawns.append(l.cell_to_world(mc.x, mc.y))
	if data.has("boss"):
		var bc: Vector2i = boss_placement(data)["cell"]
		l.mob_spawns.append(l.cell_to_world(bc.x, bc.y))
	return l


# --- Null-safe helpers (WarlordMap discipline) ---

static func _arr(v: Variant) -> Array:
	if v is Array:
		return v
	return []


static func _dict(v: Variant) -> Dictionary:
	if v is Dictionary:
		return v
	return {}


static func _cell_of(v: Variant) -> Vector2i:
	if not (v is Array) or (v as Array).size() != 2:
		return Vector2i(-1, -1)
	var a: Array = v
	if not (a[0] is float or a[0] is int) \
			or not (a[1] is float or a[1] is int):
		return Vector2i(-1, -1)
	return Vector2i(int(a[0]), int(a[1]))
