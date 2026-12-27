class_name ScatterLock
extends RefCounted
## Issue #313 P5: the scatter lock — the pure half of the
## scatter runtime (spec sections 3 + 6 + Amendment 3).
##
## Everything here is a pure function of the world seed, the
## pinned pool manifest, and the run's scatter ledger: every
## client computes the same roll, the same eligibility, and the
## same rendezvous winner, so the server is a coordinator, not
## an oracle. NetworkManager owns the stateful half (the
## pending-entry machine, the download surface, the barrier);
## Dungeon owns the ledger storage (the Act 2 record). This
## module owns the math both sides share:
##
## - the eligibility roll (section 3.1): rand01 over the world
##   hash family with SCATTER_SALT, rate 0.25;
## - eligibility itself, against the same street derivation
##   the world streams (playable + shell exists + non-home +
##   undiscovered);
## - designation (section 3.2): PoolManifest's rendezvous
##   assignment over the client's pinned manifest;
## - the ledger entry shape (section 3.3) and the merge rule
##   (Amendment 3): an entered building's entry IS the lock,
##   never recomputed; an unentered building simply follows
##   the newest manifest's math (no per-save pool pin);
## - the level cache under user://designed_levels/
##   (<file_id>_<hash>.json): hash-verified, shared-validated
##   reads and writes — the offline build path (section 6.4);
## - the credit + fallback lines (sections 6.4/6.5), capped
##   and sanitized per section 1.5.

const DL := preload("res://scripts/dungeon/designed_level.gd")
const PM := preload("res://scripts/dungeon/pool_manifest.gd")
# WorldGen / TrainNetwork carry no class_name (NetworkManager
# preloads them the same way); FloorGen / Dungeon are globals.
const WorldGen := preload("res://scripts/world/world_gen.gd")
const TrainNetwork := preload(
	"res://scripts/world/train_network.gd")

## The scatter salt in the world hash family (WorldGen salts
## 11-14/100/200-206, BuildingSelect 4001, FloorGen 5001,
## ScatterGen 4099-4112, world streamer 4201-4203 are taken;
## 4002 is the scatter roll's own).
const SCATTER_SALT := 4002
const SCATTER_RATE := 0.25
const SCOPE_BUILDING := "building"
## The level content's filename inside a Workshop item folder
## (LevelPublisher.CONTENT_FILENAME — mirrored, not imported:
## the publisher preloads nothing from here, and a constant
## string cannot drift silently because the download verify
## below rehashes whatever bytes arrive).
const LEVEL_FILENAME := "level.json"

const OUTCOME_FETCHED := "fetched"
const OUTCOME_FALLBACK := "fallback"
const OUTCOME_TOMBSTONED := "tombstoned"


# --- The roll (section 3.1) ---

## The two integer lot coords of a building key, or null.
static func key_lots(key: String) -> Variant:
	var parts := key.split(",")
	if parts.size() != 2:
		return null
	if not parts[0].is_valid_int() or not parts[1].is_valid_int():
		return null
	return Vector2i(int(parts[0]), int(parts[1]))


## The scatter roll for a building key in [0, 1); -1.0 for an
## unparseable key. A pure function of (WORLD_SEED, lot, salt)
## over the same _hash_int/rand01 family as every other world
## derivation — identical on every client, forever.
static func roll01(key: String) -> float:
	var lots: Variant = key_lots(key)
	if lots == null:
		return -1.0
	var v: Vector2i = lots
	return WorldGen.rand01(WorldGen.WORLD_SEED, v.x, v.y,
		SCATTER_SALT)


static func roll_scatters(key: String) -> bool:
	var r := roll01(key)
	return r >= 0.0 and r < SCATTER_RATE


# --- Eligibility (section 3.1) ---

## The train-deleted anchor map for the CURRENT run state,
## derived exactly as the world streamer derives it (the
## discovered cities + the home anchor). Empty before the
## train network is discovered.
static func deleted_map_now() -> Dictionary:
	var out: Dictionary = {}
	var cities: Array = Dungeon.act2_train_cities
	if cities.is_empty():
		return out
	var home: Dictionary = Dungeon.home_building()
	if home.is_empty():
		return out
	var origin: Vector3 = home.get("origin", Vector3.ZERO)
	var door: Vector3 = home.get("doorstep", Vector3.ZERO)
	for v in TrainNetwork.deleted_buildings(WorldGen.WORLD_SEED,
			cities, Vector2(origin.x, origin.z),
			Vector2(door.x, door.z)):
		out[v] = true
	return out


## Whether the building's shell exists in the street
## derivation under the given train-deleted set (a deleted or
## suppressed anchor generates nothing).
static func shell_exists(key: String, deleted_map: Dictionary) -> bool:
	var lots: Variant = key_lots(key)
	if lots == null:
		return false
	var v: Vector2i = lots
	return not WorldGen.building_at(WorldGen.WORLD_SEED, v.x, v.y,
		{}, {"__deleted": deleted_map}).is_empty()


## The pure eligibility form: street derivation says playable
## + shell exists (not train-deleted/suppressed) + non-home +
## undiscovered (no ledger entry, no floor_masks entry) + the
## roll passes. Every input is passed in, so the suite pins
## each disqualifier independently.
static func is_eligible(key: String, ledger: Dictionary,
		masks: Dictionary, deleted_map: Dictionary,
		home_anchor: Dictionary) -> bool:
	if FloorGen.is_home_key(key, home_anchor):
		return false
	if ledger.has(key) or masks.has(key):
		return false
	var rec: Dictionary = FloorGen.record_for(key, home_anchor)
	if rec.is_empty():
		return false
	if not bool(rec.get("playable", false)):
		return false
	if not shell_exists(key, deleted_map):
		return false
	return roll_scatters(key)


## Eligibility against the live run state.
static func is_eligible_now(key: String) -> bool:
	return is_eligible(key, Dungeon.scatter_ledger,
		Dungeon.floor_masks, deleted_map_now(),
		Dungeon.home_anchor)


# --- Designation (section 3.2) + the ledger (section 3.3) ---

## The rendezvous winner for a building over a manifest's
## entry list: PoolManifest.assign's HRW (score =
## splitmix64(building_key_hash, file_id), winner = max) —
## reused, never re-encoded. {} when the pool is empty or the
## winner is not in the list. Append-only stable by
## construction; tombstoned ids never appear in a manifest's
## entries (they ride the tombstones list instead), so a
## tombstone moves only its winners to their next-highest.
static func designate(entries: Array, key: String) -> Dictionary:
	if entries.is_empty():
		return {}
	var winner := PM.assign(entries, PM.building_key_hash(key))
	if winner <= 0:
		return {}
	for e in entries:
		if e is Dictionary and int(e.get("file_id", 0)) == winner:
			return (e as Dictionary).duplicate(true)
	return {}


## The ledger entry written at first designation (section
## 3.3): the manifest snapshot — pool version, file id, the
## winner's content hash AS PINNED IN THE MANIFEST, the
## author display name snapshot, the scope, and a blank
## outcome (outcomes are the only field that ever changes
## afterwards: fetched / fallback / tombstoned).
static func make_ledger_entry(manifest_entry: Dictionary,
		pool_version: int) -> Dictionary:
	return {
		"pool_version": pool_version,
		"file_id": int(manifest_entry.get("file_id", 0)),
		"content_sha256": str(manifest_entry.get(
			"content_sha256", "")),
		"title": str(manifest_entry.get("title", "")),
		"author": str(manifest_entry.get("author_name", "")),
		"scope": SCOPE_BUILDING,
		"outcome": "",
	}


## The wire descriptor broadcast with a pending entry
## (section 6.2): exactly what a peer needs to fetch and
## verify the pinned bytes — and to credit the author before
## entry (section 6.5).
static func descriptor_for(entry: Dictionary) -> Dictionary:
	return {
		"file_id": int(entry.get("file_id", 0)),
		"content_sha256": str(entry.get("content_sha256", "")),
		"title": str(entry.get("title", "")),
		"author": str(entry.get("author", "")),
	}


## Amendment 3's merge rule, the entered half: a building
## with a ledger entry keeps it exactly, forever — the entry
## is returned as-is and the newest manifest is never
## consulted for it. (The unentered half needs no code:
## designate() over the client's current manifest IS the
## newest math.)
static func locked_entry(ledger: Dictionary, key: String) -> Dictionary:
	var e: Variant = ledger.get(key, {})
	return (e as Dictionary).duplicate(true) if e is Dictionary \
		else {}


# --- The level cache (sections 6.2/6.4) ---

static func cache_path(file_id: int, sha: String) -> String:
	return DL.USER_DIR + "/%d_%s.json" % [file_id, sha]


## Write verified bytes to the cache. Returns "" on success,
## else the refusal. The bytes are stored EXACTLY as given —
## the cache filename carries the hash they verified against.
static func cache_write(file_id: int, sha: String,
		text: String) -> String:
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(DL.USER_DIR))
	var f := FileAccess.open(cache_path(file_id, sha),
		FileAccess.WRITE)
	if f == null:
		return "could not open the cache file for writing"
	f.store_string(text)
	f.close()
	return ""


## Verify downloaded (or host-sent) bytes against the pinned
## hash, in the Warlord discipline: parse -> format version
## -> hash -> shared validation. {ok, data, error, mismatch}
## — mismatch is true only when the bytes parse as a level
## whose content hash differs from the pin (the
## tombstone-for-this-lock signal); every other failure is a
## plain error.
static func verify_download(text: String, sha: String) -> Dictionary:
	var parsed: Variant = JSON.parse_string(text)
	if not (parsed is Dictionary):
		return {"ok": false, "data": {}, "error": "not a level",
			"mismatch": false}
	var data: Dictionary = parsed
	if int(data.get("format_version", 0)) != 2:
		return {"ok": false, "data": {},
			"error": "unsupported format version",
			"mismatch": false}
	if DL.content_hash(data) != sha:
		return {"ok": false, "data": {},
			"error": "content hash does not match the pin",
			"mismatch": true}
	var problem: String = DL.validate(data)
	if problem != "":
		return {"ok": false, "data": {}, "error": problem,
			"mismatch": false}
	return {"ok": true, "data": data, "error": "",
		"mismatch": false}


## Read + verify a cache entry. The designed floor builds
## offline from exactly this (section 6.4).
static func cache_read(file_id: int, sha: String) -> Dictionary:
	var path := cache_path(file_id, sha)
	if not FileAccess.file_exists(path):
		return {"ok": false, "data": {}, "error": "not cached",
			"mismatch": false}
	return verify_download(FileAccess.get_file_as_string(path),
		sha)


# --- Credit + fallback lines (sections 6.4/6.5, 1.5) ---

## Cap + sanitize a credit string per section 1.5: stripped,
## no newlines or control whitespace, at most cap chars.
static func sanitize_credit(s: String, cap: int) -> String:
	var out := s.strip_edges()
	out = out.replace("\n", "").replace("\r", "") \
		.replace("\t", "")
	if out.length() > cap:
		out = out.substr(0, cap)
	return out.strip_edges()


## The credit for a designed floor: the ledger entry's
## manifest snapshot first (the lock's author/title), the
## design's own fields as the fallback (the test-play path,
## which has no ledger entry).
static func credit_for(entry: Dictionary,
		design_data: Dictionary) -> Dictionary:
	var title := str(entry.get("title", ""))
	if title == "":
		title = str(design_data.get("title", ""))
	var author := str(entry.get("author", ""))
	if author == "":
		author = str(design_data.get("author_name", ""))
	return {
		"title": sanitize_credit(title, DL.TITLE_MAX),
		"author": sanitize_credit(author, DL.AUTHOR_MAX),
	}


## The door panel's pre-entry credit line (section 6.5).
static func credit_panel_line(entry: Dictionary) -> String:
	var credit := credit_for(entry, {})
	if str(credit["author"]) != "":
		return "Designed level: %s — Designed by %s" % [
			str(credit["title"]), str(credit["author"])]
	return "Designed level: %s" % str(credit["title"])


## The honest fallback line (section 6.4): a fallback visit
## shows this, never a credit. The reason rides in
## parentheses when there is one worth speaking.
static func fallback_line(reason: String) -> String:
	var base := "Designed level unavailable — generated floor"
	match reason:
		"timeout":
			return base + " (the download timed out)"
		"cancelled":
			return base + " (the entry was cancelled)"
		"offline":
			return base + " (Steam is offline and the level is not cached)"
		"host_lacks":
			return base + " (the host does not have this level)"
		"download_failed":
			return base + " (the download failed)"
		"hash_mismatch", "tombstoned":
			return base + " (the pinned level changed or was removed)"
		_:
			return base
