extends Node
## SaveManager: persists player progress, meta unlocks, and settings.
## Two clean layers (issue #4):
##  (1) Account profile = meta that follows the player:
##      user://profile_<account>.cfg (Steam account id, or "local" when
##      headless/offline). Holds achievements, unlocked_items,
##      cipher_fragments, architect_unlocked, lifetime stats.
##  (2) Run slots: DYNAMIC — user://runs/<mode>_<slot>.cfg with
##      slot in [0, MAX_DYNAMIC_SLOTS); existing saves are found by
##      scanning the runs directory, never by probing a fixed range
##      (findings #6: this header once described a fixed 3-slot
##      world). Each slot file stores one run dict — the run dict
##      itself carries save_version + saved_at (see the format
##      contract below). Slot paths derive from (mode, slot) ONLY —
##      never from class_id, so switching class can never clobber
##      another slot.
## Steam Cloud (GodotSteam RemoteStorage): write-through on every save,
## read-through at boot. Every cloud call is guarded by _cloud_available()
## (SteamManager.initialized); headless/offline is local-only, zero errors.
## Issue #243: copies are ordered by a content-embedded monotonic
## save_seq (never the offset-less saved_at clock string alone), a boot
## fetch never silently or destructively replaces a local copy (the
## loser is preserved at <path>.precloud and the outcome is logged),
## and write-through failures surface via cloud_status().
##
## RUN SAVE FORMAT CONTRACT (v2, SAVE_VERSION = 2) — frozen by issue #111
## (Save-Format Future-Proofing). save_run() below is the ONLY sanctioned
## run-save writer; every run dict passes through migrate_run() on load.
## AMENDMENT (issue #192): SAVE_VERSION is now 2. The only v1 -> v2
## transformation is the ATK SPD rescale in migrate_run (stored
## bonus_atk_spd x10 — the per-point rate changed 0.001 -> 0.01);
## player_state also carries bonus_atk_spd (#184).
## A slot file stores ONE Dictionary under ConfigFile section "run", key
## "data". Fields a future converter may rely on:
##   Run top level: theme_id (String), level_number (int), seed (int),
##     wave (int, dungeon runs), at_station (bool), is_multiplayer (bool,
##     stamped by save_run from the mode), host_difficulty (float, MP),
##     host_loot_mult (float, MP), lobby (Dictionary, MP: {max_players,
##     lobby_name, visibility}), roster (Array of roster entries, MP),
##     class_id (String), player_state (Dictionary), saved_at (String,
##     stamped by save_run), save_version (int, stamped by save_run).
##   Roster entries (MP): steam_id (int64 — THE roster key; when no Steam
##     identity exists the session peer id is stored in its place),
##     player_name (String), class_id (String), player_state (Dictionary),
##     rts_faction (int, -1 = none), is_host (bool).
##   player_state (Player.get_state): level, xp, xp_next, stat_points,
##     bonus_damage, bonus_health, bonus_speed, bonus_aura, inventory
##     (Array of {id: String, count: int, slot: int equip marker}),
##     run_start_msec, run_kills, run_damage_dealt, supermarket_cash,
##     bounty_progress (Dictionary), totem_charges, specialization,
##     affinity (Dictionary), family_collection (Dictionary),
##     equipped_special, no_death_streak, second_wind_armed,
##     second_wind_used.
##   DERIVED MIRROR: in MP runs the top-level class_id / player_state are
##   a DERIVED mirror of roster[0] (the host), written by the save path
##   for backwards compatibility — NOT an independent record; converters
##   must treat roster[0] as authoritative. (Solo runs have no roster;
##   there the same two keys are the run's primary character record.)
##   Unknown keys at any level are outside this contract and must survive
##   load/save round-trips untouched (converter readiness).

const SETTINGS_PATH := "user://settings.cfg"

# Run-slot modes for the slot API.
const MODE_SOLO := "solo"
const MODE_MP := "mp"
const RUNS_DIR := "user://runs"
## Jesse 2026-10-11: unlimited saves — slots grow dynamically. Existing
## saves keep their indices; new saves take the next free index.
const MAX_DYNAMIC_SLOTS := 999
## Save format version. Continue refuses saves with a mismatched version
## (checked against the MIGRATED dict — migrate_run upgrades older
## versions on load, so a bump never orphans a convertible save).
## v2 (issue #192): the ATK SPD retune rescale — see migrate_run.
const SAVE_VERSION := 2
## Issue #111 minor 2: player-facing warning for pre-roster MP saves
## (see is_legacy_mp_save). One shared string so every surface that
## refuses such a save says exactly the same thing.
const LEGACY_MP_SAVE_MESSAGE := "This save predates roster saves and can't restore characters."


## List all slot indices that have a save for the given mode, sorted.
func list_slots(mode: String) -> Array[int]:
	var slots: Array[int] = []
	var base := _test_runs_dir if _test_runs_dir != "" else RUNS_DIR
	var dir := DirAccess.open(base)
	if dir == null:
		return slots
	dir.list_dir_begin()
	var fname := dir.get_next()
	while fname != "":
		if fname.begins_with(mode + "_") and fname.ends_with(".cfg"):
			var num := fname.trim_prefix(mode + "_").trim_suffix(".cfg")
			if num.is_valid_int():
				slots.append(int(num))
		fname = dir.get_next()
	dir.list_dir_end()
	slots.sort()
	return slots


## Next free slot index for a new save.
func next_free_slot(mode: String) -> int:
	var used := list_slots(mode)
	var candidate := 0
	for s in used:
		if s == candidate:
			candidate += 1
		elif s > candidate:
			break
	return candidate

# Meta progression: unlocks that broaden (not flatten).
# - unlocked_items: Array[String] of item IDs added to drop pool
# - unlocked_classes: Array[String] (future class variants)
# - total_runs: int
# - total_kills: int
# - deepest_cycle: int
# - total_cash_earned: int (supermarket)

var _profile := ConfigFile.new()
var _profile_account := ""
## Test hook: pin the profile account for scratch-profile tests. When set,
## _resolve_account() returns the pin instead of the Steam/local account, so
## load_game()/save_game() use user://profile_<pin>.cfg and never touch (or
## get clobbered by) the real profile. Empty (default) = normal resolution.
var _test_account_pin := ""
## Test hook: redirect run-slot storage to a scratch directory. When set,
## _slot_path() builds paths under this dir instead of user://runs, so
## save_run()/load_run()/clear_run() never touch real run slots. Empty
## (default) = normal user://runs. Drivers must delete the scratch dir after.
var _test_runs_dir := ""
var _settings := ConfigFile.new()
## Observability hook: cloud writes attempted (guard passed). Tests use this
## to prove no cloud call fires without Steam.
var _cloud_write_count := 0
## Issue #243: the cloud backend seam (design §6). The default is the
## real Steam backend; production code NEVER reassigns this var (the
## suite source-pins that). Tests assign a fake in-memory backend to a
## standalone instance to exercise the layer without Steam.
var _cloud_backend = SteamCloudBackend.new()
## Issue #243: write-failure surfacing state (design §5). Every failed
## mirror write is counted; the warning fires once on the transition
## into degraded and once on recovery, never per save.
var _cloud_fail_count := 0
var _cloud_last_failed := ""
var _cloud_degraded := false
var _cloud_warn_count := 0
## Issue #243: per-file outcome of the last boot fetch, keyed by
## cloud-relative name: {verdict, local_seq, cloud_seq, behind, sidecar}.
var _cloud_last_sync := {}


# --- Legacy migration (issue #4 Phase 3) ---
# Pre-slot saves: user://solo_<class>.cfg (warrior/rogue/mage/architect),
# user://run_save.cfg (old MP slot), user://savegame.cfg (old profile meta).
# Migration is COPY-only: legacy files are never deleted, so nothing can be
# lost. Runs once per profile; migrated paths are recorded so overflow files
# stay listed (and a later-freed slot is never back-filled with a stale copy).

const LEGACY_SOLO_CLASSES: Array[String] = ["warrior", "rogue", "mage", "architect"]
const LEGACY_SOLO_PATTERN := "user://solo_%s.cfg"
const LEGACY_MP_PATH := "user://run_save.cfg"
const LEGACY_PROFILE_PATH := "user://savegame.cfg"


func _ready() -> void:
	load_game()
	load_settings()
	_migrate_legacy()


# --- Account profile ---

## Account resolution: Steam id when Steam is up, "local" headless/offline.
## SteamManager is first in autoload order and inits synchronously, so this
## is final by the time _ready runs. Everything works offline: local
## profile, local-only writes, zero errors.
func _resolve_account() -> String:
	if _test_account_pin != "":
		return _test_account_pin
	if SteamManager.initialized:
		return str(SteamManager.steam_id)
	return "local"


func _profile_path_for(account: String) -> String:
	return "user://profile_%s.cfg" % account


## Current profile path (test hook).
func _profile_path() -> String:
	return _profile_path_for(_resolve_account())


func _seed_profile_defaults() -> void:
	_profile.set_value("meta", "unlocked_items", [])
	_profile.set_value("meta", "total_runs", 0)
	_profile.set_value("meta", "total_kills", 0)
	_profile.set_value("meta", "deepest_cycle", 0)
	_profile.set_value("meta", "total_cash_earned", 0)
	_profile.set_value("meta", "unlocked_achievements", [])
	_profile.set_value("meta", "cipher_fragments", [])
	_profile.set_value("meta", "combos_discovered", [])
	_profile.set_value("meta", "architect_unlocked", false)
	_profile.set_value("meta", "mason_vault_cleared", false)
	_profile.set_value("meta", "vault_specials", [])
	# Issue #11 Phase 1: Ascension count (permanent +5% XP per ascension, cap +50%).
	_profile.set_value("meta", "ascension_count", 0)


func load_game() -> void:
	_profile_account = _resolve_account()
	_cloud_sync_down()
	var path := _profile_path_for(_profile_account)
	if FileAccess.file_exists(path):
		_profile.load(path)
	else:
		# Fresh profile with defaults (kept in memory until first mutation).
		_seed_profile_defaults()


func save_game() -> void:
	var account := _resolve_account()
	if _profile_account == "":
		# First touch on a standalone instance (tests): the in-memory
		# mutations are the source of truth; don't load over them.
		_profile_account = account
	elif account != _profile_account:
		# Account changed mid-session (Steam came up late): switch profiles
		# instead of writing one account's meta into another's file.
		_profile_account = account
		_profile.load(_profile_path_for(account))
	_profile.set_value("meta", "saved_at", Time.get_datetime_string_from_system())
	# Issue #243: the profile's ordering counter rides the same stamp.
	# The in-memory profile is authoritative in-session, so the
	# increment lives here and never re-reads the file.
	_profile.set_value("meta", "save_seq",
		int(_profile.get_value("meta", "save_seq", 0)) + 1)
	var path := _profile_path_for(_profile_account)
	_profile.save(path)
	_cloud_write(_relative(path), FileAccess.get_file_as_bytes(path))


func load_settings() -> void:
	_settings.load(SETTINGS_PATH)


func save_settings() -> void:
	_settings.save(SETTINGS_PATH)


# --- Steam Cloud sync ---

## Issue #243 (design §6): every raw Steam RemoteStorage call lives
## behind this backend object, held in _cloud_backend above. The layer
## was previously untestable — inert in every VM probe with no seam by
## which it could ever be exercised. Production code never reassigns
## the var; tests assign a fake in-memory backend instead.
class SteamCloudBackend:
	extends RefCounted

	## _cloud_available()'s condition, unchanged: Steam is up.
	func available() -> bool:
		return SteamManager.initialized and Engine.has_singleton("Steam")

	func write(rel_name: String, data: PackedByteArray) -> bool:
		return bool(Steam.fileWrite(rel_name, data))

	## fileRead returns {"ret": bool, "buf": PackedByteArray}.
	func read(rel_name: String, size: int) -> Dictionary:
		var result: Dictionary = Steam.fileRead(rel_name, size)
		return result

	func exists(rel_name: String) -> bool:
		return bool(Steam.fileExists(rel_name))

	func size(rel_name: String) -> int:
		return int(Steam.getFileSize(rel_name))

	## RemoteStorage enumeration: getFileCount + getFileNameAndSize.
	func file_names() -> Array:
		var names: Array = []
		var count := int(Steam.getFileCount())
		for i in count:
			var info: Dictionary = Steam.getFileNameAndSize(i)
			var n := str(info.get("name", ""))
			if n != "":
				names.append(n)
		return names


## Every cloud call funnels through here. Headless/offline: no-op.
func _cloud_available() -> bool:
	return bool(_cloud_backend.available())


## user://-relative name for the cloud (RemoteStorage keys are relative).
func _relative(path: String) -> String:
	if path.begins_with("user://"):
		return path.substr("user://".length())
	return path


## Write-through: every profile/slot save also lands in the cloud.
## Issue #243 (design §5): the mirror's bool is CAPTURED. A failure
## never gates the local save (save_run's return stays the local
## verdict alone) — it is counted, recorded, and warned about once on
## the transition into the degraded state; recovery warns once back.
## The clear tombstone rides this identical path, so a failed clear
## (a cleared run that could resurrect) surfaces the same way.
func _cloud_write(rel_name: String, data: PackedByteArray) -> void:
	if not _cloud_available():
		return
	_cloud_write_count += 1
	if bool(_cloud_backend.write(rel_name, data)):
		if _cloud_degraded:
			_cloud_degraded = false
			_cloud_warn_count += 1
			push_warning("[SaveManager] Steam Cloud writes recovered — mirror healthy again (last failure was %s)." % _cloud_last_failed)
		return
	_cloud_fail_count += 1
	_cloud_last_failed = rel_name
	if not _cloud_degraded:
		_cloud_degraded = true
		_cloud_warn_count += 1
		push_warning("[SaveManager] Steam Cloud write FAILED for %s — the local save is intact; the cloud mirror is degraded and later saves keep retrying." % rel_name)


## Issue #243 (design §5): the session's cloud health for any surface
## that wants it (a player-visible indicator is a specced follow-up;
## this build delivers the API). state is "ok" or "degraded".
func cloud_status() -> Dictionary:
	return {
		"state": "degraded" if _cloud_degraded else "ok",
		"degraded": _cloud_degraded,
		"failures": _cloud_fail_count,
		"last_failed": _cloud_last_failed,
		"writes": _cloud_write_count,
	}


## Boot read-through (post-#243 — this docstring once claimed
## last-write-wins by saved_at; that is NOT what the code does):
## every local slot file, plus every slot file that exists only
## in the cloud (#107 M-2), is fetched through _cloud_fetch,
## whose verdict comes from _cloud_decide over the copies'
## content-embedded save_seq counters — never the saved_at
## clock string. A winning cloud copy replaces the local file
## only after the local bytes are preserved at <path>.precloud;
## a stale cloud copy is refused and logged. A zero-length
## cloud copy is a clear tombstone: never restored.
func _cloud_sync_down() -> void:
	if not _cloud_available():
		return
	_cloud_fetch(_profile_path_for(_profile_account))
	var fetched := {}
	for mode in [MODE_SOLO, MODE_MP]:
		for slot in list_slots(mode):
			var path := _slot_path(mode, slot)
			fetched[path] = true
			_cloud_fetch(path)
	# Issue #107 (M-2): also fetch slot files that exist ONLY in the
	# cloud. list_slots() scans the LOCAL directory, so on a fresh
	# device (new install, wiped profile) it returns nothing and no run
	# was ever fetched — cross-device continue silently showed zero
	# runs. Enumerate the cloud's own file list and fetch every remote
	# slot file as well. _cloud_fetch's tombstone guard (size <= 0)
	# still applies, so cleared saves are never resurrected.
	for path in _remote_slot_paths(_cloud_file_names()):
		if not fetched.has(path):
			_cloud_fetch(path)


## Names of every file stored in Steam Cloud (the backend's
## RemoteStorage enumeration).
func _cloud_file_names() -> Array:
	if not _cloud_available():
		return []
	return _cloud_backend.file_names()


## Map cloud file names to local slot paths. Cloud names are the
## user://-relative names _cloud_write stored ("runs/<mode>_<slot>.cfg").
## Anything that is not a well-formed slot file (profile, settings,
## foreign files) is ignored, and local paths are rebuilt through
## _slot_path so mode/slot validation and the test scratch dir behave
## exactly like local enumeration.
func _remote_slot_paths(remote_names: Array) -> Array:
	var out: Array = []
	var seen := {}
	var prefix := _relative(RUNS_DIR) + "/"
	for raw in remote_names:
		var rel := str(raw)
		if not rel.begins_with(prefix) or not rel.ends_with(".cfg"):
			continue
		var stem := rel.trim_prefix(prefix).trim_suffix(".cfg")
		var cut := stem.rfind("_")
		if cut <= 0:
			continue
		var mode := stem.substr(0, cut)
		var slot_str := stem.substr(cut + 1)
		if (mode != MODE_SOLO and mode != MODE_MP) or not slot_str.is_valid_int():
			continue
		var path := _slot_path(mode, int(slot_str))
		if path != "" and not seen.has(path):
			seen[path] = true
			out.append(path)
	return out


## Boot read-through for one file. A zero-length cloud copy is a
## clear tombstone: never restored. Issue #243 (design §§3–4): the
## verdict comes from the pure _cloud_decide over content-embedded
## save_seq counters — never from the offset-less saved_at string
## alone, and never from the old unconditional leg that discarded an
## existing local file whose stamp was unreadable. A winning fetch
## over an existing local first preserves the local bytes at
## <path>.precloud and logs both copies' identities; a stale-cloud
## refusal logs how far behind the cloud copy is. Every decided
## outcome is recorded in _cloud_last_sync.
func _cloud_fetch(local_path: String) -> void:
	if local_path == "":
		return
	if not _cloud_available():
		return
	var rel := _relative(local_path)
	if not _cloud_backend.exists(rel):
		return
	var size := _cloud_backend.size(rel)
	if size <= 0:
		return  # clear tombstone (or empty file): don't resurrect
	# Backend read returns {"ret": bool, "buf": PackedByteArray}.
	var result: Dictionary = _cloud_backend.read(rel, size)
	if not bool(result.get("ret", false)):
		return
	var bytes: PackedByteArray = result.get("buf", PackedByteArray())
	if bytes.is_empty():
		return
	var tmp := "user://.cloud_fetch.tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return
	f.store_buffer(bytes)
	f.close()
	var cloud_cfg := ConfigFile.new()
	if cloud_cfg.load(tmp) != OK:
		DirAccess.remove_absolute(tmp)
		return
	DirAccess.remove_absolute(tmp)
	var cloud_desc := _cloud_describe(cloud_cfg, local_path)
	var local_desc := {"exists": false, "has_seq": false, "seq": 0,
		"saved_at": ""}
	var local_bytes := PackedByteArray()
	if FileAccess.file_exists(local_path):
		local_desc["exists"] = true
		local_bytes = FileAccess.get_file_as_bytes(local_path)
		var local_cfg := ConfigFile.new()
		if local_cfg.load(local_path) == OK:
			local_desc = _cloud_describe(local_cfg, local_path)
	var verdict := _cloud_decide(local_desc, cloud_desc)
	var behind := 0
	if bool(local_desc["has_seq"]) and bool(cloud_desc["has_seq"]):
		behind = int(local_desc["seq"]) - int(cloud_desc["seq"])
	if verdict == "take_cloud":
		var sidecar := ""
		if bool(local_desc["exists"]):
			# §4 preservation: the losing local copy survives at
			# <path>.precloud (latest replaced copy only). The suffix
			# keeps it invisible to every consumer — list_slots matches
			# <mode>_<int>.cfg exactly, the cloud enumeration filters
			# on .cfg — and it is never passed to _cloud_write, so it
			# is never uploaded.
			sidecar = local_path + ".precloud"
			var sf := FileAccess.open(sidecar, FileAccess.WRITE)
			if sf != null:
				sf.store_buffer(local_bytes)
				sf.close()
			else:
				sidecar = ""
		# Issue #107 (M-2): on a fresh device the runs directory may not
		# exist yet — create it or the fetched run silently fails to land.
		DirAccess.make_dir_recursive_absolute(local_path.get_base_dir())
		var out := FileAccess.open(local_path, FileAccess.WRITE)
		if out != null:
			out.store_buffer(bytes)
			out.close()
		_cloud_last_sync[rel] = {"verdict": "take_cloud",
			"local_seq": int(local_desc["seq"]),
			"cloud_seq": int(cloud_desc["seq"]), "behind": behind,
			"sidecar": sidecar}
		if bool(local_desc["exists"]):
			push_warning("[SaveManager] Steam Cloud fetch replaced %s: local (seq %d, saved_at %s) -> cloud (seq %d, saved_at %s); previous local copy preserved at %s" % [rel, int(local_desc["seq"]), str(local_desc["saved_at"]), int(cloud_desc["seq"]), str(cloud_desc["saved_at"]), sidecar])
		else:
			print("[SaveManager] Steam Cloud fetch restored %s from the cloud (seq %d, saved_at %s); no local copy existed." % [rel, int(cloud_desc["seq"]), str(cloud_desc["saved_at"])])
	else:
		_cloud_last_sync[rel] = {"verdict": "keep_local",
			"local_seq": int(local_desc["seq"]),
			"cloud_seq": int(cloud_desc["seq"]), "behind": behind,
			"sidecar": ""}
		if behind > 0:
			push_warning("[SaveManager] Steam Cloud copy of %s is %d saves behind local (cloud seq %d < local seq %d); kept local." % [rel, behind, int(cloud_desc["seq"]), int(local_desc["seq"])])


## Issue #243 (design §3): the fetch's verdict, factored PURE — no
## file reads, no clock, no Steam — so the suite can pin the whole
## table. Each side is {exists, has_seq, seq, saved_at} as built by
## _cloud_describe; a zero-length cloud copy (clear tombstone) is
## mapped to exists=false by the fetch's size guard before this is
## ever called. Ordering rests on save_seq wherever both copies
## carry one; the saved_at string survives only on the legacy row,
## narrowed to a strict win over a readable local stamp.
func _cloud_decide(local: Dictionary, cloud: Dictionary) -> String:
	if not bool(cloud.get("exists", false)):
		return "keep_local"
	if not bool(local.get("exists", false)):
		return "take_cloud"  # #107 M-2: fresh-device restore
	if bool(local.get("has_seq", false)) and bool(cloud.get("has_seq", false)):
		return "take_cloud" if int(cloud.get("seq", 0)) > int(local.get("seq", 0)) else "keep_local"
	var local_at := str(local.get("saved_at", ""))
	var cloud_at := str(cloud.get("saved_at", ""))
	if local_at != "" and cloud_at > local_at:
		return "take_cloud"
	return "keep_local"


## Issue #243: one side of a copy pair, in the shape _cloud_decide
## consumes. Run slots carry their stamp inside the run dict; the
## profile carries it in meta. A copy with no save_seq key is legacy
## (has_seq false, seq reads as 0).
func _cloud_describe(cfg: ConfigFile, local_path: String) -> Dictionary:
	var runs_base := _test_runs_dir if _test_runs_dir != "" else RUNS_DIR
	if local_path.begins_with(runs_base):
		var data = cfg.get_value("run", "data", {})
		if data is Dictionary:
			var d: Dictionary = data
			return {"exists": true, "has_seq": d.has("save_seq"),
				"seq": int(d.get("save_seq", 0)),
				"saved_at": str(d.get("saved_at", ""))}
		return {"exists": true, "has_seq": false, "seq": 0, "saved_at": ""}
	return {"exists": true,
		"has_seq": cfg.has_section_key("meta", "save_seq"),
		"seq": int(cfg.get_value("meta", "save_seq", 0)),
		"saved_at": str(cfg.get_value("meta", "saved_at", ""))}


func _saved_at_of(cfg: ConfigFile, local_path: String) -> String:
	var runs_base := _test_runs_dir if _test_runs_dir != "" else RUNS_DIR
	if local_path.begins_with(runs_base):
		var data = cfg.get_value("run", "data", {})
		return str(data.get("saved_at", "")) if data is Dictionary else ""
	return str(cfg.get_value("meta", "saved_at", ""))


# --- Meta progression (lives on the account profile) ---

func get_unlocked_items() -> Array:
	return _profile.get_value("meta", "unlocked_items", [])


## All unlocked achievement IDs.
func get_unlocked_achievements() -> Array:
	return _profile.get_value("meta", "unlocked_achievements", [])


func unlock_item(item_id: String) -> bool:
	var unlocked: Array = get_unlocked_items()
	if item_id in unlocked:
		return false
	unlocked.append(item_id)
	_profile.set_value("meta", "unlocked_items", unlocked)
	save_game()
	return true


func is_item_unlocked(item_id: String) -> bool:
	return item_id in get_unlocked_items()


## Relic Vault (issue #6): earned special ids. Account-level, follows the
## player across runs. Earned via SpecialData.earn().
func get_vault_specials() -> Array:
	return _profile.get_value("meta", "vault_specials", [])


func set_vault_specials(ids: Array) -> void:
	_profile.set_value("meta", "vault_specials", ids)
	save_game()


## Settings (issue #17): per-section key/value store on the profile.
## Used for client-local settings (volumes, CRT, shake, fullscreen).
func set_profile_setting(section: String, key: String, value: Variant) -> void:
	_profile.set_value(section, key, value)
	save_game()


func get_profile_setting(section: String, key: String, default: Variant) -> Variant:
	return _profile.get_value(section, key, default)


func add_run() -> void:
	_profile.set_value("meta", "total_runs", get_total_runs() + 1)
	save_game()


## Apex trophies (issue #5 Phase 3): account-level list of slain apex boss mob
## ids. Shown in the Collection tab; each also unlocks a vault special passive.
func get_apex_trophies() -> Array:
	return _profile.get_value("meta", "apex_trophies", [])


## Record an apex boss kill. Returns true if this is the first kill (no dupes).
func record_apex_trophy(apex_mob_id: String) -> bool:
	var trophies: Array = get_apex_trophies()
	if apex_mob_id in trophies:
		return false
	trophies.append(apex_mob_id)
	_profile.set_value("meta", "apex_trophies", trophies)
	save_game()
	return true


func has_apex_trophy(apex_mob_id: String) -> bool:
	return apex_mob_id in get_apex_trophies()


## Dock trophies (issue #102 Phase 3): account-level list of trophy ids from
## the misty docks level (golden crop; the legendary fish joins in a later
## phase). Parallels the apex trophy pattern; shown in the Collection tab.
func get_dock_trophies() -> Array:
	return _profile.get_value("meta", "dock_trophies", [])


## Record a dock trophy. Returns true if this is the first record (no dupes).
func record_dock_trophy(trophy_id: String) -> bool:
	var trophies: Array = get_dock_trophies()
	if trophy_id in trophies:
		return false
	trophies.append(trophy_id)
	_profile.set_value("meta", "dock_trophies", trophies)
	save_game()
	return true


func has_dock_trophy(trophy_id: String) -> bool:
	return trophy_id in get_dock_trophies()


func get_total_runs() -> int:
	return int(_profile.get_value("meta", "total_runs", 0))


func add_kills(count: int) -> void:
	_profile.set_value("meta", "total_kills", get_total_kills() + count)
	save_game()


func get_total_kills() -> int:
	return int(_profile.get_value("meta", "total_kills", 0))


## Issue #11 Phase 1: Ascension count (permanent XP buff).
func get_ascension_count() -> int:
	return int(_profile.get_value("meta", "ascension_count", 0))


func add_ascension() -> int:
	var n := get_ascension_count() + 1
	_profile.set_value("meta", "ascension_count", n)
	save_game()
	return n


## Ascension XP multiplier: 1.0 + 0.05 * min(count, 10), cap +50%.
func get_ascension_xp_mult() -> float:
	return 1.0 + 0.05 * minf(float(get_ascension_count()), 10.0)


## Issue #312 (ASCEND P1): the refusal reason for an ascend in
## this mode, "" when the mode may ascend. Every refusal speaks —
## the #11 bad_theme lesson: no silent no-op path. Warlord matches
## are match-scoped (no run slot to reset); solo/mp clear their
## slot; LAN is eligible under the explicit mapping that LAN runs
## hold no slot file (#70), so there is nothing to clear.
func ascend_refusal(mode: String) -> String:
	if mode == "warlord":
		return "ASCEND is not available in a Warlord match."
	if mode == MODE_SOLO or mode == MODE_MP or mode == "lan":
		return ""
	return "ASCEND is not available here."


## Issue #312 (ASCEND P1): validate -> increment -> wipe, in
## that order — no path increments without the wipe (the old
## _do_ascend LAN trap: it would have errored, cleared nothing,
## and still incremented). The wipe is the RUN SLOT ONLY
## (Jesse's clarification, 2026-12-13): the portable character
## build record (#290) is profile-level and is NOT touched —
## build, Deep Tree, family collection and vault specials all
## survive, and the fresh run ports the build back in at spawn.
## LAN clears no file (no slot file exists, #70); the wipe cost
## there is the transition itself. Returns {ok, reason, count}.
func ascend_execute(mode: String, slot: int) -> Dictionary:
	var reason := ascend_refusal(mode)
	if reason != "":
		return {"ok": false, "reason": reason,
			"count": get_ascension_count()}
	var n := add_ascension()
	if mode == MODE_SOLO or mode == MODE_MP:
		clear_run(mode, slot)
	return {"ok": true, "reason": "", "count": n}


func set_deepest_cycle(cycle: int) -> void:
	if cycle > get_deepest_cycle():
		_profile.set_value("meta", "deepest_cycle", cycle)
		save_game()


## Issue #234: the main menu's "Buildings cleared"
## figure — the highest buildings_cleared across all
## REVEALED run saves (both modes: a save with
## proc-gen unlocked is the gate), or -1 when no save
## has revealed yet (the menu then shows no segment
## at all). Display-only: the deepest-cycle profile
## stat above stays — achievements read it.
func max_buildings_cleared() -> int:
	var best := -1
	for mode in [MODE_SOLO, MODE_MP]:
		for entry in list_runs(mode):
			var run: Dictionary = entry["run"]
			if bool(run.get("revealed", false)):
				best = maxi(best, int(run.get(
					"buildings_cleared", 0)))
	return best


func get_deepest_cycle() -> int:
	return int(_profile.get_value("meta", "deepest_cycle", 0))


func add_cash_earned(amount: int) -> void:
	_profile.set_value("meta", "total_cash_earned", get_total_cash_earned() + amount)
	save_game()


func get_total_cash_earned() -> int:
	return int(_profile.get_value("meta", "total_cash_earned", 0))


# --- Achievements & Meta Unlocks ---
# Broaden (new items/builds), not flatten (no raw stats).

const ACHIEVEMENTS := [
	{"id": "kill_100", "name": "Slayer", "desc": "Kill 100 mobs", "item": "void_blade", "check": "kills", "threshold": 100},
	{"id": "cycle_2", "name": "Explorer", "desc": "Reach Cycle 2", "item": "phoenix_feather", "check": "cycle", "threshold": 2},
	{"id": "cash_1000", "name": "Entrepreneur", "desc": "Earn $1000 at MegaMart", "item": "storm_caller", "check": "cash", "threshold": 1000},
	{"id": "drafted", "name": "Drafted", "desc": "Unlock the secret Architect class", "item": "", "check": "manual", "threshold": 1},
]


func check_achievements() -> Array:
	# Returns list of newly unlocked achievement IDs.
	var unlocked := []
	var done: Array = _profile.get_value("meta", "unlocked_achievements", [])
	for a in ACHIEVEMENTS:
		if a["id"] in done:
			continue
		var progress := 0
		match a["check"]:
			"kills":
				progress = get_total_kills()
			"cycle":
				progress = get_deepest_cycle()
			"cash":
				progress = get_total_cash_earned()
			"manual":
				# Never auto-fires; granted via unlock_achievement().
				progress = 0
		if progress >= a["threshold"]:
			done.append(a["id"])
			unlocked.append(a["id"])
			if str(a["item"]) != "":
				unlock_item(a["item"])
	if not unlocked.is_empty():
		_profile.set_value("meta", "unlocked_achievements", done)
		save_game()
	return unlocked


## Manually grant an achievement (for "manual"-check achievements).
## Returns true if newly unlocked.
func unlock_achievement(ach_id: String) -> bool:
	var done: Array = _profile.get_value("meta", "unlocked_achievements", [])
	if ach_id in done:
		return false
	done.append(ach_id)
	for a in ACHIEVEMENTS:
		if a["id"] == ach_id and str(a.get("item", "")) != "":
			unlock_item(a["item"])
	_profile.set_value("meta", "unlocked_achievements", done)
	save_game()
	return true


func get_achievement_progress(ach_id: String) -> Dictionary:
	for a in ACHIEVEMENTS:
		if a["id"] == ach_id:
			var progress := 0
			match a["check"]:
				"kills":
					progress = get_total_kills()
				"cycle":
					progress = get_deepest_cycle()
				"cash":
					progress = get_total_cash_earned()
				"manual":
					progress = 1 if a["id"] in _profile.get_value("meta", "unlocked_achievements", []) else 0
			return {"name": a["name"], "desc": a["desc"], "progress": progress, "threshold": a["threshold"], "done": progress >= a["threshold"]}
	return {}


# --- Architect Cipher (meta) ---
# Fragments: Array[int] of collected poem indices 0..7, permanent like achievements.

func get_cipher_fragments() -> Array:
	return _profile.get_value("meta", "cipher_fragments", [])


## Grant a fragment. Returns true if newly added.
func add_cipher_fragment(idx: int) -> bool:
	var frags: Array = get_cipher_fragments()
	if idx in frags:
		return false
	frags.append(idx)
	_profile.set_value("meta", "cipher_fragments", frags)
	save_game()
	return true


# --- Combo Finishers codex (issue #8, account-level meta) ---
# Discovered finisher ids; permanent like achievements.

func get_combos_discovered() -> Array:
	return _profile.get_value("meta", "combos_discovered", [])


## Record a finisher discovery. Returns true if newly discovered.
func add_combo_discovered(finisher_id: String) -> bool:
	var found: Array = get_combos_discovered()
	if finisher_id in found:
		return false
	found.append(finisher_id)
	_profile.set_value("meta", "combos_discovered", found)
	save_game()
	return true


func is_architect_unlocked() -> bool:
	return bool(_profile.get_value("meta", "architect_unlocked", false))


## Permanently unlock the Architect class. Returns true if newly unlocked.
func unlock_architect() -> bool:
	if is_architect_unlocked():
		return false
	_profile.set_value("meta", "architect_unlocked", true)
	save_game()
	return true


func is_vault_cleared() -> bool:
	return bool(_profile.get_value("meta", "mason_vault_cleared", false))


## Record a completed Mason's Vault rite (issue #186). Returns
## true if newly set.
func set_vault_cleared() -> bool:
	if is_vault_cleared():
		return false
	_profile.set_value("meta", "mason_vault_cleared", true)
	save_game()
	return true


# --- Settings ---
func get_setting(section: String, key: String, default = null):
	return _settings.get_value(section, key, default)


func set_setting(section: String, key: String, value) -> void:
	_settings.set_value(section, key, value)
	save_settings()


## Affinity family collections (issue #4 Phase 2): permanent per-class
## account meta — {family_id: {"traits": [ids], "signature": bool}}.
## Persisted on every run save and level transition, loaded on player spawn.
## In MP each client writes only their OWN local profile (never the host's,
## never a peer's): collections never cross peers.
func save_collections(class_id: String, collection: Dictionary) -> void:
	_profile.set_value("collections", class_id, (collection as Dictionary).duplicate(true))
	save_game()


func load_collections(class_id: String) -> Dictionary:
	var c: Variant = _profile.get_value("collections", class_id, {})
	if c is Dictionary:
		return (c as Dictionary).duplicate(true)
	return {}


## Union of two collections: every earned trait kept, signature is OR.
## Used on spawn so a profile copy and a run-state copy can never downgrade
## each other regardless of which was written last.
static func merge_collections(a: Dictionary, b: Dictionary) -> Dictionary:
	var out := (a as Dictionary).duplicate(true)
	for fid in b:
		if not (b[fid] is Dictionary):
			continue
		if not out.has(fid):
			out[fid] = (b[fid] as Dictionary).duplicate(true)
			continue
		var oa: Dictionary = out[fid]
		var ob: Dictionary = b[fid]
		var traits: Array = oa.get("traits", [])
		for t in ob.get("traits", []):
			if not traits.has(t):
				traits.append(t)
		oa["traits"] = traits
		oa["signature"] = bool(oa.get("signature", false)) or bool(ob.get("signature", false))
	return out


## Persist collections found in a run dict into the LOCAL profile.
## Solo: the run's own player_state. MP: ONLY the host's roster entry —
## clients persist their own collections on their own machines (see
## board_train_interior), so the host never writes a peer's unlocks.
## Empty collections never clobber earned ones.
func _persist_run_collections(run: Dictionary, mode: String) -> void:
	if mode == MODE_SOLO:
		var ps: Dictionary = run.get("player_state", {})
		_persist_one_collection(str(run.get("class_id", "")), ps)
		return
	for entry in run.get("roster", []):
		if entry is Dictionary and bool(entry.get("is_host", false)):
			_persist_one_collection(str(entry.get("class_id", "")),
				entry.get("player_state", {}))
			break


func _persist_one_collection(class_id: String, player_state: Variant) -> void:
	if class_id.is_empty() or not (player_state is Dictionary):
		return
	var coll: Variant = (player_state as Dictionary).get("family_collection", {})
	if coll is Dictionary and not (coll as Dictionary).is_empty():
		save_collections(class_id, coll)


## One-time import of pre-slot saves into the slot system. Solo legacy
## files migrate newest-first into empty solo slots (slot 0 = most recent);
## the old MP file goes to the first empty MP slot. Anything that fits
## nowhere stays on disk as overflow and keeps showing up in
## list_legacy_saves(). Legacy files are COPIED, never moved or deleted.
func _migrate_legacy() -> void:
	if bool(_profile.get_value("meta", "legacy_migrated", false)):
		return
	_migrate_legacy_meta()
	var migrated: Array = _profile.get_value("meta", "legacy_migrated_paths", [])
	var solos: Array = []
	var mps: Array = []
	for e in _legacy_entries():
		if migrated.has(e["path"]):
			continue
		if e["mode"] == MODE_SOLO:
			solos.append(e)
		else:
			mps.append(e)
	# Newest first: the run the player touched last lands in slot 0.
	solos.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return str(a["saved_at"]) > str(b["saved_at"]))
	for e in solos:
		var slot := _first_empty_slot(MODE_SOLO)
		if slot < 0:
			break  # overflow: stays on disk, still listed
		var data: Dictionary = (e["run"] as Dictionary).duplicate(true)
		data["class_id"] = e["class_id"]
		save_run(data, MODE_SOLO, slot, true)
		migrated.append(e["path"])
	for e in mps:
		var slot := _first_empty_slot(MODE_MP)
		if slot < 0:
			break
		save_run((e["run"] as Dictionary).duplicate(true), MODE_MP, slot, true)
		migrated.append(e["path"])
	_profile.set_value("meta", "legacy_migrated", true)
	_profile.set_value("meta", "legacy_migrated_paths", migrated)
	save_game()


## Legacy run files still on disk that were never migrated into a slot
## (overflow, or slots were occupied at migration time). [{path, mode,
## class_id, saved_at, run}]. Migrated files are not listed — their runs
## already live in slots.
func list_legacy_saves() -> Array:
	var migrated: Array = _profile.get_value("meta", "legacy_migrated_paths", [])
	var out: Array = []
	for e in _legacy_entries():
		if not migrated.has(e["path"]):
			out.append(e)
	return out


## Every legacy run file on disk, regardless of migration state.
func _legacy_entries() -> Array:
	var out: Array = []
	for cid in LEGACY_SOLO_CLASSES:
		var path := LEGACY_SOLO_PATTERN % cid
		if FileAccess.file_exists(path):
			var run := _read_legacy_run(path)
			if not run.is_empty():
				out.append({"path": path, "mode": MODE_SOLO, "class_id": cid,
					"saved_at": _legacy_saved_at(path, run), "run": run})
	if FileAccess.file_exists(LEGACY_MP_PATH):
		var mrun := _read_legacy_run(LEGACY_MP_PATH)
		if not mrun.is_empty():
			# Ancient single-slot era: a solo run could sit in run_save.cfg.
			var mmode := MODE_MP if bool(mrun.get("is_multiplayer", true)) else MODE_SOLO
			out.append({"path": LEGACY_MP_PATH, "mode": mmode,
				"class_id": str(mrun.get("class_id", "warrior")),
				"saved_at": _legacy_saved_at(LEGACY_MP_PATH, mrun), "run": mrun})
	return out


func _read_legacy_run(path: String) -> Dictionary:
	var cfg := ConfigFile.new()
	if cfg.load(path) != OK:
		return {}
	var data = cfg.get_value("run", "data", {})
	return (data as Dictionary).duplicate(true) if data is Dictionary else {}


## Recency for ordering: the stamped saved_at, else the file mtime.
func _legacy_saved_at(path: String, run: Dictionary) -> String:
	var stamped := str(run.get("saved_at", ""))
	if stamped != "":
		return stamped
	return Time.get_datetime_string_from_unix_time(FileAccess.get_modified_time(path))


func _first_empty_slot(mode: String) -> int:
	return next_free_slot(mode)


## One-time import of the pre-profile meta (user://savegame.cfg) into the
## account profile. Merge-only: arrays union, counters take max, bools OR.
## The legacy file is left on disk.
func _migrate_legacy_meta() -> void:
	if not FileAccess.file_exists(LEGACY_PROFILE_PATH):
		return
	var old := ConfigFile.new()
	if old.load(LEGACY_PROFILE_PATH) != OK:
		return
	for key in ["unlocked_items", "unlocked_achievements", "cipher_fragments"]:
		var union: Array = _profile.get_value("meta", key, [])
		for v in old.get_value("meta", key, []):
			if not union.has(v):
				union.append(v)
		_profile.set_value("meta", key, union)
	for key in ["total_runs", "total_kills", "deepest_cycle", "total_cash_earned"]:
		_profile.set_value("meta", key, maxi(int(_profile.get_value("meta", key, 0)),
			int(old.get_value("meta", key, 0))))
	if bool(old.get_value("meta", "architect_unlocked", false)):
		_profile.set_value("meta", "architect_unlocked", true)
	if bool(old.get_value("meta", "mason_vault_cleared", false)):
		_profile.set_value("meta", "mason_vault_cleared", true)


# --- Run slots ---
# user://runs/<mode>_<slot>.cfg, slot dynamic in
# [0, MAX_DYNAMIC_SLOTS). Each slot file stores one run dict
# (save_version + saved_at ride inside it). Auto-saved on every
# level transition (annex departure); cleared on death.

## Slot file path. Slot is an int in [0, MAX_DYNAMIC_SLOTS);
## anything else is rejected ("").
func _slot_path(mode: String, slot: int) -> String:
	if mode != MODE_SOLO and mode != MODE_MP:
		push_error("[SaveManager] Bad slot mode: %s" % mode)
		return ""
	if slot < 0 or slot >= MAX_DYNAMIC_SLOTS:
		push_error("[SaveManager] Slot out of range: %d" % slot)
		return ""
	var base := _test_runs_dir if _test_runs_dir != "" else RUNS_DIR
	return "%s/%s_%d.cfg" % [base, mode, slot]


## Issue #290 (procedural items P6, spec §10): the
## mode-independent character record lives in the profile
## layer, keyed by class. Run saves reference it; they do
## not embed a second copy of the inventory
## (no-duplication: items exist once, on the character).
func save_character_record(class_id: String, record: Dictionary) -> void:
	_profile.set_value("characters", class_id, record.duplicate(true))
	save_game()


func load_character_record(class_id: String) -> Dictionary:
	var rec = _profile.get_value("characters", class_id, {})
	if rec is Dictionary:
		return (rec as Dictionary).duplicate(true)
	return {}


## Issue #290: write the local build back to the one
## character record and replace the build keys in the run
## data with a character_ref marker. Local = the solo
## player_state, the MP host roster entry, and the top-level
## host mirror. Guest roster entries stay embedded (the
## host's session copy; the guest's own record lives on
## their machine). A fresh build never overwrites an earned
## record (a fresh-builds-only session must not wipe the
## solo build): that run embeds its fresh state as before.
func _reference_local_build(data: Dictionary, mode: String) -> void:
	var states: Array = []
	if data.get("player_state") is Dictionary:
		states.append([data, "player_state",
			str(data.get("class_id", ""))])
	if mode == MODE_MP and data.get("roster") is Array:
		for entry in data["roster"]:
			if entry is Dictionary \
					and bool((entry as Dictionary).get("is_host", false)) \
					and (entry as Dictionary).get("player_state") is Dictionary:
				states.append([entry, "player_state",
					str((entry as Dictionary).get("class_id", ""))])
	for item in states:
		var holder: Dictionary = item[0]
		var state: Dictionary = holder[item[1]]
		var class_id: String = item[2]
		if class_id == "" or state.is_empty():
			continue
		var record := CharacterRecord.extract_build(state)
		if record.is_empty():
			continue
		if CharacterRecord.is_fresh(record) \
				and not CharacterRecord.is_fresh(
					load_character_record(class_id)):
			continue
		save_character_record(class_id, record)
		holder[item[1]] = CharacterRecord.strip_build(state, class_id)


## Issue #290: rehydrate a loaded run — a player_state
## carrying character_ref merges the one character record's
## build back in, so every consumer sees the full state. A
## missing record degrades to the run keys alone (fresh
## build), never a crash. Old saves (embedded build, no
## reference) pass through unchanged; the first save_run
## migrates them additively.
func _rehydrate_local_build(data: Dictionary) -> Dictionary:
	var out := data
	var ps = out.get("player_state")
	if ps is Dictionary and (ps as Dictionary).has(CharacterRecord.REF_KEY):
		out["player_state"] = CharacterRecord.merge_build(ps,
			load_character_record(str((ps as Dictionary)[CharacterRecord.REF_KEY])))
	if out.get("roster") is Array:
		for entry in out["roster"]:
			if entry is Dictionary:
				var eps = (entry as Dictionary).get("player_state")
				if eps is Dictionary \
						and (eps as Dictionary).has(CharacterRecord.REF_KEY):
					entry["player_state"] = CharacterRecord.merge_build(eps,
						load_character_record(
							str((eps as Dictionary)[CharacterRecord.REF_KEY])))
	return out


## Save a run into a slot. Stamps saved_at + save_version and the mode's
## is_multiplayer flag. Atomic write (.tmp rename) + cloud write-through.
## keep_saved_at (migration only): preserve an existing saved_at stamp
## instead of re-stamping. Returns false when the slot is invalid.
func save_run(run: Dictionary, mode: String, slot: int, keep_saved_at := false) -> bool:
	var path := _slot_path(mode, slot)
	if path == "":
		return false
	# Issue #274: a crash mid-write names the save here.
	CrashLog.breadcrumb("save write",
		"mode=%s slot=%d" % [mode, slot])
	var runs_base := _test_runs_dir if _test_runs_dir != "" else RUNS_DIR
	DirAccess.make_dir_recursive_absolute(runs_base)
	# Issue #243 (design §2): the slot's current on-disk save_seq is
	# read BEFORE the atomic rename below replaces the file — the
	# counter's integrity lives in that ordering, and the .tmp staging
	# never becomes a second source of seq truth. -1 = no readable
	# seq on disk (absent file, or a legacy seq-less copy).
	var disk_seq := -1
	if FileAccess.file_exists(path):
		var prev := ConfigFile.new()
		if prev.load(path) == OK:
			var pd = prev.get_value("run", "data", {})
			if pd is Dictionary and (pd as Dictionary).has("save_seq"):
				disk_seq = int((pd as Dictionary)["save_seq"])
	var cfg := ConfigFile.new()
	var data := run.duplicate(true)
	if not keep_saved_at or str(data.get("saved_at", "")) == "":
		data["saved_at"] = Time.get_datetime_string_from_system()
	if keep_saved_at:
		# Migration re-write: preserve the existing seq exactly as
		# saved_at is preserved — never mint newness for old content.
		if disk_seq >= 0:
			data["save_seq"] = disk_seq
	else:
		data["save_seq"] = maxi(disk_seq, 0) + 1
	data["save_version"] = SAVE_VERSION
	data["is_multiplayer"] = (mode == MODE_MP)
	# Issue #290: the local build writes back to the one
	# character record; the run file references it.
	_reference_local_build(data, mode)
	cfg.set_value("run", "data", data)
	# Atomic write: save to temp, then rename.
	var tmp_path := path + ".tmp"
	if cfg.save(tmp_path) != OK:
		return false
	DirAccess.rename_absolute(tmp_path, path)
	# Phase 2: collections ride along on every run save (host-only in MP).
	_persist_run_collections(run, mode)
	_cloud_write(_relative(path), FileAccess.get_file_as_bytes(path))
	return true


## Migration hook (issue #111, Save-Format Future-Proofing): every run
## dict passes through here on load — load_run is the ONLY caller. Pure
## dict -> dict: the input is never mutated, no key is ever deleted,
## and the transform is idempotent. At SAVE_VERSION 1 this is a true
## identity; the hook exists so a future format converter has exactly
## one place to upgrade old saves. is_save_compatible keeps its own
## semantics and does not route through here.
func migrate_run(run: Dictionary) -> Dictionary:
	var out := run.duplicate(true)
	# v1 -> v2 (issue #192): ATK SPD's per-point rate went
	# 0.001 -> 0.01 on Jesse's tuning order. A stored
	# bonus_atk_spd is an accumulated fraction written at the
	# old rate by the single spend path, so a v1 run's values
	# rescale x10 — points already spent buy the same
	# 1%-per-point they cost now. Version-gated: a v2 dict
	# never re-enters the branch, and every load of a
	# still-v1 file starts from the on-disk value, so the
	# rescale is idempotent until the next save_run stamps
	# v2 permanently. The top-level player_state (the solo
	# record / the MP derived mirror of roster[0]) and every
	# roster entry rescale together, keeping the mirror true.
	if not out.is_empty() and int(out.get("save_version", 0)) < 2:
		_rescale_atk_spd_state(out.get("player_state"))
		var roster_v: Variant = out.get("roster", [])
		if roster_v is Array:
			for entry in roster_v:
				if entry is Dictionary:
					_rescale_atk_spd_state((entry as Dictionary).get("player_state"))
		out["save_version"] = 2
	return out


## Issue #192: the v1 -> v2 rescale for one player_state.
## Absent key stays absent (pre-#184 states have no ATK SPD
## investment to convert; apply_state defaults the stat).
func _rescale_atk_spd_state(state: Variant) -> void:
	if state is Dictionary and (state as Dictionary).has("bonus_atk_spd"):
		(state as Dictionary)["bonus_atk_spd"] = float((state as Dictionary)["bonus_atk_spd"]) * 10.0


## Load a run from a slot. {} when empty or the slot is invalid.
func load_run(mode: String, slot: int) -> Dictionary:
	var path := _slot_path(mode, slot)
	if path == "":
		return {}
	var cfg := ConfigFile.new()
	if cfg.load(path) != OK:
		return {}
	var data = cfg.get_value("run", "data", {})
	if data is Dictionary:
		# Issue #290: a referenced build rehydrates from the
		# one character record before any consumer reads it.
		return _rehydrate_local_build(migrate_run(data))
	return {}


func has_run(mode: String, slot: int) -> bool:
	return not load_run(mode, slot).is_empty()


## Death clears only that slot. The cloud copy gets an empty tombstone so
## boot read-through can't resurrect a cleared run.
func clear_run(mode: String, slot: int) -> void:
	var path := _slot_path(mode, slot)
	if path == "":
		return
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	_cloud_write(_relative(path), PackedByteArray())


## All occupied slots for a mode: [{slot, run}], ordered by slot.
func list_runs(mode: String) -> Array:
	var out: Array = []
	if mode != MODE_SOLO and mode != MODE_MP:
		return out
	for slot in list_slots(mode):
		var run := load_run(mode, slot)
		if not run.is_empty():
			out.append({"slot": slot, "run": run})
	return out


## True if the slot's saved run matches the current format.
func is_save_compatible(mode: String, slot: int) -> bool:
	var run := load_run(mode, slot)
	if run.is_empty():
		return false
	return int(run.get("save_version", 0)) == SAVE_VERSION


## Issue #111 minor 2: a multiplayer save written before roster entries
## existed carries no roster — it loads fine but restores NOBODY (the
## continue flow matches joiners against the roster and the host looks
## up their own entry in it). Current-format producers always write a
## non-empty roster (the host's own entry at minimum), so an MP run
## with a missing/empty roster is exactly the legacy shape. Detection
## only — there is deliberately NO converter for these saves (Jesse's
## ruling); callers warn with LEGACY_MP_SAVE_MESSAGE instead.
func is_legacy_mp_save(run: Dictionary) -> bool:
	if run.is_empty() or not bool(run.get("is_multiplayer", false)):
		return false
	var roster: Variant = run.get("roster", [])
	return not (roster is Array) or (roster as Array).is_empty()


## Human-readable one-line summary for a run dict. Slot context ("Slot 2")
## is added by the UI.
func run_summary(run: Dictionary) -> String:
	if run.is_empty():
		return ""
	var theme_id := str(run.get("theme_id", "village"))
	var theme_name := theme_id.capitalize()
	# Friendly theme names.
	match theme_id:
		"village":
			theme_name = "Village Outskirts"
		"dungeon":
			theme_name = "The Dungeon"
		"depths":
			theme_name = "The Depths"
		"supermarket":
			theme_name = "MegaMart Supermarket"
		"warlord":
			theme_name = "Warlord's Domain"
	# Jesse 2026-10-11: station saves show the cleared level (where you are),
	# not the next level (where you're going).
	var at_station := bool(run.get("at_station", false))
	var display_theme_id := theme_id
	var display_level := int(run.get("level_number", 1))
	if at_station and display_level > 1:
		var cleared := display_level - 1
		display_theme_id = Dungeon.rotation_theme_at(cleared)
		display_level = cleared
	var display_theme_name := display_theme_id.capitalize()
	match display_theme_id:
		"village":
			display_theme_name = "Village Outskirts"
		"dungeon":
			display_theme_name = "The Dungeon"
		"depths":
			display_theme_name = "The Depths"
		"supermarket":
			display_theme_name = "MegaMart Supermarket"
		"warlord":
			display_theme_name = "Warlord's Domain"
	var level_label := "Level %d" % display_level
	if at_station:
		level_label = "Level %d (At Station)" % display_level
	# Jesse 2026-10-11: show saved wave so it's visible in the file list.
	var wave_num := int(run.get("wave", 0))
	if wave_num > 0 and not at_station:
		level_label += " · Wave %d" % wave_num
	if bool(run.get("is_multiplayer", false)):
		var roster: Array = run.get("roster", [])
		var names: Array = []
		for entry in roster:
			var ps2: Dictionary = entry.get("player_state", {})
			names.append("%s %d" % [str(entry.get("class_id", "?")).capitalize(), int(ps2.get("level", 1))])
		return "%d players (%s) · %s · %s" % [roster.size(), ", ".join(names), display_theme_name, level_label]
	var ps: Dictionary = run.get("player_state", {})
	var lvl := int(ps.get("level", 1))
	var class_id := str(run.get("class_id", "warrior")).capitalize()
	return "Lv %d %s · %s · %s" % [lvl, class_id, display_theme_name, level_label]
