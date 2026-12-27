class_name DesignedLevel
extends RefCounted
## Issue #313 P1 + the P2 amendment (Jesse's ruling, 2026-12-23)
## — the DesignedLevel format, the shared validator, and the
## designed-floor loader. (Landed-reality note, findings #10:
## the Workshop/UGC wiring this header once deferred to "P3"
## has landed — P3 publish, P4 manifest/harvest, P5 scatter
## runtime; local files remain the loader's input format.)
##
## The ruling's model: the author paints WHERE things can
## happen; the Director owns everything else. Mob cap, mob
## type, mob tier, and loot distribution are never author
## inputs — composition is the Director's, exactly as on
## generated floors (the themed buildings rely on it). What the
## author controls: the layout, the theme, the player spawn,
## the exit, the keys, the props — and the spawn AREAS: grid
## cells painted "m" (mob spawn area) and "b" (boss spawn
## area) say where the Director's mobs and the floor's boss
## may appear.
##
## The format (spec §2): versioned canonical JSON mirroring
## WarlordMap — recursively key-sorted, SHA-256 over the canonical
## bytes is the content identity (the version pin, §3.2).
##
##   format_version (2), title, author_name (self-declared display
##   fallback only — the entry credit comes from the manifest, §2),
##   theme_family (closed palette: the BuildingTheme families),
##   floor_role ("ground" | "middle" | "top"),
##   grid_size (24-64), cell_size = 2.0,
##   grid: grid_size row strings over the cell alphabet:
##     "." floor, "#" solid (wall semantics — built by the arena
##     builder extension, §1.2 trap 1), "P" pillar obstacle,
##     "R" rubble obstacle, "C" crate obstacle,
##     "m" mob spawn area (floor the Director may spawn at),
##     "b" boss spawn area (floor the boss may appear on,
##     top designs only),
##   spawn_zone {x, z, w, h} (cells) and/or spawn_points [[x, z] x12],
##   exit [x, z] (ground designs, exactly one),
##   keys [[x, z], [x, z]] (exactly 2, §4.3 — structural
##     objective items, authored as placed; not loot),
##   placements: {"props": [{"type", "cell", "rot"}]}
##
## Format v1's authored content — placements.mobs (id/tier/
## cell), placements.loot, and the boss slot — is REFUSED in
## v2, by name (see _validate_placements and the boss refusal
## in validate): nothing has shipped publicly, so v2 is a
## clean revision and v1 files refuse as unsupported.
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
## The §4.3 numbers marked PROPOSED are Jesse's balance calls,
## proposed in the build, not invented silently. Under the P2
## amendment they convert from validator caps on authored
## content to Director-side budget parameters (the DIRECTOR_*
## block below): on a designed floor the Director composes
## under a per-floor envelope — mob count 40, credit total 625
## (the Director's full 5-wave solo budget: sum of
## (50 + 25*wave) for wave 1..5), elites 8, champions 2. The
## prop cap (200) remains a validator cap because props remain
## authored. The v1 loot caps (count 20, value 2000) retire:
## loot on a designed floor is the game's own drops + clear
## shower, identical to a generated floor, so no author-side
## object remains for them to cap.
##
## Validation cannot prove (§4.5): fun/fairness, mob nav behavior,
## crowd behavior, performance, Workshop availability. Stated,
## not hidden.

const FORMAT_VERSION := 2
const SUPPORTED_VERSIONS: Array[int] = [2]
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
const CELL_MOB_ZONE := "m"
const CELL_BOSS_AREA := "b"
const ALPHABET: Array[String] = [".", "#", "P", "R", "C", "m", "b"]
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
## Spawn-area cells (m / b) keep this far from every capacity
## point — the runtime's own mob-spawn precedent (§5.2: >= 8 m).
const MOB_SAFETY_RADIUS := 8.0

## PROPOSED Director budget parameters (§4.3, converted by the
## P2 amendment — Jesse's numbers, proposed in this build; the
## Director enforces them on designed floors via
## AIDirector.set_designed_budget; they gate nothing the
## author writes).
const DIRECTOR_MOB_CAP := 40
const DIRECTOR_CREDIT_CAP := 625
const DIRECTOR_ELITE_CAP := 8
const DIRECTOR_CHAMPION_CAP := 2
## PROPOSED validator cap (§4.3): props are authored, so their
## cap still refuses at validation.
const PROP_COUNT_CAP := 200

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


# --- Parse + local file loading (the loader's input;
# Workshop distribution rides these files — P3-P5 landed) ---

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


static func key_cells(data: Dictionary) -> Array:
	var out: Array = []
	for k in _arr(data.get("keys", [])):
		out.append(_cell_of(k))
	return out


## The authored spawn areas, as grid cells in row-major order:
## the cells painted "m" (where the Director's mobs may
## appear) and "b" (where the floor's boss may appear).
static func mob_zone_cells(data: Dictionary) -> Array:
	return _cells_with_char(data, CELL_MOB_ZONE)


static func boss_area_cells(data: Dictionary) -> Array:
	return _cells_with_char(data, CELL_BOSS_AREA)


static func _cells_with_char(data: Dictionary, ch: String) -> Array:
	var out: Array = []
	var n := int(data.get("grid_size", 0))
	var rows := grid_rows(data)
	if rows.size() != n:
		return out
	for cz in n:
		for cx in n:
			if cell_char(data, cx, cz) == ch:
				out.append(Vector2i(cx, cz))
	return out


## Normalized placement lists (typed cells, spec order).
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
			return "level carries %s — refused in format v2" % key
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
	# Structure: transfers, the boss refusal, exit/boss area by
	# role, keys (its own group so the editor's all-failures
	# readout can name its verdict independently).
	var struct_err := _validate_structure(data, n)
	if struct_err != "":
		return struct_err
	# Placements: shape + per-class rules (§4.2/§4.3).
	var pl_err := _validate_placements(data)
	if pl_err != "":
		return pl_err
	# Occupancy: every claimed cell is claimed once.
	var occ_err := _validate_occupancy(data)
	if occ_err != "":
		return occ_err
	# Spawn areas (§5.2 shape, the amendment's zones): existence
	# + spawn safety — the areas keep off the player spawn.
	var zone_err := _validate_zones(data)
	if zone_err != "":
		return zone_err
	# Reachability (§4.4): flood-fill from the capacity points;
	# every required target — and every floor cell — reachable.
	# (P1 has no decorative-enclosure marker in the format, so an
	# unreachable floor cell is refused, not exempted.)
	var reached := _flood_reach(data)
	for spot in transfer_spots(data):
		if not reached.has(spot["cell"]):
			return "the %s transfer spot is unreachable from spawn" \
				% str(spot["name"])
	if data.has("exit") and not reached.has(exit_cell(data)):
		return "exit is unreachable from spawn"
	var keys := key_cells(data)
	for i in keys.size():
		if not reached.has(keys[i]):
			return "key %d is unreachable from spawn" % i
	for zc in mob_zone_cells(data):
		if not reached.has(zc):
			return "mob spawn cell %d,%d is unreachable " \
				% [zc.x, zc.y] + "from spawn"
	for zc in boss_area_cells(data):
		if not reached.has(zc):
			return "boss spawn cell %d,%d is unreachable " \
				% [zc.x, zc.y] + "from spawn"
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


## The structural rules: transfer footprints on floor, the
## authored-boss refusal, exit / boss area by role, and the
## keys. A group of validate() (extracted so validate_all can
## surface its verdict alongside the first refusal).
static func _validate_structure(data: Dictionary, n: int) -> String:
	# Transfer reservation: the runtime's spots land on floor.
	for spot in transfer_spots(data):
		var cell: Vector2i = spot["cell"]
		if cell.x < 0 or cell.y < 0 or cell.x >= n or cell.y >= n:
			return "the %s transfer spot falls outside the grid" \
				% str(spot["name"])
		if cell_char(data, cell.x, cell.y) != CELL_FLOOR:
			return "the %s transfer spot is not on floor " \
				% str(spot["name"]) + "(reserved footprint)"
	# The authored boss slot is refused in v2 (Jesse's ruling):
	# the Director chooses the boss; the author paints the boss
	# spawn area instead.
	if data.has("boss"):
		return "boss is refused in format v2 — the Director " \
			+ "chooses the boss; paint a boss spawn area " \
			+ "(b cells) instead"
	# Exit / boss area by role (§4.1: exactly-one, position-bound).
	var role := str(data.get("floor_role", ""))
	var has_exit := data.has("exit")
	var boss_cells := boss_area_cells(data)
	if role == "ground":
		if not has_exit:
			return "ground designs need exactly one exit"
		if not boss_cells.is_empty():
			return "boss spawn area is top-floor only"
	elif role == "top":
		if boss_cells.is_empty():
			return "top designs need a boss spawn area (b cells)"
		if has_exit:
			return "exit is ground-floor only"
	else:
		if has_exit:
			return "exit is ground-floor only"
		if not boss_cells.is_empty():
			return "boss spawn area is top-floor only"
	if has_exit:
		var ec := exit_cell(data)
		if ec.x < 0:
			return "exit must be [x, z]"
		if cell_char(data, ec.x, ec.y) != CELL_FLOOR:
			return "exit is not on floor"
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
	return ""


## Editor readout (§5.3): validate() names the FIRST failing
## rule; the editor shows ALL of them. Returns the first
## refusal plus each independent rule-group's own verdict
## (spawn, structure, zones, placements, occupancy) and an
## unreachable-floor summary, deduplicated, in a stable order.
## The groups only run when the grid shape parses (their cell
## reads are meaningless otherwise).
static func validate_all(data_in: Variant) -> Array:
	var out: Array = []
	var first := validate(data_in)
	if first != "":
		out.append(first)
	if not (data_in is Dictionary):
		return out
	var data: Dictionary = data_in
	var n := int(data.get("grid_size", 0))
	if n < GRID_MIN or n > GRID_MAX or grid_rows(data).size() != n:
		return out
	for e in [_validate_spawn(data, n), _validate_structure(data, n),
			_validate_zones(data), _validate_placements(data),
			_validate_occupancy(data)]:
		if e != "" and e not in out:
			out.append(e)
	var un := unreachable_floor_cells(data)
	if not un.is_empty():
		var line := "unreachable floor cells: %d (first at %d,%d)" \
			% [un.size(), un[0].x, un[0].y]
		if line not in out:
			out.append(line)
	return out


## The §4.4 flood-fill, exposed for the editor's unreachable
## highlight (§5.3): every walkable cell (floor + spawn areas)
## the fill cannot reach from the capacity points, row-major.
## Empty when the spawn spec yields no capacity points (no
## seed, no highlight).
static func unreachable_floor_cells(data: Dictionary) -> Array:
	var out: Array = []
	if capacity_points(data).is_empty():
		return out
	var reached := _flood_reach(data)
	var n := int(data.get("grid_size", 0))
	for cz in n:
		for cx in n:
			if _is_walkable(cell_char(data, cx, cz)) \
					and not reached.has(Vector2i(cx, cz)):
				out.append(Vector2i(cx, cz))
	return out


## What the editor's budget meters read (§5.3): the authored
## usage against the caps that still gate authored content
## (props). The Director's budget is not an author control —
## the editor displays the DIRECTOR_* parameters read-only.
static func budget_usage(data: Dictionary) -> Dictionary:
	return {"prop_count": prop_placements(data).size()}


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


## Spawn areas: a design needs at least one mob spawn cell,
## and every spawn-area cell (mob + boss) keeps the spawn
## safety radius from every capacity point (§5.2 geometry,
## carried to the amendment's zones). Reachability is checked
## in validate()'s flood section.
static func _validate_zones(data: Dictionary) -> String:
	var zones := mob_zone_cells(data)
	if zones.is_empty():
		return "level has no mob spawn area (m cells)"
	var cap := capacity_points(data)
	var l := _math_layout(data)
	for zc in zones:
		var w := l.cell_to_world(zc.x, zc.y)
		for cp in cap:
			if w.distance_to(cp) < MOB_SAFETY_RADIUS:
				return "mob spawn cell %d,%d is inside the " \
					% [zc.x, zc.y] + "spawn safety radius"
	for zc in boss_area_cells(data):
		var w := l.cell_to_world(zc.x, zc.y)
		for cp in cap:
			if w.distance_to(cp) < MOB_SAFETY_RADIUS:
				return "boss spawn cell %d,%d is inside the " \
					% [zc.x, zc.y] + "spawn safety radius"
	return ""


static func _validate_placements(data: Dictionary) -> String:
	var pl: Variant = data.get("placements", {})
	if not (pl is Dictionary):
		return "placements must be an object"
	# Authored mobs and loot are refused in v2 (Jesse's ruling):
	# the Director composes mobs and distributes loot. The keys
	# stay authored (structural, checked in validate); props
	# are the only placements left.
	var pld := _dict(pl)
	if not _arr(pld.get("mobs", [])).is_empty():
		return "authored mob placements are refused in " \
			+ "format v2 — the Director composes mobs; " \
			+ "paint mob spawn areas (m cells) instead"
	if not _arr(pld.get("loot", [])).is_empty():
		return "authored loot placements are refused in " \
			+ "format v2 — loot is Director-distributed"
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
	for kc in key_cells(data):
		var e5: String = claim.call(kc, "a key")
		if e5 != "":
			return e5
	for pp in prop_placements(data):
		var e8: String = claim.call(pp["cell"], "a prop placement")
		if e8 != "":
			return e8
	return ""


## Walkable for the flood: plain floor plus the two spawn-area
## chars (areas are floor cells with spawn semantics).
static func _is_walkable(ch: String) -> bool:
	return ch == CELL_FLOOR or ch == CELL_MOB_ZONE \
		or ch == CELL_BOSS_AREA


## Flood-fill over floor cells from every capacity point's cell
## (§4.4 — the inversion of ProcGen._enforce_connectivity).
static func _flood_reach(data: Dictionary) -> Dictionary:
	var n := int(data.get("grid_size", 0))
	var reached := {}
	var stack: Array = []
	for c in capacity_cells(data):
		if _is_walkable(cell_char(data, c.x, c.y)) \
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
			if not _is_walkable(cell_char(data, nb.x, nb.y)):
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
	# The loader seam (the amendment): the authored spawn areas
	# become the layout's spawn points, so the dungeon's whole
	# wave machinery — Director composition, _random_mob_pos,
	# the spawn tick — places inside the painted areas with no
	# runtime change. The boss wave reads boss_spawns (the
	# farthest-from-centre entrance rule, area-constrained).
	for zc in mob_zone_cells(data):
		l.mob_spawns.append(l.cell_to_world(zc.x, zc.y))
	for zc in boss_area_cells(data):
		l.boss_spawns.append(l.cell_to_world(zc.x, zc.y))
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
