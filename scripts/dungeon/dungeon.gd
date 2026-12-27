class_name Dungeon
extends Node3D
## Procedural arena scene. The server picks a theme + seed; every peer runs
## ProcGen.generate() locally to build a byte-identical map, so only the
## seed (one int) crosses the network. Gameplay (waves, mobs, loot) stays
## server-authoritative exactly as before.
##
## Run handoff (set before change_scene_to_file):
##   next_theme_id / next_seed / next_level_number / saved_player_state
##   TrainInterior.passenger_classes / ride_theme_id (train interior boarding)

## Multiplayer save: roster collection state.
const SAVE_STATE_TIMEOUT := 3.0
var _save_roster: Array = []
var _save_pending: Dictionary = {}
var _save_base: Dictionary = {}
## Slot index of the in-flight MP save (threaded through the save RPCs so a
## stale client response can't land in the wrong slot's roster).
var _save_slot := -1

const PlayerScene := preload("res://scenes/player/player.tscn")
const MobScene := preload("res://scenes/mobs/mob.tscn")
const PickupScene := preload("res://scenes/items/item_pickup.tscn")
const HudScene := preload("res://scenes/ui/hud.tscn")
const DecoyScript := preload("res://scripts/combat/decoy.gd")

const MAX_CONCURRENT := 8
const TOTAL_WAVES := 5
const INTERMISSION_TIME := 10.0
const THEME_ORDER: Array[String] = ["village", "dungeon", "depths", "supermarket", "warlord"]

## Issue #201 (P1 Slice 1): the Act 1 sequence — the six opening
## levels in order. Misty Docks sits inside the sequence (it is
## step 4, not an opt-in), and Warlord's Domain closes it. This
## order keys Act 1 progression; THEME_ORDER above still keys the
## legacy cycle rotation and is untouched.
const ACT1_ORDER: Array[String] = ["village", "dungeon", "depths", "supermarket", "misty_docks", "warlord"]

## Danger model (Phase 3): base tier per theme × depth scaling.
## Single source of truth for mob HP/damage, XP, and loot sell values.
## (mason_vault's tier 2 is a PLACEHOLDER — Jesse tunes it at #182 P4.)
## Risk/reward: picking a harder destination pays more if you survive.
const DANGER_TIERS := {"village": 1, "dungeon": 2, "depths": 3, "supermarket": 1, "warlord": 4, "apex": 4, "misty_docks": 1, "mason_vault": 2}
const TIER_MULT := {1: 1.0, 2: 1.3, 3: 1.7, 4: 2.2}

## Apex arena (issue #5): every 3rd cycle the warlord board row becomes the
## APEX ARENA. The rotating apex boss hits harder than the base boss it is
## cloned from; the arena picks the boss by cycle: 3->boar, 6->warden,
## 9->horror, then repeating.
const APEX_BOSS_IDS := ["apex_boar", "apex_warden", "apex_horror"]
const APEX_HP_MULT := 2.5
const APEX_DMG_MULT := 1.5


static func danger_mult(theme_id: String, level_number: int) -> float:
	return float(TIER_MULT[int(DANGER_TIERS.get(theme_id, 1))]) * pow(1.15, float(level_number - 1))


## Apex cycle detection (issue #5 Phase 1): true on every 3rd cycle
## (3, 6, 9...), when the warlord slot becomes the APEX ARENA.
static func is_apex_cycle(cycle_number: int) -> bool:
	return cycle_number >= 1 and cycle_number % 3 == 0


## Apex boss rotation (issue #5): cycle 3 -> boar, 6 -> warden, 9 -> horror,
## then repeating. Only meaningful on apex cycles.
static func apex_boss_id(cycle_number: int) -> String:
	var idx := int(cycle_number / 3 - 1) % APEX_BOSS_IDS.size()
	return APEX_BOSS_IDS[idx]


## Issue #182 (Mason's Vault P1): the vault gate verdict, mirrored
## from NetworkManager's host computation by the lan_sync handler
## on every peer. When it is false the vault does not exist
## anywhere a player
## can see (secrecy is structural).
static var vault_gate_open := false

## Issue #201 (P1 Slice 1): Act 1 axis state for the current run.
## act1_step = Act 1 levels completed (0-5) while the axis is
## open; -1 = the axis is closed (legacy formula rules). It is
## run state, set by run creation (0), by continues (the save's
## stored key, else derived from the saved theme's position),
## and by every departure (the destination's step). The default
## is closed so out-of-run callers (menus, tooling, the suite)
## see exactly the pre-P1 formula behavior.
static var act1_step := -1
## Issue #201 (P1 Slice 1, spec section 5): the successor a
## Vault detour defers. Boarding to the Vault records it;
## departing the Vault goes there, never to a Vault "successor".
## Stored as an additive run-save key alongside act1_step.
static var vault_return_theme := ""

## Issue #203 (P3): the reveal state. Set once, server-side, on
## the Warlord clear that ends the ascent; carried as additive
## run-save keys (revealed / buildings_cleared / home_anchor) and
## restored beside act1_step. `revealed` retires the interim's
## departure machinery for the run; `buildings_cleared` is Act
## 2's counter (the home building satisfies the clear rule the
## moment the reveal lands, so it starts at 1); `home_anchor` is
## the world placement record P4/P5 re-derive the vista from.
static var revealed := false
static var buildings_cleared := 0
static var home_anchor := {}

## Jesse's verbatim toast (design paper section 1, P3 spec
## section 1 beat 2) — lowercase as written, no punctuation
## added. Pinned literally in the suite.
const REVEAL_TOAST := "congratulations on beating warlords domain, welcome to the real world."
## P3 pacing (fork F3): the toast holds at most this long while
## the inner ring builds behind it — on the bound the drop
## proceeds anyway and the ring streams in (never a soft-lock).
const REVEAL_RING_BOUND_S := 3.0
## The walls sink over this window; the RTS clutter fades in it.
const REVEAL_SINK_S := 2.5
## The home building's floors: the six Act 1 levels (Jesse's
## continuity ruling — the first building is exactly six floors).
const REVEAL_FLOORS := 6


## P3 arming (fork F1 — PROXY ARM, ruled by Jesse): P1-native
## runs arm at the sixth step (act1_step == 5, the Warlord level
## in progress); axis-closed unrevealed runs arm on the level-6
## proxy (the ascent happened in some earlier loop). Below 6 an
## axis-closed run does NOT arm — a beelined early Warlord clear
## is not an ascent.
static func reveal_armed(step: int, lvl: int) -> bool:
	if step == 5:
		return true
	if step < 0 and lvl >= 6:
		return true
	return false


## The exterior shaft's height: six floor-bands to street level.
static func reveal_shaft_height() -> float:
	return float(REVEAL_FLOORS) * RevealWorldGen.FLOOR_HEIGHT


## The deterministic world anchor (P3 spec section 2): the
## nearest settlement center to the world origin, by a fixed
## search over the generator's own settlement functions — pure
## data, identical on every peer. The reserved rect is the arena
## footprint centered on that anchor. `footprint` is the current
## arena's width in meters (grid_size * cell_size).
static func compute_home_anchor(footprint: float) -> Dictionary:
	var best: Dictionary = {}
	var best_d := INF
	for gx in range(-2, 3):
		for gz in range(-2, 3):
			var s: Dictionary = RevealWorldGen.settlement_in_cell(
				RevealWorldGen.WORLD_SEED, gx, gz)
			if s.is_empty():
				continue
			var c: Vector2 = s["center"]
			if c.length() < best_d:
				best_d = c.length()
				best = s
	var c: Vector2 = best.get("center", Vector2.ZERO)
	return {"anchor_x": c.x, "anchor_z": c.y,
		"rect_x": c.x - footprint * 0.5, "rect_z": c.y - footprint * 0.5,
		"rect_w": footprint, "rect_d": footprint,
		"kind": str(best.get("kind", ""))}


## Continues restore the reveal state from the run's additive
## keys (absent = unrevealed, the pre-P3 shape).
static func restore_reveal_state(run: Dictionary) -> void:
	revealed = bool(run.get("revealed", false))
	buildings_cleared = int(run.get("buildings_cleared", 0))
	home_anchor = (run.get("home_anchor", {}) as Dictionary).duplicate()
	seed_home_ledger()


## The home building's ledger key ("" before the reveal):
## the min-corner lot of the anchor rect — the derivation
## home_building() and FloorGen share.
static func home_key() -> String:
	if home_anchor.is_empty():
		return ""
	return "%d,%d" % [
		int(floor(float(home_anchor["rect_x"]) / 8.0)),
		int(floor(float(home_anchor["rect_z"]) / 8.0))]


## Issue #205 S3: the home building's floors ARE the six
## Act 1 levels — beaten during Act 1 — so its ledger
## entry stands pre-cleared from the reveal on, and the
## building never counts twice (buildings_cleared already
## holds its 1 from P3). Idempotent; called wherever the
## reveal state is (re)established.
static func seed_home_ledger() -> void:
	var hk := home_key()
	if hk == "":
		return
	floor_masks[hk] = (1 << 6) - 1
	if not floor_counted.has(hk):
		floor_counted.append(hk)


## Fresh runs open unrevealed.
static func reset_reveal_state() -> void:
	revealed = false
	buildings_cleared = 0
	home_anchor = {}

## Issue #204 (P4): the Act 2 record — where the run lives
## once it has entered the real world. Mirrored as statics
## (the reveal pattern), carried in the run save as the
## additive `act2` dict plus `world_time`:
##   context          "" (still Act 1) or "world"
##   cleared          the cleared-buildings set as a container
##                    of anchor-lot keys — the home building's
##                    entry is written at world entry (it cleared
##                    at the reveal; P3 counted it)
##   anchor_building  the respawn anchor's building key
##   anchor_doorstep  the anchor resolved to its DOORSTEP point
##                    (the gate-confirmed section-4 reading:
##                    street death respawns there)
##   last_transition  {building, point} — continues land at
##                    transition points, never mid-street.
static var act2_context := ""
static var act2_cleared: Array = []
## Issue #244 (train T1): the discovered train-network
## set — city cell keys ("gx,gz") the run has found.
## Server-owned progression (spec section 7): the graph
## itself is never saved, it derives from this set plus
## the seed on every peer (TrainNetwork). Carried in the
## act2 record beside cleared; absent in a pre-train
## save = undiscovered, and the world entry arm
## initializes it from the home ring.
static var act2_train_cities: Array = []
## Issue #258: the discovered set's version — bumped
## on EVERY mutation of the set (the apply funnel, the
## initial-ring assignment, restores and resets). The
## derived-network bundle is cached and persisted per
## set version; consumers key on the set's contents,
## and this counter is the change signal of record.
static var act2_train_set_version := 0
## Issue #244 Phase T3: the Act 2 train's run state,
## server-owned (its NetworkManager rpc block carries it):
## TrainNetwork.initial_state()'s shape. Session state
## only — a fresh session starts the train at home; the
## discovered set (act2_train_cities) is what persists.
## train_local_departed_msec is this peer's own departure
## tick (stamped on every state receipt from the server's
## elapsed stamp — peers share no clock), and
## train_disembark_station is the one-shot placement flag
## a train arrival's disembark sets for WorldRoot (the
## spawn_in_annex pattern; _arrival_point is untouched).
static var train_state: Dictionary = {}
static var train_local_departed_msec := 0
static var train_disembark_station := ""
## Issue #247 C1 (Amendment 1, spec §4.5): the one-shot
## placement flag a mid-ride walk-out sets for WorldRoot
## (the train_disembark_station pattern, but a world XZ
## point instead of a station key). Vector3.ZERO = unset;
## Y is never carried — WorldRoot re-samples it from
## height_at at the validated XZ. Never saved, never
## synced; consumed (cleared) on the next world entry.
static var train_walkout_point := Vector3.ZERO
## Issue #244 T4 (§7): the course under edit at the GPS
## terminal — a shared draft, last editor wins. Holds
## DESTINATION keys only; the train's current node is the
## implicit origin at confirm time.
static var train_draft: Array = []
static var act2_anchor_building := ""
static var act2_anchor_doorstep := Vector3.ZERO
static var act2_last_transition := {}
## How the local peer enters the world scene: "doorstep" after
## a rooftop-door transition (arrive at the anchor's doorstep);
## "" on a continue (arrive at the last transition point).
static var act2_spawn_at := ""
## Issue #257: the walk-off entry's carried landing point
## (world XZ, Y re-sampled on arrival) — set by the
## dungeon scene when the local player leaves the home
## building on foot after the reveal; consumed by
## WorldRoot's arrival branches ahead of the generic
## precedence. Vector3.ZERO = no walk-off entry pending
## (the train_walkout_point sentinel shape).
static var act2_walkoff_point := Vector3.ZERO
## Issue #237: per-player street positions restored from
## the record's "positions" key (Steam ID string -> [x, z],
## validated per entry at restore). A continue mechanism
## only — respawns never read it. Capture never reads it
## either: records sample live (see act2_record).
static var act2_positions := {}
## The local peer's class, stashed at the rooftop door (the
## world root spawns the local player with it — the train's
## passenger-class pattern).
static var act2_local_class := ""
## Accumulated Act 2 play time (the world clock's input).
static var world_time := 0.0

## Issue #205 (P5): the party's position inside an Act 2
## building. floor_key == "" = the party is not in a building.
## Entry is party-together (F0): one shared floor instance,
## reached only by the transfer broadcasts in
## NetworkManager.load_floor / load_world_from_floor.
static var floor_key := ""
static var floor_index := 0
## The sparse ledger (issue #205 S2): building key ->
## cleared-floor bitmask (bit f = floor f cleared). Only
## entered buildings get entries — the city is large and
## almost all of it is never entered.
static var floor_masks: Dictionary = {}
## Buildings whose full clear has already incremented
## buildings_cleared (the increment fires EXACTLY ONCE).
static var floor_counted: Array = []

## Issue #313 P5: the scatter ledger (spec section 3.3):
## building key -> {pool_version, file_id, content_sha256,
## title, author, scope, outcome}. Written by the server at
## first designation (NetworkManager's pending-entry flow) and
## NEVER recomputed afterwards (Amendment 3's merge rule: an
## entered building keeps its entry exactly; unentered
## buildings simply follow the newest manifest's math). The
## only field that ever changes is outcome (fetched /
## fallback / tombstoned). Rides the Act 2 record like
## floor_masks; ScatterLock owns the entry's shape and math.
static var scatter_ledger: Dictionary = {}

## Issue #209: the building clear-time ATTEMPT — one
## continuous visit (street entry -> every floor cleared ->
## never left), timed server-side. Server-only state beside
## the floor statics (the one authority; never saved — a
## continue-restored party has no active attempt until it
## exits and re-enters through the street door). The attempt
## mask is separate from the cumulative ledger mask above:
## the ledger is progression, the attempt is the race.
static var attempt_key := ""
static var attempt_start_msec := 0
static var attempt_mask := 0
## The server's record of the last completed attempt:
## {key, seconds, details} — set at the completing floor
## clear, exactly once per completion.
static var attempt_last_completed: Dictionary = {}


## Start (or restart) the attempt clock for a street entry.
static func attempt_begin(key: String, now_msec: int) -> void:
	attempt_key = key
	attempt_start_msec = now_msec
	attempt_mask = 0


## Abandon the attempt with no post (exit / continue).
static func attempt_clear() -> void:
	attempt_key = ""
	attempt_start_msec = 0
	attempt_mask = 0


## Seconds since the attempt started, read against an
## injected clock (the seam the #209 pins drive); -1 when no
## attempt is active.
static func attempt_elapsed_seconds(now_msec: int) -> int:
	if attempt_key == "":
		return -1
	return int((now_msec - attempt_start_msec) / 1000)


## Issue #291: the boss-kill timer — server-only state in
## the attempt timer's shape. Stamped when a theme boss
## spawns (final wave or apex arena), read at its death
## for the fastest_boss_kill board; cleared on street
## entry, building exit, and continue (the attempt
## lifecycle), so a stale stamp never posts.
static var boss_spawn_msec := 0
static var boss_is_apex := false


## Start (or restart) the boss clock at a boss spawn.
static func boss_timer_begin(now_msec: int, apex: bool) -> void:
	boss_spawn_msec = now_msec
	boss_is_apex = apex


## Abandon the boss clock with no post.
static func boss_timer_clear() -> void:
	boss_spawn_msec = 0
	boss_is_apex = false


## Seconds since the boss spawned, read against an
## injected clock (the seam the #291 pins drive); -1 when
## no boss is timed.
static func boss_elapsed_seconds(now_msec: int) -> int:
	if boss_spawn_msec == 0:
		return -1
	return int((now_msec - boss_spawn_msec) / 1000)


static func floor_active() -> bool:
	return floor_key != ""


## THE danger function (issue #205 S2): Act 2 danger is
## buildings_cleared — one read, used by floor synthesis and
## every future Act 2 scaling site.
static func danger_index() -> int:
	return buildings_cleared


## The current building's cleared-floor bitmask (0 when the
## building has no ledger entry yet).
static func floor_mask() -> int:
	return int(floor_masks.get(floor_key, 0))


## The world clock's persistence beat (issue #204): the
## server writes world_time (and the act2 record, unchanged)
## into the run save, loaded-dict-first. Called periodically
## by the world root; the transition stamps remain the
## record's main writers.
static func save_act2_clock() -> void:
	if act2_context == "":
		return
	var mode: String = NetworkManager.active_run_mode
	var slot: int = NetworkManager.active_run_slot
	var run: Dictionary = SaveManager.load_run(mode, slot).duplicate(true)
	if run.is_empty():
		return
	run["act2"] = act2_record()
	run["world_time"] = world_time
	SaveManager.save_run(run, mode, slot)

const WORLD_SCENE := "res://scenes/world/world.tscn"
const TrainNetwork := preload("res://scripts/world/train_network.gd")
const Act2BuildingGen := preload("res://scripts/world/building_gen.gd")
const Act2WorldClock := preload("res://scripts/world/world_clock.gd")
const Act2FloorGen := preload("res://scripts/world/floor_gen.gd")


## The home building's identity, derived from the reveal's
## anchor record: its anchor lot is the reserved rect's
## min-corner lot, its span is the rect in lots, its plan is
## BuildingGen's at REVEAL_FLOORS — the six Act 1 levels.
## Every peer derives the identical building (and doorstep)
## from the save's record. {} until revealed.
static func home_building() -> Dictionary:
	if home_anchor.is_empty():
		return {}
	var rx := float(home_anchor["rect_x"])
	var rz := float(home_anchor["rect_z"])
	var rw := float(home_anchor["rect_w"])
	var rd := float(home_anchor["rect_d"])
	var wlx := int(floor(rx / RevealWorldGen.LOT_SIZE))
	var wlz := int(floor(rz / RevealWorldGen.LOT_SIZE))
	var span := maxi(1, int(round(rw / RevealWorldGen.LOT_SIZE)))
	var plan := Act2BuildingGen.plan_for(RevealWorldGen.WORLD_SEED,
		wlx, wlz, REVEAL_FLOORS, 1, span, span, 0)
	var cx := rx + rw * 0.5
	var cz := rz + rd * 0.5
	# Issue #236: ground the building at its DOORSTEP, not
	# its center. The footprint spans the whole arena rect
	# (a dozen lots - over 10 m of terrain relief at the
	# shipped seed), so a center sample left the door
	# floating meters above street level on its wall (or
	# buried it): no visible door, and the transfer
	# trigger hung out of reach. The door's XZ does not
	# depend on the origin's Y, so: derive the doorstep
	# from a provisional origin, sample the terrain THERE,
	# and ground the building on it - the gap base and
	# the doorstep meet the street exactly. FloorGen's
	# home record mirrors this derivation step for step.
	var door0 := Act2BuildingGen.door_world(plan,
		Vector3(cx, 0.0, cz))
	var step0: Vector3 = door0["doorstep"]
	var ground := RevealWorldGen.height_at(
		RevealWorldGen.WORLD_SEED, step0.x, step0.z)
	var origin := Vector3(cx, ground, cz)
	var door := Act2BuildingGen.door_world(plan, origin)
	return {"key": "%d,%d" % [wlx, wlz], "wlx": wlx, "wlz": wlz,
		"span": span, "plan": plan, "origin": origin,
		"doorstep": door["doorstep"],
		"gap_center": door["gap_center"]}


static func act2_record() -> Dictionary:
	var rec := {"context": act2_context,
		"cleared": act2_cleared.duplicate(),
		"train_cities": act2_train_cities.duplicate(),
		"anchor_building": act2_anchor_building,
		"anchor_doorstep": [act2_anchor_doorstep.x,
			act2_anchor_doorstep.y, act2_anchor_doorstep.z],
		"last_transition": act2_last_transition.duplicate(true),
		"floor_key": floor_key,
		"floor_index": floor_index,
		"floor_masks": floor_masks.duplicate(true),
		"floor_counted": floor_counted.duplicate(),
		"scatter_ledger": scatter_ledger.duplicate(true)}
	# Issue #237: in the world context the record ALSO
	# carries each player's street position, sampled live
	# at build time on this peer (see _sample_act2_positions
	# for the invariant). Outside the world context the key
	# is absent — never stale-carried.
	if act2_context == "world":
		rec["positions"] = _sample_act2_positions()
	return rec


## Issue #237: live-sample the street positions of every
## player this peer can see, keyed by Steam ID (the
## roster's own match key). THE INVARIANT: a record's
## positions exist only when sampled live, at build time,
## on the peer building the record, in the world scene —
## the "world_root" group gate is what makes that
## structural (rpc_act2_transition flips the context to
## "world" while still in the dungeon scene; its stamp
## must not write dungeon positions as world positions).
## A node whose Steam ID cannot be resolved gets NO
## entry (never a guessed key): remote peers resolve
## through NetworkManager.peer_steam_ids (the register
## handshake's map), the local player through
## SteamManager. Y is not sampled — arrival re-samples
## it from the terrain, as it always has.
static func _sample_act2_positions() -> Dictionary:
	var out := {}
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null \
			or tree.get_first_node_in_group("world_root") == null:
		return out
	for n in tree.get_nodes_in_group("players"):
		var node := n as Node3D
		if node == null:
			continue
		var sid := int(NetworkManager.peer_steam_ids.get(
			node.get_multiplayer_authority(), 0))
		if sid == 0 and node.is_multiplayer_authority() \
				and SteamManager.steam_id != 0:
			sid = SteamManager.steam_id
		if sid == 0:
			continue
		out[str(sid)] = [node.global_position.x,
			node.global_position.z]
	return out


## Issue #237: the local player's own restored street
## position ([x, z]), or [] when there is none — the
## arrival read in the world root. Identity is the same
## key capture writes: the peer's own Steam ID.
static func act2_my_position() -> Array:
	if SteamManager.steam_id == 0:
		return []
	var e = act2_positions.get(str(SteamManager.steam_id), [])
	return e if e is Array else []


## Issue #244 (train T1): union new city keys into the
## discovered set — append-only (discovery NEVER
## un-discovers), well-formed keys only, existing order
## preserved, new keys in the caller's order. Returns
## the keys that were actually new. This is the one
## applier every discovery path runs: the entry init,
## the arrival expansion, and the discovery rpc.
## Issue #264: a discovery event kicks the threaded
## derivation for the set it just produced, at the
## moment of discovery (in whatever scene the session
## is in) — consumers then publish-wait on a derivation
## that started when the set changed, not when they
## first demanded the record. No-op without a home.
static func _kick_train_derivation() -> void:
	var home := home_building()
	if home.is_empty() or act2_train_cities.is_empty():
		return
	var origin: Vector3 = home["origin"]
	var doorstep: Vector3 = home["doorstep"]
	TrainNetwork.request_bundle(RevealWorldGen.WORLD_SEED,
		act2_train_cities, Vector2(origin.x, origin.z),
		Vector2(doorstep.x, doorstep.z))


static func apply_train_discovered(new_keys: Array) -> Array:
	var added: Array = []
	for e in new_keys:
		var k := str(e)
		if TrainNetwork.key_cell(k) == null:
			continue
		if act2_train_cities.has(k):
			continue
		act2_train_cities.append(k)
		added.append(k)
	if not added.is_empty():
		act2_train_set_version += 1
		_kick_train_derivation()
	return added


## Issue #244: the initial discovery beat (spec section
## 2.2) — the home ring, computed on the server when the
## run first enters the world phase. Rides the world
## entry arm (both its cases call here behind the arm's
## server gate). A no-op once anything is discovered
## (the set only ever grows, by expansion from there)
## and before the reveal has a home to center on. The
## ring is a pure function of the seed and the home
## center, so initializing the static is enough: the
## record's next writer persists it, and a session that
## ends first simply re-derives the identical ring at
## the next entry.
static func train_init_discovery() -> bool:
	if not act2_train_cities.is_empty():
		return false
	if act2_context != "world" or not revealed:
		return false
	var home := home_building()
	if home.is_empty():
		return false
	var origin: Vector3 = home["origin"]
	act2_train_cities = TrainNetwork.initial_ring(
		RevealWorldGen.WORLD_SEED,
		Vector2(origin.x, origin.z))
	act2_train_set_version += 1
	_kick_train_derivation()
	return true


## Issue #244: the arrival-beat expansion hook (spec
## sections 2.2/6) — the server runs this when the train
## first arrives at a city; every city inside that
## city's expansion ring joins the discovered set.
## Returns the newly discovered keys (what the arrival
## beat broadcasts through rpc_train_discovered and
## what the next record writer stamps). T1 carries the
## hook; T5 wires the full arrival loop to it.
static func train_expand_at(city_key: String) -> Array:
	return apply_train_discovered(
		TrainNetwork.expansion_ring(RevealWorldGen.WORLD_SEED,
			city_key))


## Issue #255: the chart Refresh — a manual rescan in
## two legs, both through the same union as every
## other discovery beat, returning what was added.
## Restore leg: the cities the discovery rules have
## ALREADY granted — the initial ring, plus the
## expansion ring of the city the train currently
## stands at (that stop's arrival beat) — when they
## are missing from the live set. NO chaining (rings
## of cities the restore leg itself restores do not
## fire). Scout leg (Jesse's amendment): the nearest
## two unmapped cities to the train's current node.
## Server/solo authority (the caller routes it
## there); a no-op outside a revealed world entry.
static func train_rescan_granted() -> Array:
	if act2_context != "world" or not revealed:
		return []
	var home := home_building()
	if home.is_empty():
		return []
	var origin: Vector3 = home["origin"]
	var granted: Array = TrainNetwork.initial_ring(
		RevealWorldGen.WORLD_SEED,
		Vector2(origin.x, origin.z))
	var at := str(train_state.get("at", ""))
	if at != "" and at != TrainNetwork.HOME_KEY \
			and str(train_state.get("status", "idle")) \
				!= "moving":
		for k in TrainNetwork.expansion_ring(
				RevealWorldGen.WORLD_SEED, at):
			if not granted.has(str(k)):
				granted.append(str(k))
	var added := apply_train_discovered(granted)
	# Scout leg (the amendment, Jesse's ruling: "it will
	# also check for the nearest two unmapped cities"):
	# the nearest two cities the set does not hold yet,
	# measured from the train's current node — "at", or
	# the current leg's origin while underway, or home
	# when neither resolves. Unmapped is evaluated
	# against the set the restore leg just landed. The
	# scan is an expanding lattice walk over
	# settlement_in_cell — pure in (seed, anchor, set),
	# so every client derives the same pair; it stops
	# as soon as the second-nearest is provably unbeaten
	# by any unscanned cell, and the generous bound
	# only guards a city-less desert (hitting it means
	# fewer or no additions, never an error). No radius
	# cap: nearest is nearest.
	var seed: int = RevealWorldGen.WORLD_SEED
	var anchor_key := at
	if str(train_state.get("status", "idle")) == "moving":
		var path: Array = train_state.get("path", [])
		if not path.is_empty():
			anchor_key = str(path[0])
	var anchor := Vector2(origin.x, origin.z)
	if anchor_key != "" and anchor_key \
			!= TrainNetwork.HOME_KEY:
		var acell = TrainNetwork.key_cell(anchor_key)
		if acell != null:
			var asett: Dictionary = \
				RevealWorldGen.settlement_in_cell(seed,
					(acell as Vector2i).x,
					(acell as Vector2i).y)
			if str(asett.get("kind", "")) == "city":
				anchor = asett["center"]
	var cell_m := float(RevealWorldGen.CELL_CHUNKS) \
		* RevealWorldGen.CHUNK_SIZE
	var anchor_cell := Vector2i(
		int(floor(anchor.x / cell_m)),
		int(floor(anchor.y / cell_m)))
	var cands: Array = []  # [distance, key]
	var ring_r := 0
	while ring_r <= 64:
		for gx in range(anchor_cell.x - ring_r,
				anchor_cell.x + ring_r + 1):
			for gz in range(anchor_cell.y - ring_r,
					anchor_cell.y + ring_r + 1):
				if maxi(absi(gx - anchor_cell.x),
						absi(gz - anchor_cell.y)) != ring_r:
					continue
				var s: Dictionary = \
					RevealWorldGen.settlement_in_cell(
						seed, gx, gz)
				if str(s.get("kind", "")) != "city":
					continue
				var key := TrainNetwork.city_key(gx, gz)
				if act2_train_cities.has(key):
					continue
				cands.append([anchor.distance_to(
					s["center"]), key])
		if cands.size() >= 2 and ring_r >= 1:
			cands.sort_custom(func(a: Array, b: Array) -> bool:
				if a[0] != b[0]:
					return a[0] < b[0]
				return str(a[1]) < str(b[1]))
			# Every unscanned center lies in a cell at
			# Chebyshev distance > ring_r, so it is at
			# least ring_r cells from the anchor's cell:
			# once the second-best beats that floor,
			# the pair is final.
			if float(cands[1][0]) < float(ring_r) * cell_m:
				break
		ring_r += 1
	cands.sort_custom(func(a: Array, b: Array) -> bool:
		if a[0] != b[0]:
			return a[0] < b[0]
		return str(a[1]) < str(b[1]))
	var scout: Array = []
	for i in range(0, mini(2, cands.size())):
		scout.append(str(cands[i][1]))
	added.append_array(apply_train_discovered(scout))
	return added


static func restore_act2_state(run: Dictionary) -> void:
	var a: Dictionary = run.get("act2", {})
	act2_context = str(a.get("context", ""))
	act2_cleared = (a.get("cleared", []) as Array).duplicate()
	# Issue #244: the discovered set, validated per entry
	# (a well-formed "gx,gz" cell key). A corrupt entry
	# is dropped here and can never reach the derivation;
	# absent key = pre-train save = undiscovered.
	act2_train_cities = []
	var raw_tc = a.get("train_cities", [])
	if raw_tc is Array:
		for e in raw_tc:
			if e is String \
					and TrainNetwork.key_cell(str(e)) != null \
					and not act2_train_cities.has(str(e)):
				act2_train_cities.append(str(e))
	act2_train_set_version += 1
	_kick_train_derivation()
	act2_anchor_building = str(a.get("anchor_building", ""))
	var ds: Array = a.get("anchor_doorstep", [])
	act2_anchor_doorstep = Vector3(float(ds[0]), float(ds[1]),
		float(ds[2])) if ds.size() == 3 else Vector3.ZERO
	act2_last_transition = (a.get("last_transition", {})
		as Dictionary).duplicate(true)
	# Issue #244 rider: heal the legacy point shape at
	# restore. The record's canonical form is the
	# [x, y, z] array (rpc_act2_transition's shape), but
	# two writers once stamped a raw Vector3 (the entry
	# arm's reconstruction and load_floor's registry
	# write) and the snapshot/restore path duplicates
	# the record verbatim — so a save stamped by either
	# would error a fall-through arrival forever. The
	# writers are fixed; this is where files already in
	# the wild get healed (the #111 pattern).
	var lt_pt = act2_last_transition.get("point")
	if lt_pt is Vector3:
		var lt_v := lt_pt as Vector3
		act2_last_transition["point"] = [lt_v.x, lt_v.y, lt_v.z]
	# Issue #237: street positions, validated per entry —
	# a 2-number array, finite, inside a generous sanity
	# bound. A corrupt entry is dropped here and can
	# never reach the spawn; valid neighbours are
	# unaffected. Absent key = legacy save = empty.
	act2_positions = {}
	var raw_pos = a.get("positions", {})
	if raw_pos is Dictionary:
		for k in (raw_pos as Dictionary).keys():
			var e = (raw_pos as Dictionary)[k]
			if not (e is Array) or (e as Array).size() != 2:
				continue
			var ex = (e as Array)[0]
			var ez = (e as Array)[1]
			if not ((ex is int or ex is float)
					and (ez is int or ez is float)):
				continue
			var fx := float(ex)
			var fz := float(ez)
			if not (is_finite(fx) and is_finite(fz)):
				continue
			if absf(fx) > 1000000.0 or absf(fz) > 1000000.0:
				continue
			act2_positions[str(k)] = [fx, fz]
	floor_key = str(a.get("floor_key", ""))
	floor_index = int(a.get("floor_index", 0))
	floor_masks = (a.get("floor_masks", {})
		as Dictionary).duplicate(true)
	floor_counted = (a.get("floor_counted", []) as Array).duplicate()
	# Issue #313 P5: the scatter ledger, validated per entry
	# (the house discipline): an entry is a Dictionary with a
	# positive file_id, a 64-hex content hash, and string
	# title/author/scope/outcome. A corrupt entry is dropped
	# here and can never reach the designation math; absent
	# key = pre-P5 save = no designations.
	scatter_ledger = {}
	var raw_ledger: Variant = a.get("scatter_ledger", {})
	if raw_ledger is Dictionary:
		for k in raw_ledger:
			var e: Variant = raw_ledger[k]
			if not (e is Dictionary):
				continue
			var ed: Dictionary = e
			var sha := str(ed.get("content_sha256", ""))
			if int(ed.get("file_id", 0)) <= 0 or sha.length() != 64 \
					or not sha.is_valid_hex_number() \
					or not (ed.get("title", "") is String) \
					or not (ed.get("author", "") is String) \
					or not (ed.get("scope", "") is String) \
					or not (ed.get("outcome", "") is String):
				continue
			scatter_ledger[str(k)] = ed.duplicate(true)
	world_time = float(run.get("world_time", 0.0))
	seed_home_ledger()


## Fresh runs have no Act 2 record.
static func reset_act2_state() -> void:
	act2_context = ""
	act2_cleared = []
	act2_anchor_building = ""
	act2_anchor_doorstep = Vector3.ZERO
	act2_last_transition = {}
	act2_spawn_at = ""
	act2_walkoff_point = Vector3.ZERO
	act2_positions = {}
	act2_train_cities = []
	act2_train_set_version += 1
	train_state = {}
	train_draft = []
	floor_key = ""
	floor_index = 0
	floor_masks = {}
	floor_counted = []
	scatter_ledger = {}
	world_time = 0.0

## The ONE loop-index read (amended spec section 1): 0 while the
## Act 1 axis is open, the legacy formula value otherwise. Every
## formula-cycle site in the stretch reads through here, so no
## site keeps a private copy that can drift from the axis.
static func loop_index_for(level_number: int) -> int:
	if act1_step >= 0:
		return 0
	return (level_number - 1) / THEME_ORDER.size()


## Whether (theme) takes the baked path's cycle test under the
## axis: during the stretch, membership in the six is the test
## (a baked theme's pin engages at ANY level number, so detour
## drift can never un-pin a level); outside it, the legacy
## formula-cycle-1 test, via the shared read.
static func _bake_cycle_ok(theme_id: String, level_number: int) -> bool:
	if act1_step >= 0:
		return ACT1_ORDER.has(theme_id)
	return loop_index_for(level_number) == 0


## The departing theme's successor in the six ("" past Warlord).
static func act1_successor(theme_id: String) -> String:
	var i := ACT1_ORDER.find(theme_id)
	if i < 0 or i >= ACT1_ORDER.size() - 1:
		return ""
	return ACT1_ORDER[i + 1]


## The axis step in effect during the DESTINATION level of a
## departure from current_theme to dest_theme. The axis closes
## permanently at Warlord's departure; a Vault detour holds the
## step (the Vault consumes a level number, not a step); entering
## any six-level sets the step to that level's index — which is
## what makes the Vault's exit land on its deferred successor's
## step exactly.
static func act1_step_after_departure(current_theme: String, dest_theme: String) -> int:
	if act1_step < 0:
		return -1
	if current_theme == "warlord":
		return -1
	if dest_theme == "mason_vault":
		return act1_step
	var idx := ACT1_ORDER.find(dest_theme)
	if idx >= 0:
		return idx
	return act1_step


## Legacy-save derivation (spec section 1): a save with no
## act1_step key derives its step from the saved theme's position
## in the six. The drift tolerance covers the old rotation's
## one-early Warlord (drift -1) and up to two opt-in detours
## (the docks / the Vault each consumed a level number); a theme
## repeated beyond that has looped past the axis — closed.
static func derive_act1_step(theme_id: String, level_number: int) -> int:
	var idx := ACT1_ORDER.find(theme_id)
	if idx < 0:
		return -1
	var drift := (level_number - 1) - idx
	if drift < -1 or drift > 2:
		return -1
	return idx


## The step a continued run resumes with: the stored key when
## the save carries one, the derivation for legacy saves.
static func act1_step_for_run(run: Dictionary) -> int:
	if run.has("act1_step"):
		return int(run["act1_step"])
	return derive_act1_step(str(run.get("theme_id", "")),
		int(run.get("level_number", 1)))


## Jesse 2026-10-28: a legacy save (no stored act1_step key)
## that still sits inside the Act 1 sequence is routed to the
## top floor — the elevator takes it straight to Warlord's
## Domain instead of reconstructing its old place in the
## climb. The run's character and player state carry over;
## only the destination changes (the baked Warlord seed, a
## fresh wave, no pending Vault detour). A legacy save
## already at Warlord's (derived step 5) and one the
## sequence cannot place (later cycles) pass through
## untouched. Applied by every continue path.
static func routed_run(run: Dictionary) -> Dictionary:
	if run.has("act1_step"):
		return run
	var step := derive_act1_step(str(run.get("theme_id", "")),
		int(run.get("level_number", 1)))
	if step < 0 or step >= 5:
		return run
	var out := run.duplicate()
	out["theme_id"] = "warlord"
	out["level_number"] = 6
	out["act1_step"] = 5
	if run.has("seed"):
		out["seed"] = fresh_seed_for("warlord", 6,
			int(run.get("seed", 0)))
	out["wave"] = 0
	out["vault_return_theme"] = ""
	return out


## Treated-site helpers (amended spec section 1 census): the
## supermarket cash goal and mob cap, the solo Warlord AI count,
## and the cycle-grown puzzle-key count, each reading the shared
## loop index so the pins can drive the sites' own functions.
static func supermarket_goal(level_number: int) -> int:
	return 500 + loop_index_for(level_number) * 250


static func supermarket_mob_cap(level_number: int) -> int:
	return 8 + loop_index_for(level_number) * 4


static func warlord_solo_ai_count(level_number: int) -> int:
	return 2 if loop_index_for(level_number) >= 2 else 1


static func puzzle_key_count_for(base_keys: int, level_number: int) -> int:
	return mini(8, base_keys + loop_index_for(level_number))

## The rotation theme at a level number: THEME_ORDER directly,
## with warlord swapped for the APEX ARENA on apex cycles
## (issue #5). The axis-closed hub's cab destination and the
## save-display / pause-save readers resolve through this
## (issue #281: replaces the departure board's destination list).
static func rotation_theme_at(level_number: int) -> String:
	var idx := (level_number - 1) % THEME_ORDER.size()
	var tid: String = THEME_ORDER[idx]
	var cycle := loop_index_for(level_number) + 1
	if tid == "warlord" and is_apex_cycle(cycle):
		return "apex"
	return tid


## Boss spawn scaling (issue #5): normal bosses get danger x host difficulty;
## the apex boss multiplies HP x APEX_HP_MULT and damage x APEX_DMG_MULT on
## top. Returns [hp_scale, dmg_scale].
static func boss_spawn_scales(apex_mode: bool, danger: float, host_diff: float) -> Array:
	var hp := danger * host_diff
	var dmg := danger * host_diff
	if apex_mode:
		hp *= APEX_HP_MULT
		dmg *= APEX_DMG_MULT
	return [hp, dmg]


## Theme tint for the NOW ARRIVING banner (Phase 5; mirrors station lamps).
static func arrival_tint(theme_id: String) -> Color:
	match theme_id:
		"village":
			return Color(0.6, 1.0, 0.6)
		"dungeon":
			return Color(0.5, 0.7, 1.0)
		"depths":
			return Color(0.8, 0.4, 0.9)
		"supermarket":
			return Color(1.0, 1.0, 0.95)
		"warlord":
			return Color(1.0, 0.55, 0.25)
		"apex":
			return Color(1.0, 0.25, 0.2)
		"misty_docks":
			return Color(0.45, 0.7, 0.9)
		"mason_vault":
			return Color(0.78, 0.72, 0.58)
	return Color.WHITE

static var next_theme_id: String = "village"
static var next_seed: int = 12345
static var next_level_number: int = 1
## Jesse 2026-10-11: wave to resume at when continuing a save.
static var next_wave: int = 0
## Issue #154: player count for the next level — host-counted ONCE
## at departure and carried on the board_train_interior payload
## (0 = not carried; _warlord_player_count then falls back to the
## replicated lobby size, then to 1).
static var next_player_count: int = 0
## Issue #154 test seam: tooling (suite / scene checks) may simulate
## a party size. Production code never sets this.
static var simulated_player_count: int = 0
static var saved_player_state: Dictionary = {}
## Jesse 2026-10-10 fix: host-collected player states (peer_id -> state dict)
## for the train transition. The host gathers these in save_multiplayer_run;
## clients use them as the source of truth instead of relying on local
## capture which can fail if the player node isn't ready.
static var saved_player_states: Dictionary = {}
## Train interior (issue #3 Phase 3): set by the car's do_disembark before the
## hop. The next dungeon spawns the party in its annex hall, and the
## dungeon-entry arrival beat skips the brake + banner (the car already
## played them at the platform) — the fade-in stays.
static var spawn_in_annex := false
## Issue #201 (spec section 3): the elevator cab's disembark sets this
## instead — the dungeon-entry beat treats it like a train arrival
## (the cab already showed the name-alone banner), and Act 2's train
## keeps its own flag.
static var arrived_by_elevator := false
## Roster from a continued multiplayer save (empty for fresh runs).
static var continued_roster: Array = []
## Host toggle: allow strangers to join a continued run as fresh characters.
static var continued_open_lobby: bool = false

## Warlord's Domain: the river runs north-south at x=0, 8m wide.
## Ships move freely but get +50% speed on water.
static func is_on_water(pos: Vector3) -> bool:
	return absf(pos.x) < 4.0

## 1-based cycle number (1 = first run through the four themes).
## Used by the HUD and the death screen's run stats.
func get_cycle_number() -> int:
	return loop_index_for(level_number) + 1


## Issue #154: the party size Warlord's Domain scales by, resolved
## in order — simulated seam (tooling) > the departure handoff value
## > the replicated lobby size > 1. Solo is 1 by construction (no
## handoff, empty lobby).
func _warlord_player_count() -> int:
	if simulated_player_count > 0:
		return simulated_player_count
	if next_player_count > 0:
		return next_player_count
	if NetworkManager.lobby_members.size() > 0:
		return NetworkManager.lobby_members.size()
	return 1


## Issue #154: Jesse's curve — 48 (1P) / 72 (2P) / 96 (3P) /
## 96 (4P cap): +24 per extra player, counts above 4 clamp to 96.
func _warlord_grid_size() -> int:
	return WarlordSetup.grid_size_for(_warlord_player_count())


## Issue #138 Phase 2: baked-path selection (spec section 5, as
## amended). A level takes the baked path exactly when it is cycle 1,
## a baked scene ships for its theme, and the level seed IS the
## theme's pinned seed. Fresh entries force the pin (see
## fresh_seed_for), so fresh cycle-1 runs and their saves always
## qualify; a continued save carrying any other seed falls back to
## the untouched procgen path and loads exactly as it always has.
static func select_baked(theme_id: String, level_number: int, seed: int) -> bool:
	if not _bake_cycle_ok(theme_id, level_number):
		return false
	var pin := LevelData.pinned_seed(theme_id)
	return pin >= 0 and seed == pin


## The seed a FRESH entry to (theme, level) must carry: the pinned
## seed when the baked path will engage there, else the rolled seed
## untouched (cycle 2+, unbaked themes, daily/continue flows never
## call this — they keep their own seed semantics).
static func fresh_seed_for(theme_id: String, level_number: int, rolled: int) -> int:
	var pin := LevelData.pinned_seed(theme_id)
	if pin >= 0 and _bake_cycle_ok(theme_id, level_number):
		return pin
	return rolled


## The content hash a peer must hold for (theme, level, seed) to load
## the level without a version mismatch: the shipped baked hash when
## the baked path engages there, else "" (procgen levels carry no
## hash — their identity is the seed, as before #138).
static func expected_baked_hash(theme_id: String, level_number: int, seed: int) -> String:
	if not select_baked(theme_id, level_number, seed):
		return ""
	return LevelData.shipped_hash(theme_id)


enum WaveState { INTERMISSION, ACTIVE, CLEARED }

var theme: LevelTheme
var level_number := 1
## Issue #293: the current building's floor count, stamped
## in _ready from the building record (0 = not in a
## building). The variant ctx's true-top read compares
## floor_index against it — mini-bosses seat on the actual
## top floor, not a depth approximation.
var building_floors := 0
## Issue #202 (the P3 interface): _build_environment publishes its
## products here — the WorldEnvironment node (also findable by its
## stable name "WorldEnvironment") and the Environment resource
## itself — so P3's reveal sequence can swap the level's background
## in a single call (level_environment.background_mode / .sky = ...)
## instead of reaching into the scene tree and rebuilding anything.
var world_environment_node: WorldEnvironment = null
var level_environment: Environment = null
var mob_types: Array[MobData] = []
var spawn_points: Array[Vector3] = []
var peer_classes := {} # int peer_id -> String class_id
## Jesse 2026-10-10 fix: int peer_id -> int Steam64 ID. Clients send their
## Steam ID in the register_class handshake; the server needs this to match
## rejoining players against the saved roster (peer IDs are session-scoped).
var peer_steam_ids := {}
var wave := 0
var wave_state: WaveState = WaveState.INTERMISSION
# Supermarket mode: collect & sell loot to unlock the gate.
var is_supermarket := false
## Issue #185: the Mason's Vault — authored chambers, no waves;
## the VaultDirector owns its mechanisms (see _build_vault).
var is_vault := false
# Warlord mode: AoE4-style RTS hybrid. No waves, no keys.
var is_warlord := false
# Apex arena (issue #5): boss arena replacing the warlord slot every 3rd cycle.
# Normal wave flow; the level objective is killing the rotating apex boss.
var is_apex := false
var _rts_manager: RTSManager = null
## Issue #10: Warlord Seasons scheduler (typed as Node to avoid load-order issues).
var _season_manager: Node = null
## Issue #10 Phase 2: seasons can be disabled (sim harness baseline).
var seasons_enabled := true
var _warlord_setup_pending := false
## Issue #266: session RNG for the warlord setup (starting clusters +
## resource scatter via WarlordSetup); created once per _setup_warlord.
var _warlord_rng: RandomNumberGenerator = null
## Issue #106 (M-1): peer_id -> faction_id reclaims that arrived
## before _rts_manager existed; flushed at the end of _setup_warlord.
var _pending_reclaims: Dictionary = {}
## Warlord setup: how long we've waited for all players to load (timeout
## fallback so a slow/disconnected loader can't stall the level forever).
var _warlord_setup_wait := 0.0
const WARLORD_SETUP_TIMEOUT := 15.0
## Late-joiner check tick (Jesse 2026-10-10: slow loaders get a faction).
var _warlord_late_join_tick := 0.0
var _construction_check_tick := 0.0
## Issue #86 Bug 2: handshake retry timer. -1.0 = inactive.
var _handshake_timer := -1.0
## Issue #164: the steam id our last register_class carried (0 =
## none yet); a late Steam init re-registers once with the real id.
var _sent_sid := 0
## Issue #164: cadence for the periodic roster re-offer.
var _roster_reoffer_t := 0.0
var market_cash_goal := 500
## Per-visit supermarket earnings (server). The gate unlocks on earnings, not
## held cash, so spending at vendors can never re-lock it (Phase 4: cash is
## persistent across the whole run).
var market_earned_visit := 0
var _market_spawn_tick := 0.0
var _market_loot_tick := 0.0
var wave_timer := 8.0 # countdown to the first wave
var mobs_to_spawn := 0
# AI Director composition for the current wave: Array of {"type": String, "elite": bool}.
var _wave_composition: Array = []
var _director: Node = null
## Bounty Board manager (issue #7): server generates the run's 3 bounties,
## clients receive them via sync_bounties.
## Preloaded (not class_name) so this script compiles even when the global
## class cache is stale on a fresh clone (Eng 5's false-positive red).
const BountySys := preload("res://scripts/systems/bounty.gd")
## Issue #203 (P3): the reveal's world machinery — the generator's
## pure data (anchor derivation only; its functions are never
## modified) and the streamer's build layer (the vista + the
## reserved-rect suppression live there).
const RevealWorldGen := preload("res://scripts/world/world_gen.gd")
const RevealWorldStreamer := preload("res://scripts/world/world_streamer.gd")
const RooftopDoorScript := preload("res://scripts/dungeon/rooftop_door.gd")
var _bounty: BountySys = null
## Team goals (Jesse 2026-10-19): bounty progress is the PARTY's, not
## each player's. This one server-side dictionary is the source of
## truth; every player's bounty_progress mirrors it for HUD/snapshot
## display, and a completion pays every player.
var _team_bounty_progress: Dictionary = {}
var wave_info := {"wave": 0, "total": TOTAL_WAVES, "level": 1, "theme_name": "", "state": 0, "time_left": 8.0, "mobs_left": 0, "keys_found": 0, "keys_needed": 0}

var _layout: LevelLayout
## Issue #313 P1: the designed level consumed by this floor
## instance ({} = generated floor, exactly as before). Set in
## _ready from DesignedLevel's pending seam when the design
## validates and its role matches this floor's position.
var _designed_data: Dictionary = {}
## Issue #313 P5: the fallback line NetworkManager's
## pending-entry machine left for this floor (a scattered
## building whose designed visit fell back to generated) —
## read once in _ready via scatter_take_notice, shown at
## entry instead of a credit (spec section 6.5).
var _scatter_fallback_notice := ""
## Issue #138 Phase 1: the static arena output of the build (terrain /
## floor, walls, obstacles, props, torches, door apron) lives under this
## ONE container so the bake tool can capture exactly the static set as
## a pregenerated scene. Identity transform — global placement of every
## arena node is unchanged. Dynamic systems never parent here.
var _arena: Node3D = null
## Issue #138 Phase 2: pending baked-scene capture, set by
## _try_baked() before _build_arena_from_layout adopts it. The
## instance root shell is freed at adoption; its Arena subtree
## becomes _arena and its LevelData node rides under the dungeon.
var _pending_baked_root: Node = null
var _pending_baked_arena: Node3D = null
var _pending_baked_data: LevelData = null
## The content hash of the baked scene this level loaded from
## ("" on the procgen path). Read by checks and diagnostics.
var _baked_hash: String = ""
## Issue #103: heightmap terrain instance when the theme opts in via
## LevelTheme.use_heightmap_terrain. Null on every flat-floor theme,
## where ground_height_at() is the old constant 0.0.
var _terrain: HeightmapTerrain = null
var _mob_mix_sorted: Array[Dictionary] = []
var _server_rng := RandomNumberGenerator.new()
## Station annex placement (issue #2 Phase 1): computed from the level seed
## before walls go up so the north wall leaves a doorway gap.
var _annex_plan := {}
var _torch_lights: Array[OmniLight3D] = []
var _ambient_timer := 6.0
var _mob_id := 0
## Issue #159: pickup ids are allocated ONLY by the server (see
## _alloc_pickup_id). A pickup's node name derives from the allocated
## id carried in the spawn RPC, never from a per-peer counter — the
## counter discipline is what let one path bind different items on
## different peers (the claim RPC addresses pickups by node path).
var _next_pickup_id := 0
## Issue #142: supermarket purchases awaiting their grant outcome,
## keyed by purchase tag (see buy_potion / report_claim). A purchase
## whose outcome never reports refunds by default after a timeout.
var _pending_buys: Dictionary = {}
var _buy_seq := 0
var _spawn_tick := 0.0
var _wave_broadcast := 0.0
## Wave-clear watchdog (issue #27): seconds since the wave had no alive mobs
## with nothing left to spawn. Force-completes the wave if it stalls.
var _wave_stall_t := 0.0
const WAVE_STALL_TIMEOUT := 5.0
## Issue #31: last seen alive count. The watchdog only fires when the count
## is UNCHANGED for the full timeout (a true stall). Any decrease (a mob
## died = progress) resets the timer.
var _wave_last_alive := -1
## Issue #125: progress sampling for the watchdog. The count-only trigger
## fired mid-fight whenever the player went 5s without a kill (kiting,
## tanking, mobs still walking in from spread spawns) — the wave then
## "cleared" under a fully engaged field. _stall_history keeps a ~4s
## position history per alive mob (instance id -> Array[Vector3],
## oldest first), sampled twice a second by _wave_progress_made().
var _stall_sample_t := 0.0
var _stall_history := {}
var _local_hud: CanvasLayer
var _boss: Mob = null
# --- Key objective ---
var _keys_needed := 0
var _keys_found := 0
# --- Station annex forfeit (issue #2 Phase 4) ---
## True once the level objective is complete (all keys found, warlord
## victory, or market gate unlocked). Departing before this forfeits the
## level's gains.
var level_cleared := false
## Endless themes (Jesse 2026-10-15): set when the final-wave clear
## sequence (loot shower + key scatter) has fired. It fires exactly
## once per level instance; on an endless theme the host may then keep
## starting waves, and their clears cycle INTERMISSION like waves 1-4.
var _clear_sequence_done := false
## Issue #134: entry snapshots live on each player (peer-captured —
## see Player.capture_entry_snapshot). The server keeps none: its node
## for a remote peer is a replica and cannot author that peer's state.
## Issue #140: the server's dungeon works from its OWN captured copy of
## the continued roster, taken at _ready. The hand-off static above is
## cleared by leave_lobby() for hygiene; the capture is a duplicate, so
## a live session's matcher can never be disarmed by a boundary clear
## of its source.
var _session_roster: Array = []
## Issue #140 leg 2: the register-time continued state, stashed per
## peer so the owning client can PULL it once its player node exists
## (the one-shot push raced the guest's scene readiness and dropped).
## Instance state — dies with the scene, like the session it serves.
var _continued_state_by_peer: Dictionary = {}
## Issue #160: peers whose mirrors were wiped by a death this
## session — their next farm-theme entry takes the starter grant
## again (a death reset is a fresh start, not a continued arrival).
var _death_reset_peers: Dictionary = {}
## Continued-run reselect: peers the register rule treated as fresh
## arrivals (off-class pick behind a delivered saved-class notice).
## Consulted by _do_spawn's farm gate so the fresh build takes its
## starter grant like any fresh joiner; cleared on disconnect.
var _reselected_peers: Dictionary = {}
## Issue #160: set inside _do_spawn when the local player's spawn
## consumed a restored state; read by the same call's server block.
var _spawn_arrived_with_state := false


## Issue #160: rebuild a peer's dock mirrors from a bag — the bag
## is the durable truth, the mirrors are a server cache of it,
## re-derived (SET, never accumulated) at every state-apply. The
## tracked-stock enumeration comes from DockEconomy/FarmPlot's own
## grant sites: bait and fertilizer (merchant), every fish (catch),
## every crop (harvest). Issue #155 (ii): BOTH seed tiers derive
## into their own FarmPlot buckets — the tracked set is written
## in three places (this derivation, the dispose debit in
## player.gd, the claim credit in item_pickup.gd) and a new
## dock good must move all three together.
func _derive_dock_mirrors(peer_id: int, inv_entries: Array) -> void:
	var cash := 0
	var seeds := 0
	var seeds_fine := 0
	var stock: Dictionary = {}
	for e in inv_entries:
		if not (e is Dictionary):
			continue
		var item_id := str((e as Dictionary).get("id", ""))
		var n := int((e as Dictionary).get("count", 0))
		if item_id == DockEconomy.CASH_ITEM:
			cash += n
		elif item_id == FarmPlot.SEED_ITEM:
			seeds += n
		elif item_id == FarmPlot.SEED_ITEM_FINE:
			seeds_fine += n
		elif _is_tracked_dock_stock(item_id):
			stock[item_id] = int(stock.get(item_id, 0)) + n
	DockEconomy.set_mirrors(peer_id, cash, stock)
	FarmPlot.set_seed_count(peer_id, seeds)
	FarmPlot.set_seed_count(peer_id, seeds_fine, FarmPlot.TIER_FINE)


func _is_tracked_dock_stock(item_id: String) -> bool:
	return item_id == DockEconomy.BAIT_ITEM \
		or item_id == DockEconomy.FERTILIZER_ITEM \
		or item_id.begins_with("fish_") \
		or item_id.begins_with("crop_")
## Issue #140 leg 2 (client side): latched when the server answers the
## continued-state pull — with the state, or with an empty dict (its
## definitive "none for you"). The register-time push sets it too.
var _continued_state_latched := false
var _continued_pull_tries := 0


func _ready() -> void:
	add_to_group("dungeon")
	# Issue #274: level-enter breadcrumb (crash-catch log).
	CrashLog.breadcrumb("level enter",
		"theme=%s level=%d" % [next_theme_id,
			next_level_number])
	# Issue #140: capture this session's roster before anyone can register.
	if multiplayer.is_server():
		_session_roster = capture_session_roster(NetworkManager.continued_session_roster, continued_roster)
	randomize()
	_server_rng.seed = randi()
	# AI Director for wave composition (server-side only, but harmless on clients).
	_director = load("res://scripts/systems/ai_director.gd").new()
	_director.name = "AIDirector"
	add_child(_director)
	if floor_active():
		# Issue #205 (P5): a building floor. The theme is
		# SYNTHESIZED from the building record (FloorGen —
		# pure, identical on every peer) and the seed is the
		# floor's own; everything below this seam is the
		# game's ordinary level machinery, un-forked: same
		# layout, waves, objectives and loot.
		var frec := Act2FloorGen.record_for(floor_key, home_anchor)
		building_floors = int(frec.get("floors", 0))
		theme = Act2FloorGen.theme_for(frec, floor_index,
			danger_index(),
			Act2FloorGen.is_home_key(floor_key, home_anchor))
		next_seed = Act2FloorGen.seed_for(floor_key, floor_index)
		next_level_number = 1
		# Issue #313 P1: a pending designed level is consumed
		# here — validated again at the seam, and only when its
		# role matches this floor's position in the building.
		# The scatter excludes the home building (§3.1), whose
		# floors are the Act 1 themes, so consumption requires
		# the synthesized floor theme. A refused design falls
		# back to the generated floor, loudly.
		if DesignedLevel.has_pending() \
				and theme.theme_id == "floor":
			var pdata := DesignedLevel.pending_data()
			var perr := DesignedLevel.validate(pdata)
			if perr == "" and DesignedLevel.role_matches(
					str(pdata.get("floor_role", "")),
					floor_index, building_floors):
				_designed_data = pdata
			else:
				push_warning("[Dungeon] Designed level refused " \
					+ "for %s floor %d: %s" % [floor_key,
						floor_index,
						perr if perr != "" else "role mismatch"])
			DesignedLevel.clear_pending()
		# Issue #313 P5: a fallback visit to a scattered
		# building left its honest line with NetworkManager;
		# take it for the entry announce below.
		var snotice: Dictionary = NetworkManager \
			.scatter_take_notice(floor_key)
		if not snotice.is_empty():
			_scatter_fallback_notice = str(snotice.get("line", ""))
	else:
		theme = load("res://data/levels/theme_%s.tres" % next_theme_id) as LevelTheme
		if theme == null:
			push_warning("[Dungeon] Unknown theme '%s', falling back to village." % next_theme_id)
			theme = load("res://data/levels/theme_village.tres") as LevelTheme
	level_number = next_level_number
	# Jesse 2026-10-11: resume at the saved wave (0 = fresh level).
	wave = next_wave
	next_wave = 0
	# Cycle scaling: each full loop (village->dungeon->depths) enlarges the
	# map and adds keys. Duplicate the theme so the .tres stays pristine.
	var cycle := loop_index_for(level_number)
	if theme.theme_id == "warlord":
		# Issue #154: Warlord's Domain scales by PLAYER COUNT at every
		# cycle (Jesse's ruling) — the grid comes from the player-count
		# curve, never from cycle enlargement. Puzzle keys still grow
		# with cycle, exactly like every other theme (+cycle, cap 8).
		theme = theme.duplicate() as LevelTheme
		theme.grid_size = _warlord_grid_size()
		if cycle > 0:
			theme.puzzle_key_count = puzzle_key_count_for(theme.puzzle_key_count, level_number)
	elif cycle > 0:
		theme = theme.duplicate() as LevelTheme
		# Issue #49: the apex arena is a fixed colosseum layout — exempt it
		# from endless grid enlargement (96x96 hangs ProcGen for 5+ minutes).
		if theme.theme_id != "apex":
			theme.grid_size = mini(96, theme.grid_size + cycle * 40)
		theme.puzzle_key_count = puzzle_key_count_for(theme.puzzle_key_count, level_number)
	# Apex arena (issue #5 Phase 1): the boss rotates by cycle. Apex cycles
	# are always >= 3, so the theme is already a duplicate here — safe to
	# mutate without touching the .tres.
	if theme.theme_id == "apex":
		theme.boss_id = apex_boss_id(get_cycle_number())
	# Issue #185: the Mason's Vault is an authored layout (a
	# chamber chain built in code by VaultLayout) — never procgen,
	# never baked.
	if theme.theme_id == "mason_vault":
		_layout = VaultLayoutScript.make_layout(theme)
	# Issue #313 P1: a designed floor builds its layout from the
	# authored design (§9.5 ruling) instead of ProcGen.
	elif not _designed_data.is_empty():
		_layout = DesignedLevel.build_layout(_designed_data)
	# Issue #138 Phase 2: baked path for pinned cycle-1 levels;
	# every other level generates exactly as before.
	elif not _try_baked():
		_layout = ProcGen.generate(theme, next_seed)
	_mob_mix_sorted = ProcGen.sorted_mob_mix(theme)
	# AI Director only spawns mobs this theme allows.
	_director.set_allowed_mobs(theme.mob_mix.keys())
	# Issue #313 P2 amendment: on a designed floor the Director
	# composes under the PROPOSED per-floor budget envelope
	# (the §4.3 caps, converted to Director parameters).
	if not _designed_data.is_empty():
		_director.set_designed_budget(
			DesignedLevel.DIRECTOR_CREDIT_CAP,
			DesignedLevel.DIRECTOR_MOB_CAP,
			DesignedLevel.DIRECTOR_ELITE_CAP,
			DesignedLevel.DIRECTOR_CHAMPION_CAP)
	# Issue #205: a building floor gets its transfer surfaces
	# (elevator cab + stair doors + street exit) at the arena
	# entrance — built after the layout exists (below, once
	# the arena is built and spawn points are known).
	# Bounty Board (issue #7 Phase 1): server generates the run's 3 bounties
	# seeded by the level seed; every peer sees the same set.
	if multiplayer.is_server():
		_bounty = BountySys.new()
		_bounty.name = "BountySystem"
		_bounty.add_to_group("bounty_system")
		add_child(_bounty)
		_bounty.setup_for_level(next_seed, theme.theme_id, theme.mob_mix, get_cycle_number())
		rpc("sync_bounties", _bounty.bounties)
	_load_mob_types()
	_build_arena_from_layout()
	if floor_active():
		_spawn_floor_transfers()
		# Issue #313 P2 amendment: nothing authored spawns at
		# floor start any more — the Director's waves place mobs
		# inside the authored spawn areas (the layout carries
		# them), and the authored keys spawn on the final wave's
		# clear, at their authored cells (_wave_cleared).
		# Issue #205 S3: post-reveal, the home building's
		# top floor keeps its rooftop door — the reveal
		# created it in the original instance; later
		# visits stand it again so the rooftop (and the
		# street below) stay reachable.
		if revealed and floor_index == 5 \
				and Act2FloorGen.is_home_key(floor_key,
					home_anchor):
			_create_rooftop_door()
	var music_id := next_theme_id
	if floor_active():
		music_id = theme.theme_id if theme.theme_id != "floor" \
			else "dungeon"
	AudioManager.play_music(music_id)
	wave_info["theme_name"] = theme.display_name
	wave_info["theme_id"] = theme.theme_id
	wave_info["level"] = level_number
	# Supermarket mode: no waves, collect & sell to unlock the gate.
	is_supermarket = theme.theme_id == "supermarket"
	if is_supermarket:
		market_cash_goal = supermarket_goal(level_number)
		market_earned_visit = 0
		wave_state = WaveState.CLEARED  # skip wave logic
		# Spawn checkout and potion shop immediately. (The brass
		# lockbox that stood near the checkout is gone — issue
		# #186 retired it for the Mason's Vault rite; the plaza
		# spot stands empty.)
		if multiplayer.is_server():
			_spawn_checkout()
			_spawn_potion_shop()
	# Mason's Cipher: one parchment note per dungeon level.
	# (Act 2 floors are not cipher levels — issue #205.)
	if multiplayer.is_server() and not is_supermarket and not is_warlord \
			and not floor_active():
		rpc("spawn_cipher_plaque", _cipher_plaque_pos())
	# Warlord mode: RTS hybrid. No waves, no keys. Victory clears the level.
	is_warlord = theme.theme_id == "warlord"
	if is_warlord:
		wave_state = WaveState.CLEARED  # skip wave logic
		if multiplayer.is_server():
			# Defer RTS setup until players have spawned.
			_warlord_setup_pending = true
	# Mason's Vault (issue #185): no waves, no keys — the chamber
	# chain is the level; mechanisms are player-paced.
	is_vault = theme.theme_id == "mason_vault"
	if is_vault:
		wave_state = WaveState.CLEARED  # skip wave logic
	# Issue #313 P2 amendment: designed floors run the ordinary
	# wave/Director system — no override. The Director composes
	# (theme mix, designed budget envelope) and places inside
	# the authored spawn areas via the layout's mob_spawns /
	# boss_spawns; the authored keys complete the clear contract
	# when the final wave falls.
	# Apex arena (issue #5): normal waves, boss wave spawns the rotating apex
	# boss; killing it clears the level (no keys).
	is_apex = theme.theme_id == "apex"
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	if multiplayer.is_server():
		var host_id := multiplayer.get_unique_id()
		peer_classes[host_id] = NetworkManager.selected_class_id
		peer_steam_ids[host_id] = SteamManager.steam_id
		NetworkManager.peer_steam_ids[host_id] = SteamManager.steam_id
		_do_spawn(host_id, NetworkManager.selected_class_id, spawn_points[0], SteamManager.steam_id)
		# Issue #182: the host reports its own cipher completion
		# through the same core its guests' reports land on.
		_report_cipher_complete_as(host_id,
			SaveManager.get_cipher_fragments().size() >= 8)
	else:
		# Pull-based: the server pushes new arrivals to everyone already in
		# the game, and each newcomer pulls the full world state once loaded.
		# Issue #86 Bug 2: after train disembark, clients can send
		# register_class before the server has loaded dungeon.tscn (the
		# server only changes scene when the host disembarks). The RPC then
		# has no dungeon node to land on and is lost -> black screen (no
		# player -> no camera). Retry until the local player spawns.
		_send_handshake()
		_handshake_timer = 0.0
		set_process(true)


func get_spawn_point() -> Vector3:
	if spawn_points.size() > 0:
		return spawn_points[0]
	return Vector3(0, 1, 8)


func get_player_node(peer_id: int) -> Node:
	return $Players.get_node_or_null("Player_%d" % peer_id)


func _my_player() -> Player:
	for n in get_tree().get_nodes_in_group("players"):
		var p := n as Player
		if p != null and p.get_multiplayer_authority() == multiplayer.get_unique_id():
			return p
	return null


func _load_mob_types() -> void:
	for entry in _mob_mix_sorted:
		var type_id := str(entry.get("id", ""))
		var data := load("res://data/mobs/%s.tres" % type_id) as MobData
		if data != null:
			mob_types.append(data)
		else:
			push_warning("[Dungeon] Missing mob data: %s" % type_id)
	# The theme boss isn't in the wave mix; load it too.
	if theme.boss_id != "":
		var boss_data := load("res://data/mobs/%s.tres" % theme.boss_id) as MobData
		if boss_data != null and not mob_types.has(boss_data):
			mob_types.append(boss_data)
		elif boss_data == null:
			push_warning("[Dungeon] Missing boss data: %s" % theme.boss_id)


# --- Players ---

## Relic Vault (issue #6): a client equipped a special mid-run — apply it
## to the SERVER's copy of that player so checkout/cooldown math uses the
## same choice. Server-only; the client's own copy applied it locally.
@rpc("any_peer", "call_local")
func sync_equipped_special(peer_id: int, special_id: String) -> void:
	if not multiplayer.is_server():
		return
	for p in get_tree().get_nodes_in_group("players"):
		if int(p.get_multiplayer_authority()) == peer_id:
			p.set("equipped_special", special_id)
			p.call("_apply_equipped_special")
			return


## Issue #86 Bug 2: send the register_class + request_state handshake.
## Called once from _ready() and retried by _process() until the local
## player spawns (covers the train-disembark race where the server hasn't
## loaded dungeon.tscn yet when the first handshake goes out).
func _send_handshake() -> void:
	if multiplayer.is_server():
		return
	# Jesse 2026-10-10 fix: include our Steam ID so the server can match us
	# against the saved roster (peer IDs change every session).
	# Issue #164: advertise NO id until Steam has initialized — the
	# old fallback sent our PEER id as a steam id, and the bogus
	# value keyed the roster match and every nameplate downstream.
	var my_sid := SteamManager.steam_id if SteamManager.initialized else 0
	_sent_sid = my_sid
	rpc_id(NetworkManager.server_peer_id, "register_class", NetworkManager.selected_class_id, my_sid)
	# Issue #182: report cipher completion alongside registration —
	# ONE boolean computed from our OWN profile. Fragments, counts
	# and missing identity never cross the wire.
	rpc_id(NetworkManager.server_peer_id, "report_cipher_complete",
		SaveManager.get_cipher_fragments().size() >= 8)
	rpc_id(NetworkManager.server_peer_id, "request_state")


## Issue #164: the register broadcast (spawn_player) is one-shot
## and unacknowledged — a peer whose dungeon didn't exist at that
## instant (mid scene-transition) never hears it, and the roster
## pull only runs during the handshake window, so the puppet is
## missing until the next scene change. Re-offer the whole roster
## periodically from the server; spawn is idempotent (an existing
## node just adopts any corrected steam id in _do_spawn).
func _reoffer_roster() -> void:
	if not multiplayer.is_server():
		return
	for pid in peer_classes:
		# Unconditional: the server HAS every registered peer's
		# node — the puppet a re-offer exists for is missing on a
		# RECEIVING peer, which spawns what it lacks and ignores
		# (adopts identity on) what it has.
		var node := get_player_node(pid)
		var pos: Vector3 = node.position if node != null else _next_spawn_point()
		rpc("spawn_player", pid, peer_classes[pid], pos, int(peer_steam_ids.get(pid, 0)))


@rpc("any_peer", "call_local")
func register_class(class_id: String, steam_id: int = 0) -> void:
	if not multiplayer.is_server():
		return
	_register_class_as(multiplayer.get_remote_sender_id(), class_id, steam_id)


## Issue #182 (Mason's Vault P1): a peer's cipher-complete report.
## Mirrors register_class exactly — any_peer shell, server-only
## body, treatment split into a testable core.
@rpc("any_peer", "call_local")
func report_cipher_complete(complete: bool) -> void:
	if not multiplayer.is_server():
		return
	_report_cipher_complete_as(multiplayer.get_remote_sender_id(), complete)


## The report treatment, split from its RPC shell so tests can
## drive it with an explicit sender (the #135 pattern). Only the
## BOOLEAN is recorded — fragments, counts and identity never
## enter session state. The claim is accepted as-is (spec §1
## trust posture): no profile is read or written here; each
## client computed the bool from its OWN profile.
func _report_cipher_complete_as(sender: int, complete: bool) -> void:
	NetworkManager.peer_cipher_complete[sender] = complete
	NetworkManager.recompute_vault_gate()


## The register treatment, split from its RPC shell so tests can
## drive it with an explicit sender (the #135 pattern).
func _register_class_as(sender: int, class_id: String, steam_id: int = 0) -> void:
	# Jesse 2026-10-10 fix: record the peer -> Steam ID mapping, then match
	# the joiner against the saved roster by Steam ID (not peer ID).
	if steam_id != 0:
		peer_steam_ids[sender] = steam_id
		# Issue #164: NetworkManager.member_name translates through
		# the same mapping (its callers pass peer ids).
		NetworkManager.peer_steam_ids[sender] = steam_id
	var roster_entry := _find_roster_entry(sender)
	if not _active_roster().is_empty():
		if roster_entry.is_empty() and not continued_open_lobby:
			# Stranger on a roster-locked lobby: reject.
			rpc_id(sender, "reject_join", "This lobby is continuing a saved run (roster-locked).")
			return
		if not roster_entry.is_empty():
			# Returning player. Continued-run reselect: an off-class
			# pick stands ONLY behind a delivered saved-class notice
			# (NetworkManager.saved_class_notices is the host's
			# delivery record) — the guest saw the warning and
			# confirmed in the lobby. No notice on record: the saved
			# class is restored regardless of pick, exactly as before
			# — a session can never reset by a timing accident.
			var saved_class := str(roster_entry.get("class_id", class_id))
			if class_id != saved_class and NetworkManager.saved_class_notices.has(int(roster_entry.get("steam_id", 0))):
				_reselected_peers[sender] = true
			else:
				class_id = saved_class
	peer_classes[sender] = class_id
	_do_spawn(sender, class_id, _next_spawn_point(), int(peer_steam_ids.get(sender, 0)))
	var node := get_player_node(sender)
	if node != null:
		rpc("spawn_player", sender, class_id, node.position, int(peer_steam_ids.get(sender, 0)))
	# Send the saved state to the rejoiner (server also applies locally).
	if not roster_entry.is_empty():
		if _reselected_peers.has(sender):
			# Reselect: a fresh character of the chosen class (the
			# spawn above already built it). NO stash — the
			# continued-state pull answers the definitive empty and
			# the #140 latch closes on it; push that empty answer
			# now as well. Dock mirrors derive from the FRESH bag
			# through the same #160 derive the restore path uses.
			rpc_id(sender, "apply_continued_state", {})
			if node != null:
				_derive_dock_mirrors(sender, node.get_state().get("inventory", []))
		elif not (roster_entry.get("player_state", {}) as Dictionary).is_empty():
			var ps: Dictionary = roster_entry.get("player_state", {})
			# Issue #140 leg 2: stash it — the push below is one-shot
			# and can drop across the guest's readiness gap; the pull
			# (request_continued_state) answers from this stash.
			_continued_state_by_peer[sender] = ps
			node.apply_state(ps)
			# Issue #160: derive the rejoiner's dock mirrors from the
			# restored bag on the server (their spawn-time grant was
			# already gated on this roster entry in _do_spawn).
			_derive_dock_mirrors(sender, ps.get("inventory", []))
			# Bounty Board (issue #7): the continued level runs fresh
			# bounties — progress from the saved level does not carry over.
			# Team goals: the rejoiner mirrors the party's shared progress.
			if _bounty != null:
				node.set("bounty_progress", _team_progress())
			rpc_id(sender, "apply_continued_state", ps)
			# Issue #206 (spec section 4.4): join sync — the
			# joiner receives a tree_sync_player for EVERY
			# present player (itself included), and the
			# joiner's own set broadcasts to the replicas.
			_sync_tree_to_joiner(sender)
		# Warlord: reclaim their faction from AI control.
		if is_warlord:
			_reclaim_faction(sender, int(roster_entry.get("rts_faction", -1)))
	if roster_entry.is_empty():
		# Issue #290 (spec §10): a fresh-run joiner (no roster
		# seat) brings their mode-independent character record
		# through the validated submission. A roster seat's
		# saved state already IS that player's build.
		rpc_id(sender, "rpc_request_character_record")


## Issue #206 (spec section 4.4): converge Deep Tree owned
## sets + aggregates for a joiner whose continued state was
## just applied. Runs on the server inside the register
## flow. Fresh-run joins need nothing: every copy spawns
## with empty sets by construction.
func _sync_tree_to_joiner(joiner: int) -> void:
	for peer in peer_classes.keys():
		var pid := int(peer)
		var p := get_player_node(pid)
		if p == null:
			continue
		if pid == joiner:
			p.rpc("tree_sync_player", pid,
				p.get("tree_owned"), p.get("tree_aggregates"))
		else:
			p.rpc_id(joiner, "tree_sync_player", pid,
				p.get("tree_owned"), p.get("tree_aggregates"))


## Find a roster entry by Steam ID. Returns {} if not found.
## Jesse 2026-10-10 fix: takes a peer ID, looks up the Steam ID from the
## handshake mapping, then matches against the roster's Steam IDs.
## Issue #140: matches against this session's captured roster (see
## _session_roster), never the clearable hand-off static directly.
func _find_roster_entry(peer_id: int) -> Dictionary:
	var sid: int = int(peer_steam_ids.get(peer_id, peer_id))
	return find_roster_entry(_active_roster(), sid)


## Issue #140: pick the roster a dungeon session works from. The
## NetworkManager session store (set when the continued run launches)
## wins; the hand-off static is the fallback (the LAN continue path sets
## only the static). Always a duplicate — the session copy is isolated
## from any later clear of either source.
static func capture_session_roster(nm_roster: Array, static_roster: Array) -> Array:
	if not nm_roster.is_empty():
		return nm_roster.duplicate()
	return static_roster.duplicate()


## Issue #140: the roster the matcher and setup consult — this session's
## capture, falling back to the hand-off static when no capture exists.
func _active_roster() -> Array:
	if not _session_roster.is_empty():
		return _session_roster
	return continued_roster


## Static roster match: which saved seat does this Steam ID own? Pure so
## tests can verify per-slot rejoin matching without a live dungeon.
static func find_roster_entry(roster: Array, steam_id: int) -> Dictionary:
	for entry in roster:
		if entry is Dictionary and int(entry.get("steam_id", 0)) == steam_id:
			return entry
	return {}


## Issue #108 (M-3): bind a client's submitted save state to the SENDER's
## Steam64 from the server's own register-time mapping (peer_steam_ids).
## The client-supplied steam_id is never trusted: a public-lobby peer
## could otherwise claim another player's Steam64 and poison/steal their
## roster seat (roster lookup is first-match-wins). Returns {} when the
## sender has no server-assigned identity (reject the submission).
static func bind_submitted_state(state: Dictionary, sender: int, mapping: Dictionary) -> Dictionary:
	if not mapping.has(sender):
		return {}
	var bound := state.duplicate()
	bound["steam_id"] = int(mapping[sender])
	return bound


## Issue #109 (M-4): merge the previous save's roster into a freshly
## collected one. The collection only covers peers connected right now,
## so without this merge a roster member who misses a single save point
## (sat out a level, crashed before the transition) is silently deleted
## from the run. Entries keyed by Steam64 that the new collection does
## not represent are carried forward verbatim; current-session entries
## always win. A character leaves the roster only through an explicit
## removal path, never through absence.
static func carry_forward_roster(new_roster: Array, prev_roster: Array) -> Array:
	var out := new_roster.duplicate()
	var have := {}
	for e in out:
		if e is Dictionary:
			have[int(e.get("steam_id", 0))] = true
	for e in prev_roster:
		if not (e is Dictionary):
			continue
		var sid := int(e.get("steam_id", 0))
		if sid != 0 and not have.has(sid):
			out.append(e)
			have[sid] = true
	return out


## Pick one peer's boarding state from the host-collected map. Pure so tests
## can verify the fallback without a live dungeon. Returns the host state
## when it's non-empty; returns {} when the entry is missing or empty so the
## caller falls back to local capture. (Jesse 2026-10-10: a peer that misses
## the 3s save window gets an empty roster entry — treating that as a real
## state would wipe them even though their local player node is right there.)
static func pick_boarding_state(states: Dictionary, my_id: int) -> Dictionary:
	var hs: Dictionary = states.get(my_id, {})
	if not hs.is_empty():
		return hs
	return {}


@rpc("any_peer", "call_local")
func reject_join(reason: String) -> void:
	var hud := get_tree().get_first_node_in_group("hud")
	if hud != null and hud.has_method("toast"):
		hud.toast(reason)
	await get_tree().create_timer(2.0).timeout
	NetworkManager.leave_lobby()
	get_tree().change_scene_to_file("res://scenes/ui/main_menu.tscn")


@rpc("any_peer", "call_local")
func apply_continued_state(ps: Dictionary) -> void:
	_apply_continued_state_local(ps, _my_player())


## Issue #140 leg 2: the continued-state answer, split from its RPC
## guard so tests can drive it (the #135 pattern). Latch rules: an
## empty answer is the server's definitive "none for you" — latch and
## stop asking. A real state with no local player yet does NOT latch:
## the pull retries until the node exists and the apply lands.
func _apply_continued_state_local(ps: Dictionary, me: Player) -> void:
	if ps.is_empty():
		_continued_state_latched = true
		return
	if me == null:
		return
	me.apply_state(ps)
	# Issue #134: the restored state IS this peer's entry state —
	# capture it here, on the owning peer, for a possible forfeit.
	me.capture_entry_snapshot()
	_continued_state_latched = true


## Issue #140 leg 2: a client whose player node now exists pulls its
## continued state. The server answers through apply_continued_state
## with the register-time stash — or an empty dict when it holds none
## for this peer (a fresh-run joiner), which latches the pull.
@rpc("any_peer", "call_local")
func request_continued_state() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender <= 0:
		return
	var ps: Dictionary = _continued_state_by_peer.get(sender, {})
	rpc_id(sender, "apply_continued_state", ps)


## A returning player takes their saved Warlord faction back from AI control.
func _reclaim_faction(peer_id: int, faction_id: int) -> void:
	if faction_id < 0:
		return
	if _rts_manager == null:
		# Issue #106 (M-1): a fast loader can reclaim before warlord
		# setup creates the manager. Queue the reclaim instead of
		# dropping it — a dropped reclaim fell through to
		# _warlord_assign_late_joiners and a brand-new faction.
		# Flushed at the end of _setup_warlord.
		_pending_reclaims[peer_id] = faction_id
		return
	if not _rts_manager.factions.has(faction_id):
		return
	_rts_manager.faction_peers[faction_id] = peer_id
	# Remove the AI driver for this faction.
	for child in get_children():
		if child is AIWarlord and child.faction_id == faction_id:
			child.queue_free()
	var node := get_player_node(peer_id)
	if node != null:
		node.set("rts_faction", faction_id)
	rpc("announce_text", "%s has rejoined the battle!" % [NetworkManager.member_name(peer_id)])


@rpc("any_peer", "call_local")
func request_state() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	for pid in peer_classes:
		var existing := get_player_node(pid)
		if existing != null:
			rpc_id(sender, "spawn_player", pid, peer_classes[pid], existing.position, int(peer_steam_ids.get(pid, 0)))
	for m in $Mobs.get_children():
		var mob := m as Mob
		if mob != null and mob.alive:
			# Issue #292 P8: the replay carries the full variant
			# record AND is_champion (the pre-existing omission,
			# fixed here) — a late joiner renders the same
			# variant + champion tell as the host (pin ii). The
			# snapshot still carries no variant identity.
			rpc_id(sender, "spawn_mob", mob.mob_id, mob.data.id, mob.position, mob.hp_scale, mob.dmg_scale, mob.is_elite, mob.reward_scale, mob.is_champion, mob.variant)
	for p in $Pickups.get_children():
		var pickup := p as ItemPickup
		if pickup != null and not pickup.claimed:
			if pickup.is_key:
				rpc_id(sender, "spawn_key", pickup.position, pickup.pickup_id)
			elif pickup.item != null:
				rpc_id(sender, "spawn_pickup", pickup.item.id, pickup.position, pickup.value_mult, pickup.count, pickup.pickup_id)
	# Warlord: sync RTS state for late joiners.
	if is_warlord and _rts_manager != null:
		sync_rts_state(sender)
	# Bounty Board (issue #7): late joiners get the run's bounties too.
	if _bounty != null:
		rpc_id(sender, "sync_bounties", _bounty.bounties)


## Send full RTS state to a late-joining client.
func sync_rts_state(target_peer: int) -> void:
	if _rts_manager == null:
		return
	for fid in _rts_manager.factions:
		var fi := int(fid)
		var f: Dictionary = _rts_manager.factions[fi]
		var res: Dictionary = f.get("resources", {})
		var civ: CivData = f.get("civ")
		rpc_id(target_peer, "client_sync_faction", fi,
			_rts_manager.faction_peers.get(fi, -1),
			civ.civ_id if civ else "iron_vanguard",
			int(res.get("wood", 0)), int(res.get("food", 0)),
			int(res.get("gold", 0)), int(res.get("stone", 0)),
			int(f.get("age", 0)))
	for u in get_tree().get_nodes_in_group("rts_units"):
		var uciv: CivData = u.get("civ")
		rpc_id(target_peer, "client_spawn_unit",
			str(u.get("unit_type")), int(u.get("faction")),
			u.global_position, uciv.civ_id if uciv else "iron_vanguard",
			int(u.get("unit_id")))
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		var bciv: CivData = b.get("civ")
		rpc_id(target_peer, "client_spawn_building",
			int(b.get("faction")), str(b.get("building_type")),
			b.global_position, bciv.civ_id if bciv else "iron_vanguard",
			int(b.get("building_id")))
		# Issue #251 (D9): the replay spawns every building
		# under construction (start_construction), so a
		# completed building arrived as a stuck dim shadow.
		# Send its actual state right after the spawn rpc
		# (same peer, reliable channel: the spawn lands
		# first), so the late joiner sees the real building.
		rpc_id(target_peer, "client_sync_building_state",
			int(b.get("building_id")), float(b.get("hp")),
			float(b.get("build_progress")),
			bool(b.get("under_construction")))


@rpc("any_peer", "call_local")
func client_sync_faction(faction_id: int, peer_id: int, civ_id: String, wood: int, food: int, gold: int, stone: int, age: int) -> void:
	if multiplayer.is_server():
		return
	if _rts_manager == null:
		return
	if not _rts_manager.factions.has(faction_id):
		_rts_manager.register_faction(faction_id, peer_id, _class_from_civ(civ_id))
	var f: Dictionary = _rts_manager.factions[faction_id]
	f["resources"] = {"wood": wood, "food": food, "gold": gold, "stone": stone}
	f["age"] = age
	_rts_manager.resources_changed.emit(faction_id)


@rpc("any_peer", "call_local")
func spawn_player(peer_id: int, class_id: String, pos: Vector3, steam_id: int = 0) -> void:
	_do_spawn(peer_id, class_id, pos, steam_id)


func _next_spawn_point() -> Vector3:
	var idx := peer_classes.size() % maxi(1, spawn_points.size())
	return spawn_points[idx]


## Echoes (issue #9 Phase 2 + 3): spawn the visual-only ghost if the player
## toggled "Race my best echo" and an echo exists. Phase 3: a downloaded
## Workshop echo (race_echo_path) takes priority over the local best.
func _maybe_spawn_echo_ghost() -> void:
	# Runtime lookup (not the EchoRecorder global): keeps dungeon.gd free of
	# compile-time autoload dependencies that break -s script-mode loading.
	var recorder: Node = get_tree().root.get_node_or_null("EchoRecorder")
	var daily: Node = get_tree().root.get_node_or_null("DailyRun")
	if recorder == null or daily == null:
		return
	if not bool(recorder.get("race_echo")):
		return
	var echo_path := ""
	var dl_path := str(recorder.get("race_echo_path"))
	if not dl_path.is_empty() and FileAccess.file_exists(dl_path):
		echo_path = dl_path
	else:
		var date_str: String = daily.call("get_today_string")
		if not bool(recorder.call("has_echo_for_date", date_str)):
			return
		echo_path = recorder.call("echo_path_for_date", date_str)
	# Use load() not the EchoGhost class_name: avoids a global-class
	# load-order cycle when station.gd pulls in dungeon.gd in -s mode.
	var GhostScript: GDScript = load("res://scripts/combat/echo_ghost.gd")
	var ghost: Node3D = GhostScript.new()
	ghost.name = "EchoGhost"
	add_child(ghost)
	if ghost.call("load_echo", echo_path):
		ghost.call("start")
	else:
		ghost.queue_free()


func _do_spawn(peer_id: int, class_id: String, pos: Vector3, steam_id: int = 0) -> void:
	var existing := get_player_node(peer_id)
	if existing != null:
		# Issue #164: a re-offer repairs identity on the live node —
		# the corrected steam id lands here, and the puppet's
		# nameplate re-resolves from it on its tick.
		if steam_id != 0 and int(existing.get("steam_id")) != steam_id:
			existing.set("steam_id", steam_id)
		return
	var p := PlayerScene.instantiate() as Player
	p.name = "Player_%d" % peer_id
	p.class_id = class_id
	p.steam_id = steam_id
	p.set_multiplayer_authority(peer_id)
	p.position = pos
	$Players.add_child(p)
	if peer_id == multiplayer.get_unique_id():
		# Echoes (issue #9 Phase 2): start 10Hz recording on daily runs.
		# Pure observation — the recorder never touches RNG or gameplay.
		# Runtime autoload lookup: avoids compile-time dependencies.
		var _rec: Node = get_tree().root.get_node_or_null("EchoRecorder")
		var _daily: Node = get_tree().root.get_node_or_null("DailyRun")
		if _rec != null and _daily != null and next_seed == int(_daily.call("get_today_seed")):
			_rec.call("start_recording", p, _daily.call("get_today_string"), next_seed)
			_maybe_spawn_echo_ghost()
		_spawn_arrived_with_state = not saved_player_state.is_empty()
		if not saved_player_state.is_empty():
			p.apply_state(saved_player_state)
			saved_player_state = {}
		elif multiplayer.is_server() and _active_roster().is_empty() \
				and not (multiplayer.has_multiplayer_peer() \
					and NetworkManager.host_fresh_builds_only):
			# Issue #290 (spec §10): a fresh run of this class
			# starts from the one character record — the build
			# is mode-independent (solo, or an MP host whose
			# lobby allows ported builds). Guests bring theirs
			# through the validated submission instead. The
			# ported flag (#291) is authoritative at a fresh
			# spawn: an MP host porting an earned build flags
			# the session; solo never does.
			var record := SaveManager.load_character_record(class_id)
			var ported := false
			if not record.is_empty() and bool(CharacterRecord \
					.validate_build(record, class_id).get("ok", false)):
				p.apply_state(CharacterRecord.merge_build(
					p.get_state(), record))
				ported = multiplayer.has_multiplayer_peer() \
					and not CharacterRecord.is_fresh(record)
			_set_local_build_ported(ported)
		else:
			# Fresh spawn that cannot port here (a guest
			# pre-submission, a fresh-builds-only host): the
			# session starts unflagged; a guest's accepted
			# submission sets it.
			_set_local_build_ported(false)
		# Issue #4 Phase 2: collections are permanent account meta — merge the
		# profile copy on every spawn so cross-run unlocks survive new runs,
		# level transitions and rejoins. Union, never a downgrade.
		p.family_collection = SaveManager.merge_collections(
			p.family_collection, SaveManager.load_collections(class_id))
		_local_hud = HudScene.instantiate()
		add_child(_local_hud)
		_local_hud.setup(p)
		# Arrival: fade in from the cab ride.
		_local_hud.fade_in(1.5)
		if arrived_by_elevator:
			# Issue #201 (spec section 3): the cab already announced
			# the destination's name alone at its arrival — no second
			# banner here.
			arrived_by_elevator = false
		elif not _designed_data.is_empty():
			# Issue #313 P5 (spec section 6.5): a designed floor's
			# entry announce carries the DESIGN's title; the
			# "Designed by X" sub-line rides the toast below.
			_local_hud.announce(str(ScatterLock.credit_for(
				Dungeon.scatter_ledger.get(floor_key, {}),
				_designed_data)["title"]),
				Dungeon.arrival_tint(theme.theme_id))
		else:
			# Issue #201 (fork 4): a direct entry (run start,
			# continue) announces the level's display name alone —
			# no verb around it.
			_local_hud.announce(theme.display_name,
				Dungeon.arrival_tint(theme.theme_id))
		# Issue #313 P5 (spec section 6.5): the credit sub-line
		# (or, on a fallback visit, the honest line) rides the
		# toast on EVERY arrival path, the cab's included.
		if not _designed_data.is_empty():
			var dcredit := ScatterLock.credit_for(
				Dungeon.scatter_ledger.get(floor_key, {}),
				_designed_data)
			if str(dcredit["author"]) != "":
				_local_hud.toast("Designed by %s"
					% str(dcredit["author"]))
		elif _scatter_fallback_notice != "":
			_local_hud.toast(_scatter_fallback_notice)
	if multiplayer.is_server():
		# Bounty Board (issue #7): fresh progress for the new level, before
		# the forfeit snapshot so entry state includes it. Team goals: the
		# node mirrors the party's shared progress dictionary.
		var pnode := get_player_node(peer_id)
		if pnode != null and _bounty != null:
			pnode.set("bounty_progress", _team_progress())
		# Issue #102 Phase 3: free starter seed packet on misty-docks level
		# entry so the farming loop boots even without fishing. The server
		# tracks the seed ledger; each seed also lands in the player's own
		# inventory stack (receive_item executes on the peer as authority).
		# Issue #160: the peer's mirrors are first DERIVED from the bag
		# (the durable truth) — for the local player here, where the
		# state apply just ran; for remote peers at the register_class
		# apply point, theirs lands after this call. The starter grant
		# then fires only for arrivals WITHOUT a restored state (a
		# continued run derives N and takes no second grant) — or after
		# a death reset, which is a fresh start.
		if theme != null and theme.has_farm_plots:
			var arrived := false
			if peer_id == int(multiplayer.get_unique_id()):
				arrived = _spawn_arrived_with_state
				if pnode != null:
					_derive_dock_mirrors(peer_id,
						pnode.get_state().get("inventory", []))
			else:
				var roster_entry := _find_roster_entry(peer_id)
				arrived = not roster_entry.is_empty() and not (
					roster_entry.get("player_state", {}) as Dictionary).is_empty() \
					and not _reselected_peers.has(peer_id)
			if not arrived or _death_reset_peers.has(peer_id):
				FarmPlot.grant_starter_seeds(peer_id)
				if pnode != null:
					for s in FarmPlot.STARTER_SEED_COUNT:
						if peer_id == int(multiplayer.get_unique_id()):
							pnode.receive_item(FarmPlot.SEED_ITEM)
						else:
							pnode.rpc_id(peer_id, "receive_item", FarmPlot.SEED_ITEM)
				_death_reset_peers.erase(peer_id)
	# Issue #134: the OWNING peer captures its own entry snapshot, here
	# at the end of spawn — after the continue-state restore above, so
	# "entry" means what the player arrived with. (The server used to
	# capture it from its local node; for remote peers that node is a
	# replica and the capture was a fabricated fresh spawn.)
	if peer_id == multiplayer.get_unique_id():
		p.capture_entry_snapshot()
		# Issue #140 leg 2: pull my continued state — my node exists
		# now, which is the readiness proof the register-time push
		# could not rely on. Clients only; the host's state arrives
		# via saved_player_state above. The server's answer (state or
		# empty) latches the pull in apply_continued_state.
		if not multiplayer.is_server():
			rpc_id(NetworkManager.server_peer_id, "request_continued_state")


@rpc("any_peer", "call_local")
func despawn_player(peer_id: int) -> void:
	var node := get_player_node(peer_id)
	if node != null:
		node.queue_free()


func _on_peer_disconnected(peer_id: int) -> void:
	if not multiplayer.is_server():
		return
	peer_classes.erase(peer_id)
	_continued_state_by_peer.erase(peer_id)
	# Issue #160: ledgers clear on disconnect — what DockEconomy's
	# header has always advertised. Peer ids get reused; a stale
	# ledger inherited by a fresh bag is a phantom balance.
	DockEconomy.reset_peer(peer_id)
	FarmPlot.clear_ledger(peer_id)
	_death_reset_peers.erase(peer_id)  # Issue #140 leg 2 stash hygiene.
	_reselected_peers.erase(peer_id)  # Reselect marks die with the peer.
	rpc("despawn_player", peer_id)
	# Jesse 2026-10-10: clean up the leaver's Holy Light beams (including
	# lingering heal zones) so they don't orphan.
	for n in get_tree().get_nodes_in_group("players"):
		var p := n as Player
		if p != null:
			p.rpc("hl_end_beam", peer_id, 0) # issue #171: seq 0 = all of the leaver's beams
			break
	# Warlord: NO AI in multiplayer (Jesse 2026-10-17) — the leaver's
	# faction stands LEADERLESS. It keeps the leaver's peer id as its
	# owner (no live peer matches it), so nothing drives it and no
	# one else can command it: _owns_me passes owner -1 for ANY
	# sender, so -1 must never be the inert marker here. No soft-lock:
	# the winner is decided by destruction, and a leaderless faction
	# is eliminable — it auto-defends but never rebuilds or
	# retaliates. A rejoiner reclaims the seat by Steam ID as before.
	if is_warlord and _rts_manager != null:
		for fid in _rts_manager.faction_peers:
			if int(_rts_manager.faction_peers[fid]) == peer_id:
				var fi := int(fid)
				rpc("announce_text", "%s has left — their faction stands leaderless." % [_rts_manager.get_civ(fi).display_name])
				break


# --- Level transitions ---

func _difficulty_scale() -> float:
	return pow(1.15, float(level_number - 1)) * NetworkManager.host_difficulty


## Danger multiplier for this level: theme tier × depth. Drives mob HP and
## damage, XP rewards, and loot sell values (risk/reward).
func _danger_mult() -> float:
	return danger_mult(theme.theme_id, level_number)


## Average damage output across all players. Used to scale mob HP so
## the challenge stays consistent as the team gears up.
func _team_avg_damage() -> float:
	var total := 0.0
	var count := 0
	for n in get_tree().get_nodes_in_group("players"):
		var dmg := float(n.get("damage"))
		if dmg > 0.0:
			total += dmg
			count += 1
	if count == 0:
		return 10.0
	return total / float(count)


## Mob HP multiplier: danger model (tier × depth) × host difficulty × team
## damage adaptation. At 15 avg damage the adaptation is 1.0x; scales
## linearly beyond that. Uncapped per Jesse (2026-10-07): mob HP fully
## mirrors team damage, so high-DPS builds face proportionally tankier mobs.
## Scope split (findings #9): this adaptation is the DUNGEON's system,
## separate from the AI Director — the Director's composition never
## adapts to player performance (see ai_director.gd); HP scaling does.
func _hp_scale() -> float:
	var adapt := _team_avg_damage() / 15.0
	return _danger_mult() * NetworkManager.host_difficulty * adapt


# --- Mobs (host only) ---

var _floor_clock_save_t := 0.0


func _process(delta: float) -> void:
	# Sim clock for the RTS economy (respawns etc.) — tracks time_scale.
	sim_time += delta
	# Issue #205: the world clock advances while an Act 2 run
	# is played — inside buildings too (the world root owns
	# it on the street). Server-advanced, saved periodically.
	if floor_active() and multiplayer.is_server():
		world_time += delta
		_floor_clock_save_t += delta
		if _floor_clock_save_t >= 30.0:
			_floor_clock_save_t = 0.0
			save_act2_clock()
	# Issue #250: the reveal vista follows the local player
	# once the reveal completes (a no-op until then).
	_update_vista_follow()
	# Issue #273: publish the vista's train dressing when
	# the async bundle derivation lands (a no-op until
	# the reveal kicks it).
	_pump_vista_track()
	# Issue #257: leaving the home building on foot after
	# the reveal is a world entry where the player lands.
	_update_walkoff_entry()
	_process_pending_buys()
	# Issue #86 Bug 2: retry the server handshake until the local player
	# spawns. The first attempt can be lost if the server hasn't finished
	# loading dungeon.tscn (train disembark race).
	if _handshake_timer >= 0.0 and not multiplayer.is_server():
		_handshake_timer += delta
		if _handshake_timer >= 2.0:
			_handshake_timer = 0.0
			var me_found := false
			var my_id := multiplayer.get_unique_id()
			for p in get_tree().get_nodes_in_group("players"):
				if int(p.get_multiplayer_authority()) == my_id:
					me_found = true
					break
			if me_found:
				# Issue #164: if Steam finished initializing after
				# our first register went out (which therefore
				# carried no steam id), re-register ONCE with the
				# real id — the server re-keys its peer->steam map
				# and re-runs the roster match, repairing the key
				# the first write couldn't carry.
				if SteamManager.initialized and _sent_sid != SteamManager.steam_id:
					_sent_sid = SteamManager.steam_id
					rpc_id(NetworkManager.server_peer_id, "register_class", NetworkManager.selected_class_id, _sent_sid)
				# Issue #140 leg 2: the node exists — the handshake is
				# done, but keep pulling the continued state until the
				# server's answer latches it (bounded tries).
				if _continued_state_latched or _continued_pull_tries >= 30:
					_handshake_timer = -1.0
				else:
					_continued_pull_tries += 1
					rpc_id(NetworkManager.server_peer_id, "request_continued_state")
			else:
				_send_handshake()
	# Torch flicker runs on every peer; pure ambience.
	var t := Time.get_ticks_msec() / 1000.0
	for i in _torch_lights.size():
		_torch_lights[i].light_energy = 1.4 + sin(t * 7.0 + float(i) * 2.1) * 0.18
	if multiplayer.is_server():
		# Deferred warlord setup: wait for ALL expected players, not just the
		# first (Jesse 2026-10-10: a 2-player test only gave the host a faction
		# because setup ran as soon as the host's player node appeared).
		if _warlord_setup_pending:
			_warlord_setup_wait += delta
			var players := get_tree().get_nodes_in_group("players")
			var expected := _warlord_expected_players()
			if not players.is_empty() and (players.size() >= expected or _warlord_setup_wait >= WARLORD_SETUP_TIMEOUT):
				_warlord_setup_pending = false
				_setup_warlord()
		# Late joiners: a slow loader who finishes after setup gets a faction
		# instead of wandering without a base (Jesse 2026-10-10).
		if is_warlord and _rts_manager != null and not _warlord_setup_pending:
			_warlord_late_join_tick += delta
			if _warlord_late_join_tick >= 2.0:
				_warlord_late_join_tick = 0.0
				_warlord_assign_late_joiners()
		if is_warlord and _rts_manager != null:
			_construction_check_tick += delta
			if _construction_check_tick >= 5.0:
				_construction_check_tick = 0.0
				_check_stalled_construction()
			_process_node_respawns()
			_process_river(delta)
			# Issue #162: Holy Light's damage/heal tick is server-owned
			# — tick EVERY player's beam registry from here, so a
			# client-cast beam applies on the server's world too (it
			# used to run only inside the caster's authority process,
			# which the server never executes for a client-caster).
			for pn in get_tree().get_nodes_in_group("players"):
				var pp := pn as Player
				if pp != null:
					pp.server_tick_holy_light(delta)
		# Issue #164: periodic roster re-offer (see _reoffer_roster).
		_roster_reoffer_t -= delta
		if _roster_reoffer_t <= 0.0:
			_roster_reoffer_t = 5.0
			_reoffer_roster()
		if is_supermarket:
			_process_supermarket(delta)
		else:
			_process_waves(delta)
			_check_apex_boss_kill()
			_check_boss_kill_time()
	if _local_hud != null:
		_local_hud.set_wave(wave_info)
		if is_supermarket:
			# Gate progress shows per-visit EARNINGS (what unlocks the gate),
			# not held cash (Jesse 2026-10-10).
			_local_hud.set_market_cash(market_earned_visit, market_cash_goal)
		_update_boss_bar()
	_process_ambient(delta)


## Supermarket: continuous mob spawner + loot spawner. Runs on server.
func _process_supermarket(delta: float) -> void:
	# Mob capacity grows with cycle and map size.
	var mob_cap := supermarket_mob_cap(level_number)
	var mob_count := $Mobs.get_child_count()
	if mob_count < mob_cap:
		_market_spawn_tick -= delta
		if _market_spawn_tick <= 0.0:
			_market_spawn_tick = 2.0
			_spawn_market_mob()
	# Loot spawns randomly, up to 20 at a time.
	var loot_count := 0
	for p in $Pickups.get_children():
		var item = p.get("item")
		if item != null and bool(item.get("supermarket_loot")):
			loot_count += 1
	if loot_count < 20:
		_market_loot_tick -= delta
		if _market_loot_tick <= 0.0:
			_market_loot_tick = 3.0
			_spawn_market_loot()


func _spawn_market_mob() -> void:
	# AI Director picks from its accumulated credits for continuous spawning.
	var comp: Array = _director.get_wave_composition()
	var data: MobData = null
	var elite := false
	var champion := false
	if not comp.is_empty():
		var pick: Dictionary = comp[0]
		data = _mob_data(str(pick["type"]))
		var tier := int(pick.get("tier", 1 if bool(pick.get("elite", false)) else 0))
		elite = tier >= 1
		champion = tier >= 2
	if data == null:
		data = _pick_mob_type()
	if data == null:
		return
	var pos := _random_floor_pos()
	if pos == Vector3.INF:
		return
	_mob_id += 1
	var hp_scale := _hp_scale()
	var dmg_scale := _danger_mult() * NetworkManager.host_difficulty
	rpc("spawn_mob", _mob_id, data.id, pos, hp_scale, dmg_scale, elite and not data.is_boss, _danger_mult(), champion and not data.is_boss, _roll_variant(data, elite, champion))


func _spawn_market_loot() -> void:
	var loot_ids := ["cereal_box", "soda_can", "milk_carton", "frozen_pizza", "snack_cake"]
	var pos := _random_floor_pos()
	if pos == Vector3.INF:
		return
	pos.y += 0.8
	spawn_pickup_allocated(loot_ids[_server_rng.randi() % loot_ids.size()], pos)


## Warlord's Domain setup: RTS factions, town halls, villagers, resources.
## How many player factions to expect on this warlord level. Used to delay
## RTS setup until everyone has loaded (Jesse 2026-10-10).
func _warlord_expected_players() -> int:
	if not _active_roster().is_empty():
		return maxi(1, _active_roster().size())
	# Fresh run: everyone currently connected (peers + host).
	return maxi(1, multiplayer.get_peers().size() + 1)


## Jesse 2026-10-17: NO AI in multiplayer RTS at all — multiplayer
## is a session type, not a headcount, so a lone MP host plays a
## humans-only map with the other seats empty. Solo always gets AI
## opponents. (Supersedes the 2026-10-10 line, which barred AI only
## at 2+ expected players and let a 1-human MP session have one.)
func _warlord_wants_ai() -> bool:
	# Issue #266: Jesse's 2026-11-24 ruling 2 — the host decides AI
	# fill in STANDALONE mode, superseding the 2026-10-17 no-AI-in-MP
	# rule for that mode only. The dungeon branch below is untouched.
	if NetworkManager.active_run_mode == "warlord":
		return NetworkManager.warlord_ai_fill
	return NetworkManager.active_run_mode == SaveManager.MODE_SOLO


## Map scale factor for the warlord level: keeps area-per-faction constant
## so 12 players aren't crowded (Jesse 2026-10-10). 1.0 at 2 factions.
func _warlord_map_scale() -> float:
	return WarlordSetup.map_scale_for(_warlord_expected_players())


## Jesse 2026-10-10: if a slow loader finishes after setup (or anyone joins
## mid-level), they get a faction instead of wandering without a base.
## Reconnects are handled by _reclaim_faction; this covers fresh late loads.
func _warlord_assign_late_joiners() -> void:
	if _rts_manager == null:
		return
	for p in get_tree().get_nodes_in_group("players"):
		if int(p.get("rts_faction")) >= 0:
			continue
		if _pending_reclaims.has(int(p.get_multiplayer_authority())):
			continue # M-1: a saved-faction reclaim is queued — never fresh-assign over it
		var fid := 0
		for existing in _rts_manager.factions:
			fid = maxi(fid, int(existing) + 1)
		var peer_id := int(p.get_multiplayer_authority())
		_rts_manager.register_faction(fid, peer_id, str(p.get("class_id")))
		p.set("rts_faction", fid)
		_spawn_faction_base(fid, _faction_spawn_pos(fid))
		rpc("announce_text", "%s has joined the battle!" % [NetworkManager.member_name(peer_id)])


func _setup_warlord() -> void:
	print("[Warlord] Setting up RTS mode...")
	# Issue #274: the playtester crash logs all end at
	# this phase — bracket it in the breadcrumb log.
	CrashLog.begin_op("warlord setup")
	_rts_manager = RTSManager.new()
	_rts_manager.name = "RTSManager"
	# Issue #266: the RTS stack resolves its host through match_host —
	# the dungeon is its own host here (same object, same methods,
	# behavior identical); the match controller sets itself instead.
	_rts_manager.match_host = self
	add_child(_rts_manager)
	_rts_manager.winner_declared.connect(_on_warlord_winner)
	_warlord_rng = RandomNumberGenerator.new()
	_warlord_rng.randomize()

	# Register player factions.
	var faction_id := 0
	# Jesse 2026-10-17: AI warlords exist in SOLO only (mode-only).
	var want_ai := _warlord_wants_ai()
	if not _active_roster().is_empty():
		# Continued run: pre-register ALL roster factions by saved ID.
		# No-shows become AI immediately; rejoiners reclaim via _reclaim_faction.
		# Issue #106 (M-1): key the connected map by STEAM64 — roster
		# entries are Steam64-keyed, while get_multiplayer_authority()
		# is a peer id; the two namespaces never collide, so the old
		# authority-keyed map never matched and no saved faction (the
		# host's above all — the host has no register_class reclaim
		# path) ever bound as present. faction_peers stores PEER ids,
		# so registration passes the node's authority, never the sid.
		var connected := {}
		for pl in get_tree().get_nodes_in_group("players"):
			var peer_id := int(pl.get_multiplayer_authority())
			var psid := int(pl.get("steam_id")) if pl.get("steam_id") != null else 0
			if psid == 0:
				psid = int(peer_steam_ids.get(peer_id, peer_id))
			connected[psid] = pl
		for entry in _active_roster():
			var fid := int(entry.get("rts_faction", -1))
			if fid < 0:
				continue
			var sid := int(entry.get("steam_id", 0))
			var cls := str(entry.get("class_id", "warrior"))
			if connected.has(sid):
				_rts_manager.register_faction(fid,
					int(connected[sid].get_multiplayer_authority()), cls)
				connected[sid].set("rts_faction", fid)
			else:
				# No-show: faction stays registered (reclaimable on rejoin);
				# AI driver only when AI is wanted — solo only since
				# Jesse's 2026-10-17 no-AI-in-MP ruling, so an MP no-show
				# seat stands driverless at any count.
				_rts_manager.register_faction(fid, -1, cls)
				if want_ai:
					var ai := AIWarlord.new()
					ai.faction_id = fid
					add_child(ai)
			_spawn_faction_base(fid, _faction_spawn_pos(fid))
			faction_id = maxi(faction_id, fid + 1)
	else:
		var players := get_tree().get_nodes_in_group("players")
		print("[Warlord] Found %d players" % players.size())
		for p in players:
			var class_id := str(p.get("class_id"))
			var peer_id := p.get_multiplayer_authority()
			var spawn_pos := WarlordSetup.register_and_place(_rts_manager, faction_id, peer_id, class_id, _warlord_map_scale())
			p.set("rts_faction", faction_id)
			_spawn_faction_base(faction_id, spawn_pos)
			faction_id += 1

	# AI warlord opponent(s): solo only (Jesse 2026-10-17: no AI in
	# multiplayer RTS at any headcount).
	if want_ai and faction_id == 1:
		var ai_count := warlord_solo_ai_count(level_number)
		for i in ai_count:
			_rts_manager.register_faction(faction_id, -1, ["warrior", "rogue", "mage"][randi() % 3])
			_spawn_faction_base(faction_id, _faction_spawn_pos(faction_id))
			var ai := AIWarlord.new()
			ai.faction_id = faction_id
			add_child(ai)
			faction_id += 1

	# Issue #106 (M-1): apply any reclaims queued before the manager
	# existed (fast loaders) now that all factions are registered.
	if not _pending_reclaims.is_empty():
		var pending := _pending_reclaims.duplicate()
		_pending_reclaims.clear()
		for pid in pending:
			_reclaim_faction(int(pid), int(pending[pid]))

	# Scatter resource nodes.
	_spawn_resource_nodes()

	# River across the map + one dock per faction near the river bank.
	rpc("spawn_rts_river")
	for fid in _rts_manager.factions:
		var fi := int(fid)
		var bp := _faction_spawn_pos(fi)
		var side := 1.0 if bp.x >= 0.0 else -1.0
		var dciv := _rts_manager.get_civ(fi)
		rpc("spawn_rts_dock", fi, Vector3(side * 6.0, 0.0, bp.z), dciv.civ_id, _rts_manager.alloc_building_id())

	# RTS camera for the local player (Tab to toggle).
	var rts_cam := RTSCamera.new()
	rts_cam.name = "RTSCamera"
	rts_cam.add_to_group("rts_camera")
	add_child(rts_cam)
	# Jesse 2026-10-11: MultiMesh unit renderer (one draw call per type).
	var renderer := RTSUnitRenderer.new()
	renderer.name = "RTSUnitRenderer"
	add_child(renderer)
	# Find local player's faction.
	var local_faction := 0
	for p in get_tree().get_nodes_in_group("players"):
		if p.get_multiplayer_authority() == multiplayer.get_unique_id():
			local_faction = int(p.get("rts_faction"))
			break
	rts_cam.setup(_rts_manager, local_faction)

	# RTS HUD: resource bar, age, population (one per local player).
	var rts_hud := RTSHUD.new()
	rts_hud.name = "RTSHUD"
	add_child(rts_hud)
	rts_hud.setup(_rts_manager, local_faction)
	rts_hud.show_guide()
	# Issue #10: connect the SeasonManager to the RTS HUD for countdown.
	if _season_manager != null:
		rts_hud.set_season_manager(_season_manager)

	rpc("announce_text", "WARLORD'S DOMAIN — Last faction standing wins!")
	rpc("announce_text", "Press {command_view} for command view. {build_menu} to build. {alt_attack} to order units.")

	# Tell clients to build their local RTS stack (manager + camera + HUD).
	for p in get_tree().get_nodes_in_group("players"):
		var pid := p.get_multiplayer_authority()
		if pid != multiplayer.get_unique_id() and multiplayer.get_peers().has(pid):
			var pfaction := int(p.get("rts_faction"))
			var pciv := _rts_manager.get_civ(pfaction).civ_id
			rpc_id(pid, "client_setup_warlord", pfaction, pciv)
	# Issue #10 Phase 1: Warlord Seasons scheduler (server-side 8-min rotation).
	# Issue #10 Phase 2: conditional for sim harness baseline.
	if not seasons_enabled:
		return
	# Use load() to avoid class_name resolution issues in test contexts.
	var season_script := load("res://scripts/rts/season_manager.gd")
	_season_manager = season_script.new()
	_season_manager.name = "SeasonManager"
	add_child(_season_manager)
	_season_manager.setup(_rts_manager, self)
	_season_manager.start()
	CrashLog.end_op("warlord setup")


## Client-side RTS bootstrap: create local manager, camera, and HUD.
## The server runs the sim; this just gives the client something to render.
@rpc("any_peer", "call_local")
func client_setup_warlord(my_faction: int, my_civ_id: String) -> void:
	if multiplayer.is_server():
		return
	# Only the server should invoke this.
	if multiplayer.get_remote_sender_id() != NetworkManager.server_peer_id:
		return
	print("[Warlord] Client setting up RTS (faction %d)..." % my_faction)
	_rts_manager = RTSManager.new()
	_rts_manager.name = "RTSManager"
	add_child(_rts_manager)
	# Register our faction locally (server will sync resources/state).
	var class_id := _class_from_civ(my_civ_id)
	_rts_manager.register_faction(my_faction, multiplayer.get_unique_id(), class_id)
	var rts_cam := RTSCamera.new()
	rts_cam.name = "RTSCamera"
	rts_cam.add_to_group("rts_camera")
	add_child(rts_cam)
	# Jesse 2026-10-11: MultiMesh unit renderer (one draw call per type).
	var renderer := RTSUnitRenderer.new()
	renderer.name = "RTSUnitRenderer"
	add_child(renderer)
	rts_cam.setup(_rts_manager, my_faction)
	var rts_hud := RTSHUD.new()
	rts_hud.name = "RTSHUD"
	add_child(rts_hud)
	rts_hud.setup(_rts_manager, my_faction)
	# Issue #10: client-side SeasonManager (receives RPCs, drives HUD).
	# The timer only runs on the server; the client just displays.
	var season_script := load("res://scripts/rts/season_manager.gd")
	var season_mgr: Node = season_script.new()
	season_mgr.name = "SeasonManager"
	add_child(season_mgr)
	rts_hud.set_season_manager(season_mgr)
	# Sync rts_faction onto the local player so _damage_rts_targets runs.
	var me := get_player_node(multiplayer.get_unique_id())
	if me != null:
		me.set("rts_faction", my_faction)


## Server tick: reassign builders to stalled construction, or refund if none available.
func _check_stalled_construction() -> void:
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if not bool(b.get("under_construction")) or bool(b.get("destroyed")):
			continue
		var faction_id := int(b.get("faction"))
		# Is anyone building this?
		var has_builder := false
		for u in get_tree().get_nodes_in_group("rts_units"):
			if int(u.get("faction")) != faction_id:
				continue
			var target = u.get("_build_target")
			if target == b and is_instance_valid(target):
				has_builder = true
				break
		if has_builder:
			continue
		# Find an idle villager to reassign.
		var builder: Node3D = null
		for u in get_tree().get_nodes_in_group("rts_units"):
			if int(u.get("faction")) != faction_id or str(u.get("unit_type")) != "villager":
				continue
			if not bool(u.get("alive")):
				continue
			builder = u
			break
		if builder != null:
			builder.rpc("rpc_order_build", b.get_path())
		else:
			# No builders left: refund and remove the stalled site.
			var btype := str(b.get("building_type"))
			var cost: Dictionary = RTSTuning.get_cost("building_costs", btype, RTSManager.BUILDING_COSTS.get(btype, {}))
			for k in cost:
				_rts_manager.add_resource(faction_id, k, int(cost[k]))
			b.queue_free()


## Server-side build spot validation: spacing from other buildings, not on river.
func _is_valid_build_spot(pos: Vector3) -> bool:
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if pos.distance_to(b.global_position) < 5.0:
			return false
	if is_on_water(pos):
		return false
	return true


func _faction_spawn_pos(faction_id: int) -> Vector3:
	# Spread factions around the map; radius scales with player count
	# (Jesse 2026-10-10) so 12 factions aren't crowded.
	return WarlordSetup.spawn_pos(_rts_manager, faction_id, _warlord_map_scale())


func _spawn_faction_base(faction_id: int, pos: Vector3) -> void:
	var civ := _rts_manager.get_civ(faction_id)
	# Jesse 2026-10-10: allocate deterministic network IDs on the server and pass
	# them in the RPC so client and server name the entities identically.
	var town_hall_id := _rts_manager.alloc_building_id()
	var villager_ids := [_rts_manager.alloc_unit_id(), _rts_manager.alloc_unit_id(), _rts_manager.alloc_unit_id()]
	rpc("spawn_rts_base", faction_id, pos, civ.civ_id, town_hall_id, villager_ids)
	# Guaranteed starting cluster near the town center (tunable via [map]).
	for entry in WarlordSetup.starting_cluster_positions(pos, _warlord_rng, Callable(Dungeon, "is_on_water")):
		var e: Dictionary = entry
		var npos: Vector3 = e["pos"]
		rpc("spawn_rts_node", str(e["type"]), npos, _rts_manager.alloc_node_id())


@rpc("any_peer", "call_local")
func spawn_rts_base(faction_id: int, pos: Vector3, civ_id: String, building_id: int, villager_ids: Array) -> void:
	var civ := CivData.for_class(_class_from_civ(civ_id))
	# Town Hall.
	var th := RTSBuilding.new()
	th.setup(faction_id, "town_hall", civ)
	th.building_id = building_id
	th.name = "RTSBuilding_%d" % building_id
	th.position = pos
	$RTS.add_child(th)
	_wire_building(th, faction_id)
	# 3 villagers around it.
	var villagers: Array = []
	for i in 3:
		var v := RTSUnit.new()
		v.setup(faction_id, "villager", civ)
		var vid := int(villager_ids[i]) if i < villager_ids.size() else 0
		v.unit_id = vid
		v.name = "RTSUnit_%d" % vid
		var angle := TAU * float(i) / 3.0
		v.position = pos + Vector3(cos(angle) * 3.0, 0, sin(angle) * 3.0)
		$RTS.add_child(v)
		villagers.append(v)
	# Server: AI factions auto-gather immediately.
	if multiplayer.is_server() and _rts_manager != null:
		if int(_rts_manager.faction_peers.get(faction_id, -2)) == -1:  # AI faction
			for v in villagers:
				var node := _nearest_resource(v.position)
				if node != null:
					v.order_gather(node)


func _nearest_resource(pos: Vector3) -> Node3D:
	var best: Node3D = null
	var best_d := 9999.0
	for n in get_tree().get_nodes_in_group("rts_resources"):
		var d: float = pos.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best


## Server-side wiring so building production (training) actually works.
func _wire_building(b: RTSBuilding, faction_id: int) -> void:
	if not multiplayer.is_server():
		return
	var mgr := get_tree().get_first_node_in_group("rts_manager")
	b.rts_manager = mgr
	if _rts_manager != null:
		b.knights_unlocked = _rts_manager.get_age(faction_id) >= 1


@rpc("any_peer", "call_local")
func spawn_rts_dock(faction_id: int, pos: Vector3, civ_id: String, building_id: int) -> void:
	var civ := CivData.for_class(_class_from_civ(civ_id))
	var dock := RTSBuilding.new()
	dock.setup(faction_id, "dock", civ)
	dock.building_id = building_id
	dock.name = "RTSBuilding_%d" % building_id
	dock.position = pos
	$RTS.add_child(dock)
	_wire_building(dock, faction_id)


## Water material for the river UV scroll effect.
var _river_mat: StandardMaterial3D = null


@rpc("any_peer", "call_local")
func spawn_rts_river() -> void:
	# Visual-only water plane (no collision: units have no pathfinding,
	# so a solid river would trap land units). Group "rts_water" for queries.
	# PlaneMesh at y=0.08 — avoids z-fighting with the ground at y=0.
	var water := StaticBody3D.new()
	water.name = "River"
	water.add_to_group("rts_water")
	# Dark riverbed for depth, just above the ground. Length scales with the
	# map so it still spans the play area at 12 players (Jesse 2026-10-10).
	var bed := MeshInstance3D.new()
	var bedm := PlaneMesh.new()
	bedm.size = Vector2(8.0, 96.0 * _warlord_map_scale())
	bed.mesh = bedm
	var bedmat := StandardMaterial3D.new()
	bedmat.albedo_color = Color(0.08, 0.16, 0.22, 1.0)
	bed.material_override = bedmat
	bed.position = Vector3(0, 0.02, 0)
	water.add_child(bed)
	# Water surface.
	var mi := MeshInstance3D.new()
	var pm := PlaneMesh.new()
	pm.size = Vector2(8.0, 96.0 * _warlord_map_scale())
	mi.mesh = pm
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.15, 0.38, 0.65, 0.92)
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mi.material_override = mat
	mi.position = Vector3(0, 0.08, 0)
	water.add_child(mi)
	_river_mat = mat
	$RTS.add_child(water)
	# Decorative reeds along the banks.
	for i in 24:
		var z := randf_range(-44.0, 44.0)
		var side := 1.0 if i % 2 == 0 else -1.0
		var x := side * randf_range(4.5, 6.0)
		_spawn_reed(Vector3(x, 0, z))


## Scroll the river UVs for a subtle flow effect.
func _process_river(delta: float) -> void:
	if _river_mat != null:
		var off := _river_mat.uv1_offset
		off.y += delta * 0.05
		_river_mat.uv1_offset = off


func _spawn_reed(pos: Vector3) -> void:
	var reed := MeshInstance3D.new()
	var cm := CylinderMesh.new()
	cm.top_radius = 0.03
	cm.bottom_radius = 0.05
	cm.height = randf_range(0.6, 1.2)
	reed.mesh = cm
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.3, 0.55, 0.25)
	reed.material_override = mat
	reed.position = pos + Vector3(0, cm.height / 2.0, 0)
	$RTS.add_child(reed)


func _class_from_civ(civ_id: String) -> String:
	match civ_id:
		"iron_vanguard":
			return "warrior"
		"shadow_covenant":
			return "rogue"
		"arcane_dominion":
			return "mage"
	return "warrior"


## Pending node respawns: {type, due} — server-side only.
var _node_respawns: Array = []
## Simulation clock (seconds). Advanced by _process delta so it tracks
## Engine.time_scale — wall-clock Time.get_ticks_msec() does not.
var sim_time := 0.0


## Server: schedule a node respawn after depletion (faster in later cycles).
func schedule_node_respawn(res_type: String) -> void:
	if not multiplayer.is_server():
		return
	var cycle := loop_index_for(level_number)
	var base := RTSTuning.get_float("map", "respawn_base", 75.0)
	var per_cycle := RTSTuning.get_float("map", "respawn_cycle_reduction", 10.0)
	var min_d := RTSTuning.get_float("map", "respawn_min", 30.0)
	var delay := maxf(min_d, base - per_cycle * float(cycle))
	_node_respawns.append({"type": res_type, "due": sim_time + delay})


func _spawn_resource_nodes() -> void:
	var faction_count := maxi(2, _rts_manager.factions.size())
	var cycle := loop_index_for(level_number)
	for entry in WarlordSetup.scatter_positions(_warlord_map_scale(), faction_count, cycle, _warlord_rng, Callable(Dungeon, "is_on_water")):
		var e: Dictionary = entry
		var npos: Vector3 = e["pos"]
		rpc("spawn_rts_node", str(e["type"]), npos, _rts_manager.alloc_node_id())


## Random position on land (not river), within a radius band.
func _random_land_pos(min_r: float, max_r: float) -> Vector3:
	for attempt in 20:
		var angle := randf() * TAU
		var radius := min_r + randf() * (max_r - min_r)
		var pos := Vector3(cos(angle) * radius, 0, sin(angle) * radius)
		if not is_on_water(pos):
			return pos
	var angle2 := randf() * TAU
	return Vector3(cos(angle2) * 20.0, 0, sin(angle2) * 20.0)


func _process_node_respawns() -> void:
	if _node_respawns.is_empty():
		return
	var ready: Array = []
	for entry in _node_respawns:
		if float(entry["due"]) <= sim_time:
			ready.append(entry)
	for entry in ready:
		_node_respawns.erase(entry)
		rpc("spawn_rts_node", str(entry["type"]), _random_land_pos(10.0, 42.0), _rts_manager.alloc_node_id())


@rpc("any_peer", "call_local")
func spawn_rts_node(res_type: String, pos: Vector3, node_id: int) -> void:
	var amounts := RTSTuning.get_dict("map", "node_amounts",
		{"wood": 1000, "food": 800, "gold": 800, "stone": 800})
	var node := RTSResourceNode.new()
	node.setup(res_type, int(amounts.get(res_type, 500)))
	node.node_id = node_id
	node.name = "RTSNode_%d" % node_id
	node.position = pos
	node.add_to_group("rts_resources")
	$RTS.add_child(node)


func _on_warlord_winner(winner_faction: int) -> void:
	rpc("announce_text", "VICTORY!")
	rpc("complete_level_objective")


## Server-side: start construction of a building at a position.
## Charges the cost, spawns the building under construction, and orders
## an idle villager of the faction to build it.
@rpc("any_peer", "call_local")
func rpc_start_construction(faction_id: int, btype: String, pos: Vector3, builder_paths: Array = []) -> void:
	if not multiplayer.is_server():
		return
	if _rts_manager == null:
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var owner := int(_rts_manager.faction_peers.get(faction_id, -2))
		if owner != sender and owner != -1:
			return
	# Issue #297: unique buildings civ-gated (class-mapped civ in
	# the dungeon loop); discounted cost surface.
	if not _rts_manager.can_construct(faction_id, btype):
		return
	var cost: Dictionary = _rts_manager.building_cost_for(faction_id, btype)
	if cost.is_empty():
		return
	var age_req := 1 if btype in ["siege_workshop", "monastery"] else 0
	if _rts_manager.get_age(faction_id) < age_req:
		return
	# Server-side position validation (client ghost is advisory only).
	if not _is_valid_build_spot(pos):
		return
	if not _rts_manager.spend(faction_id, cost):
		return
	# Jesse 2026-10-11: no more server auto-find. Builders come from the
	# player's selection (or the AI warlord, which passes its own picks).
	# Empty list = refund, no building.
	var builders: Array[Node3D] = []
	for p in builder_paths:
		var u := get_node_or_null(p) as Node3D
		if u != null and is_instance_valid(u) \
				and int(u.get("faction")) == faction_id \
				and str(u.get("unit_type")) == "villager":
			builders.append(u)
	if builders.is_empty():
		for k in cost:  # refund
			_rts_manager.add_resource(faction_id, k, int(cost[k]))
		return
	var civ: CivData = _rts_manager.factions[faction_id]["civ"]
	var bid := _rts_manager.alloc_building_id()
	var b := _spawn_building_local(faction_id, btype, pos, civ.civ_id, bid)
	rpc("client_spawn_building", faction_id, btype, pos, civ.civ_id, bid)
	for builder in builders:
		builder.rpc("rpc_order_build", b.get_path())


@rpc("any_peer", "call_local")
func client_spawn_building(faction_id: int, btype: String, pos: Vector3, civ_id: String, building_id: int) -> void:
	if multiplayer.is_server():
		return
	_spawn_building_local(faction_id, btype, pos, civ_id, building_id)


## Issue #251 (D9): the late-join replay state for one
## building, sent by sync_rts_state right after its spawn
## rpc. Applies the building's actual HP / progress /
## under-construction flag — a completed building arrives
## completed, a mid-build one keeps its real progress.
@rpc("any_peer")
func client_sync_building_state(building_id: int, new_hp: float, new_progress: float, new_under: bool) -> void:
	# Same D7 server-origin rule as the building's sync_hp:
	# only the server (or the local path, sender 0) may set
	# a building's state; anything else is a forged write.
	# No is_server early-return here (unlike
	# client_spawn_building): the state applies idempotently
	# wherever it lands, and the suite drives the handler
	# directly on a host-side instance.
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		push_warning("[D7] refused forged building state for %d from peer %d" % [building_id, sender])
		return
	var b := get_node_or_null("RTS/RTSBuilding_%d" % building_id) as RTSBuilding
	if b == null:
		return
	b.apply_build_state(new_hp, new_progress, new_under)


func _spawn_building_local(faction_id: int, btype: String, pos: Vector3, civ_id: String, building_id: int) -> RTSBuilding:
	var civ := CivData.for_civ_id(civ_id)
	var b := RTSBuilding.new()
	b.setup(faction_id, btype, civ)
	b.building_id = building_id
	b.name = "RTSBuilding_%d" % building_id
	b.rts_manager = _rts_manager
	b.position = pos
	$RTS.add_child(b)
	b.start_construction()
	return b


## Checkout counter: walk through to auto-sell supermarket loot for cash.
func _spawn_checkout() -> void:
	var pos := _plaza_pos() + Vector3(12, 0, 0)
	# Issue: on cycle 2+ the map is larger but the plaza can be near the edge,
	# pushing the checkout (4m radius) off the map. Clamp to the playable area.
	var half := float(_layout.grid_size) * _layout.cell_size * 0.5 - 6.0
	pos.x = clampf(pos.x, -half, half)
	pos.z = clampf(pos.z, -half, half)
	pos.y = 0.0
	rpc("spawn_checkout", pos)


@rpc("any_peer", "call_local")
func spawn_checkout(pos: Vector3) -> void:
	var root := Area3D.new()
	root.name = "Checkout"
	root.position = pos
	var col := CollisionShape3D.new()
	var cyl := CylinderShape3D.new()
	cyl.radius = 4.0
	cyl.height = 4.0
	col.shape = cyl
	col.position.y = 2.0
	root.add_child(col)
	# Visual: green glowing register.
	var mesh := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = Vector3(1.2, 1.0, 0.8)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.2, 0.8, 0.3)
	mat.emission_enabled = true
	mat.emission = Color(0.2, 0.8, 0.3)
	mat.emission_energy_multiplier = 1.5
	box.material = mat
	mesh.mesh = box
	mesh.position.y = 0.5
	root.add_child(mesh)
	# Glowing sell-zone ring on the floor.
	var ring := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = 3.6
	torus.outer_radius = 4.0
	var ring_mat := StandardMaterial3D.new()
	ring_mat.albedo_color = Color(0.2, 1.0, 0.4)
	ring_mat.emission_enabled = true
	ring_mat.emission = Color(0.2, 1.0, 0.4)
	ring_mat.emission_energy_multiplier = 2.0
	torus.material = ring_mat
	ring.mesh = torus
	ring.position.y = 0.1
	root.add_child(ring)
	var label := Label3D.new()
	label.text = "CHECKOUT\n(walk through to sell)"
	label.position = Vector3(0, 2.6, 0)
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	root.add_child(label)
	$Pickups.add_child(root)
	root.body_entered.connect(_on_checkout_body.bind(root))


func _on_checkout_body(body: Node3D, checkout: Area3D) -> void:
	# Jesse 2026-10-10 fix: the server's physics can't see client bodies, so
	# clients never triggered the sell (same root cause as the heal pad).
	# Each peer detects its OWN player entering; the server sells directly,
	# clients RPC the server to perform the authoritative sell.
	if not body.is_in_group("players"):
		return
	if multiplayer.is_server():
		_request_checkout_sell(int(body.get_multiplayer_authority()))
	elif int(body.get_multiplayer_authority()) == multiplayer.get_unique_id():
		rpc_id(NetworkManager.server_peer_id, "rpc_request_checkout_sell")


## Client walked through the checkout on their own screen; the server
## performs the authoritative sell for them.
@rpc("any_peer")
func rpc_request_checkout_sell() -> void:
	if not multiplayer.is_server():
		return
	_request_checkout_sell(multiplayer.get_remote_sender_id())


## Authoritative sell entry (server only). The tally runs on the
## OWNER's instance: since issue #105, inventory is per-peer
## authoritative and never replicates, so the server's copy of a
## client's bag is a spawn-time snapshot. Tallying there always
## totalled 0 for groceries picked up in the level (client sells
## silently never happened), and for groceries carried INTO a level
## it would have paid out without ever removing them from the real
## bag — the same items sellable again after the next transition.
## The server therefore asks the owner to tally + remove and report
## the total back (rpc_report_checkout_total), then credits the sale
## from the reported total. The host tallies locally — its server
## copy IS the real bag.
func _request_checkout_sell(peer_id: int) -> void:
	var node := get_player_node(peer_id)
	if node == null:
		return
	if peer_id == multiplayer.get_unique_id():
		_credit_checkout_sale(node, int(node.call("tally_and_remove_groceries")))
	else:
		node.rpc_id(peer_id, "rpc_collect_groceries")


## Owner's report-back: the groceries are already removed from the
## owner's real bag; credit the sale from the reported total. The
## total is computed owner-side from real item data — accepted under
## the co-op trust model, like client-claimed ability damage.
@rpc("any_peer")
func rpc_report_checkout_total(total: int) -> void:
	if not multiplayer.is_server():
		return
	var node := get_player_node(multiplayer.get_remote_sender_id())
	if node != null:
		_credit_checkout_sale(node, total)


## Potion shop: 3D counter with 3 buyable potions. E at a pedestal to buy.
func _spawn_potion_shop() -> void:
	var base := _plaza_pos() + Vector3(-14, 0, 0)
	var potions := [
		{"id": "health_potion", "price": 50, "color": Color(0.9, 0.2, 0.2), "label": "Health Potion\n$50"},
		{"id": "swift_potion", "price": 75, "color": Color(0.2, 0.7, 1.0), "label": "Swift Potion\n$75"},
		{"id": "power_elixir", "price": 100, "color": Color(1.0, 0.6, 0.1), "label": "Power Elixir\n$100"},
	]
	for i in potions.size():
		var p: Dictionary = potions[i]
		var pos := base + Vector3(i * 5.0 - 5.0, 0, 0)
		rpc("spawn_shop_pedestal", pos, p["id"], p["price"], p["color"], p["label"])
	# Shop sign.
	rpc("spawn_shop_sign", base + Vector3(0, 0, -2.5))


@rpc("any_peer", "call_local")
func spawn_shop_sign(pos: Vector3) -> void:
	var label := Label3D.new()
	label.text = "POTION SHOP"
	label.font_size = 64
	label.position = pos + Vector3(0, 3.0, 0)
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	label.modulate = Color(1.0, 0.85, 0.3)
	$Pickups.add_child(label)


@rpc("any_peer", "call_local")
func spawn_shop_pedestal(pos: Vector3, item_id: String, price: int, color: Color, label_text: String) -> void:
	var root := Area3D.new()
	root.name = "Shop_%s" % item_id
	root.position = pos
	root.set_meta("item_id", item_id)
	root.set_meta("price", price)
	var col := CollisionShape3D.new()
	var cyl := CylinderShape3D.new()
	cyl.radius = 1.5
	cyl.height = 3.0
	col.shape = cyl
	col.position.y = 1.5
	root.add_child(col)
	# Pedestal.
	var ped := MeshInstance3D.new()
	var cyl_mesh := CylinderMesh.new()
	cyl_mesh.top_radius = 0.5
	cyl_mesh.bottom_radius = 0.6
	cyl_mesh.height = 1.0
	var ped_mat := StandardMaterial3D.new()
	ped_mat.albedo_color = Color(0.4, 0.42, 0.48)
	cyl_mesh.material = ped_mat
	ped.mesh = cyl_mesh
	ped.position.y = 0.5
	root.add_child(ped)
	# Floating potion bottle (spinning).
	var bottle := MeshInstance3D.new()
	var sph := SphereMesh.new()
	sph.radius = 0.3
	sph.height = 0.6
	var bmat := StandardMaterial3D.new()
	bmat.albedo_color = color
	bmat.emission_enabled = true
	bmat.emission = color
	bmat.emission_energy_multiplier = 2.0
	sph.material = bmat
	bottle.mesh = sph
	bottle.position.y = 1.6
	root.add_child(bottle)
	# Spin animation.
	var tw := bottle.create_tween().set_loops()
	tw.tween_property(bottle, "rotation:y", TAU, 3.0)
	var bob := bottle.create_tween().set_loops()
	bob.tween_property(bottle, "position:y", 1.8, 1.0)
	bob.tween_property(bottle, "position:y", 1.6, 1.0)
	# Price label.
	var label := Label3D.new()
	label.text = "%s\n(E to buy)" % label_text
	label.font_size = 32
	label.position = Vector3(0, 2.5, 0)
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	root.add_child(label)
	$Pickups.add_child(root)


## Buy a potion from the shop. Called via E interaction.
@rpc("any_peer", "call_local")
func buy_potion(item_id: String, price: int) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	var player := get_player_node(sender)
	if player == null:
		return
	var cash := int(player.get("supermarket_cash"))
	if cash < price:
		player.rpc_id(sender, "on_buy_failed", price)
		return
	player.set("supermarket_cash", cash - price)
	# Issue #142: the purchase stays pending until the grant reports
	# its outcome (receive_item's report leg). The success tell fires
	# in report_claim; a grant that lands nothing refunds in full —
	# money never vanishes silently.
	_buy_seq += 1
	_pending_buys[_buy_seq] = {"peer": sender, "item_id": item_id, "price": price,
		"since": Time.get_ticks_msec() / 1000.0}
	player.rpc_id(sender, "receive_item", item_id, -1, str(get_path()), 1, _buy_seq)


## Issue #142: the grant outcome for a supermarket purchase (called
## by the buyer's own receive_item via the report leg). Success moves
## the on_bought tell here; failure refunds in full.
@rpc("any_peer", "call_local")
func report_claim(taken: int, tag: int = 0) -> void:
	if not multiplayer.is_server():
		return
	var rec: Dictionary = _pending_buys.get(tag, {})
	if rec.is_empty():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	if int(rec.get("peer", -1)) != sender:
		return
	_pending_buys.erase(tag)
	if taken >= 1:
		var player := get_player_node(sender)
		if player != null:
			player.rpc_id(sender, "on_bought", str(rec.get("item_id", "")), int(rec.get("price", 0)))
	else:
		_refund_buy(sender, rec)


## Issue #142: refund a purchase whose grant landed nothing (or
## whose outcome never arrived — _process_pending_buys).
func _refund_buy(peer: int, rec: Dictionary) -> void:
	var player := get_player_node(peer)
	if player == null:
		return
	player.set("supermarket_cash", int(player.get("supermarket_cash")) + int(rec.get("price", 0)))
	if peer == multiplayer.get_unique_id() or multiplayer.get_peers().has(peer):
		player.rpc_id(peer, "on_buy_refunded", int(rec.get("price", 0)))


## Issue #142: purchases with no outcome after the timeout refund
## by default.
func _process_pending_buys() -> void:
	if not multiplayer.is_server() or _pending_buys.is_empty():
		return
	var now := Time.get_ticks_msec() / 1000.0
	for tag in _pending_buys.keys():
		var rec: Dictionary = _pending_buys[tag]
		if now - float(rec.get("since", now)) > 3.0:
			_pending_buys.erase(tag)
			_refund_buy(int(rec.get("peer", 0)), rec)


## Server-side: convert a player's supermarket loot into cash.
## Credit a checkout sale (server only): payout with the seller's
## Greed Charm multiplier, visit earnings, achievements, bounty
## progress, and the seller's sold feedback. The tally itself happens
## owner-side (see _request_checkout_sell) — this runs purely from
## the reported total. A zero total means the bag held no groceries:
## the seller gets the nothing-to-sell toast (a zero sell used to be
## silent, indistinguishable from the sell not happening at all).
func _credit_checkout_sale(player: Node, total: int) -> void:
	var sender := int(player.get_multiplayer_authority())
	if total <= 0:
		if sender == multiplayer.get_unique_id():
			player.call("on_checkout_empty")
		else:
			player.rpc_id(sender, "on_checkout_empty")
		return
	# Greed Charm (issue #6): +25% loot-sale cash while equipped.
	var payout := checkout_payout(total, float(player.get("cash_mult")))
	player.set("supermarket_cash", int(player.get("supermarket_cash")) + payout)
	market_earned_visit += payout
	rpc("sync_market_earnings", market_earned_visit)
	SaveManager.add_cash_earned(payout)
	SaveManager.check_achievements()
	if market_earned_visit >= SpecialData.GREED_CHARM_GOAL:
		SpecialData.earn_for(player, "greed_charm")
	# Bounty Board (issue #7): cash bounties progress on the sale total.
	notify_bounty_checkout(sender, payout)
	player.rpc_id(sender, "on_sold", payout)
	_check_gate_unlock()


## Relic Vault (issue #6): pure checkout math, static for testability. The
## payout applies the seller's Greed Charm multiplier; the visit total the
## $500 earn condition and gate check run against is the paid-out amount.
static func checkout_payout(total: int, cash_mult: float) -> int:
	return int(round(float(total) * cash_mult))


## Supermarket: broadcast per-visit earnings so clients' HUDs show the
## same gate progress as the server (Jesse 2026-10-10).
@rpc("any_peer", "call_local")
func sync_market_earnings(earned: int) -> void:
	market_earned_visit = earned


func _check_gate_unlock() -> void:
	if not is_supermarket or level_cleared:
		return
	# Gate integrity: unlock on per-visit EARNINGS, not held cash. Cash is
	# persistent (Phase 4), so a team-cash check would trivialize future gates
	# and spending could re-lock this one. Earnings only grow.
	# (Issue #2 Phase 5: the old sealed-portal gate is gone — reaching the
	# earnings goal clears the level outright, securing the run's gains.)
	if gate_unlocked(market_earned_visit, market_cash_goal):
		rpc("announce_text", "GATE UNLOCKED!")
		rpc("complete_level_objective")


## Static for testability: the gate opens on per-visit earnings.
static func gate_unlocked(earned: int, goal: int) -> bool:
	return earned >= goal


func _random_floor_pos() -> Vector3:
	for attempt in 20:
		var cx := _server_rng.randi() % _layout.grid_size
		var cz := _server_rng.randi() % _layout.grid_size
		if _layout.is_floor(cx, cz):
			var pos := _layout.cell_to_world(cx, cz)
			pos.y = ground_height_at(pos) + 0.5
			return pos
	return Vector3.INF


## Boss HP bar: every peer reads its local boss copy (hp syncs via snapshots).
func _update_boss_bar() -> void:
	if _boss != null and is_instance_valid(_boss) and bool(_boss.get("alive")):
		var bd := _boss.get("data") as MobData
		var max_hp: float = bd.health * float(_boss.get("hp_scale"))
		_local_hud.set_boss(bd.boss_title, clampf(float(_boss.get("hp")) / max_hp, 0.0, 1.0))
	else:
		_local_hud.hide_boss()


## Random ambient one-shots per theme. Runs on every peer; positions are
## cosmetic so they don't need to agree across the network.
func _process_ambient(delta: float) -> void:
	_ambient_timer -= delta
	if _ambient_timer > 0.0:
		return
	_ambient_timer = randf_range(5.0, 11.0)
	var spot := Vector3(randf_range(-16.0, 16.0), 1.5, randf_range(-16.0, 16.0))
	match theme.theme_id:
		"village":
			if randf() < 0.65:
				AudioManager.sfx("bird", spot, randf_range(0.85, 1.15), 0.7)
			else:
				AudioManager.sfx("wind_gust")
		"dungeon":
			var r := randf()
			if r < 0.45:
				AudioManager.sfx("drip", spot, randf_range(0.8, 1.25), 0.8)
			elif r < 0.75:
				AudioManager.sfx("wind_gust", null, 1.0, 0.7)
			else:
				AudioManager.sfx("torch_crackle", spot, randf_range(0.9, 1.1), 0.6)
		_:
			# depths and beyond
			if randf() < 0.5:
				AudioManager.sfx("rumble", null, randf_range(0.85, 1.1), 0.8)
			else:
				AudioManager.sfx("drip", spot, randf_range(0.6, 0.9), 0.7)


# --- Waves (host only) ---

func _process_waves(delta: float) -> void:
	match wave_state:
		WaveState.INTERMISSION:
			# No auto-countdown: the host starts the next wave manually.
			pass
		WaveState.ACTIVE:
			_spawn_tick -= delta
			if _spawn_tick <= 0.0 and mobs_to_spawn > 0 and $Mobs.get_child_count() < MAX_CONCURRENT:
				_spawn_tick = 1.1
				mobs_to_spawn -= 1
				_mob_id += 1
				# Pop the next mob from the AI Director's composition.
				var pick: Dictionary = {"type": "slime", "tier": 0}
				if not _wave_composition.is_empty():
					pick = _wave_composition.pop_front()
				var data := _mob_data(str(pick["type"]))
				if data == null:
					data = _pick_mob_type()
				var hp_scale := _hp_scale()
				var dmg_scale := _danger_mult() * NetworkManager.host_difficulty
				var tier := int(pick.get("tier", 1 if bool(pick.get("elite", false)) else 0))
				var elite := tier >= 1 and not data.is_boss
				var champion := tier >= 2 and not data.is_boss
				rpc("spawn_mob", _mob_id, data.id, _random_mob_pos(), hp_scale, dmg_scale, elite, _danger_mult(), champion, _roll_variant(data, elite, champion))
			# Issue #27: count ALIVE mobs, not raw $Mobs children — a lingering
			# non-mob child (or dead mob awaiting free) must not stall the wave.
			if mobs_to_spawn <= 0:
				var alive_now := _mobs_alive()
				if alive_now == 0:
					_wave_stall_t = 0.0
					_wave_last_alive = -1
					_wave_cleared()
				else:
					# Issue #31: only force-clear on a TRUE stall (count unchanged
					# for the full timeout). Any decrease = progress, reset timer.
					# Issue #125: a kill gap is not a stall — mobs that are
					# engaged with a player or still covering ground are
					# progress too, and reset the timer the same way.
					var progressed := _wave_progress_made(delta)
					if alive_now < _wave_last_alive or _wave_last_alive < 0 or progressed:
						_wave_stall_t = 0.0
					_wave_last_alive = alive_now
					_wave_stall_t += delta
					if _wave_stall_t >= WAVE_STALL_TIMEOUT:
						push_warning("[Dungeon] Wave %d watchdog: %d mobs stuck for %.1fs, force-clearing" % [wave, alive_now, _wave_stall_t])
						_wave_stall_t = 0.0
						_wave_last_alive = -1
						_wave_cleared()
			else:
				_wave_stall_t = 0.0
				_wave_last_alive = -1
	_wave_broadcast -= delta
	if _wave_broadcast <= 0.0:
		_wave_broadcast = 0.25
		_push_wave_info()
		rpc_unreliable_wave()


func _start_wave() -> void:
	wave += 1
	wave_state = WaveState.ACTIVE
	_spawn_tick = 0.5
	_wave_stall_t = 0.0  # Issue #27: reset the stall watchdog.
	_wave_last_alive = -1  # Issue #31: reset the stall-progress tracker.
	_stall_sample_t = 0.0  # Issue #125: reset the progress sampler.
	_stall_history.clear()
	if wave >= TOTAL_WAVES and theme.boss_id != "":
		# Boss wave: the theme boss plus a small honor guard.
		mobs_to_spawn = 4
		_wave_composition = []
		_spawn_boss()
	else:
		# AI Director decides the wave composition.
		# Wave credits scale with player count (Jesse 2026-10-10, issue #101).
		_director.player_count = maxi(1, multiplayer.get_peers().size() + 1)
		_director.start_wave(wave)
		_wave_composition = _director.get_wave_composition()
		mobs_to_spawn = _wave_composition.size()
		rpc("announce_text", "WAVE %d" % [wave], "horn")


## Host-only: manually trigger the next wave during intermission.
@rpc("any_peer", "call_local")
func request_next_wave() -> void:
	if not multiplayer.is_server():
		return
	if is_vault:
		return  # Issue #185: the vault has no waves, ever.
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		return
	# Endless themes (Jesse 2026-10-15): the host may also start the
	# next wave from the CLEARED state — continuing past the final wave
	# while the key hunt (keys already scattered) runs its course.
	if wave_state == WaveState.INTERMISSION or (wave_state == WaveState.CLEARED and _endless_waves()):
		_start_wave()
	_push_wave_info()
	rpc_unreliable_wave()


func _spawn_boss() -> void:
	_mob_id += 1
	# Farthest spawn from the center so the boss makes an entrance.
	# Issue #313 P2 amendment: on a designed floor the boss is
	# the theme's (Director-chosen, as on generated floors) but
	# its entrance is constrained to the authored boss area.
	var pos := _random_mob_pos()
	var pool: Array[Vector3] = _layout.mob_spawns
	if not _layout.boss_spawns.is_empty():
		pool = _layout.boss_spawns
	var best_d := 0.0
	for s in pool:
		var d: float = (Vector3(s.x, 0, s.z) - Vector3.ZERO).length()
		if d > best_d:
			best_d = d
			pos = Vector3(s.x, ground_height_at(s) + 0.5, s.z)
	var scales: Array = boss_spawn_scales(is_apex, _danger_mult(), NetworkManager.host_difficulty)
	rpc("spawn_mob", _mob_id, theme.boss_id, pos, scales[0], scales[1], false, _danger_mult())


## Apex arena (issue #5 Phase 1): the level objective is killing the apex
## boss — no keys. Server fires complete_level_objective once on boss death.
func _check_apex_boss_kill() -> void:
	if not is_apex or not multiplayer.is_server() or level_cleared:
		return
	if _boss == null:
		return
	if not is_instance_valid(_boss) or not bool(_boss.get("alive")):
		# Relic Vault (issue #6): the party earns the apex trophy special.
		var trophy := SpecialData.apex_special_for_boss(theme.boss_id)
		if trophy != "":
			for p in get_tree().get_nodes_in_group("players"):
				SpecialData.earn_for(p, trophy)
		# Apex trophies (issue #5 Phase 3): each peer records the kill in
		# their own profile (Collection tab) + toast.
		if theme.boss_id != "":
			rpc("record_apex_kill", theme.boss_id)
		rpc("complete_level_objective")


## Issue #291: fastest boss kill — the server death poll
## beside the apex check, covering every theme boss. On
## the timed boss's death the elapsed seconds broadcast;
## every peer posts under its own account (the
## announce_building_cleared shape).
func _check_boss_kill_time() -> void:
	if not multiplayer.is_server() or boss_spawn_msec == 0:
		return
	if _boss != null and is_instance_valid(_boss) \
			and bool(_boss.get("alive")):
		return
	var secs := boss_elapsed_seconds(Time.get_ticks_msec())
	var apex := boss_is_apex
	boss_timer_clear()
	if secs < 0:
		return
	rpc("announce_boss_killed", secs, apex,
		maxi(1, multiplayer.get_peers().size() + 1),
		danger_index())


## Issue #291: a boss died; every peer posts the
## server-authored kill time under its own account, the
## ported flag stamped from its own build.
@rpc("any_peer", "call_local")
func announce_boss_killed(seconds: int, apex: bool,
		party: int, danger: int) -> void:
	if multiplayer.get_remote_sender_id() not in [0, 1]:
		return
	var post := Leaderboard.boss_kill_post(seconds, apex,
		party, danger, Leaderboard.local_build_ported)
	Leaderboard.upload_score(post[0], post[1], post[2])


## Each peer records the apex kill in their own profile + toast (server RPC).
@rpc("any_peer", "call_local")
func record_apex_kill(apex_mob_id: String) -> void:
	if SaveManager.record_apex_trophy(apex_mob_id):
		var trophy_name := SpecialData.trophy_name_for_apex(apex_mob_id)
		var hud = get("_local_hud")
		if hud != null:
			hud.toast("TROPHY: %s slain!" % trophy_name)
		AudioManager.sfx("unlock")


## Jesse 2026-10-15: only themes that opt in (Misty Docks) continue
## past the final wave; every other theme's wave flow is unchanged.
func _endless_waves() -> bool:
	return theme != null and theme.endless_waves


func _wave_cleared() -> void:
	# Issue #102 Phase 3: crops grow per wave cleared (host only). Plots
	# exist on every peer; the server advances them, states sync via RPC.
	# The dungeon is always in the tree in-game; the guard keeps tree-less
	# unit-test doubles working.
	if is_inside_tree():
		for n in get_tree().get_nodes_in_group("farm_plots"):
			if n.has_method("on_wave_cleared"):
				n.call("on_wave_cleared")
	# Issue #102 Phase 4: wave-counted buffs (buff_waves) tick down on every
	# peer's own player. SteamMultiplayerPeer can't rpc_id its own peer id:
	# direct call for the host's own player, rpc_id for remote owners.
	if is_inside_tree():
		for pnode in get_tree().get_nodes_in_group("players"):
			if pnode.has_method("on_wave_cleared"):
				var auth := int(pnode.get_multiplayer_authority())
				if auth == multiplayer.get_unique_id():
					pnode.on_wave_cleared()
				else:
					pnode.rpc_id(auth, "on_wave_cleared")
	# The clear sequence fires exactly once, at the first final-wave
	# clear (Jesse 2026-10-15). On an endless theme the host can then
	# start waves past the final one; those clears fall through to the
	# INTERMISSION branch below like any other wave — no re-shower, no
	# key re-scatter, no _keys_found reset. (Non-endless themes can
	# never reach this branch twice: CLEARED locks their wave flow.)
	if wave >= TOTAL_WAVES and not _clear_sequence_done:
		_clear_sequence_done = true
		wave_state = WaveState.CLEARED
		_shower_loot()
		if is_apex:
			# Apex arena (issue #5): no key hunt — the boss-death hook already
			# cleared the level when the apex boss fell.
			rpc("announce_text", "%s CLEARED!" % [theme.display_name.to_upper()], "clear")
			return
		# Keys spawn: the party must find every key to clear the level.
		# Issue #313 P2 amendment: a designed floor's keys are
		# authored — they spawn here, on the final wave's clear,
		# at their authored cells (never scattered), so the
		# waves-then-keys contract matches generated floors.
		if not _designed_data.is_empty():
			_spawn_designed_keys()
		else:
			_keys_needed = theme.puzzle_key_count
			_keys_found = 0
			for spot in _key_spots():
				spawn_key_allocated(spot)
		rpc("announce_text", "%s CLEARED! Find %d keys to clear the level!" % [theme.display_name.to_upper(), _keys_needed], "clear")
		rpc("update_key_count", 0, _keys_needed)
	else:
		wave_state = WaveState.INTERMISSION
		wave_timer = INTERMISSION_TIME
		rpc("announce_text", "Wave cleared!", "clear")
	_push_wave_info()
	rpc_unreliable_wave()


## Key hiding spots: maze dead-ends for labyrinth themes, far-flung floor
## cells otherwise. Server-side only.
func _key_spots() -> Array[Vector3]:
	var spots: Array[Vector3] = []
	if not _layout.maze_dead_ends.is_empty():
		var pool := _layout.maze_dead_ends.duplicate()
		pool.shuffle()
		for i in mini(_keys_needed, pool.size()):
			var p: Vector3 = pool[i]
			spots.append(Vector3(p.x, ground_height_at(p) + 1.0, p.z))
	else:
		var rng := RandomNumberGenerator.new()
		rng.randomize()
		for p in ProcGen.key_spots(_layout, _keys_needed, rng):
			spots.append(Vector3(p.x, ground_height_at(p) + 1.0, p.z))
	return spots


func _shower_loot() -> void:
	var ids: Array = []
	for id in ItemDB.items.keys():
		var item = ItemDB.items[id]
		# Issue #113 Phase 3: starting gear never drops as loot.
		if bool(item.get("supermarket_loot")) or bool(item.get("starting_gear")):
			continue
		# Issue #205 (F2): a replayed floor's shower pays
		# consumables only — no gear.
		if is_floor_replay() and not bool(item.get("consumable")):
			continue
		ids.append(id)
	if ids.is_empty():
		return
	for i in mini(4, ids.size()):
		var item_id: String = ids[randi() % ids.size()]
		var pos := Vector3(randf_range(-6.0, 6.0), 0.8, randf_range(-6.0, 6.0))
		pos.y = ground_height_at(pos) + 0.8
		spawn_pickup_allocated(item_id, pos)


## Exit-plaza landmark: away from the center so checkout/shop/lockbox
## don't crowd the loot shower.
func _plaza_pos() -> Vector3:
	if _layout.mob_spawns.is_empty():
		return Vector3(0, 0, -8.0)
	var pos: Vector3 = _layout.mob_spawns[randi() % _layout.mob_spawns.size()]
	pos.y = 0.0
	return pos


func _mobs_alive() -> int:
	var count := 0
	for m in $Mobs.get_children():
		var mob := m as Mob
		# Issue #286 P3: a converted mob is not hostile while
		# alive, so it does not count toward room-clear; on
		# revert it counts again.
		if mob != null and mob.alive and mob.team == Mob.TEAM_HOSTILE:
			count += 1
	return count


## Issue #125: has the wave made progress since the last sample?
## Sampled twice a second; a sample finds progress when ANY alive mob
## is inside its engagement band of a player (melee: attack range +
## margin; ranged: the fire band around its preferred range; boss: a
## flat generous band, since boss specials reach well past melee) or
## has displaced > 2m across its ~4s position history (still walking
## in). A newly tracked mob counts as progressing until its history
## fills. A truly wedged mob — pressed on an obstacle, out of band,
## oscillating in place — shows neither, so the watchdog still catches
## it on the usual timeout.
func _wave_progress_made(delta: float) -> bool:
	if not is_inside_tree():
		return false
	_stall_sample_t -= delta
	if _stall_sample_t > 0.0:
		return false
	_stall_sample_t = 0.5
	var players := get_tree().get_nodes_in_group("players")
	var progressed := false
	var fresh := {}
	for m in $Mobs.get_children():
		var mob := m as Mob
		if mob == null or not mob.alive:
			continue
		var pos := mob.global_position
		var band := mob.data.attack_range + 1.5
		if mob.data.is_boss:
			band = 16.0
		elif mob.data.ranged:
			band = mob.data.preferred_range * 1.6 + 1.0
		for p in players:
			if pos.distance_to((p as Node3D).global_position) <= band:
				progressed = true
		var hist: Array = _stall_history.get(mob.get_instance_id(), [])
		hist.append(pos)
		while hist.size() > 8:
			hist.pop_front()
		fresh[mob.get_instance_id()] = hist
		if hist.size() < 8 or pos.distance_to(hist[0]) > 2.0:
			progressed = true
	_stall_history = fresh
	return progressed


func _push_wave_info() -> void:
	wave_info["wave"] = wave
	# Endless themes report total 0 ("no final wave"): the HUD renders
	# the bare "Wave N" form and offers the host a next-wave button in
	# the CLEARED state; peers derive both from this same snapshot.
	wave_info["total"] = 0 if _endless_waves() else TOTAL_WAVES
	wave_info["level"] = level_number
	wave_info["theme_name"] = theme.display_name
	wave_info["theme_id"] = theme.theme_id
	wave_info["state"] = int(wave_state)
	wave_info["time_left"] = maxf(wave_timer, 0.0)
	wave_info["mobs_left"] = _mobs_alive() + mobs_to_spawn
	wave_info["keys_found"] = _keys_found
	wave_info["keys_needed"] = _keys_needed


func rpc_unreliable_wave() -> void:
	rpc("wave_snapshot", wave_info["wave"], wave_info["total"], wave_info["level"],
		wave_info["state"], wave_info["time_left"], wave_info["mobs_left"],
		wave_info["keys_found"], wave_info["keys_needed"])


@rpc("any_peer", "call_local", "unreliable")
func wave_snapshot(w: int, total: int, level: int, state: int, time_left: float, mobs_left: int, keys_found: int, keys_needed: int) -> void:
	wave_info["wave"] = w
	wave_info["total"] = total
	wave_info["level"] = level
	wave_info["state"] = state
	wave_info["time_left"] = time_left
	wave_info["mobs_left"] = mobs_left
	wave_info["keys_found"] = keys_found
	wave_info["keys_needed"] = keys_needed


@rpc("any_peer", "call_local")
func announce(text: String) -> void:
	if _local_hud != null:
		_local_hud.announce(text)
	# Every peer hears wave stingers locally.
	if text.begins_with("WAVE"):
		AudioManager.sfx("wave_horn")
	elif text.contains("CLEARED") or text == "Wave cleared!":
		AudioManager.sfx("wave_clear")


## Announce a pre-formatted English banner to all peers (localization
## reverted 2026-10-06: callers format the text before sending).
@rpc("any_peer", "call_local")
func announce_text(text: String, sfx: String = "") -> void:
	if sfx == "horn":
		AudioManager.sfx("wave_horn")
	elif sfx == "clear":
		AudioManager.sfx("wave_clear")
	announce(text)


## Combo Finisher banner (issue #8): gold banner + one shared thunderclap
## SFX. The server triggers this via RPC; every peer (call_local) shows the
## banner and hears the stinger locally, keeping the SFX budget sane.
## is_new: first-ever trigger — also show a codex discovery toast.
@rpc("any_peer", "call_local")
func announce_combo(finisher_id: String, is_new: bool = false) -> void:
	var fin: Dictionary = Combo.finisher_by_id(finisher_id)
	if fin.is_empty():
		return
	if _local_hud != null:
		_local_hud.announce("%s!" % [str(fin["name"]).to_upper()], Color(1.0, 0.85, 0.3))
		if is_new:
			_local_hud.show_toast("Codex updated: %s discovered!" % [str(fin["name"])])
	# Per-finisher fanfare: the 5 distinct SFX supersede the old shared
	# thunderclap (which stays registered as-is). First discovery also
	# plays the codex_discover sting.
	AudioManager.sfx("finisher_" + finisher_id)
	if is_new:
		AudioManager.sfx("codex_discover")


func _pick_mob_type() -> MobData:
	if mob_types.is_empty():
		return null
	var type_id := ProcGen.pick_mob_id(_server_rng, _mob_mix_sorted)
	return _mob_data(type_id)


## Issue #292 P8 (Amendment 1 §A2.1): server-roll a variant
## record at the same decision point that computes
## hp_scale/dmg_scale. The seed is server-allocated; clients
## never roll — the record rides spawn_mob as data and applies
## in Mob.setup() on every peer. Bosses roll neutral.
func _roll_variant(data: MobData, elite: bool, champion: bool) -> Dictionary:
	if data == null:
		return {}
	var tier := MobVariant.TIER_REGULAR
	if data.is_boss:
		tier = MobVariant.TIER_BOSS
	elif champion:
		tier = MobVariant.TIER_CHAMPION
	elif elite:
		tier = MobVariant.TIER_ELITE
	return MobVariant.roll(_server_rng.randi(), data.id, tier, _variant_ctx())


## Issue #292 P8 + #293 follow-up (§A2.4): the roll
## context — the theme family from the ONE variant read
## (LevelTheme.variant_family: the P5 building identity on
## Act 2 floors, the authored flavor on Act 1 floors,
## "" = unthemed), the top-floor gate for named
## mini-bosses, and level depth. The top read is true
## building-top identity now that P5 landed: the final
## wave of an Act 1 floor, or the building's actual top
## floor (floor_index == building_floors - 1).
func _variant_ctx() -> Dictionary:
	var family := ""
	if theme != null:
		family = theme.variant_family()
	var top_floor := wave >= TOTAL_WAVES
	if floor_active() and building_floors > 0 \
			and floor_index >= building_floors - 1:
		top_floor = true
	return {"theme": family, "top_floor": top_floor, "level": level_number}


@rpc("any_peer", "call_local")
func spawn_mob(mob_id: int, type_id: String, pos: Vector3, hp_scale: float = 1.0, dmg_scale: float = 1.0, elite: bool = false, reward_scale: float = 1.0, champion: bool = false, variant: Dictionary = {}) -> void:
	var data := _mob_data(type_id)
	if data == null:
		return
	var m := MobScene.instantiate() as Mob
	m.name = "Mob_%d" % mob_id
	m.setup(mob_id, data, hp_scale, dmg_scale, elite, reward_scale, champion, variant)
	m.position = pos
	$Mobs.add_child(m)
	if data.is_boss:
		_boss = m
		# Issue #291: the server stamps the boss clock at
		# spawn (every theme boss, final wave or apex).
		if multiplayer.is_server():
			boss_timer_begin(Time.get_ticks_msec(), is_apex)
		rpc("announce_text", "WARNING: %s" % [data.boss_title])
		if _local_hud != null:
			_local_hud.show_boss_card(data.boss_title)
		AudioManager.sfx("apex_roar" if is_apex else "boss_roar", pos)
	elif elite and _local_hud != null:
		_local_hud.toast("Elite %s appeared!" % data.display_name)


## Fires an enemy arrow on all peers. Each peer simulates its own copy;
## only the server applies damage (see EnemyArrow).
@rpc("any_peer", "call_local")
func spawn_arrow(origin: Vector3, dir: Vector3, damage: float, speed: float, shooter_name: String = "Goblin Archer", shooter_team: int = 0, shooter_attacker: int = 0, shooter_mob_id: int = 0) -> void:
	var arrow := EnemyArrow.new()
	arrow.setup(dir.normalized() * speed, damage, shooter_team, shooter_attacker, shooter_mob_id)
	arrow.attacker_name = shooter_name
	add_child(arrow)
	arrow.global_position = origin


## Places a warrior totem on all peers.
@rpc("any_peer", "call_local")
func place_totem(totem_id: String, pos: Vector3, owner: int, rank: int = 1) -> void:
	var totem := Totem.new()
	totem.setup(totem_id, owner, rank)
	add_child(totem)
	totem.global_position = Vector3(pos.x, ground_height_at(pos) + 0.05, pos.z)


## Places an architect structure on all peers. Caps are enforced
## deterministically on every peer (same reliable RPC order => same outcome).
@rpc("any_peer", "call_local")
func place_structure(structure_id: String, pos: Vector3, owner: int, rank: int, uid: String) -> void:
	var mine: Array = []
	for n in get_tree().get_nodes_in_group("structures"):
		var s := n as Structure
		if s != null and s.owner_peer == owner and not s.is_queued_for_deletion():
			mine.append(s)
	# Per-type caps: 3 traps; keystones replace (a 2nd keystone despawns the first).
	var same := 0
	for s in mine:
		if (s as Structure).structure_id == structure_id:
			same += 1
	if structure_id == "spike_trap" and same >= 3:
		return
	if structure_id == "keystone":
		for s in mine.duplicate():
			if (s as Structure).structure_id == "keystone":
				(s as Structure).queue_free()
				mine.erase(s)
	# Global cap: evict the oldest non-keystone structure.
	if mine.size() >= Structure.STRUCTURE_CAP:
		var evicted := false
		for s in mine:
			var st := s as Structure
			if st.structure_id != "keystone":
				st.queue_free()
				evicted = true
				break
		if not evicted:
			return
	# Keystone buff: +50% max HP when placed within 6m of a keystone.
	var hp_mult := 1.0
	if Structure.keystone_near(get_tree(), Vector3(pos.x, 0.0, pos.z), owner):
		hp_mult = 1.5
	# Issue #210 (slice B4): hp_pct and life_add join at
	# the placement, read from the owner's aggregates on
	# this peer's copy (the design's sync keeps them
	# current); life_add reaches setup, which applies
	# it only where life > 0.
	var owner_p := get_player_node(owner) as Player
	var life_add := 0.0
	if owner_p != null:
		hp_mult *= 1.0 + owner_p.tree_structure_mod(
			structure_id, "hp_pct", 0.0)
		life_add = owner_p.tree_structure_mod(structure_id,
			"life_add", 0.0)
	var st := Structure.new()
	st.setup(structure_id, owner, rank, hp_mult, uid,
		life_add)
	add_child(st)
	st.global_position = Vector3(pos.x, ground_height_at(pos) + 0.05, pos.z)
	# Issue #210 (Overbuilt): placing a structure repairs
	# the owner's OTHER structures (server-side; the new
	# values ride structure_repaired like the wrench's).
	if multiplayer.is_server() and owner_p != null:
		var ob: float = owner_p.tree_structure_behavior(
			"overbuilt")
		if ob > 0.0:
			for n in get_tree().get_nodes_in_group(
					"structures"):
				var ss := n as Structure
				if ss == null or ss == st or ss.owner_peer \
						!= owner or ss.is_queued_for_deletion():
					continue
				var nh: float = minf(ss.max_hp,
					ss.hp + ss.max_hp * ob / 100.0)
				if nh > ss.hp:
					ss.hp = nh
					rpc("structure_repaired", ss.uid, nh)


## Server: a structure was destroyed. Every peer plays rubble FX and frees
## its local copy (structures are created per-peer via call_local).
@rpc("any_peer", "call_local")
func break_structure(uid: String) -> void:
	for n in get_tree().get_nodes_in_group("structures"):
		var s := n as Structure
		if s != null and s.uid == uid and not s.is_queued_for_deletion():
			Effects.burst(s.get_parent(), s.global_position + Vector3(0, 0.8, 0), Color(0.5, 0.48, 0.45), 12, 4.0)
			AudioManager.sfx("totem_expire", s.global_position)
			s.queue_free()
			return


## Issue #113 Phase 3: the server repaired a structure. Client copies
## carry no HP of their own (damage is server-only), so the new value is
## pushed here for the repair prompt; every peer plays the weld FX.
@rpc("any_peer", "call_local")
func structure_repaired(uid: String, new_hp: float) -> void:
	for n in get_tree().get_nodes_in_group("structures"):
		var s := n as Structure
		if s != null and s.uid == uid and not s.is_queued_for_deletion():
			s.hp = new_hp
			Effects.burst(s.get_parent(), s.global_position + Vector3(0, 0.9, 0), Color(0.55, 0.95, 0.6), 6, 2.5)
			AudioManager.sfx("repair_complete" if new_hp >= s.max_hp else "wrench_turn",
				s.global_position)
			return


## Architect Demolish: detonate all of one player's structures. Damage is
## server-side; every peer plays the explosion and frees its copies.
@rpc("any_peer", "call_local")
func demolish_structures(owner: int) -> void:
	var mine: Array = []
	for n in get_tree().get_nodes_in_group("structures"):
		var s := n as Structure
		if s != null and s.owner_peer == owner and not s.is_queued_for_deletion():
			mine.append(s)
	# Issue #210 (slice B4): demolish's dmg_pct, radius_add,
	# Wrecking Ball (per standing structure) and the
	# Aegis Shell read join at the detonation.
	var demo_p := get_player_node(owner) as Player
	var demo_radius: float = Structure.DEMOLISH_RADIUS
	var demo_mult := 1.0
	if demo_p != null:
		demo_radius += demo_p.tree_structure_mod("demolish",
			"radius_add", 0.0)
		demo_mult = demo_p.tree_structure_mod("demolish",
			"dmg_mult", 1.0)
		if demo_p.tree_structure_variant("demolish") \
				== "wrecking_ball":
			demo_mult *= 1.0 + 0.10 * float(mine.size())
		if demo_p.tree_aegis_active():
			demo_mult *= 1.25
	for s in mine:
		var st := s as Structure
		if multiplayer.is_server():
			var dmg := st.max_hp * 0.5 * demo_mult
			for m in get_tree().get_nodes_in_group("mobs"):
				var mob := m as Mob
				if mob == null or not mob.alive:
					continue
				if mob.global_position.distance_to(st.global_position) < demo_radius:
					if multiplayer.is_server():
						mob.take_damage(dmg, owner, st.global_position)
					else:
						mob.rpc_id(NetworkManager.server_peer_id, "take_damage", dmg, owner, st.global_position)
			# Issue #283: the demolition blast hits hostile
			# RTS targets in the same radius.
			var demo_caster = get_player_node(owner)
			var demo_cf := int(demo_caster.get("rts_faction")) if demo_caster != null else -1
			for n in get_tree().get_nodes_in_group("rts_units"):
				if bool(n.get("alive")) and int(n.get("faction")) != demo_cf \
						and n.global_position.distance_to(st.global_position) < demo_radius:
					n.rpc_take_damage(dmg, owner)
			for n in get_tree().get_nodes_in_group("rts_buildings"):
				if not bool(n.get("destroyed")) and int(n.get("faction")) != demo_cf \
						and n.global_position.distance_to(st.global_position) < demo_radius:
					n.rpc_take_damage(dmg, owner)
		st.demolish()


## Spawns a rogue shadow decoy (Double Take trait) on all peers.
@rpc("any_peer", "call_local")
func spawn_decoy(pos: Vector3, owner: int) -> void:
	var decoy: Node3D = DecoyScript.new()
	decoy.setup(owner)
	add_child(decoy)
	decoy.global_position = Vector3(pos.x, ground_height_at(pos) + 0.05, pos.z)


## Server-side helper for boss summons. force_elite guarantees elite adds
## (apex Warden/Horror mechanics); random 10% roll otherwise.
func server_spawn_mob(type_id: String, pos: Vector3, force_elite: bool = false) -> void:
	if not multiplayer.is_server():
		return
	_mob_id += 1
	var data := _mob_data(type_id)
	var elite := data != null and not data.is_boss and (force_elite or randf() < 0.10)
	rpc("spawn_mob", _mob_id, type_id, pos, _danger_mult() * NetworkManager.host_difficulty, _danger_mult() * NetworkManager.host_difficulty, elite, _danger_mult(), false, _roll_variant(data, elite, false))


## Random floor position in the arena (apex Horror phaseshift teleports).
func random_arena_pos() -> Vector3:
	return _random_floor_pos()


func _mob_data(type_id: String) -> MobData:
	for d in mob_types:
		if d.id == type_id:
			return d
	# Fallback: load directly (e.g. a boss summoning a type outside the mix).
	if ResourceLoader.exists("res://data/mobs/%s.tres" % type_id):
		return load("res://data/mobs/%s.tres" % type_id) as MobData
	return null


func _random_mob_pos() -> Vector3:
	if _layout.mob_spawns.is_empty():
		return Vector3(0, 1.0, -10.0)
	for attempt in 12:
		var pos: Vector3 = _layout.mob_spawns[randi() % _layout.mob_spawns.size()]
		pos.y = ground_height_at(pos) + 1.0
		var clear := true
		for n in get_tree().get_nodes_in_group("players"):
			var p := n as Node3D
			if p != null and p.global_position.distance_to(pos) < 8.0:
				clear = false
				break
		if clear:
			return pos
	var fallback: Vector3 = _layout.mob_spawns[0]
	fallback.y = ground_height_at(fallback) + 1.0
	return fallback


# --- Pickups ---

## Issue #159: the server is the ONLY allocator of pickup ids. Runs
## on the server instance; clients never call this (their spawn
## requests route through _alloc_spawn_pickup below).
func _alloc_pickup_id() -> int:
	_next_pickup_id += 1
	return _next_pickup_id


## True when this instance speaks for the server. An out-of-tree
## instance (test rigs drive script instances) has no multiplayer
## object at all; it is its own authority, and its rpc() broadcasts
## no-op exactly as they did before the allocation door existed.
func _is_server_authority() -> bool:
	return multiplayer == null or multiplayer.is_server()


## Issue #159: the single door for runtime pickup spawns, callable
## from any peer's code. On the server it allocates and broadcasts;
## on a client it asks the server to, so allocation is single-sourced
## and every peer names the pickup from the same allocated id (the
## RTSUnit_<id> discipline). Direct spawn_pickup broadcasts outside
## this door must not come back — they re-open the ordering hole.
func spawn_pickup_allocated(item_id: String, pos: Vector3, value_mult: float = 1.0, count: int = 1) -> void:
	if _is_server_authority():
		rpc("spawn_pickup", item_id, pos, value_mult, count, _alloc_pickup_id())
	else:
		rpc_id(NetworkManager.server_peer_id, "_alloc_spawn_pickup", item_id, pos, value_mult, count)


@rpc("any_peer")
func _alloc_spawn_pickup(item_id: String, pos: Vector3, value_mult: float, count: int) -> void:
	if not multiplayer.is_server():
		return
	rpc("spawn_pickup", item_id, pos, value_mult, count, _alloc_pickup_id())


## Issue #284 (procedural items P1): the proc twin of
## spawn_pickup_allocated — the server-rolled record rides
## the same allocated-id door. Records are created only by
## the server's drop roll; clients receive them as data.
func spawn_proc_pickup_allocated(record: Dictionary, pos: Vector3, value_mult: float = 1.0) -> void:
	if _is_server_authority():
		rpc("spawn_proc_pickup", record, pos, value_mult, _alloc_pickup_id())
	else:
		rpc_id(NetworkManager.server_peer_id, "_alloc_spawn_proc_pickup", record, pos, value_mult)


@rpc("any_peer")
func _alloc_spawn_proc_pickup(record: Dictionary, pos: Vector3, value_mult: float) -> void:
	if not multiplayer.is_server():
		return
	rpc("spawn_proc_pickup", record, pos, value_mult, _alloc_pickup_id())


@rpc("any_peer", "call_local")
func spawn_proc_pickup(record: Dictionary, pos: Vector3, value_mult: float = 1.0, pickup_id: int = 0) -> void:
	var item := ItemDB.get_item(str(record.get("base", "")))
	if item == null:
		return
	if value_mult != 1.0 and item.sell_value > 0:
		item = item.duplicate() as ItemData
		item.sell_value = roundi(float(item.sell_value) * value_mult)
	var pickup := PickupScene.instantiate() as ItemPickup
	pickup.name = "Pickup_%d" % pickup_id
	pickup.pickup_id = pickup_id
	pickup.value_mult = value_mult
	pickup.count = 1
	pickup.setup_proc(record, item)
	pickup.position = pos
	$Pickups.add_child(pickup)


## Issue #159: the key twin of spawn_pickup_allocated (keys share the
## pickup id space, as they shared the old counter).
func spawn_key_allocated(pos: Vector3) -> void:
	if _is_server_authority():
		rpc("spawn_key", pos, _alloc_pickup_id())
	else:
		rpc_id(NetworkManager.server_peer_id, "_alloc_spawn_key", pos)


@rpc("any_peer")
func _alloc_spawn_key(pos: Vector3) -> void:
	if not multiplayer.is_server():
		return
	rpc("spawn_key", pos, _alloc_pickup_id())


@rpc("any_peer", "call_local")
func spawn_pickup(item_id: String, pos: Vector3, value_mult: float = 1.0, count: int = 1, pickup_id: int = 0) -> void:
	var item := ItemDB.get_item(item_id)
	if item == null:
		return
	# Danger model: mob drops carry scaled sell values (risk/reward).
	# Shelf loot, keys, and shop stock use the default 1.0.
	if value_mult != 1.0 and item.sell_value > 0:
		item = item.duplicate() as ItemData
		item.sell_value = roundi(float(item.sell_value) * value_mult)
	var pickup := PickupScene.instantiate() as ItemPickup
	pickup.name = "Pickup_%d" % pickup_id
	pickup.pickup_id = pickup_id
	pickup.value_mult = value_mult
	# Issue #142: a disposed stack drops as one multi-unit pickup.
	pickup.count = maxi(count, 1)
	pickup.setup(item)
	pickup.position = pos
	$Pickups.add_child(pickup)


## Spawns a puzzle key. Keys never expire and count toward the key objective.
@rpc("any_peer", "call_local")
func spawn_key(pos: Vector3, key_id: int = 0) -> void:
	var key := PickupScene.instantiate() as ItemPickup
	key.name = "Key_%d" % key_id
	key.pickup_id = key_id
	key.is_key = true
	key.position = pos
	$Pickups.add_child(key)


## Mason's Cipher: parchment note hiding one poem (one per dungeon level).
@rpc("any_peer", "call_local")
func spawn_cipher_plaque(pos: Vector3) -> void:
	var plaque := CipherPlaque.new()
	plaque.name = "CipherPlaque"
	plaque.position = pos
	$Pickups.add_child(plaque)


## Random floor spot for the cipher note, away from the spawn area.
## Server-side only.
func _cipher_plaque_pos() -> Vector3:
	var rng := RandomNumberGenerator.new()
	rng.seed = _server_rng.randi()
	var spots := ProcGen.key_spots(_layout, 1, rng)
	if spots.is_empty():
		var fb := Vector3(6, 0.6, 6)
		fb.y = ground_height_at(fb) + 0.6
		return fb
	var p: Vector3 = spots[0]
	return Vector3(p.x, ground_height_at(p) + 0.6, p.z)


# --- Key objective ---


## Server-side: a key was claimed by a player.
@rpc("any_peer", "call_local")
func collect_key(claimer: int) -> void:
	if not multiplayer.is_server():
		return
	_keys_found += 1
	AudioManager.sfx("key")
	rpc("update_key_count", _keys_found, _keys_needed)
	if _keys_found >= _keys_needed:
		rpc("complete_level_objective")


@rpc("any_peer", "call_local")
func update_key_count(found: int, needed: int) -> void:
	_keys_found = found
	_keys_needed = needed
	_push_wave_info()


## The level objective is complete (all keys found, warlord victory, or
## market gate unlocked): gains from this level are secured, no forfeit on
## departure. (Issue #2 Phase 5: renamed from unseal_portal; the portal is gone.)
@rpc("any_peer", "call_local")
func complete_level_objective() -> void:
	level_cleared = true
	AudioManager.sfx("unlock")
	rpc("announce_text", "Level cleared — gains secured.")
	# Bounty Board (issue #7): surviving no_death bounties complete now.
	_bounty_level_cleared()
	# Issue #203 (P3): the reveal check rides the clear spine,
	# server-side only. Every clear path reaches here (keys,
	# market gate, the Warlord winner), but only an armed Warlord
	# clear fires it — and only once: `revealed` is the latch.
	if multiplayer.is_server() and not revealed and theme != null \
			and theme.theme_id == "warlord" \
			and reveal_armed(act1_step, level_number):
		_server_begin_reveal()
	# Issue #205 (P5): a floor clear stamps the ledger on
	# the same spine (server-side). The party leaves by the
	# floor's own transfer surfaces — no annex departure.
	if multiplayer.is_server() and floor_active():
		_server_floor_cleared()


# -------------------------------------------------------------------
# Issue #203 (P3): the reveal sequence. The server arms it on the
# clear spine above; ONE server-origin broadcast starts the same
# local sequence on every peer — presence, not posture: wherever
# a peer stands in the arena, downed or not, the moment happens
# to the whole party at once.
# -------------------------------------------------------------------

var _reveal_played := false
var _vista_streamer: Node3D = null
## Issue #250: latched when the reveal sequence completes;
## from then on the vista follows the local player (the
## living edge) instead of sitting on the anchor island.
var _vista_follow := false
## Issue #273: the vista's train-network dressing is applied
## asynchronously (the #264 pattern) — the bundle derivation
## runs on the worker pool and _pump_vista_track publishes
## the dressing + consist when the record lands.
var _vista_track_pending := false
var _vista_track_discovered: Array = []
var _vista_track_hc := Vector2.ZERO
var _vista_track_hs := Vector2.ZERO
## Issue #273 (Jesse's amendment): the vista build window
## sits behind a loading screen with visible progress (the
## boot screen's presentation, reveal-scoped). Shown for
## the ring wait; lifted before the sky swap so the beats
## after it stay visible and in order.
var _reveal_loading: CanvasLayer = null
var _reveal_loading_bar: ProgressBar = null
## Issue #257: latched when this peer's walk-off world
## entry fires — it fires exactly once per departure.
var _walkoff_fired := false


## Server-only: latch the state, persist it, broadcast. The
## anchor record rides the broadcast — every peer builds the
## identical vista from it.
func _server_begin_reveal() -> void:
	revealed = true
	buildings_cleared = 1
	var footprint := 96.0
	if _layout != null:
		footprint = float(_layout.grid_size) * _layout.cell_size
	home_anchor = compute_home_anchor(footprint)
	seed_home_ledger()
	_fire_reveal_save()
	rpc("begin_reveal", home_anchor)


## The reveal save: a save fires at the reveal (transitions are
## when this game saves). Loaded-dict-first, like every run
## write since #111 — only the three additive keys change; the
## run otherwise continues exactly where it stands.
func _fire_reveal_save() -> void:
	var mode: String = NetworkManager.active_run_mode
	var slot: int = NetworkManager.active_run_slot
	var run: Dictionary = SaveManager.load_run(mode, slot).duplicate(true)
	if run.is_empty():
		run = {"theme_id": theme.theme_id if theme != null else next_theme_id,
			"level_number": level_number, "seed": next_seed}
	run["revealed"] = true
	run["buildings_cleared"] = 1
	run["home_anchor"] = home_anchor.duplicate(true)
	SaveManager.save_run(run, mode, slot)


## Issue #204 (P4): a transition-point stamp for the Act 2
## record, fired by the transitioning peer (the rooftop door);
## the server's dungeon instance executes the save. The record
## moves as one unit: context, the cleared set (the entered
## building's key joins it), the respawn anchor resolved to
## the entered building's doorstep, and the last transition
## point. First entry also starts the world clock at its
## bright-day entry time.
@rpc("any_peer", "call_local")
func rpc_act2_transition(building_key: String,
		doorstep: Vector3) -> void:
	act2_context = "world"
	if not act2_cleared.has(building_key):
		act2_cleared.append(building_key)
	act2_anchor_building = building_key
	act2_anchor_doorstep = doorstep
	act2_last_transition = {"building": building_key,
		"point": [doorstep.x, doorstep.y, doorstep.z]}
	if world_time <= 0.0:
		world_time = Act2WorldClock.ENTRY_TIME
	if not multiplayer.is_server():
		return
	var mode: String = NetworkManager.active_run_mode
	var slot: int = NetworkManager.active_run_slot
	var run: Dictionary = SaveManager.load_run(mode, slot).duplicate(true)
	if run.is_empty():
		return
	run["act2"] = act2_record()
	run["world_time"] = world_time
	SaveManager.save_run(run, mode, slot)


## Issue #244: a discovery update rides the arrival
## beat's broadcast (spec section 7) — the new keys,
## applied to the same statics on every peer, so every
## chart and derivation sees the grown set at once. The
## record stays the save-side truth; this is only the
## mid-session sync. Same trust posture as
## rpc_act2_transition (any_peer, call_local, collective
## run state).
@rpc("any_peer", "call_local")
func rpc_train_discovered(new_keys: Array) -> void:
	apply_train_discovered(new_keys)


## Remove a world-bound peer's player node from this dungeon
## (all peers): the rooftop-door counterpart of the train's
## scrub_passenger — without it a ghost body is left standing
## in the annex for everyone still inside.
@rpc("any_peer", "call_local")
func scrub_departed_player(peer_id: int) -> void:
	var node := get_node_or_null("Players/Player_%d" % peer_id)
	if node != null:
		node.queue_free()


# -------------------------------------------------------------------
# Issue #205 (P5): building floors inside the dungeon scene.
# The transfer surfaces stand at the arena entrance; the
# clear spine stamps the ledger; a wipe inside a building is
# a transfer to its ground floor, never a run erasure.
# -------------------------------------------------------------------

## The transfer props for this floor (elevator cab, stair
## doors, the street exit on the ground floor), placed at the
## player spawn — the floor's entrance. Runtime load: the
## prop script reads Dungeon statics (the station pattern).
func _spawn_floor_transfers() -> void:
	if spawn_points.is_empty():
		return
	var base := spawn_points[0]
	var script: GDScript = load(
		"res://scripts/world/floor_transfer.gd")
	var rec := Act2FloorGen.record_for(floor_key, home_anchor)
	var floors := int(rec.get("floors", 1))
	var spots := {"cab": Vector3(-3.4, 0, -2.5)}
	if floor_index < floors - 1:
		spots["stair_up"] = Vector3(3.4, 0, -2.5)
	if floor_index > 0:
		spots["stair_down"] = Vector3(6.2, 0, -2.5)
	if floor_index == 0:
		spots["exit"] = Vector3(0, 0, -4.5)
		# Issue #313 P1: a designed ground floor's exit stands
		# on its authored cell (the cab/stairs keep their fixed
		# offsets — the §4.1 stairs contract).
		if not _designed_data.is_empty():
			var ec := DesignedLevel.exit_cell(_designed_data)
			if ec.x >= 0:
				spots["exit"] = _layout.cell_to_world(ec.x, ec.y) \
					- base
	for mode in spots:
		var prop := Node3D.new()
		prop.set_script(script)
		prop.set("mode", mode)
		prop.position = base + spots[mode]
		add_child(prop)


## Issue #313 P2 amendment: the designed floor's authored
## keys, spawned by the server on the final wave's clear (from
## _wave_cleared) at their authored cells — feeding the
## ordinary key contract (collect_key ->
## complete_level_objective). Mobs, the boss, and loot are the
## Director's now: waves place them, never the design.
func _spawn_designed_keys() -> void:
	var keys := DesignedLevel.key_cells(_designed_data)
	_keys_needed = keys.size()
	_keys_found = 0
	for kc in keys:
		var kwp := _layout.cell_to_world(kc.x, kc.y)
		spawn_key_allocated(Vector3(kwp.x,
			ground_height_at(kwp) + 1.0, kwp.z))
	rpc("update_key_count", 0, _keys_needed)


## Whether the CURRENT floor is a replay: its ledger bit
## was already set before this visit. F2's tiering input —
## a replay pays consumables + XP only, no gear (the bit is
## read at generation/drop time; a first clear sees its own
## bit unset until the clear spine stamps it).
func is_floor_replay() -> bool:
	return floor_active() \
		and (floor_mask() >> floor_index) & 1 == 1


## Server leg of the floor clear (called from the clear
## spine): stamp the ledger bit on every peer; when the bit
## completes the building, count it — exactly once.
func _server_floor_cleared() -> void:
	# Issue #214: the generic announce issues BEFORE the
	# sync rpc so a completing clear's announce (the clear
	# time, from sync_floor_cleared's completion branch)
	# supersedes it and rests on the banner - the most
	# specific announce is the resting one (leaderboards
	# spec section 3: the handler shows the time locally).
	# Non-completing floors rest exactly as before.
	rpc("announce_text", "Floor cleared.")
	rpc("sync_floor_cleared", floor_key, floor_index)


@rpc("any_peer", "call_local")
func sync_floor_cleared(key: String, f: int) -> void:
	if multiplayer.get_remote_sender_id() not in [0, 1]:
		return  # server-origin only (the #135 discipline)
	var mask := int(floor_masks.get(key, 0))
	mask |= (1 << f)
	floor_masks[key] = mask
	if not multiplayer.is_server():
		return
	# Issue #209: stamp the attempt mask; on completion the
	# post is computed HERE, ahead of the ledger increment
	# block below, so details slot 2 reads the danger index
	# BEFORE this clear's increment (the danger the run was
	# played under). The attempt completes exactly once —
	# its state clears as the post is computed.
	if key == attempt_key:
		attempt_mask |= (1 << f)
		var arec := Act2FloorGen.record_for(key, home_anchor)
		var afloors := int(arec.get("floors", 0))
		if afloors > 0 and Act2FloorGen.lowest_uncleared(
				attempt_mask, afloors) >= afloors:
			var secs := attempt_elapsed_seconds(
				Time.get_ticks_msec())
			var details: Array = [afloors,
				maxi(1, multiplayer.get_peers().size() + 1),
				danger_index(), Leaderboard.LAYOUT_VERSION]
			attempt_last_completed = {"key": key,
				"seconds": secs, "details": details}
			attempt_clear()
			rpc("announce_building_cleared", key, secs, details)
	var counted_before := buildings_cleared
	var rec := Act2FloorGen.record_for(key, home_anchor)
	var floors := int(rec.get("floors", 0))
	if floors > 0 and Act2FloorGen.lowest_uncleared(mask, floors) \
			>= floors and not floor_counted.has(key):
		floor_counted.append(key)
		buildings_cleared += 1
	# Persist on EVERY floor clear (loaded-dict-first):
	# cleared floors stay cleared across continues, and the
	# counter's root key moves with the counted set.
	var mode: String = NetworkManager.active_run_mode
	var slot: int = NetworkManager.active_run_slot
	var run: Dictionary = SaveManager.load_run(mode, slot).duplicate(true)
	if not run.is_empty():
		run["buildings_cleared"] = buildings_cleared
		run["act2"] = act2_record()
		run["world_time"] = world_time
		SaveManager.save_run(run, mode, slot)
	# Issue #291: the count moved and is persisted — every
	# peer posts its own most-buildings figure.
	if buildings_cleared > counted_before:
		rpc("post_buildings_count")


## Issue #209 section 3: a building attempt completed.
## Server-origin (the standing guard); EVERY peer's handler
## posts the server-authored time under its own Steam
## account (a host-only upload would put only the host on
## the board) and shows the time locally. No Steam: the
## upload silently no-ops, the toast still shows.
@rpc("any_peer", "call_local")
func announce_building_cleared(key: String, seconds: int,
		details: Array) -> void:
	if multiplayer.get_remote_sender_id() not in [0, 1]:
		return
	var board := Leaderboard.board_name_for(key)
	# Issue #291: the per-building board and the aggregate
	# fastest board post together, the ported flag stamped
	# from this peer's own build.
	for post in Leaderboard.building_clear_posts(board,
			seconds, details, Leaderboard.local_build_ported):
		Leaderboard.upload_score(post[0], post[1], post[2])
	announce_text("Building cleared in "
		+ Leaderboard.format_score(board, seconds), "clear")


## Issue #291: the buildings-cleared count moved; every
## peer posts its own figure (the menu's max across
## revealed saves) under its own account.
@rpc("any_peer", "call_local")
func post_buildings_count() -> void:
	if multiplayer.get_remote_sender_id() not in [0, 1]:
		return
	var count := SaveManager.max_buildings_cleared()
	if count < 0:
		return
	var post := Leaderboard.buildings_count_post(count,
		Leaderboard.local_build_ported)
	Leaderboard.upload_score(post[0], post[1], post[2])


## Server-origin, idempotent (the #135 discipline): a forged or
## repeated application is a no-op.
@rpc("any_peer", "call_local")
func begin_reveal(anchor: Dictionary) -> void:
	if multiplayer.get_remote_sender_id() not in [0, 1]:
		return
	if _reveal_played:
		return
	_reveal_played = true
	revealed = true
	buildings_cleared = 1
	home_anchor = anchor.duplicate(true)
	seed_home_ledger()
	_play_reveal()


## The beats (P3 spec section 1): the toast while the inner ring
## builds behind it (bounded — the drop never waits on a slow
## machine); the RTS clutter fading in the same window; then the
## walls sink into the slab and are freed, the dome swaps through
## the P2 interface, and the rooftop door appears in the annex
## hall. The shaft is built with the vista, under the slab,
## before anything can be seen over an edge.
## Issue #230 (Jesse's ruling): the RTS layer retires at
## the reveal. A player sitting in command view is forced
## back to FPS through the camera's own toggle (the same
## exit a manual Tab runs - mouse recaptured, FPS camera
## current, viewmodel back), then the camera and the RTS
## HUD are retired for the run: no hint bar, no guide
## card, no RTS panels in the proc-gen world. With no
## node left in the "rts_camera" group, the player's Tab
## gate falls back to inventory, like every non-Warlord
## context. Local to each peer - every client retires
## its own stack when the reveal plays.
func _retire_rts_for_reveal() -> void:
	var cam := get_tree().get_first_node_in_group(
		"rts_camera")
	if cam != null:
		if bool(cam.get("active")):
			cam.call("toggle")
		cam.queue_free()
	var rhud := get_node_or_null("RTSHUD")
	if rhud != null:
		rhud.queue_free()


func _play_reveal() -> void:
	CrashLog.begin_op("reveal")
	_retire_rts_for_reveal()
	announce(REVEAL_TOAST)
	# Issue #273: the build window runs behind a loading
	# screen with visible progress (Jesse's amendment);
	# the toast text headlines it, and it lifts before
	# the sky swap so the remaining beats play in view.
	_show_reveal_loading()
	_build_reveal_vista()
	_fade_reveal_clutter()
	var t0 := Time.get_ticks_msec()
	while not _reveal_ring_ready() \
			and Time.get_ticks_msec() - t0 < int(REVEAL_RING_BOUND_S * 1000.0):
		_update_reveal_loading()
		await get_tree().process_frame
		if not is_inside_tree():
			return
	_hide_reveal_loading()
	_swap_reveal_sky()
	var sink := _sink_reveal_walls()
	if sink != null:
		await sink.finished
		if not is_inside_tree():
			return
	_create_rooftop_door()
	_begin_vista_follow()
	CrashLog.end_op("reveal")


## The vista: the world streamer rooted so the anchor lands on
## the arena and street level sits one shaft-height below the
## slab (spec section 2: the streamer's root at y = -18 relative
## to the arena floor). The reserved rect suppresses stock
## buildings on the home plot at the build layer. The streamer
## stays attached when the sequence ends — P4 takes it over.
func _build_reveal_vista() -> void:
	if _vista_streamer != null:
		return
	var ax := float(home_anchor.get("anchor_x", 0.0))
	var az := float(home_anchor.get("anchor_z", 0.0))
	var streamer := RevealWorldStreamer.new() as Node3D
	streamer.name = "WorldVista"
	streamer.position = Vector3(-ax, -reveal_shaft_height(), -az)
	streamer.set("suppress_rect", Rect2(
		float(home_anchor.get("rect_x", 0.0)),
		float(home_anchor.get("rect_z", 0.0)),
		float(home_anchor.get("rect_w", 0.0)),
		float(home_anchor.get("rect_d", 0.0))))
	streamer.set("suppress_enabled", true)
	add_child(streamer)
	# Issue #252: hand the streamer the run's train network
	# (the WorldRoot._setup_streamer mirror) so tracks and
	# stations dress into the vista chunks, and set a visual
	# consist at the home station — the reveal view shows
	# the railway the party is about to enter. With an
	# empty discovered set the initial ring derives exactly
	# as train_init_discovery derives it; a populated set
	# is handed over verbatim. The consist is visual only:
	# the real one (collision, boarding, NetworkManager
	# train state) is WorldRoot's, in the world scene.
	var home := home_building()
	if not home.is_empty():
		var ho: Vector3 = home["origin"]
		var hd: Vector3 = home["doorstep"]
		var hc := Vector2(ho.x, ho.z)
		var hs := Vector2(hd.x, hd.z)
		var discovered: Array = act2_train_cities
		if discovered.is_empty():
			discovered = TrainNetwork.initial_ring(
				RevealWorldGen.WORLD_SEED, hc)
		# Issue #273: the bundle derivation behind
		# set_track_network is ~16 s of synchronous math
		# cold (measured) — it must not run inside the
		# reveal. Kick the #264 async derivation;
		# _pump_vista_track applies the dressing and the
		# consist when the record publishes (the
		# WorldRoot._setup_streamer mirror, async). The
		# reveal sequence never waits on it: the ring
		# wait is already bounded, and the streamer
		# re-dresses built chunks on publication.
		_vista_track_pending = true
		_vista_track_discovered = discovered.duplicate()
		_vista_track_hc = hc
		_vista_track_hs = hs
		TrainNetwork.request_bundle(
			RevealWorldGen.WORLD_SEED, discovered, hc, hs)
		CrashLog.breadcrumb("vista derivation kicked")
	streamer.call("set_target_position", Vector3(ax, 0.0, az))
	_vista_streamer = streamer
	_build_reveal_shaft()


## Issue #273: the reveal loading screen (the boot
## screen's presentation, reveal-scoped): a dim, the
## toast text as headline, and a progress bar fed by the
## ring fill and the bundle derivation. One-shot: built
## at the reveal, freed when the ring wait ends.
func _show_reveal_loading() -> void:
	if _reveal_loading != null:
		return
	_reveal_loading = CanvasLayer.new()
	_reveal_loading.name = "RevealLoading"
	_reveal_loading.layer = 30
	add_child(_reveal_loading)
	var dim := ColorRect.new()
	dim.color = Color(0, 0, 0, 0.85)
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	_reveal_loading.add_child(dim)
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	_reveal_loading.add_child(center)
	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 14)
	center.add_child(vbox)
	var headline := Label.new()
	headline.text = REVEAL_TOAST
	headline.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	headline.add_theme_font_size_override("font_size", 24)
	vbox.add_child(headline)
	var status := Label.new()
	status.text = "Building the world…"
	status.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	status.add_theme_font_size_override("font_size", 16)
	vbox.add_child(status)
	_reveal_loading_bar = ProgressBar.new()
	_reveal_loading_bar.custom_minimum_size = Vector2(420, 22)
	_reveal_loading_bar.min_value = 0.0
	_reveal_loading_bar.max_value = 1.0
	_reveal_loading_bar.value = 0.0
	_reveal_loading_bar.show_percentage = false
	vbox.add_child(_reveal_loading_bar)


func _update_reveal_loading() -> void:
	if _reveal_loading_bar != null:
		_reveal_loading_bar.value = _reveal_loading_fraction()


func _hide_reveal_loading() -> void:
	if _reveal_loading != null:
		_reveal_loading.queue_free()
		_reveal_loading = null
		_reveal_loading_bar = null


## Loading progress: the mean of the vista ring's fill
## fraction and the train-bundle derivation's fraction
## (1.0 when nothing is pending). Pure reads — the bar
## never drives the sequence, the bounded ring wait does.
func _reveal_loading_fraction() -> float:
	var ring_frac := 1.0
	if _vista_streamer != null:
		var acx := int(floor(float(home_anchor.get("anchor_x", 0.0)) \
			/ RevealWorldGen.CHUNK_SIZE))
		var acz := int(floor(float(home_anchor.get("anchor_z", 0.0)) \
			/ RevealWorldGen.CHUNK_SIZE))
		var r := maxi(1, int(_vista_streamer.get("load_radius")))
		var need := (2 * r + 1) * (2 * r + 1)
		var active: Array = _vista_streamer.call("active_chunks")
		var have := 0
		for dx in range(-r, r + 1):
			for dz in range(-r, r + 1):
				if active.has(Vector2i(acx + dx, acz + dz)):
					have += 1
		ring_frac = clampf(float(have) / float(maxi(need, 1)), 0.0, 1.0)
	var bundle_frac := 1.0
	if _vista_track_pending:
		var pr := TrainNetwork.bundle_progress()
		if int(pr[1]) > 0:
			bundle_frac = clampf(
				float(int(pr[0])) / float(int(pr[1])), 0.0, 1.0)
		else:
			bundle_frac = 0.0
	return (ring_frac + bundle_frac) * 0.5


## Issue #273: per-frame publish hook for the vista's
## train dressing (the WorldRoot _process mirror). Reaps
## the async derivation; when the record for the vista's
## set is published, hands it to the streamer (which
## re-dresses any already-built chunks) and sets the
## visual consist. Until then the vista dresses a
## trackless world — exactly the world scene's behavior
## while its derivation runs.
func _pump_vista_track() -> void:
	if not _vista_track_pending:
		return
	TrainNetwork.pump_bundle()
	if _vista_streamer == null \
			or not is_instance_valid(_vista_streamer):
		return
	if not TrainNetwork.bundle_ready(
			RevealWorldGen.WORLD_SEED, _vista_track_discovered,
			_vista_track_hc, _vista_track_hs):
		return
	_vista_track_pending = false
	_vista_streamer.call("set_track_network",
		_vista_track_discovered, _vista_track_hc,
		_vista_track_hs)
	_build_vista_consist(_vista_streamer,
		_vista_track_discovered, _vista_track_hc,
		_vista_track_hs)
	CrashLog.breadcrumb("vista dressed")


## Issue #252: the vista's visual train — the network's
## consist boxes as bare meshes, parented to the vista
## streamer so they render in vista space, placed at the
## idle home position (train_position over initial_state).
## No collision, no TrainBoarding, no train state: set
## dressing for the reveal view.
func _build_vista_consist(streamer: Node3D, discovered: Array,
		home_center: Vector2, home_station: Vector2) -> void:
	var boxes := TrainNetwork.consist_boxes(
		RevealWorldGen.WORLD_SEED, discovered, home_center,
		home_station)
	if boxes.is_empty():
		return
	var consist := Node3D.new()
	consist.name = "VistaConsist"
	streamer.add_child(consist)
	var yaw0 := float(boxes[0]["yaw"])
	var fwd := Vector2(sin(yaw0), cos(yaw0))
	var perp := Vector2(-fwd.y, fwd.x)
	for box in boxes:
		var rel: Vector2 = (box["at"] as Vector2) - home_station
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = box["size"]
		var mat := StandardMaterial3D.new()
		mat.albedo_color = box["color"]
		bm.material = mat
		mi.mesh = bm
		mi.position = Vector3(rel.dot(perp),
			TrainNetwork.RAIL_TOP + float(box["y_off"]),
			rel.dot(fwd))
		consist.add_child(mi)
	var pos := TrainNetwork.train_position(
		RevealWorldGen.WORLD_SEED, discovered, home_center,
		home_station, TrainNetwork.initial_state(), 0)
	consist.position = pos["pos"]
	consist.rotation = Vector3(-float(pos["pitch"]),
		float(pos["yaw"]), 0.0)


## Is the ring the streamer is actually configured to build
## (2 x load_radius + 1 chunks per side) built? The predicate
## behind the bounded wait. Derived, never pinned: at the
## radius-1 default the ring is 9 chunks, so a hardcoded 5x5
## (25) gate could never be satisfied and always burned the
## full bound before dropping the walls on a 3x3 island.
func _reveal_ring_ready() -> bool:
	if _vista_streamer == null:
		return true
	var acx := int(floor(float(home_anchor.get("anchor_x", 0.0)) \
		/ RevealWorldGen.CHUNK_SIZE))
	var acz := int(floor(float(home_anchor.get("anchor_z", 0.0)) \
		/ RevealWorldGen.CHUNK_SIZE))
	var r := maxi(1, int(_vista_streamer.get("load_radius")))
	var active: Array = _vista_streamer.call("active_chunks")
	for dx in range(-r, r + 1):
		for dz in range(-r, r + 1):
			if not active.has(Vector2i(acx + dx, acz + dz)):
				return false
	return true


## Issue #250 (Jesse's void fix): the reveal sequence is
## complete — the vista stops being a fixed island and starts
## following the local player, so the world edge lives
## wherever the player walks. Each peer's dungeon follows its
## OWN local player; generation stays seed-pure and local.
func _begin_vista_follow() -> void:
	_vista_follow = true


## Per-frame (from _process): point the vista streamer at the
## local player. The target is the player's position in WORLD
## coordinates: the vista root is offset by (-anchor_x,
## -anchor_z), so the anchor offset is added back here —
## feeding the raw dungeon position (or set_target_node on
## the player node) would be wrong by the full anchor vector.
## No local player: leave the target where it is.
func _update_vista_follow() -> void:
	if not _vista_follow or _vista_streamer == null:
		return
	var p := _my_player()
	if p == null:
		return
	_vista_streamer.call("set_target_position",
		p.global_position + Vector3(
			float(home_anchor.get("anchor_x", 0.0)), 0.0,
			float(home_anchor.get("anchor_z", 0.0))))


## Issue #257: the walk-off world entry (Jesse's ruling:
## "Walk-off becomes world entry where I land"). The
## reveal's vista ground is walkable, so a player can
## leave the roof on foot and land in the vista without
## ever touching the rooftop door — and until this
## trigger existed, no Act 2 entry ran for them at all
## (context stayed "", discovery never armed, every
## world consumer dark). Per-frame from _process: when
## the LOCAL player has left the home building's
## footprint (dungeon coordinates: the anchor rect
## offset by -anchor) AND dropped below half the reveal
## shaft AND settled (no longer falling fast, or
## already at street level), run the door's entry for
## this peer with the landing point carried instead of
## the doorstep. The footprint + depth conditions
## cannot be met from inside the walled arena, on the
## roof slab at roof level, or on a pre-reveal floor,
## so the trigger needs no vista-streamer gate.
func _update_walkoff_entry() -> void:
	if _walkoff_fired or not revealed:
		return
	if act2_context != "" or home_anchor.is_empty():
		return
	var p := _my_player()
	if p == null:
		return
	var ax := float(home_anchor.get("anchor_x", 0.0))
	var az := float(home_anchor.get("anchor_z", 0.0))
	var rect := Rect2(
		float(home_anchor.get("rect_x", 0.0)) - ax,
		float(home_anchor.get("rect_z", 0.0)) - az,
		float(home_anchor.get("rect_w", 0.0)),
		float(home_anchor.get("rect_d", 0.0)))
	var pos := p.global_position
	if rect.has_point(Vector2(pos.x, pos.z)):
		return
	var shaft := reveal_shaft_height()
	if pos.y > -0.5 * shaft:
		return
	if p.velocity.y < -1.0 and pos.y > -shaft + 2.5:
		return
	_enter_world_on_foot(p)


## The walk-off counterpart of the rooftop door's
## interact: the same collective transition record and
## server save (rpc_act2_transition), the same scrub of
## this peer's body for the party staying behind, the
## same local stamps — except the arrival: the landing
## point (converted back to world coordinates) rides
## act2_walkoff_point, and WorldRoot spawns this peer
## where they landed, not at the doorstep.
func _enter_world_on_foot(player: Player) -> void:
	_walkoff_fired = true
	var home := home_building()
	if home.is_empty():
		return
	rpc("rpc_act2_transition", str(home["key"]),
		home["doorstep"] as Vector3)
	rpc("scrub_departed_player",
		multiplayer.get_unique_id())
	saved_player_state = player.get_state()
	act2_local_class = player.class_id
	var pos := player.global_position
	act2_walkoff_point = Vector3(
		pos.x + float(home_anchor.get("anchor_x", 0.0)),
		0.0,
		pos.z + float(home_anchor.get("anchor_z", 0.0)))
	# Issue #241's posture, mirrored from the door: the
	# context is this peer's entry fact, set locally.
	act2_context = "world"
	get_tree().call_deferred("change_scene_to_file",
		WORLD_SCENE)


## The home building's exterior shaft under the arena slab: six
## plain floor-bands of exterior wall (6 x FLOOR_HEIGHT = 18 m)
## down to a street-level base, so looking over any edge reads
## as a building side, never a floating platform. Visual only in
## P3 — descent mechanics are P4/P5's.
func _build_reveal_shaft() -> void:
	if get_node_or_null("HomeShaft") != null:
		return
	var root := Node3D.new()
	root.name = "HomeShaft"
	add_child(root)
	var half := 48.0
	if _layout != null:
		half = _layout.arena_half_size()
	var fh: float = RevealWorldGen.FLOOR_HEIGHT
	var thick := 1.5
	var span := half * 2.0 + thick
	var mat := _flat_mat(theme.wall_color.darkened(0.3)) \
		if theme != null else _flat_mat(Color(0.4, 0.38, 0.36))
	for f in REVEAL_FLOORS:
		var y := -(float(f) + 0.5) * fh
		for spec in [
				[Vector3(0, y, -half), Vector3(span, fh, thick)],
				[Vector3(0, y, half), Vector3(span, fh, thick)],
				[Vector3(-half, y, 0), Vector3(thick, fh, span)],
				[Vector3(half, y, 0), Vector3(thick, fh, span)]]:
			var mi := MeshInstance3D.new()
			var bm := BoxMesh.new()
			bm.size = spec[1]
			bm.material = mat
			mi.mesh = bm
			mi.position = spec[0]
			root.add_child(mi)
	var base := MeshInstance3D.new()
	var bb := BoxMesh.new()
	bb.size = Vector3(span, 0.4, span)
	bb.material = mat
	base.mesh = bb
	base.position = Vector3(0, -reveal_shaft_height() - 0.2, 0)
	root.add_child(base)


## Fork F4 (ruled): the match's clutter — its units and
## buildings, everything under the RTS holder — fades during
## the toast, so the rooftop reads clean. The arena's own
## trees/rocks stay (post-reveal they are rooftop landscaping).
func _fade_reveal_clutter() -> void:
	var holder := get_node_or_null("RTS")
	if holder == null:
		return
	var roots: Array = []
	var geos: Array = []
	for child in holder.get_children():
		roots.append(child)
		_collect_geometry(child, geos)
	if geos.is_empty():
		return
	var tw := create_tween()
	tw.set_parallel(true)
	for g in geos:
		tw.tween_property(g, "transparency", 1.0, REVEAL_SINK_S)
	tw.set_parallel(false)
	tw.tween_callback(func() -> void:
		for r in roots:
			if is_instance_valid(r):
				r.queue_free())


static func _collect_geometry(n: Node, out: Array) -> void:
	if n is GeometryInstance3D:
		out.append(n)
	for c in n.get_children():
		_collect_geometry(c, out)


## Fork F2 (ruled): the walls SINK into the slab over the sink
## window and are freed. Each wall drops by its own box height
## plus a margin, so terrain-adjusted walls clear fully too.
func _sink_reveal_walls() -> Tween:
	var walls := collect_arena_walls(_arena)
	if walls.is_empty():
		return null
	var tw := create_tween()
	tw.set_parallel(true)
	for w in walls:
		var body := w as Node3D
		var drop := 6.0
		for sub in body.get_children():
			var cs := sub as CollisionShape3D
			if cs != null and cs.shape is BoxShape3D:
				drop = (cs.shape as BoxShape3D).size.y + 2.0
				break
		tw.tween_property(body, "position:y",
			body.position.y - drop, REVEAL_SINK_S)
	tw.set_parallel(false)
	tw.tween_callback(func() -> void:
		for w2 in walls:
			if is_instance_valid(w2):
				w2.queue_free())
	return tw


## The dome swap, through the P2 interface and nothing else:
## one assignment on the Dungeon-held Environment. At P3 the
## real-world sky is a plain presentation of the same palette —
## the dome's strengthened gradient is gone, the horizon is
## open. P4 finalizes the real-world treatment's values.
func _swap_reveal_sky() -> void:
	if level_environment == null or theme == null:
		return
	var mat := ProceduralSkyMaterial.new()
	mat.sky_top_color = theme.sky_color
	mat.sky_horizon_color = theme.sky_color.lightened(0.25)
	mat.ground_bottom_color = theme.ground_color.darkened(0.4)
	mat.ground_horizon_color = theme.ground_color
	var sky := Sky.new()
	sky.sky_material = mat
	level_environment.sky = sky


## Beat 5: the rooftop exit door, created in the annex hall at
## the reveal — never before (a pre-existing door would be a
## clue). It stands on the hall's north wall, facing the hall.
func _create_rooftop_door() -> void:
	if get_node_or_null("RooftopDoor") != null:
		return
	var annex := get_node_or_null("StationAnnex")
	if annex == null:
		return
	var hc: Vector3 = annex.call("hall_center")
	var door := RooftopDoorScript.new() as Node3D
	door.name = "RooftopDoor"
	door.position = Vector3(float(annex.get("attach_x")), 0.0,
		hc.z - StationAnnex.HALL_D * 0.5 + StationAnnex.WALL_T + 0.15)
	add_child(door)


# --- Arena construction from the procedural layout ---

## Issue #138 Phase 2: when this level selects the baked path,
## instance the shipped scene and stage its Arena + LevelData for
## adoption by _build_arena_from_layout. Sets _layout from the
## LevelData and returns true; returns false (procgen) for every
## other level. The baked terrain node's own placement is the
## generation run's, untouched — adoption only re-parents.
func _try_baked() -> bool:
	if not select_baked(theme.theme_id, level_number, next_seed):
		return false
	# Issue #154 §3: the shipped warlord scene is the 1-player
	# layout — parties of 2+ on cycle 1 take the procgen path (the
	# quiet-fallback shape of the #138 seed rule; no loud failure).
	if theme.theme_id == "warlord" and _warlord_player_count() != 1:
		return false
	var path := LevelData.baked_scene_path(theme.theme_id)
	if path == "" or not ResourceLoader.exists(path):
		return false
	var ps := load(path) as PackedScene
	if ps == null:
		return false
	var root_node = ps.instantiate()
	var data = root_node.get_node_or_null("LevelData") as LevelData
	var arena_node = root_node.get_node_or_null("Arena") as Node3D
	if data == null or arena_node == null or str(data.get("theme_id")) != theme.theme_id:
		root_node.free()
		return false
	_pending_baked_root = root_node
	_pending_baked_arena = arena_node
	_pending_baked_data = data
	_baked_hash = str(data.get("content_hash"))
	_layout = data.to_layout()
	return true


## Adopt the staged baked Arena (see _try_baked): it becomes _arena,
## its LevelData rides under the dungeon for inspection, the empty
## instance shell is freed, and the terrain's query heights are
## restored from the LevelData (the mesh-mode surface is already
## frozen into the scene; heights-mode scenes regenerate it here
## via the same terrain code that generated it).
func _adopt_baked_arena() -> bool:
	if _pending_baked_arena == null or _pending_baked_data == null:
		return false
	var data := _pending_baked_data
	_pending_baked_root.remove_child(_pending_baked_arena)
	_pending_baked_root.remove_child(data)
	_arena = _pending_baked_arena
	add_child(_arena)
	add_child(data)
	_pending_baked_root.free()
	_pending_baked_root = null
	_pending_baked_arena = null
	_pending_baked_data = null
	_terrain = _arena.get_node_or_null("HeightmapTerrain") as HeightmapTerrain
	if _terrain != null:
		if str(data.get("terrain_mode")) == "heights":
			_terrain.build_from_heights(data.get("heights"),
				int(data.get("terrain_map_points")), float(data.get("terrain_cell_size")))
		else:
			_terrain.load_heights(data.get("heights"))
	return true


func _build_arena_from_layout() -> void:
	CrashLog.begin_op("level build")
	for holder_name in ["Players", "Mobs", "Pickups", "Projectiles", "RTS"]:
		var holder := Node3D.new()
		holder.name = holder_name
		add_child(holder)
	_build_environment()
	_annex_plan = StationAnnex.plan(next_seed, _layout)
	# Issue #138 Phase 2: a baked level adopts its captured Arena
	# subtree wholesale — the static builders below are the procgen
	# path and are skipped entirely. Everything after this block
	# (fishing, farm, annex, station, spawns, merchant) is runtime
	# and runs identically on both paths, fed by _layout.
	var adopted := _adopt_baked_arena()
	if not adopted:
		# Issue #138 Phase 1: static arena container (see _arena).
		# Created before every static builder runs; the builders
		# parent into it.
		_arena = Node3D.new()
		_arena.name = "Arena"
		add_child(_arena)
		if theme != null and theme.use_heightmap_terrain:
			_build_terrain()
		else:
			_build_floor()
		_build_walls()
		_build_obstacles()
		_build_props()
		_build_torches()
	_build_fishing_director()
	_build_farm_plots()
	# (theme read directly: is_vault is assigned later in _ready.)
	if theme != null and theme.theme_id == "mason_vault":
		_build_vault()
	StationAnnex.build(self, _annex_plan, _layout)
	_build_station_annex_content()
	spawn_points = _layout.player_spawns
	if _terrain != null:
		# Ground the arena spawns on the terrain (the annex-disembark
		# override below keeps its own flat y — the hall floor is y=0).
		var grounded_spawns: Array[Vector3] = []
		for s in _layout.player_spawns:
			grounded_spawns.append(Vector3(s.x, ground_height_at(s), s.z))
		spawn_points = grounded_spawns
	_build_dock_merchant()
	# Train disembark (issue #3 Phase 3): the party steps out of the car into
	# the annex hall, so spawn there instead of the arena spawn points.
	if spawn_in_annex:
		spawn_in_annex = false
		spawn_points = _annex_spawn_spots()
	CrashLog.end_op("level build")


## Station annex content (issue #2 Phase 2): the station lives inside the
## annex hall in embedded mode — no own players, HUD, or floor. The 45s vote
## timer starts on the first board interaction; on resolve the station emits
## departure_resolved and the dungeon drives the Phase 3 ride + hop.
func _build_station_annex_content() -> void:
	var annex := get_node_or_null("StationAnnex") as StationAnnex
	if annex == null:
		return
	# Runtime load: station.gd references the Dungeon class, so a parse-time
	# Station reference here would be a cyclic dependency.
	var StationScript: GDScript = load("res://scripts/station/station.gd")
	var station = StationScript.new()
	station.name = "Station"
	station.dungeon = self
	station.annex = annex
	station.position = annex.hall_center()
	# Handoff the departures board needs: recommended levels are computed
	# against the upcoming level number (set before add_child / _ready).
	StationScript.next_level_number = level_number + 1
	# Issue #201: the station's linear flow keys off the CURRENT
	# theme (the successor rule is theme-keyed, never number-keyed).
	station.current_theme_id = theme.theme_id if theme != null else next_theme_id
	station.departure_resolved.connect(_on_station_departure_resolved)
	add_child(station)


## Station departure resolved in the annex (issue #2 Phase 3): the server
## drives the whistle/chug/fade ride on all peers, saves the run, then hops
## to the next level directly.
var _ride_running := false


func _on_station_departure_resolved(theme_id: String) -> void:
	if not multiplayer.is_server() or _ride_running:
		return
	# Issue #203 (P3): a revealed run's departure machinery is
	# retired — the interim's post-Warlord board flow never runs
	# for it, and there is no departure from the rooftop in the
	# old sense. The party stays.
	if revealed:
		return
	_ride_running = true
	# Station annex (issue #2 Phase 4): leaving before the level is cleared
	# forfeits everything gained in it. Restore first, then ride and save.
	if not level_cleared:
		_apply_forfeits()
		rpc("announce_text", "Left early!\nLevel gains forfeited.")
	else:
		# Relic Vault (issue #6): level cleared without dying — bump the
		# no-death streak on every living player's OWN instance (call_local +
		# authority guard) so the saved state carries it.
		for p in get_tree().get_nodes_in_group("players"):
			if bool(p.get("alive")):
				p.rpc("rpc_level_cleared_streak")
	var new_level := level_number + 1
	var seed := randi()
	# Issue #138 Phase 2: a fresh hop into a pinned cycle-1 level
	# carries the pinned seed, so the baked path engages there and
	# the save written below stores the pin (its continues re-enter
	# the baked scene; see select_baked).
	seed = fresh_seed_for(theme_id, new_level, seed)
	rpc("begin_annex_departure", theme_id)
	# Save point (moved here from the old station's depart()): persist the
	# run so it can be continued from the menu. Server-only.
	# Issue #201 (census site 9): the deepest-cycle write reads the
	# axis through the shared loop index — Act 1 writes 1, so no
	# cycle-2 record accrues from Act 1 levels; legacy writes resume
	# with the interim. Read BEFORE the axis transition below.
	SaveManager.set_deepest_cycle(loop_index_for(new_level) + 1)
	SaveManager.check_achievements()
	# Issue #201: the axis transition for this departure. From here
	# the static names the DESTINATION level's step: the saves below
	# stamp it, and the boarding RPC carries it to every peer.
	var dest_step := act1_step_after_departure(theme.theme_id, theme_id)
	act1_step = dest_step
	var me := _my_player()
	if me != null:
		# Jesse 2026-10-10: always start from a clean map — a stale one from
		# a previous MP session would leak into a solo boarding RPC.
		saved_player_states.clear()
		if multiplayer.get_peers().size() > 0:
			await save_multiplayer_run(theme_id, new_level, seed)
			# Jesse 2026-10-10 fix: build peer_id -> state map from the roster
			# for the train transition. Maps Steam IDs back to peer IDs.
			var steam_to_peer := {}
			for pid in peer_steam_ids:
				steam_to_peer[int(peer_steam_ids[pid])] = int(pid)
			# Host's own entry.
			var host_sid := SteamManager.steam_id if SteamManager.initialized else multiplayer.get_unique_id()
			steam_to_peer[int(host_sid)] = multiplayer.get_unique_id()
			for entry in _save_roster:
				var sid := int(entry.get("steam_id", 0))
				if steam_to_peer.has(sid):
					saved_player_states[steam_to_peer[sid]] = entry.get("player_state", {})
		else:
			# Issue #111 PF Phase 2: loaded-dict-first (see
			# save_multiplayer_run) — unknown top-level keys survive.
			var solo_base: Dictionary = SaveManager.load_run(
				SaveManager.MODE_SOLO, NetworkManager.active_run_slot).duplicate(true)
			solo_base["theme_id"] = theme_id
			solo_base["level_number"] = new_level
			solo_base["class_id"] = me.class_id
			solo_base["player_state"] = me.get_state()
			solo_base["seed"] = seed
			solo_base["act1_step"] = dest_step
			solo_base["vault_return_theme"] = vault_return_theme
			# Issue #203: the reveal keys ride every run write.
			solo_base["revealed"] = revealed
			solo_base["buildings_cleared"] = buildings_cleared
			solo_base["home_anchor"] = home_anchor
			# Issue #204: the Act 2 record rides every run write.
			if act2_context != "":
				solo_base["act2"] = act2_record()
				solo_base["world_time"] = world_time
			SaveManager.save_run(solo_base, SaveManager.MODE_SOLO,
				NetworkManager.active_run_slot)
	# Jesse 2026-10-10 fix: send the collected states with the boarding RPC
	# so clients don't rely on local capture.
	# Issue #154: the party size is host-counted ONCE, here at
	# departure, from the replicated lobby roster, and carried on
	# the payload — every peer generates the same warlord grid.
	var player_count := maxi(1, NetworkManager.lobby_members.size())
	rpc("board_train_interior", theme_id, seed, new_level, peer_classes, saved_player_states,
		expected_baked_hash(theme_id, new_level, seed), player_count, dest_step)


## Station annex (issue #2 Phase 4): on an early departure every player
## rolls back to their level-entry snapshot. Issue #134: the rollback
## target is each peer's OWN capture (Player.capture_entry_snapshot) —
## the server sends a bare signal and never authors state for another
## peer (its replica capture was a fabricated fresh spawn). The signal
## goes out before the ride so the save 3.5s later records the
## rolled-back state.
func _apply_forfeits() -> void:
	var holders := get_node_or_null("Players")
	if holders == null:
		return
	for child in holders.get_children():
		if not child.has_method("apply_forfeit_local"):
			continue
		var pid := int(child.get_multiplayer_authority())
		if pid == multiplayer.get_unique_id():
			child.apply_forfeit_local()
		else:
			child.rpc_id(pid, "apply_forfeit_net")


## Departure beat (all peers): leaving the supermarket
## confiscates its loot. (Issue #281: the annex ride leg —
## whistle/pull-aboard/fade — is gone; the cab hop follows
## immediately.)
@rpc("any_peer", "call_local")
func begin_annex_departure(theme_id: String) -> void:
	# Leaving the supermarket: confiscate supermarket loot (potions stay).
	# Cash persists across the run — only loot is taken. Each peer strips
	# its own player (moved here from the old go_to_station_net).
	if theme != null and theme.theme_id == "supermarket":
		var me := _my_player()
		if me != null:
			var kept: Array = []
			# Issue #104 marker-preservation audit: entries carried by
			# reference (never rebuilt) — "equipped_slot" markers survive.
			for entry in me.get("inventory"):
				var item = entry["item"]
				if not bool(item.get("supermarket_loot")):
					kept.append(entry)
			me.set("inventory", kept)


## Train interior boarding (issue #3 Phase 1, all peers): capture each peer's
## state locally (per peer — the server can't write a client-owned static),
## set the handoff statics, and load the car scene. The interior's
## leave_interior() hops to the next dungeon when the ride ends.
##
## The state capture also fixes a wipe the hop had since the station shipped
## (issue #1): leave_station/hop_to_next_level never captured
## saved_player_state, so every departure reset progression. The old
## go_to_station_net/change_level handoff did capture it.
@rpc("any_peer", "call_local")
func board_train_interior(theme_id: String, new_seed: int, new_level: int, classes: Dictionary, states: Dictionary = {}, baked_hash: String = "", player_count: int = 0, act1_step_next: int = -2) -> void:
	# Issue #205: inside a building there is no annex
	# departure — the floor's own transfer surfaces are the
	# only way out (the funnel gate; the vote may run, the
	# hop never fires).
	if floor_active():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		return
	# Issue #138 Phase 2: MP content-hash handshake (spec section 8).
	# The host names the baked scene's hash for the destination; a
	# peer whose shipped scene differs (or is missing) fails LOUDLY
	# here — before any state is captured or the scene changes —
	# instead of desyncing silently (the #135 lesson). Procgen
	# destinations carry "", and the check is skipped.
	if baked_hash != "":
		var mine := LevelData.shipped_hash(theme_id)
		if mine != baked_hash:
			var msg := "Level version mismatch (%s): the host's game build differs from yours. Update the game to play this run." % theme_id
			push_error("[Dungeon] %s host=%s local=%s" % [msg, baked_hash, mine])
			NetworkManager.baked_version_mismatch.emit(msg)
			return
	var me := _my_player()
	# Jesse 2026-10-10 fix: prefer the host-collected states (reliable);
	# fall back to local capture when the host entry is missing or empty.
	var my_id := multiplayer.get_unique_id()
	var host_state := pick_boarding_state(states, my_id)
	if not host_state.is_empty():
		saved_player_state = host_state
	elif me != null:
		saved_player_state = me.get_state()
	# Issue #4 Phase 2: every peer persists its OWN collection to its OWN
	# local profile here — collections never cross peers, and clients
	# (who never run the host's save_run) keep their unlocks too.
	if me != null:
		var coll: Dictionary = me.family_collection
		if not coll.is_empty():
			SaveManager.save_collections(str(me.class_id), coll)
	Dungeon.next_theme_id = theme_id
	Dungeon.next_seed = new_seed
	Dungeon.next_level_number = new_level
	# Issue #154: the host-counted party size rides the handoff.
	Dungeon.next_player_count = player_count
	# Issue #201: the destination's Act 1 step rides the handoff the
	# same way — every peer's axis must agree, since level generation
	# runs per-peer. -2 = not carried (a legacy caller): derive from
	# the destination's identity instead of leaving a stale axis.
	if act1_step_next != -2:
		Dungeon.act1_step = act1_step_next
	else:
		Dungeon.act1_step = derive_act1_step(theme_id, new_level)
	# Issue #281: the elevator cab is the only between-level
	# vehicle (the Act 1 train is removed; Act 2's world train
	# boards through NetworkManager's grant, never here).
	# Runtime load: the vehicle script references the Dungeon
	# class, so a parse-time reference here would be a cyclic
	# dependency (same pattern as the station.gd runtime load in
	# _build_station_annex_content).
	var InteriorScript: GDScript = load(
		"res://scripts/station/elevator_cab.gd")
	InteriorScript.passenger_classes = classes
	InteriorScript.passenger_steam_ids = peer_steam_ids.duplicate()
	InteriorScript.ride_theme_id = theme_id
	# Fresh trip: the interior's late-_ready ride check must not see a stale
	# ride_active from the previous ride (issue #3 Phase 3).
	InteriorScript.ride_active = false
	# The departure completes with the doors closed + locked
	# for the ride.
	InteriorScript.doors_locked = true
	get_tree().call_deferred("change_scene_to_file", "res://scenes/station/elevator_cab.tscn")


## Train disembark (issue #93 Phase 3): the party steps out of the car into
## the new level's boarding lobby — spawn at the lobby's interior spots so
## players arrive inside, doors closed, and walk out on foot.
func _annex_spawn_spots() -> Array[Vector3]:
	var spots: Array[Vector3] = []
	var annex := get_node_or_null("StationAnnex")
	if annex != null and annex.has_method("lobby_spawn_spots_global"):
		for s in annex.lobby_spawn_spots_global():
			var v: Vector3 = s
			v.y = 0.1
			spots.append(v)
		return spots
	var c := Vector3.ZERO
	if annex != null and annex.has_method("hall_center"):
		c = annex.hall_center()
	# Fallback grid (Jesse 2026-10-10): 12 spots, was 4.
	for r in 3:
		for col in 4:
			spots.append(c + Vector3(-4.5 + col * 3.0, 0.1, -2.0 + r * 2.0))
	return spots


func _build_environment() -> void:
	var env := Environment.new()
	if theme.sun_energy > 0.0:
		var sky := Sky.new()
		var sky_mat := ProceduralSkyMaterial.new()
		sky_mat.sky_top_color = theme.sky_color
		sky_mat.sky_horizon_color = theme.sky_color.lightened(theme.horizon_lighten)
		sky_mat.sky_curve = theme.sky_curve
		sky_mat.sky_energy_multiplier = theme.sky_energy_multiplier
		sky_mat.ground_bottom_color = theme.ground_color.darkened(0.4)
		sky_mat.ground_horizon_color = theme.ground_color
		sky_mat.ground_curve = theme.ground_curve
		sky_mat.ground_energy_multiplier = theme.ground_energy_multiplier
		sky_mat.sun_angle_max = theme.sun_angle_max
		sky_mat.sun_curve = theme.sun_curve
		sky.sky_material = sky_mat
		env.background_mode = Environment.BG_SKY
		env.sky = sky
	else:
		env.background_mode = Environment.BG_COLOR
		env.background_color = theme.sky_color
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = theme.ambient_color
	env.ambient_light_energy = theme.ambient_energy
	env.fog_enabled = true
	env.fog_light_color = theme.fog_color
	env.fog_density = theme.fog_density
	env.fog_sky_affect = theme.fog_sky_affect
	var world_env := WorldEnvironment.new()
	world_env.name = "WorldEnvironment"
	world_env.environment = env
	add_child(world_env)
	world_environment_node = world_env
	level_environment = env

	var sun := DirectionalLight3D.new()
	sun.light_color = theme.sun_color
	sun.light_energy = theme.sun_energy
	var dir := theme.sun_direction.normalized()
	sun.rotation = Vector3(asin(clampf(-dir.y, -1.0, 1.0)), atan2(-dir.x, -dir.z), 0.0)
	add_child(sun)


func _flat_mat(color: Color) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = 1.0
	return mat


## Ground height at a world position (issue #103). Terrain-backed when
## the theme uses heightmap terrain; flat 0.0 on every other theme, so
## all existing spawn/placement math keeps its exact old values there.
func ground_height_at(pos: Vector3) -> float:
	if _terrain != null:
		return _terrain.get_ground_height(pos)
	return 0.0


## Lowest ground height under a square footprint centered at `center`
## (obstacle / large-prop basing: sit on the low corner, sunk, so no
## edge floats or gaps on a slope). 0.0 on flat themes.
func _min_ground_height(center: Vector3, half_size: float) -> float:
	if _terrain == null:
		return 0.0
	var m := ground_height_at(center)
	for off in [Vector2(-1, -1), Vector2(1, -1), Vector2(-1, 1), Vector2(1, 1),
			Vector2(0, -1), Vector2(0, 1), Vector2(-1, 0), Vector2(1, 0)]:
		m = minf(m, ground_height_at(center + Vector3(off.x * half_size, 0.0, off.y * half_size)))
	return m


## Issue #103: true heightmap terrain for opt-in themes. The profile
## (amplitude, frequency, offset, water, palette) comes from the theme
## (issue #118 — previously the misty docks constants were hardcoded
## here; they now live in theme_misty_docks.tres, values unchanged).
## The terrain conforms to the generated layout (ProcGen placement and
## RNG untouched) and the noise seed derives from the level seed, so
## every peer builds identical heights locally; no new network state.
func _build_terrain() -> void:
	_terrain = HeightmapTerrain.new()
	_terrain.name = "HeightmapTerrain"
	var extent := float(_layout.grid_size) * _layout.cell_size
	_terrain.map_points = int(round(extent)) + 1 # 1.0m cells
	_terrain.cell_size = 1.0
	_terrain.terrain_seed = next_seed
	_terrain.noise_frequency = theme.terrain_noise_frequency
	_terrain.amplitude = theme.terrain_amplitude
	_terrain.height_offset = theme.terrain_height_offset
	_terrain.water_level = theme.terrain_water_level
	_terrain.pond_depth = theme.terrain_pond_depth
	_terrain.smooth_passes = theme.terrain_smooth_passes
	_terrain.flatten_radius = theme.terrain_flatten_radius
	# Vertex palette from the theme profile.
	_terrain.tint_bed = theme.terrain_tint_bed
	_terrain.tint_low = theme.terrain_tint_low
	_terrain.tint_mid = theme.terrain_tint_mid
	_terrain.tint_high = theme.terrain_tint_high
	# Tint ramp anchor (issue #118 follow-up): NAN in the theme = the
	# terrain anchors at its water level, as before.
	_terrain.tint_anchor = theme.terrain_tint_anchor
	# POI flattening: the spawn clearing, every farm plot, the merchant.
	for s in _layout.player_spawns:
		_terrain.poi_points.append(s)
	for f in _layout.farm_plots:
		_terrain.poi_points.append(f)
	if not _layout.player_spawns.is_empty():
		_terrain.poi_points.append(_layout.player_spawns[0] + Vector3(3.0, 0.0, 0.0))
	# Ponds: the layout's own basins, each at its individual radius.
	for pd in _layout.ponds:
		var pond: Dictionary = pd
		_terrain.pond_specs.append({"center": pond["center"], "radius": float(pond["radius"])})
	# Annex doorway: meet the annex floor at y=0 — no step at the train
	# door. Radius is wide because the smoothstep profile is soft at its
	# rim: the whole door approach (not just the edge row) must sit low.
	var ax := float(_annex_plan.get("attach_x", 0.0))
	_terrain.flatten_targets.append({
		"pos": Vector3(ax, 0.0, -_layout.arena_half_size()),
		"height": 0.0, "radius": 6.5})
	# Arena-center disc (issue #122, Apex Arena): a theme that opts in
	# gets a wide local-height flatten at the center — the boss-fight
	# floor. NAN height = relax toward the local terrain height there
	# (HeightmapTerrain resolves it), so the disc sits at the terrain's
	# own level instead of a hardcoded one; rim relief is untouched.
	if theme.terrain_center_flatten_radius > 0.0:
		_terrain.flatten_targets.append({
			"pos": Vector3.ZERO, "height": NAN,
			"radius": theme.terrain_center_flatten_radius})
	_arena_add(_terrain)
	_terrain.generate()
	_build_door_apron(ax)


## Issue #138 Phase 1: parent a static arena node into the Arena
## container (falls back to the dungeon root if a builder ever runs
## outside _build_arena_from_layout).
func _arena_add(node: Node) -> void:
	if _arena != null:
		_arena.add_child(node)
	else:
		add_child(node)


## The flat floor always reached 3m past the north wall to meet the
## annex corridor floor (see station_annex.gd's floor contract). The
## terrain ends at the arena edge, so the doorway strip gets this apron
## instead: top at y=0, butt-jointed to the terrain edge (flattened to
## y=0 at the door) and to the corridor floor.
func _build_door_apron(ax: float) -> void:
	var half := _layout.arena_half_size()
	var body := StaticBody3D.new()
	body.name = "TerrainDoorApron"
	body.position = Vector3(ax, -0.5, -half - 1.5)
	var size := Vector3(StationAnnex.CORRIDOR_W + 1.0, 1.0, 3.0)
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	col.shape = box
	body.add_child(col)
	var mesh := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = size
	bm.material = _flat_mat(theme.ground_color.darkened(0.35))
	mesh.mesh = bm
	body.add_child(mesh)
	_arena_add(body)


func _build_floor() -> void:
	var size := float(_layout.grid_size) * _layout.cell_size + 6.0
	var body := StaticBody3D.new()
	body.name = "Floor"
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(size, 1.0, size)
	col.shape = box
	col.position.y = -0.5
	body.add_child(col)
	var mesh := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(size, size)
	plane.material = TextureGen.textured_mat(TextureGen.floor_tex(theme.ground_color), size / 8.0)
	mesh.mesh = plane
	body.add_child(mesh)
	_arena_add(body)


## Issue #203 (P3): the arena's play walls, collected
## geometrically. Name-based collection is impossible: only the
## first wall keeps the name "Wall" — the rest carry engine
## @-names from the global auto-name counter, identically in the
## baked scenes (saved from this same build; verified first-hand
## in theme_warlord.tscn: "Wall" + "@StaticBody3D@25/28/31/34").
## A wall is a StaticBody3D arena child holding a long, thin,
## tall box: one horizontal axis is wall-length, the other is
## wall thickness (<= 2.5 m), height >= 3 m. The length bound
## is 8 m, not arena-spanning: the north wall splits around the
## annex doorway and the annex plan's attach range can leave a
## segment as short as ~11.75 m (the shipped warlord bake's
## short segment measures 18.75 m) — while prop-scale collision
## (a few meters at most) stays below the bound. The floor body
## (both axes long), the obstacles body (prop-scale shapes) and
## stall bodies (small) all fall outside the predicate.
static func collect_arena_walls(arena: Node) -> Array:
	var out: Array = []
	if arena == null:
		return out
	for child in arena.get_children():
		var body := child as StaticBody3D
		if body == null:
			continue
		for sub in body.get_children():
			var cs := sub as CollisionShape3D
			if cs == null or not (cs.shape is BoxShape3D):
				continue
			var sz := (cs.shape as BoxShape3D).size
			if maxf(sz.x, sz.z) >= 8.0 and minf(sz.x, sz.z) <= 2.5 \
					and sz.y >= 3.0:
				out.append(body)
				break
	return out


func _build_walls() -> void:
	var half := _layout.arena_half_size()
	var wall_h := 4.0
	var thick := 1.5
	var mat := TextureGen.textured_mat(TextureGen.wall_tex(theme.wall_color), 3.0)
	var walls: Array = [
		[Vector3(0, wall_h * 0.5, half), Vector3(half * 2.0 + thick, wall_h, thick)],
		[Vector3(-half, wall_h * 0.5, 0), Vector3(thick, wall_h, half * 2.0 + thick)],
		[Vector3(half, wall_h * 0.5, 0), Vector3(thick, wall_h, half * 2.0 + thick)],
	]
	# North wall: split around the station annex doorway (issue #2).
	for seg in StationAnnex.north_wall_segments(half, thick, wall_h,
			float(_annex_plan.get("attach_x", 0.0)), StationAnnex.DOOR_W):
		walls.append(seg)
	# Issue #103: on heightmap terrain, drop every wall's bottom 2m so
	# terrain variance can never open a gap underneath (tops unchanged).
	if _terrain != null:
		for data in walls:
			var c: Vector3 = data[0]
			var sz: Vector3 = data[1]
			c.y -= 1.0
			sz.y += 2.0
			data[0] = c
			data[1] = sz
	for data in walls:
		_wall_box(data[0], data[1], mat)


func _wall_box(center: Vector3, size: Vector3, mat: Material) -> void:
	var body := StaticBody3D.new()
	body.name = "Wall"
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = size
	col.shape = box
	body.add_child(col)
	var mesh := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = size
	bm.material = mat
	mesh.mesh = bm
	body.add_child(mesh)
	body.position = center
	_arena_add(body)


func _build_obstacles() -> void:
	var n := _layout.grid_size
	var body := StaticBody3D.new()
	body.name = "Obstacles"
	var shape_count := 0
	# Issue #313 P1 (§1.2 trap 1): interior WALL cells build as
	# solid boxes too — before this extension they were grid
	# logic only (invisible, walk-through), which made authored
	# solid cells (§2's "#") unbuildable. Two carve-outs keep the
	# shipped behavior intact: border cells stay with the
	# perimeter bodies (_build_walls), and WALL cells inside the
	# annex doorway band (rows 0-1 within the plan's own 3.5 m
	# measure of attach_x) stay unbuilt — the doorway mouth the
	# annex plan cleared must not be re-blocked.
	var annex_x := float(_annex_plan.get("attach_x", 0.0))
	for cz in n:
		for cx in n:
			var cell := _layout.grid[_layout.idx(cx, cz)]
			if cell == LevelLayout.WALL:
				if cx == 0 or cz == 0 or cx == n - 1 or cz == n - 1:
					continue
				var cwp := _layout.cell_to_world(cx, cz)
				if cz <= 1 and absf(cwp.x - annex_x) <= 3.5:
					continue
			elif cell != LevelLayout.OBSTACLE:
				continue
			var col := CollisionShape3D.new()
			var box := BoxShape3D.new()
			box.size = Vector3(_layout.cell_size, 3.0, _layout.cell_size)
			col.shape = box
			var wp := _layout.cell_to_world(cx, cz)
			var base_y := 1.5
			if _terrain != null:
				# Base the box at the lowest ground under the cell,
				# sunk 0.3m, so no corner floats or gaps on a slope.
				base_y = _min_ground_height(wp, _layout.cell_size * 0.5) + 1.5 - 0.3
			col.position = Vector3(wp.x, base_y, wp.z)
			body.add_child(col)
			shape_count += 1
	if shape_count > 0:
		_arena_add(body)
	else:
		body.queue_free()


func _build_props() -> void:
	for p in _layout.props:
		var prop_type := str(p.get("type", "rock"))
		var pos: Vector3 = p.get("pos", Vector3.ZERO)
		if _terrain != null:
			# The terrain's carved basins + water plane replace the flat
			# pond discs; everything else seats on the ground height.
			if prop_type == "pond":
				continue
			pos = Vector3(pos.x, _prop_ground_y(p, pos), pos.z)
		var visual: Node3D
		if bool(p.get("obstacle_visual", false)):
			# Obstacle block visual, tinted by the theme, scaled to the block.
			visual = PropBuilder.build(prop_type, float(p.get("scl", 1.0)), {"pos": pos})
			if not visual.has_meta("is_model"):
				_tint_prop(visual, theme.obstacle_color)
		else:
			visual = PropBuilder.build(prop_type, float(p.get("scl", 1.0)), {"pos": pos})
		visual.position = pos
		visual.rotation.y = float(p.get("rot", 0.0))
		_arena_add(visual)


func _tint_prop(node: Node, color: Color) -> void:
	# Recolor placeholder obstacle visuals toward the theme palette.
	for child in node.get_children():
		if child is MeshInstance3D:
			var mi := child as MeshInstance3D
			var m := (mi.material_override as StandardMaterial3D)
			if m != null:
				var tinted := m.duplicate() as StandardMaterial3D
				tinted.albedo_color = tinted.albedo_color.lerp(color, 0.55)
				mi.material_override = tinted
		_tint_prop(child, color)


## Ground Y for a layout prop (issue #103): obstacle block visuals base
## at the lowest ground under the whole block; decorative props sit at
## the ground height of their own position.
func _prop_ground_y(p: Dictionary, pos: Vector3) -> float:
	if bool(p.get("obstacle_visual", false)):
		return _min_ground_height(pos, float(p.get("scl", 1.0)) * _layout.cell_size * 0.5)
	return ground_height_at(pos)


func _build_torches() -> void:
	for pos in _layout.torches:
		var torch := PropBuilder.build("torch", 1.0, {
			"light_color": theme.torch_light_color,
			"light_energy": theme.torch_light_energy,
		})
		# Layout stores flame height (y=1.6); the prop is ground-based.
		# ground_height_at is 0.0 on flat themes — identical placement.
		var base := Vector3(pos.x, ground_height_at(pos), pos.z)
		torch.position = base
		_arena_add(torch)
		for child in torch.get_children():
			if child is OmniLight3D:
				_torch_lights.append(child)
		var sparks := Effects.make_flame()
		sparks.position = base + Vector3(0, 1.95, 0)
		_arena_add(sparks)


# --- Issue #102: fishing + farm plots ---

## Issue #126 Phase 2: the FishingDirector owns all fishing now —
## per-peer sessions on the dungeon, no spot nodes (FishingSpot is
## deleted; layout.fishing_spots remains as pier placement data).
## Built on every theme: validation reads the layout ponds / terrain
## water, which simply never match on dry themes.
const FishingDirectorScript := preload("res://scripts/fishing/fishing_director.gd")

func _build_fishing_director() -> void:
	var director := FishingDirectorScript.new()
	director.name = "FishingDirector"
	add_child(director)


## Issue #185: the Mason's Vault's director + authored chambers.
## Built for the vault theme only (from _build_arena_from_layout);
## the director owns all mechanism state, VaultLayout builds the
## chamber chain and registers every mechanism with it.
const VaultDirectorScript := preload("res://scripts/dungeon/vault_director.gd")
const VaultLayoutScript := preload("res://scripts/dungeon/vault_layout.gd")

func _build_vault() -> void:
	var director := VaultDirectorScript.new()
	director.name = "VaultDirector"
	add_child(director)
	VaultLayoutScript.build(self, director)


## E-interact farm plot nodes from the layout (misty docks only).
func _build_farm_plots() -> void:
	if theme == null or not theme.has_farm_plots:
		return
	var idx := 0
	for pos in _layout.farm_plots:
		var plot := FarmPlot.new()
		plot.name = "FarmPlot_%d" % idx
		plot.plot_index = idx
		plot.position = Vector3(pos.x, ground_height_at(pos), pos.z)
		add_child(plot)
		idx += 1


## E-interact dock merchant (issue #102 Phase 4, misty docks only). One
## merchant per level, placed 3m east of the party spawn (guaranteed floor
## on the spawn clearing; placement is Jesse's call to move).
func _build_dock_merchant() -> void:
	if theme == null or not theme.has_farm_plots:
		return
	if spawn_points.is_empty():
		return
	var merch := DockMerchant.new()
	merch.name = "DockMerchant"
	merch.position = spawn_points[0] + Vector3(3.0, 0.0, 0.0)
	merch.position.y = ground_height_at(merch.position)
	add_child(merch)


# --- Multiplayer save ---

## Save a multiplayer run: collect each peer's state, then write the roster.
## Called by the server on level transition and from the host's pause menu.
func save_multiplayer_run(theme_id: String, level_number: int, level_seed: int) -> void:
	if not multiplayer.is_server():
		return
	# Issue #70: LAN has no saves — skip the departure auto-save.
	if NetworkManager.transport == NetworkManager.Transport.LAN:
		return
	# Jesse 2026-10-11: use scene path, not node existence — stale nodes lie.
	var scene_path := str(get_tree().current_scene.scene_file_path) if get_tree().current_scene != null else ""
	var at_station := scene_path.contains("station")
	var wave_number := 0
	if not at_station:
		wave_number = wave
		if wave_state == WaveState.ACTIVE:
			wave_number = max(0, wave_number - 1)
	# Issue #111 PF Phase 2: start from the loaded dict for this slot
	# (the _save_base pattern) so unknown top-level keys written by a
	# newer build survive this write-back instead of being dropped by
	# a fresh literal. A fresh slot loads {} and behaves exactly like
	# the old literal. Known fields are overwritten below.
	_save_base = SaveManager.load_run(SaveManager.MODE_MP,
		NetworkManager.active_run_slot).duplicate(true)
	_save_base["theme_id"] = theme_id
	_save_base["level_number"] = level_number
	_save_base["seed"] = level_seed
	_save_base["is_multiplayer"] = true
	_save_base["at_station"] = at_station
	_save_base["wave"] = wave_number
	# Issue #201: additive Act 1 axis keys (old builds ignore them;
	# continues read them via act1_step_for_run).
	_save_base["act1_step"] = act1_step
	_save_base["vault_return_theme"] = vault_return_theme
	# Issue #203: the reveal keys ride every run write.
	_save_base["revealed"] = revealed
	_save_base["buildings_cleared"] = buildings_cleared
	_save_base["home_anchor"] = home_anchor
	# Issue #204: the Act 2 record rides every run write.
	if act2_context != "":
		_save_base["act2"] = act2_record()
		_save_base["world_time"] = world_time
	_save_base["host_difficulty"] = NetworkManager.host_difficulty
	_save_base["host_loot_mult"] = NetworkManager.host_loot_mult
	var lobby: Dictionary = (_save_base.get("lobby", {}) as Dictionary).duplicate(true)
	# Findings #3: the stamp records the host's chosen cap
	# (the size the lobby was created at), not the hard max —
	# continue_multiplayer recreates the lobby at this size.
	lobby["max_players"] = NetworkManager.lobby_player_cap
	lobby["lobby_name"] = ("%s's Dungeon" % SteamManager.persona_name) \
		if SteamManager.initialized else "Dungeon"
	# Issue #110 (M-5): persist the lobby visibility so a continued run
	# re-hosts with the same visibility it was started with.
	lobby["visibility"] = NetworkManager.lobby_visibility
	_save_base["lobby"] = lobby
	_save_roster.clear()
	_save_pending.clear()
	_save_slot = NetworkManager.active_run_slot
	# Host's own state first (Jesse 2026-10-10 fix: real Steam ID, not peer ID).
	var me := _my_player()
	if me != null:
		var host_sid := SteamManager.steam_id if SteamManager.initialized else multiplayer.get_unique_id()
		_save_roster.append(_roster_entry(host_sid, multiplayer.get_unique_id(), me))
	# Ask each connected peer for their state.
	for pid in multiplayer.get_peers():
		_save_pending[pid] = true
	if _save_pending.is_empty():
		_write_multiplayer_save()
		return
	rpc("rpc_request_save_state", _save_slot)
	# 3s window, then write with whoever responded.
	await get_tree().create_timer(SAVE_STATE_TIMEOUT).timeout
	_mark_missing_disconnected()
	_write_multiplayer_save()


func _roster_entry(steam_id: int, peer_id: int, player_node: Node) -> Dictionary:
	var rts_faction := -1
	if is_warlord and _rts_manager != null:
		for fid in _rts_manager.faction_peers:
			if int(_rts_manager.faction_peers[fid]) == peer_id:
				rts_faction = int(fid)
				break
	var my_sid := SteamManager.steam_id if SteamManager.initialized else multiplayer.get_unique_id()
	return {
		"steam_id": steam_id,
		"player_name": NetworkManager.member_name(steam_id),
		"class_id": str(player_node.get("class_id")),
		"player_state": player_node.get_state(),
		"rts_faction": rts_faction,
		"is_host": steam_id == my_sid,
	}


func _mark_missing_disconnected() -> void:
	if _save_pending.is_empty():
		return
	# Issue #105 (C-1, CRITICAL): a peer that missed the save-state
	# window must NEVER be filled in from its server-side replica node.
	# Inventory is per-peer authoritative and never replicates, so a
	# replica get_state() is a near-fresh character (xp 0, starter kit)
	# — writing it over the peer's saved entry permanently destroys
	# their earned progression on continue. Instead, carry the
	# previously saved roster entry forward verbatim (keyed by Steam64),
	# the same discipline pick_boarding_state applies on the boarding
	# path. Load the current slot BEFORE _write_multiplayer_save
	# overwrites it.
	var previous: Dictionary = SaveManager.load_run(SaveManager.MODE_MP, _save_slot)
	var prev_roster: Array = previous.get("roster", [])
	for pid in _save_pending:
		# Jesse 2026-10-10 fix: use the mapped Steam ID if we know it.
		var sid: int = int(peer_steam_ids.get(pid, pid))
		var prev := find_roster_entry(prev_roster, sid)
		if not prev.is_empty():
			# Last known-good character survives the missed window.
			_save_roster.append(prev)
			continue
		# No previous entry: store NO state (restore treats an empty
		# player_state as "no restore") with the peer's real class —
		# never a replica capture, never a hardcoded class.
		_save_roster.append({
			"steam_id": sid, "player_name": NetworkManager.member_name(sid),
			"class_id": str(peer_classes.get(pid, "warrior")), "player_state": {},
			"rts_faction": -1, "is_host": false,
		})


func _write_multiplayer_save() -> void:
	# Issue #109 (M-4): read the save being overwritten BEFORE writing
	# and carry its roster forward — the fresh collection covers only
	# currently connected peers, and an absent member must not lose
	# their saved character by missing one save point.
	var previous: Dictionary = SaveManager.load_run(SaveManager.MODE_MP, _save_slot)
	_save_roster = carry_forward_roster(_save_roster, previous.get("roster", []))
	# Issue #111 PF Phase 2: unknown keys on a previous roster entry
	# survive into its fresh replacement (keyed by steam_id; the fresh
	# entry's own fields always win). Absent members' entries already
	# carried forward verbatim above.
	var prev_by_sid := {}
	for e in previous.get("roster", []):
		prev_by_sid[int((e as Dictionary).get("steam_id", 0))] = e
	for entry in _save_roster:
		var prev_e: Dictionary = prev_by_sid.get(int(entry.get("steam_id", 0)), {})
		for k in prev_e.keys():
			if not entry.has(k):
				entry[k] = prev_e[k]
	_save_base["roster"] = _save_roster
	# class_id at top level for backwards compat (host's class).
	if not _save_roster.is_empty():
		_save_base["class_id"] = _save_roster[0].get("class_id", "warrior")
		_save_base["player_state"] = _save_roster[0].get("player_state", {})
	SaveManager.save_run(_save_base, SaveManager.MODE_MP, _save_slot)


@rpc("any_peer", "call_local")
func rpc_request_save_state(slot_index: int) -> void:
	if multiplayer.is_server():
		return
	var me := _my_player()
	if me == null:
		return
	var state := {
		# Jesse 2026-10-10 fix: store the real Steam64 ID, not the peer ID.
		# Peer IDs (1, 2, 3...) are session-scoped; Steam IDs persist across
		# sessions so returning players match their roster seat.
		"steam_id": SteamManager.steam_id if SteamManager.initialized else multiplayer.get_unique_id(),
		"player_name": SteamManager.persona_name if SteamManager.initialized else "Player",
		"class_id": str(me.get("class_id")),
		"player_state": me.get_state(),
		"rts_faction": -1,
		"is_host": false,
	}
	# Steam IDs are the peer IDs — never hardcode server peer 1.
	rpc_id(NetworkManager.server_peer_id, "rpc_submit_save_state", state, slot_index)


@rpc("any_peer")
func rpc_submit_save_state(state: Dictionary, slot_index: int) -> void:
	if not multiplayer.is_server():
		return
	if slot_index != _save_slot:
		return  # stale response from an earlier save; ignore
	var sender := multiplayer.get_remote_sender_id()
	if not _save_pending.has(sender):
		return
	# Issue #108 (M-3): the claimed steam_id is never trusted — bind the
	# submission to the sender's Steam64 from the server's own mapping
	# and reject senders with no server-assigned identity.
	var bound := bind_submitted_state(state, sender, peer_steam_ids)
	if bound.is_empty():
		return
	_save_pending.erase(sender)
	var sid := int(bound["steam_id"])
	# One sender = one roster entry: a resubmission replaces only the
	# sender's own entry, never another player's.
	for i in range(_save_roster.size() - 1, -1, -1):
		if int(_save_roster[i].get("steam_id", 0)) == sid:
			_save_roster.remove_at(i)
	_save_roster.append(bound)


## Issue #290 (procedural items P6, spec §10): build
## portability. A fresh-run joiner (no roster seat) brings
## their mode-independent character record through the
## save-state protocol shape: the server requests it, the
## client submits it, the server binds it to the sender's
## identity and validates it by regeneration. A build the
## server cannot regenerate does not enter; a
## "fresh builds only" lobby refuses a ported build with a
## named message (the player stays, playing fresh).
const FRESH_BUILDS_MSG := "This lobby requires fresh builds only — a ported build can't join."
const BUILD_VERIFY_MSG := "Your build could not be verified and can't join this game."
## One sender = one record: peers whose submission was
## already decided (applied or refused).
var _character_decided: Dictionary = {}


## Issue #291 seam: mark this session's local build as
## ported for the leaderboard details payload. Defensive —
## the var lands with P7; until then this is a no-op.
func _set_local_build_ported(value: bool) -> void:
	var lb := get_node_or_null("/root/Leaderboard")
	if lb != null and "local_build_ported" in lb:
		lb.set("local_build_ported", value)


## Server -> joiner: bring your character record.
@rpc("any_peer", "call_local")
func rpc_request_character_record() -> void:
	if multiplayer.is_server():
		return
	var record := SaveManager.load_character_record(
		NetworkManager.selected_class_id)
	if not CharacterRecord.is_fresh(record):
		_set_local_build_ported(true)
	rpc_id(NetworkManager.server_peer_id,
		"rpc_submit_character_record", record)


@rpc("any_peer")
func rpc_submit_character_record(record: Dictionary) -> void:
	if not multiplayer.is_server():
		return
	_submit_character_record_as(multiplayer.get_remote_sender_id(),
		record)


## The submission treatment, split from its RPC shell so
## tests can drive it with an explicit sender (the #135
## pattern). Returns "" on accept, else the refusal
## message ("" also for an empty/fresh record: nothing to
## port, the fresh spawn stands).
func _submit_character_record_as(sender: int,
		record: Dictionary) -> String:
	if not multiplayer.is_server():
		return "not_server"
	if _character_decided.has(sender):
		return "already_decided"
	_character_decided[sender] = true
	if record.is_empty() or CharacterRecord.is_fresh(record):
		return ""
	# Server-bound identity: the record carries no steam_id
	# claim to trust; the sender IS the identity (the
	# register-time mapping when Steam is up, the peer id on
	# LAN). One sender = one record, enforced above.
	var bound := bind_submitted_state({"record": record}, sender,
		peer_steam_ids)
	var _identity := int(bound.get("steam_id", sender))
	var node := get_player_node(sender)
	var class_id := str(peer_classes.get(sender, ""))
	if node != null:
		class_id = str(node.get("class_id"))
	if NetworkManager.host_fresh_builds_only:
		rpc_id(sender, "character_record_refused", FRESH_BUILDS_MSG)
		return FRESH_BUILDS_MSG
	var check := CharacterRecord.validate_build(record, class_id)
	if not bool(check.get("ok", false)):
		rpc_id(sender, "reject_join", BUILD_VERIFY_MSG)
		return BUILD_VERIFY_MSG
	# Handmade entries whose ItemDB id no longer resolves are
	# dropped and recorded, never silently kept.
	var dropped: Array = check.get("dropped", [])
	if not dropped.is_empty():
		print("[CharacterRecord] dropped unresolvable items for peer %d: %s"
			% [sender, str(dropped)])
		var drop_ids := {}
		for d in dropped:
			drop_ids[str((d as Dictionary).get("id", ""))] = true
		var kept: Array = []
		for e in record.get("inventory", []):
			if e is Dictionary and drop_ids.has(str(e.get("id", ""))) \
					and (e.get("proc", {}) as Dictionary).is_empty():
				continue
			kept.append(e)
		record = record.duplicate(true)
		record["inventory"] = kept
	if node != null:
		var merged := CharacterRecord.merge_build(
			node.get_state(), record)
		node.apply_state(merged)
		rpc_id(sender, "apply_continued_state", merged)
	return ""


## Server -> joiner: your ported build was refused (named
## message); you stay, playing the fresh spawn.
@rpc("any_peer", "call_local")
func character_record_refused(reason: String) -> void:
	_set_local_build_ported(false)
	var hud := get_tree().get_first_node_in_group("hud")
	if hud != null and hud.has_method("toast"):
		hud.toast(reason)


## A player died; the server checks if the whole party wiped.
@rpc("any_peer", "call_local")
func notify_player_died() -> void:
	if not multiplayer.is_server():
		return
	# Issue #102 Phase 4: death wipes the inventory mirror, so the
	# server-side dock ledgers must go too (else phantom farm cash, seeds,
	# bait or fertilizer after respawn).
	var dead_peer := multiplayer.get_remote_sender_id()
	if dead_peer == 0:
		dead_peer = multiplayer.get_unique_id()
	DockEconomy.reset_peer(dead_peer)
	FarmPlot.clear_ledger(dead_peer)
	_death_reset_peers[dead_peer] = true
	# Issue #312 P2: a death shrinks the ASCEND vote's required
	# set (living-only) — the vote re-evaluates on the server.
	NetworkManager.ascend_on_player_died(dead_peer)
	# Defer one frame so the death flag settles.
	await get_tree().process_frame
	check_party_wipe()


# --- Bounty Board hooks (issue #7 Phase 1) ---
# All tracking is server-authoritative. Team goals (Jesse 2026-10-19):
# progress is the party's — one shared dictionary on the server
# (_team_bounty_progress; {bounty_id: count}, -1 = failed). Anyone's
# kills and sales advance it, any player's death fails the team's
# no_death bounties, and a completion pays EVERY player. Each player's
# bounty_progress mirrors the team dictionary for HUD/snapshot display.

## The party's shared bounty progress (server source of truth),
## lazily seeded fresh for the level's bounties.
func _team_progress() -> Dictionary:
	if _team_bounty_progress.is_empty() and _bounty != null:
		_team_bounty_progress = BountySys.new_progress(_bounty.bounties)
	return _team_bounty_progress


## Push the team progress onto every player's bounty_progress (server
## copies directly; clients via rpc so their HUDs show team progress).
func _mirror_team_bounty_progress() -> void:
	for p in get_tree().get_nodes_in_group("players"):
		p.set("bounty_progress", _team_bounty_progress)
	rpc("sync_team_bounty_progress", _team_bounty_progress)


## Client side of the team-progress mirror: adopt the team's progress
## for display on every local player node.
@rpc("any_peer", "call_local")
func sync_team_bounty_progress(progress: Dictionary) -> void:
	if multiplayer.is_server():
		return
	for p in get_tree().get_nodes_in_group("players"):
		p.set("bounty_progress", progress.duplicate())


@rpc("any_peer", "call_local")
func sync_bounties(bounty_list: Array) -> void:
	if _bounty == null:
		_bounty = BountySys.new()
		_bounty.name = "BountySystem"
		_bounty.add_to_group("bounty_system")
		add_child(_bounty)
	_bounty.bounties = bounty_list
	if multiplayer.is_server():
		_team_bounty_progress = BountySys.new_progress(bounty_list)
	for p in get_tree().get_nodes_in_group("players"):
		p.set("bounty_progress", BountySys.new_progress(bounty_list))


## Mob death hook (called from Mob._drop_and_reward, server only).
## Team goals: the kill advances the PARTY's progress, whoever made it.
func notify_bounty_kill(peer_id: int, mob_id: String, is_elite: bool) -> void:
	if not multiplayer.is_server():
		return
	if _bounty == null:
		return
	var done: Array = BountySys.record_kill(_team_progress(), _bounty.bounties, mob_id, is_elite)
	_mirror_team_bounty_progress()
	for b in done:
		_pay_bounty_team(b)


## Player death hook: team goals — ANY player's death fails the
## team's no_death bounties. Clients route through the server; the
## server calls bounty_death_local.
@rpc("any_peer", "call_local")
func notify_bounty_death() -> void:
	if not multiplayer.is_server():
		return
	var peer_id := multiplayer.get_remote_sender_id()
	if peer_id <= 0:
		return
	_bounty_fail_no_death(peer_id)


func bounty_death_local(peer_id: int) -> void:
	if not multiplayer.is_server():
		return
	_bounty_fail_no_death(peer_id)


func _bounty_fail_no_death(peer_id: int) -> void:
	if _bounty == null:
		return
	BountySys.record_death(_team_progress(), _bounty.bounties)
	_mirror_team_bounty_progress()


## Checkout hook: cash bounties progress on the sale total — the
## team's total, whoever made the sale.
func notify_bounty_checkout(peer_id: int, earned: int) -> void:
	if not multiplayer.is_server():
		return
	if _bounty == null or earned <= 0:
		return
	var done: Array = BountySys.record_checkout(_team_progress(), _bounty.bounties, earned)
	_mirror_team_bounty_progress()
	for b in done:
		_pay_bounty_team(b)


## Level-clear hook: surviving no_death bounties complete and pay out.
func _bounty_level_cleared() -> void:
	if not multiplayer.is_server():
		return
	if _bounty == null:
		return
	var done: Array = BountySys.record_level_cleared(_team_progress(), _bounty.bounties)
	_mirror_team_bounty_progress()
	for b in done:
		_pay_bounty_team(b)


## Team payout: bonus cash and XP to EVERY player (server grants on
## each player's server copy; feedback rpc'd to each owner), then
## feed SaveManager.check_achievements() so bounties drive
## achievements. The cash-earned stat is counted once per completion
## (it tracks the host profile's earnings, not per-recipient sums).
func _pay_bounty_team(bounty: Dictionary) -> void:
	var cash := int(bounty["cash_reward"])
	var xp := int(bounty["xp_reward"])
	SaveManager.add_cash_earned(cash)
	var new_unlocks: Array = SaveManager.check_achievements()
	for p in get_tree().get_nodes_in_group("players"):
		var peer_id := int(p.get_multiplayer_authority())
		p.set("supermarket_cash", int(p.get("supermarket_cash")) + cash)
		p.rpc_id(peer_id, "gain_xp", xp, false)
		p.rpc_id(peer_id, "show_bounty_complete", str(bounty["name"]), cash, xp)
		if not new_unlocks.is_empty():
			p.rpc_id(peer_id, "show_achievement_unlock", new_unlocks)


## If all connected players are dead, the run is over: clear the save.
func check_party_wipe() -> void:
	if not multiplayer.is_server():
		return
	if multiplayer.get_peers().is_empty():
		return  # solo handled in player.die()
	var connected := {}
	for pid in multiplayer.get_peers():
		connected[int(pid)] = true
	connected[multiplayer.get_unique_id()] = true
	for n in get_tree().get_nodes_in_group("players"):
		var p := n as Player
		# Only count connected players; disconnected don't block the wipe.
		if p != null and connected.has(p.get_multiplayer_authority()):
			if bool(p.get("alive")):
				return  # someone's still standing
	# Issue #205 (Jesse's Act 2 ruling): death inside a
	# building is a party transfer to that building's
	# ground floor — never a run erasure.
	if floor_active():
		rpc("announce_text",
			"The party is thrown back to the ground floor.")
		NetworkManager.rpc("load_floor", floor_key, 0, false)
		return
	SaveManager.clear_run(SaveManager.MODE_MP, NetworkManager.active_run_slot)
	rpc("announce_text", "Party wiped! The run has been erased.")
