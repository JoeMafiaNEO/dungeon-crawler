class_name PoolManifest
extends RefCounted
## Issue #313 P4: the scatter-pool manifest (spec §7) — the
## format, the append-only pool builder, and the rendezvous
## assignment (§3.2). The harvest tool (PoolHarvest) publishes
## pool versions onto ONE dev-owned Workshop item; clients
## (PoolClient) fetch that item, cache the manifest locally,
## and pin it by pool_version + its own content hash.
##
## The manifest JSON (canonical, the DesignedLevel discipline
## — recursively key-sorted, SHA-256 over the canonical bytes
## is the manifest's own identity):
##
##   manifest_version (1),
##   pool_version (int, +1 per published pool),
##   generated_at (ISO-8601 UTC, informational),
##   entries[]: {file_id, content_sha256, title,
##     author_steam_id, author_name (snapshot), format_version}
##     — author_steam_id rides as its DECIMAL STRING form
##     (Finding B, the P4 live-leg record: JSON numbers
##     cannot carry int64 through Godot's parser — a
##     Steam64 parsed back as a rounded double
##     canonicalized differently and the client-pinned sha
##     diverged from the harvest-reported sha),
##     — one per harvested level; content_sha256 pins the
##     level's exact bytes (§3.2: author updates never move a
##     lock, because the lock pins the hash, not just the item),
##     and author_name is the harvest-time snapshot the entry
##     credit reads (§2: the manifest is the trust anchor, not
##     the file's self-declared field),
##   tombstones[]: {file_id, reason_class} — entries the
##     harvest has marked dead (§7: failed re-validation,
##     banned/deleted on the Workshop, author request).
##
## Append-only (§7): a new pool version only ADDS entries or
## tombstones them; entries never mutate. build_next is the
## only constructor the pipeline uses, and it enforces the
## rule structurally: prior entries are carried byte-identical,
## an already-pooled file_id is never re-entered or altered,
## and a tombstoned file_id leaves the entries in the same
## version that records its tombstone.
##
## Rendezvous (§3.2): assignment over a pool version is
## highest-random-weight — score = splitmix64(building key
## hash, file_id), winner = max score. Adding an entry can
## only move a building's winner TO the new entry, never
## reshuffle old winners among themselves; tombstoning an
## entry moves only its own buildings, to their next-highest.
## The hash arithmetic follows the house discipline (§1.5):
## splitmix64 with signed-decimal constants and masked shifts
## (the DeepTree precedent) — never String.hash() as a
## contract, and the building key hash derives from the
## integer lot coords inside the "wlx,wlz" key.

const DL := preload("res://scripts/dungeon/designed_level.gd")

## The manifest format's own version (distinct from the pool
## version it carries and from the level format version).
const MANIFEST_VERSION := 1
## Byte cap for a fetched manifest: ~150-250 B per entry
## (§7 census arithmetic) puts a 1,000-entry pool near
## 250 KB; the cap sits well above that and far below any
## accidental payload.
const MANIFEST_BYTE_CAP := 1048576
## The manifest item's Workshop tag — deliberately NOT the
## level tag family: the harvest queries the level tag, and
## the manifest item must never be its own candidate.
## Clients discover the manifest item by this tag.
const MANIFEST_TAG := "hintergald-pool-manifest"
## The manifest item's content filename (its staged folder
## carries exactly this, like a level item carries
## level.json).
const MANIFEST_FILENAME := "manifest.json"
## The manifest item title convention: the title carries the
## pool version, and getQueryUGCResult's "title" key is
## A-tier proven (the workshop_echo header) — so a client
## can read the current pool version from a query WITHOUT
## downloading the item, which is what makes "a current
## cache does not refetch" checkable on proven surface.
const TITLE_PREFIX := "HinterGald Level Pool (manifest v"

## The tombstone reason classes (§7): the three ways an
## entry dies — it fails re-validation, it is banned/deleted
## on the Workshop, or its author asks for its removal.
## validate_manifest accepts any non-empty reason_class
## string (a manifest carrying a class this build does not
## know still validates — the class is a label, not a gate),
## but the MARKING side (PoolHarvest.record_mark, P6) only
## ever writes one of these three, so every tombstone the
## pipeline itself produces carries a §7 class.
const TOMBSTONE_REASON_REVALIDATION := "revalidation"
const TOMBSTONE_REASON_BANNED := "banned"
const TOMBSTONE_REASON_AUTHOR_REQUEST := "author request"
const TOMBSTONE_REASONS := [TOMBSTONE_REASON_REVALIDATION,
	TOMBSTONE_REASON_BANNED, TOMBSTONE_REASON_AUTHOR_REQUEST]


## Whether a string is one of the §7 tombstone reason
## classes — the marking flow's gate (the format itself
## stays permissive; see the constants above).
static func is_tombstone_reason(s: String) -> bool:
	return s in TOMBSTONE_REASONS


## One tombstone record for the manifest's tombstones[]
## ({file_id, reason_class}, §7).
static func make_tombstone(file_id: int,
		reason_class: String) -> Dictionary:
	return {"file_id": file_id, "reason_class": reason_class}

# splitmix64 constants, signed-decimal form (the DeepTree
# discipline: hex literals above INT64_MAX are clamped by
# the parser, and >> on negative ints is arithmetic, so the
# finalizer masks after each shift).
const MIX_A := -7046029254386353131 # 0x9E3779B97F4A7C15
const MIX_B := -4658895280553007687 # 0xBF58476D1CE4E5B9
const MIX_C := -7723592293110705685 # 0x94D049BB133111EB
## The assignment stream's salt: scatter assignment gets its
## own stream, independent of the world hash family (§1.5
## salt-stream discipline); P5's eligibility roll uses a
## different salt again.
const ASSIGN_SALT := 313004


# --- Canonical JSON + hash (the shared discipline) ---

static func canonical_json(data: Dictionary) -> String:
	return DL.canonical_json(data)


## SHA-256 hex of the manifest's canonical bytes — the pin
## clients hold alongside pool_version (§7).
static func content_hash(data: Dictionary) -> String:
	return DL.content_hash(data)


# --- The title convention (the client's staleness signal) ---

static func title_for_version(pool_version: int) -> String:
	return "%s%d)" % [TITLE_PREFIX, pool_version]


## The pool version a manifest item's title declares, or -1
## when the title is not this pool's manifest item (a foreign
## title reads as unknown, and the client falls back to
## downloading + hash-verifying).
static func version_from_title(title: String) -> int:
	var i := title.find(TITLE_PREFIX)
	if i < 0:
		return -1
	var rest := title.substr(i + TITLE_PREFIX.length())
	var digits := ""
	for j in rest.length():
		var ch := rest.substr(j, 1)
		if ch >= "0" and ch <= "9":
			digits += ch
		else:
			break
	if digits == "":
		return -1
	return digits.to_int()


# --- Entries ---

## One manifest entry for a harvested level: the item id, the
## level's own content hash (computed over its parsed data —
## the harvest validated the exact bytes first), and the
## author snapshot the entry credit reads. The author id is
## stored in its decimal STRING form (Finding B: as a JSON
## number it would re-parse as a rounded double on the
## client and change the manifest's canonical bytes).
static func make_entry(file_id: int, level_data: Dictionary,
		author_steam_id: int) -> Dictionary:
	return {
		"file_id": file_id,
		"content_sha256": DL.content_hash(level_data),
		"title": str(level_data.get("title", "")),
		"author_steam_id": str(author_steam_id),
		"author_name": str(level_data.get("author_name", "")),
		"format_version": int(level_data.get("format_version", 0)),
	}


static func empty_manifest() -> Dictionary:
	return {"manifest_version": MANIFEST_VERSION,
		"pool_version": 0, "generated_at": "",
		"entries": [], "tombstones": []}


# --- Parse + validate (the manifest is untrusted bytes) ---

## Parse manifest JSON. Never crashes on malformed input.
static func parse_manifest(text: String) -> Dictionary:
	var parsed: Variant = JSON.parse_string(text)
	if parsed == null or not (parsed is Dictionary):
		return {"ok": false, "data": {},
			"error": "manifest is not valid JSON object"}
	return {"ok": true, "data": parsed, "error": ""}


## Structural validation of a fetched/built manifest -> ""
## or the first failing rule's named refusal. Null-safe
## throughout (WarlordMap discipline): a manifest arrives
## from the Workshop and is never trusted by shape alone.
static func validate_manifest(data_in: Variant) -> String:
	var data: Dictionary = {}
	if data_in is String:
		if (data_in as String).to_utf8_buffer().size() \
				> MANIFEST_BYTE_CAP:
			return "manifest exceeds the byte cap"
		var parsed := parse_manifest(data_in)
		if not bool(parsed.get("ok", false)):
			return str(parsed.get("error",
				"manifest is not valid JSON object"))
		data = parsed["data"]
	elif data_in is Dictionary:
		data = data_in
	else:
		return "manifest is not valid JSON object"
	if data.is_empty():
		return "manifest is empty"
	if canonical_json(data).to_utf8_buffer().size() \
			> MANIFEST_BYTE_CAP:
		return "manifest exceeds the byte cap"
	if int(data.get("manifest_version", -1)) != MANIFEST_VERSION:
		return "unsupported manifest_version %d" \
			% int(data.get("manifest_version", -1))
	if int(data.get("pool_version", -1)) < 0:
		return "pool_version must be a non-negative integer"
	if not (data.get("generated_at", "") is String):
		return "generated_at must be a string"
	var entries: Variant = data.get("entries", null)
	if not (entries is Array):
		return "entries must be an array"
	var seen := {}
	for e in entries:
		if not (e is Dictionary):
			return "manifest entry must be an object"
		var ed := e as Dictionary
		var fid := int(ed.get("file_id", 0))
		if fid <= 0:
			return "manifest entry carries no file_id"
		if seen.has(fid):
			return "duplicate file_id %d in manifest entries" % fid
		seen[fid] = true
		var sha := str(ed.get("content_sha256", ""))
		if sha.length() != 64 or not _is_hex(sha):
			return "entry %d carries a bad content_sha256" % fid
		var title := str(ed.get("title", ""))
		if title.length() < 1 or title.length() > DL.TITLE_MAX:
			return "entry %d title must be 1-%d characters" \
				% [fid, DL.TITLE_MAX]
		if str(ed.get("author_name", "")).length() > DL.AUTHOR_MAX:
			return "entry %d author_name exceeds %d characters" \
				% [fid, DL.AUTHOR_MAX]
		var author_raw: Variant = ed.get("author_steam_id", "")
		if not (author_raw is String) \
				or not _is_valid_author_id(author_raw as String):
			return "entry %d carries a bad author_steam_id" % fid
		if int(ed.get("format_version", -1)) \
				not in DL.SUPPORTED_VERSIONS:
			return "entry %d carries unsupported format_version %d" \
				% [fid, int(ed.get("format_version", -1))]
	var tombs: Variant = data.get("tombstones", null)
	if not (tombs is Array):
		return "tombstones must be an array"
	var tomb_seen := {}
	for t in tombs:
		if not (t is Dictionary):
			return "tombstone must be an object"
		var td := t as Dictionary
		var fid := int(td.get("file_id", 0))
		if fid <= 0:
			return "tombstone carries no file_id"
		if tomb_seen.has(fid):
			return "duplicate tombstone for file_id %d" % fid
		tomb_seen[fid] = true
		if str(td.get("reason_class", "")).strip_edges() == "":
			return "tombstone %d carries no reason_class" % fid
		if seen.has(fid):
			return "file_id %d is both a pool entry and a tombstone" \
				% fid
	return ""


## An entry's author id in its string form (Finding B):
## the decimal digits of a valid non-negative int64.
## Empty, signed (a negative id refuses on this same
## rule), non-numeric, and out-of-int64-range forms all
## refuse — the string must parse as the id it claims
## to carry.
static func _is_valid_author_id(s: String) -> bool:
	if not _is_int_text(s) or s.begins_with("-"):
		return false
	if s.length() > 19:
		return false
	if s.length() == 19 and s > "9223372036854775807":
		return false
	return true


static func _is_hex(s: String) -> bool:
	for i in s.length():
		var ch := s.substr(i, 1)
		if not ((ch >= "0" and ch <= "9")
				or (ch >= "a" and ch <= "f")):
			return false
	return true


# --- The append-only pool builder (§7) ---

## The next pool version after a harvest: prior entries are
## carried byte-identical (except any newly tombstoned, which
## leave in this same version), newly accepted entries append
## in harvest order (an already-pooled or tombstoned file_id
## is never re-entered or mutated), tombstones accumulate.
## prev may be {} (no pool yet) -> pool_version 1.
static func build_next(prev: Dictionary, accepted: Array,
		new_tombstones: Array, generated_at: String) -> Dictionary:
	var p := _dict(prev)
	var out := empty_manifest()
	out["pool_version"] = int(p.get("pool_version", 0)) + 1
	out["generated_at"] = generated_at
	var tomb_ids := {}
	var tombs: Array = []
	for t in _arr(p.get("tombstones", [])) + new_tombstones:
		var td := _dict(t)
		var fid := int(td.get("file_id", 0))
		if fid > 0 and not tomb_ids.has(fid):
			tomb_ids[fid] = true
			tombs.append({"file_id": fid,
				"reason_class": str(td.get("reason_class", ""))})
	out["tombstones"] = tombs
	var seen := {}
	var entries: Array = []
	for e in _arr(p.get("entries", [])):
		var ed := _dict(e)
		var fid := int(ed.get("file_id", 0))
		if fid > 0 and not seen.has(fid) and not tomb_ids.has(fid):
			seen[fid] = true
			entries.append(ed.duplicate(true))
	for e in accepted:
		var ed := _dict(e)
		var fid := int(ed.get("file_id", 0))
		if fid > 0 and not seen.has(fid) and not tomb_ids.has(fid):
			seen[fid] = true
			entries.append(ed.duplicate(true))
	out["entries"] = entries
	return out


# --- Rendezvous assignment (§3.2) ---

## splitmix64 finalizer (the DeepTree form, verified
## bit-exact there): the masks emulate splitmix's logical
## shifts over GDScript's arithmetic >>.
static func _splitmix64(x: int) -> int:
	x ^= (x >> 30) & 0x3FFFFFFFF
	x *= MIX_B
	x ^= (x >> 27) & 0x1FFFFFFFFF
	x *= MIX_C
	x ^= (x >> 31) & 0x1FFFFFFFF
	return x


## The rendezvous weight of one pool entry for one building:
## splitmix64 over the building key hash and the entry's
## stable file_id (§3.2).
static func score(key_hash: int, file_id: int) -> int:
	return _splitmix64(key_hash ^ (file_id * MIX_A) ^ ASSIGN_SALT)


## The building key ("wlx,wlz", integer lot coords) hashed
## into the assignment stream — a pure function of the lot
## coords (§1.5), never String.hash(). An unparseable key
## still hashes deterministically (char-mixed), so a bad key
## degrades to a stable wrong answer instead of a crash.
static func building_key_hash(key: String) -> int:
	var parts := key.split(",")
	if parts.size() == 2:
		var wlx := parts[0].strip_edges()
		var wlz := parts[1].strip_edges()
		if _is_int_text(wlx) and _is_int_text(wlz):
			return _splitmix64(wlx.to_int() * MIX_A
				^ wlz.to_int() * MIX_C ^ ASSIGN_SALT)
	var x := ASSIGN_SALT
	for i in key.length():
		x = _splitmix64(x ^ key.unicode_at(i) * MIX_B)
	return x


static func _is_int_text(s: String) -> bool:
	if s == "":
		return false
	var start := 1 if s.begins_with("-") else 0
	if s.length() <= start:
		return false
	for i in range(start, s.length()):
		var ch := s.substr(i, 1)
		if ch < "0" or ch > "9":
			return false
	return true


## Highest-random-weight assignment over a pool version's
## entries: the winning entry's file_id, or 0 for an empty
## pool. Ties go to the earlier entry (strict >), so the
## result depends only on (entries, key_hash).
static func assign(entries: Array, key_hash: int) -> int:
	var best_id := 0
	var best_score := 0
	var have := false
	for e in entries:
		var ed := _dict(e)
		var fid := int(ed.get("file_id", 0))
		if fid <= 0:
			continue
		var s := score(key_hash, fid)
		if not have or s > best_score:
			have = true
			best_score = s
			best_id = fid
	return best_id


# --- Null-safe helpers (WarlordMap discipline) ---

static func _arr(v: Variant) -> Array:
	if v is Array:
		return v
	return []


static func _dict(v: Variant) -> Dictionary:
	if v is Dictionary:
		return v
	return {}
