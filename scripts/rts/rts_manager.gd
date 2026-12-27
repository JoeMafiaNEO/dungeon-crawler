extends Node
## RTSManager: core of the Warlord's Domain level.
## Tracks factions, resources, ages, population, and win detection.
## Each player is a faction. Solo gets an AI warlord opponent.

class_name RTSManager

signal resources_changed(faction: int)
signal age_changed(faction: int, new_age: int)
signal faction_eliminated(faction: int)
signal winner_declared(faction: int)

const AGES := ["Settlement", "Fortress", "Empire"]
const AGE_COSTS := [
	{"wood": 0, "food": 0, "gold": 0, "stone": 0},       # Settlement (start)
	{"wood": 300, "food": 300, "gold": 0, "stone": 100},   # Fortress
	{"wood": 600, "food": 600, "gold": 400, "stone": 300}, # Empire
]
const POP_CAPS := [30, 45, 60]
const GATHER_BONUS := [1.0, 1.25, 1.5] # Per age.

## Faction colors (Jesse 2026-10-10): unique per faction so units/buildings
## are visually distinct. Code-generated (no art assets). 12 entries for the
## 12-player cap; wraps if more ever exist.
const FACTION_COLORS: Array[Color] = [
	Color(0.90, 0.20, 0.20), # red
	Color(0.20, 0.40, 0.90), # blue
	Color(0.20, 0.80, 0.30), # green
	Color(0.95, 0.85, 0.20), # yellow
	Color(0.60, 0.30, 0.85), # purple
	Color(0.95, 0.55, 0.15), # orange
	Color(0.20, 0.85, 0.85), # cyan
	Color(0.95, 0.40, 0.65), # pink
	Color(0.90, 0.90, 0.90), # white
	Color(0.55, 0.35, 0.20), # brown
	Color(0.60, 0.90, 0.20), # lime
	Color(0.20, 0.60, 0.55), # teal
]


static func faction_color(faction_id: int) -> Color:
	return FACTION_COLORS[abs(faction_id) % FACTION_COLORS.size()]

const UNIT_COSTS := {
	"villager": {"wood": 0, "food": 50, "gold": 0, "stone": 0},
	"spearman": {"wood": 0, "food": 60, "gold": 20, "stone": 0},
	"archer": {"wood": 50, "food": 40, "gold": 0, "stone": 0},
	"knight": {"wood": 0, "food": 100, "gold": 80, "stone": 0},
	"trade_cart": {"wood": 100, "food": 0, "gold": 0, "stone": 0},
	"catapult": {"wood": 150, "food": 0, "gold": 0, "stone": 100},
	"ram": {"wood": 200, "food": 0, "gold": 0, "stone": 50},
	"monk": {"wood": 0, "food": 0, "gold": 100, "stone": 0},
	"fishing_ship": {"wood": 100, "food": 0, "gold": 0, "stone": 0},
	"war_galley": {"wood": 150, "food": 0, "gold": 50, "stone": 0},
	# Issue #297 (F5): civ-unique units (civ-gated in queue_unit).
	"legionary": {"wood": 0, "food": 70, "gold": 30, "stone": 0},
	"ranger": {"wood": 60, "food": 50, "gold": 0, "stone": 0},
	"spellblade": {"wood": 0, "food": 110, "gold": 100, "stone": 0},
	"golem_engineer": {"wood": 0, "food": 60, "gold": 40, "stone": 60},
	# Issue #298 (F6): troop type expansion (Jesse tuning calls).
	"swordsman": {"wood": 0, "food": 70, "gold": 20, "stone": 0},
	"pikeman": {"wood": 30, "food": 60, "gold": 0, "stone": 0},
	"berserker": {"wood": 0, "food": 60, "gold": 40, "stone": 0},
	"crossbowman": {"wood": 60, "food": 0, "gold": 40, "stone": 0},
	"javelin_thrower": {"wood": 40, "food": 40, "gold": 0, "stone": 0},
	"ballista": {"wood": 120, "food": 0, "gold": 50, "stone": 0},
	"scout_cavalry": {"wood": 0, "food": 60, "gold": 30, "stone": 0},
	"lancer": {"wood": 0, "food": 90, "gold": 70, "stone": 0},
	"medic": {"wood": 0, "food": 50, "gold": 75, "stone": 0},
	"standard_bearer": {"wood": 0, "food": 50, "gold": 50, "stone": 0},
	"engineer": {"wood": 50, "food": 50, "gold": 0, "stone": 0},
	"trebuchet": {"wood": 200, "food": 0, "gold": 100, "stone": 0},
	"siege_tower": {"wood": 200, "food": 0, "gold": 0, "stone": 50},
	"transport_ship": {"wood": 150, "food": 0, "gold": 0, "stone": 0},
	"fire_ship": {"wood": 150, "food": 0, "gold": 50, "stone": 0},
	"war_hound": {"wood": 0, "food": 40, "gold": 0, "stone": 0},
	"battle_mage": {"wood": 0, "food": 50, "gold": 125, "stone": 0},
}
const BUILDING_COSTS := {
	"town_hall": {"wood": 400, "food": 0, "gold": 0, "stone": 200},
	"house": {"wood": 300, "food": 0, "gold": 0, "stone": 0},
	"barracks": {"wood": 150, "food": 0, "gold": 0, "stone": 0},
	"archery_range": {"wood": 150, "food": 0, "gold": 0, "stone": 0},
	"market": {"wood": 200, "food": 0, "gold": 0, "stone": 50},
	"siege_workshop": {"wood": 250, "food": 0, "gold": 0, "stone": 150},
	"monastery": {"wood": 200, "food": 0, "gold": 100, "stone": 100},
	"dock": {"wood": 200, "food": 0, "gold": 0, "stone": 0},
	"tower": {"wood": 0, "food": 0, "gold": 0, "stone": 100},
	# Issue #297 (F5): civ-unique buildings (civ-gated construction;
	# each hosts its civ's techs).
	"bastion": {"wood": 0, "food": 0, "gold": 50, "stone": 200},
	"hideout": {"wood": 100, "food": 0, "gold": 0, "stone": 0},
	"spire": {"wood": 100, "food": 0, "gold": 150, "stone": 100},
	"guild_hall": {"wood": 200, "food": 0, "gold": 50, "stone": 100},
	# Issue #305 F1: civ farms (civ-gated construction).
	"legion_fields": {"wood": 150, "food": 0, "gold": 0, "stone": 0},
	"bloodroot_hollow": {"wood": 100, "food": 0, "gold": 50, "stone": 0},
	"aether_orchard": {"wood": 100, "food": 0, "gold": 100, "stone": 0},
	"granary_engine": {"wood": 150, "food": 0, "gold": 0, "stone": 100},
}

# faction_id -> {resources: {wood, food, gold}, age: int, civ: CivData, alive: bool}
var factions: Dictionary = {}
## Jesse 2026-10-11: spatial hash grid for unit neighborhood queries.
var spatial_hash: RTSSpatialHash = null
# Jesse 2026-10-11: batched network sync (replaces per-unit 12Hz RPCs).
var _sync_tick := 0.0
const SYNC_INTERVAL := 0.12  # ~8Hz
# Jesse 2026-10-11: active squads for adaptive squad movement.
var squads: Array = []
# faction_id -> peer_id (for players). AI factions have peer_id = -1.
var faction_peers: Dictionary = {}
## Deterministic network IDs for RTS entities (Jesse 2026-10-10: units/buildings
## used Godot's @ClassName@N auto-naming — a global monotonic counter — so client
## and server node paths diverged and client order RPCs missed. Server allocates
## an ID per entity and passes it in the spawn RPC; clients name their copy
## identically. Clients never allocate.)
var _next_unit_id := 1
var _next_building_id := 1
var _next_node_id := 1


## Server-side: allocate a deterministic unit ID. Clients must use the ID from
## the spawn RPC, never allocate.
func alloc_unit_id() -> int:
	_next_unit_id += 1
	return _next_unit_id - 1


## Server-side: allocate a deterministic building ID.
func alloc_building_id() -> int:
	_next_building_id += 1
	return _next_building_id - 1


## Server-side: allocate a deterministic resource-node ID.
func alloc_node_id() -> int:
	_next_node_id += 1
	return _next_node_id - 1
# Additive instrumentation for the balance sim harness. Never affects gameplay:
# faction_id -> {"units_trained": {type: count}, "conversions": int,
#                "trade_deliveries": int, "trade_gold": int, "fish_food": int}
var sim_stats: Dictionary = {}


## Bump a sim-harness counter (no-op if the faction isn't tracked).
func sim_bump(faction_id: int, key: String, amount: int = 1, subkey: String = "") -> void:
	var s: Dictionary = sim_stats.get(faction_id, {})
	if s.is_empty():
		return
	if subkey != "":
		var d: Dictionary = s.get(key, {})
		d[subkey] = int(d.get(subkey, 0)) + amount
		s[key] = d
	else:
		s[key] = int(s.get(key, 0)) + amount


## Issue #266 (standalone Warlord, P1): the match_host seam. The scene node
## that owns this manager — the dungeon in the dungeon loop, the match
## controller in a standalone match. Consumers that used to reach the
## dungeon through the "dungeon" group resolve through here instead; when
## match_host is null the legacy group lookup applies, so dungeon behavior
## is unchanged.
var match_host: Node = null


func host_node() -> Node:
	if match_host != null and is_instance_valid(match_host):
		return match_host
	return get_tree().get_first_node_in_group("dungeon")


## Ground height at a position, from the host's terrain (0.0 on the
## dungeon's flat floor — identical behavior there).
func host_ground_height(pos: Vector3) -> float:
	var host := host_node()
	if host != null and host.has_method("ground_height_at"):
		return float(host.call("ground_height_at", pos))
	return 0.0


## Water test at a position, from the host (river band in the dungeon,
## map ponds in a standalone match).
func host_is_on_water(pos: Vector3) -> bool:
	var host := host_node()
	if host != null and host.has_method("is_on_water"):
		return bool(host.call("is_on_water", pos))
	return false


## Issue #266: per-faction match stats + timeline for a standalone match
## (spec §3.7). Server-side only; recorded at the same sites that bump
## sim_stats (plus new kill/loss hooks). sim_stats itself is untouched —
## stat 12 (trade/conversions/fish) is mirrored from sim_stats at results
## time, not re-recorded. Every record function no-ops unless a match is
## in progress (the faction was zeroed by match_begin), so dungeon play
## is unaffected.
var match_stats: Dictionary = {}
var match_timeline: Array = []
var match_clock_sec: float = 0.0
var match_eliminations: Array = []
var match_last_killer: Dictionary = {}
var match_first_blood_done: bool = false


func _match_stat(faction_id: int) -> Dictionary:
	return match_stats.get(faction_id, {})


## Zero every §3.7 stat for the match's factions and open the timeline.
## Server-only; the controller calls this once at launch.
func match_begin(faction_ids: Array) -> void:
	if not multiplayer.is_server():
		return
	match_stats = {}
	match_timeline = []
	match_clock_sec = 0.0
	match_eliminations = []
	match_last_killer = {}
	match_first_blood_done = false
	var facs: Array = []
	for fid in faction_ids:
		var id := int(fid)
		match_stats[id] = {
			"units_trained": {}, "units_killed": 0, "units_lost": 0,
			"buildings_built": 0, "buildings_destroyed": 0, "buildings_lost": 0,
			"resources_gathered": {"wood": 0, "food": 0, "gold": 0, "stone": 0},
			"ages": [], "peak_population": 0, "peak_military": 0,
		}
		facs.append({"faction": id, "color": faction_color(id).to_html(false)})
	match_timeline.append({"event": "match_start", "t": 0.0, "factions": facs})


func record_unit_trained(faction_id: int, unit_type: String) -> void:
	if not multiplayer.is_server():
		return
	var s := _match_stat(faction_id)
	if s.is_empty():
		return
	var trained: Dictionary = s.get("units_trained", {})
	trained[unit_type] = int(trained.get(unit_type, 0)) + 1
	s["units_trained"] = trained
	match_sample_peaks()


## Killer -1 = unknown, no kill credit. The first credited kill of the
## match emits the first_blood timeline event once.
func record_unit_killed(victim_faction: int, killer_faction: int) -> void:
	if not multiplayer.is_server():
		return
	var s := _match_stat(victim_faction)
	if s.is_empty():
		return
	s["units_lost"] = int(s.get("units_lost", 0)) + 1
	if killer_faction >= 0:
		match_last_killer[victim_faction] = killer_faction
		var k := _match_stat(killer_faction)
		if not k.is_empty():
			k["units_killed"] = int(k.get("units_killed", 0)) + 1
		if not match_first_blood_done:
			match_first_blood_done = true
			match_timeline.append({"event": "first_blood", "t": match_clock_sec,
				"killer": killer_faction, "victim": victim_faction})
	match_sample_peaks()


func record_building_built(faction_id: int, _btype: String) -> void:
	if not multiplayer.is_server():
		return
	var s := _match_stat(faction_id)
	if s.is_empty():
		return
	s["buildings_built"] = int(s.get("buildings_built", 0)) + 1


func record_building_destroyed(victim_faction: int, killer_faction: int, btype: String) -> void:
	if not multiplayer.is_server():
		return
	var s := _match_stat(victim_faction)
	if s.is_empty():
		return
	s["buildings_lost"] = int(s.get("buildings_lost", 0)) + 1
	if killer_faction >= 0:
		match_last_killer[victim_faction] = killer_faction
		var k := _match_stat(killer_faction)
		if not k.is_empty():
			k["buildings_destroyed"] = int(k.get("buildings_destroyed", 0)) + 1
	if btype == "town_hall":
		var ev := {"event": "town_hall_destroyed", "t": match_clock_sec, "faction": victim_faction}
		if killer_faction >= 0:
			ev["by"] = killer_faction
		match_timeline.append(ev)


func record_resource_gathered(faction_id: int, res_type: String, amount: int) -> void:
	if not multiplayer.is_server():
		return
	var s := _match_stat(faction_id)
	if s.is_empty():
		return
	var gathered: Dictionary = s.get("resources_gathered", {})
	if not gathered.has(res_type):
		return
	gathered[res_type] = int(gathered.get(res_type, 0)) + amount
	s["resources_gathered"] = gathered


func record_age_up(faction_id: int, new_age: int) -> void:
	if not multiplayer.is_server():
		return
	var s := _match_stat(faction_id)
	if s.is_empty():
		return
	var ages: Array = s.get("ages", [])
	ages.append({"age": new_age, "t": match_clock_sec})
	s["ages"] = ages
	# Issue #276: spec §3.7 pins age_up in the timeline
	# event set (t, faction, age reached); the renderer
	# case existed but nothing emitted it.
	match_timeline.append({"event": "age_up",
		"t": match_clock_sec, "faction": faction_id,
		"age": new_age})


## A conversion counts as "lost" for the victim and never as a kill
## (gate ruling); the converter's conversions mirror lives in sim_stats
## and is read at results time, not re-recorded here.
func record_conversion(from_faction: int, _to_faction: int) -> void:
	if not multiplayer.is_server():
		return
	var s := _match_stat(from_faction)
	if s.is_empty():
		return
	s["units_lost"] = int(s.get("units_lost", 0)) + 1
	match_sample_peaks()


## Census living units per faction; update peak population / peak military.
func match_sample_peaks() -> void:
	if match_stats.is_empty():
		return
	var pop := {}
	var mil := {}
	for fid in match_stats:
		pop[fid] = 0
		mil[fid] = 0
	for n in get_tree().get_nodes_in_group("rts_units"):
		var u := n as RTSUnit
		if u == null or not u.alive:
			continue
		if not pop.has(u.faction):
			continue
		pop[u.faction] = int(pop[u.faction]) + 1
		if u.unit_type != "villager":
			mil[u.faction] = int(mil[u.faction]) + 1
	for fid in match_stats:
		var s: Dictionary = match_stats[fid]
		s["peak_population"] = maxi(int(s.get("peak_population", 0)), int(pop[fid]))
		s["peak_military"] = maxi(int(s.get("peak_military", 0)), int(mil[fid]))


## Build the §3.7 results payload: placements, per-faction stats (stat 12
## mirrored from sim_stats), timeline + match_end. Winner -1 is the
## mutual-wipe draw (the controller's path): placements are the reverse
## elimination order starting at 1.
func match_results(winner_faction: int) -> Dictionary:
	var placements: Array = []
	if winner_faction >= 0:
		placements.append({"faction": winner_faction, "placement": 1})
		# Issue #315 P3: the winner's surviving teammates are
		# co-winners and place 1st alongside — without a row
		# here they would vanish from the results table
		# entirely. Pre-P3 the winner was always the sole
		# survivor, so this set was empty by construction and
		# FFA payloads are unchanged.
		for fid in match_stats:
			var fi := int(fid)
			if fi == winner_faction or match_eliminations.has(fi):
				continue
			var frec: Dictionary = factions.get(fi, {})
			if bool(frec.get("alive", false)) \
					and faction_team(fi) == faction_team(winner_faction):
				placements.append({"faction": fi, "placement": 1})
	var elim_rev := match_eliminations.duplicate()
	elim_rev.reverse()
	var place := 2 if winner_faction >= 0 else 1
	for fid in elim_rev:
		if int(fid) == winner_faction:
			continue
		placements.append({"faction": int(fid), "placement": place})
		place += 1
	var stats := {}
	for fid in match_stats:
		var s: Dictionary = (match_stats[fid] as Dictionary).duplicate(true)
		var sim: Dictionary = sim_stats.get(fid, {})
		s["trade_deliveries"] = int(sim.get("trade_deliveries", 0))
		s["trade_gold"] = int(sim.get("trade_gold", 0))
		s["conversions"] = int(sim.get("conversions", 0))
		s["fish_food"] = int(sim.get("fish_food", 0))
		stats[fid] = s
	# Issue #315 P3: team grouping rides ALONGSIDE the per-faction
	# payload (extended, never replaced — FFA consumers read the
	# same shape as before). "teams" maps each effective team key
	# to its faction ids (FFA: one single-faction group each);
	# "faction_teams" maps each faction to its raw team number
	# (0 = FFA); "winner_team" is the winning faction's raw team
	# number (0 for an FFA win or the draw).
	var teams := {}
	var faction_teams := {}
	for fid in factions:
		var fi := int(fid)
		faction_teams[fi] = get_team(fi)
		var key := faction_team(fi)
		if not teams.has(key):
			teams[key] = []
		(teams[key] as Array).append(fi)
	var winner_team := 0
	if winner_faction >= 0:
		winner_team = get_team(winner_faction)
	var tl := match_timeline.duplicate()
	tl.append({"event": "match_end", "t": match_clock_sec,
		"winner": winner_faction, "winner_team": winner_team})
	return {"winner": winner_faction, "duration_sec": match_clock_sec,
		"placements": placements, "stats": stats, "timeline": tl,
		"winner_team": winner_team, "teams": teams,
		"faction_teams": faction_teams}


func _ready() -> void:
	add_to_group("rts_manager")
	# Jesse 2026-10-11: spatial hash for O(1) neighborhood lookups.
	spatial_hash = RTSSpatialHash.new()


func _process(delta: float) -> void:
	# Jesse 2026-10-11: batched army sync. Server collects all unit
	# transforms per faction and sends ONE rpc per faction per tick,
	# instead of each unit rpc'ing individually at 12Hz.
	if not multiplayer.is_server():
		return
	_sync_tick += delta
	if _sync_tick < SYNC_INTERVAL:
		return
	_sync_tick = 0.0
	_broadcast_army_sync()
	# Jesse 2026-10-11: check squads for combat/dissolution.
	_update_squads()


## Jesse 2026-10-11: squad management.
@rpc("any_peer", "call_local")
func rpc_order_move_squad(unit_ids: Array, target: Vector3) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		# Server-authority (bug sweep 2026-10-13): a remote peer may only
		# move units of factions it owns — mirrors RTSUnit._owns_me().
		# Previously any client could order ANY player's squad by id.
		# Local calls (sender 0: server itself, AI) skip the filter.
		var wanted := {}
		for id in unit_ids:
			wanted[int(id)] = true
		var owned: Array = []
		for n in get_tree().get_nodes_in_group("rts_units"):
			var u := n as RTSUnit
			if u != null and wanted.has(u.unit_id):
				var owner := int(faction_peers.get(u.faction, -2))
				if owner == sender or owner == -1:
					owned.append(u.unit_id)
		unit_ids = owned
		if unit_ids.is_empty():
			return
	order_move_squad(unit_ids, target)


## Issue #294 (spec §2.3): the batched squad move gains a
## queued form. Each unit queues a squad_move entry under a
## shared token; formation slots recompute on execution —
## when every alive member reaches the entry, the squads
## form then (order_move_squad), not at queue time.
var _squad_queue: Dictionary = {}
var _squad_queue_next := 1


@rpc("any_peer", "call_local")
func rpc_queue_move_squad(unit_ids: Array, target: Vector3) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var wanted := {}
		for id in unit_ids:
			wanted[int(id)] = true
		var owned: Array = []
		for n in get_tree().get_nodes_in_group("rts_units"):
			var u := n as RTSUnit
			if u != null and wanted.has(u.unit_id):
				var owner := int(faction_peers.get(u.faction, -2))
				if owner == sender or owner == -1:
					owned.append(u.unit_id)
		unit_ids = owned
		if unit_ids.is_empty():
			return
	queue_move_squad(unit_ids, target)


func queue_move_squad(unit_ids: Array, target: Vector3) -> void:
	var token := _squad_queue_next
	_squad_queue_next += 1
	_squad_queue[token] = {"ids": unit_ids.duplicate(),
		"target": target}
	var id_set := {}
	for id in unit_ids:
		id_set[int(id)] = true
	for n in get_tree().get_nodes_in_group("rts_units"):
		var u := n as RTSUnit
		if u != null and id_set.has(u.unit_id) \
				and u.has_method("queue_order"):
			u.call("queue_order", {"kind": "squad_move",
				"pos": target, "target": null, "token": token})


## A member reached its squad_move entry. Forms the squads
## once every alive member is at the entry (dead or
## re-tasked members are excluded by recount). Returns 1
## when formed (the manager discharged every member's entry,
## preserving orders queued after it), 0 while waiting, -1
## when the token is gone (caller pops its own entry).
func squad_move_ready(token: int, unit: Node) -> int:
	if not _squad_queue.has(token):
		return -1
	var rec: Dictionary = _squad_queue[token]
	var id_set := {}
	for id in rec["ids"]:
		id_set[int(id)] = true
	var ready_ids: Array = []
	for n in get_tree().get_nodes_in_group("rts_units"):
		var u := n as RTSUnit
		if u == null or not id_set.has(u.unit_id):
			continue
		if not bool(u.get("alive")):
			continue
		var q: Array = u.get("_order_queue")
		if q.is_empty() or str((q[0] as Dictionary) \
				.get("kind", "")) != "squad_move" \
				or int((q[0] as Dictionary).get("token", -1)) != token:
			continue  # re-tasked: excluded from the formation
		# Head entry + idle slots = actually reached it (a
		# member still executing a prior order has the entry
		# at head but has not arrived).
		if u.has_method("_slots_idle") \
				and not bool(u.call("_slots_idle")):
			continue
		ready_ids.append(u.unit_id)
	# Every alive, still-queued member must be at the head;
	# members whose entry is not yet head keep us waiting.
	for n in get_tree().get_nodes_in_group("rts_units"):
		var u := n as RTSUnit
		if u == null or not id_set.has(u.unit_id):
			continue
		if not bool(u.get("alive")):
			continue
		var q: Array = u.get("_order_queue")
		for entry in q:
			if str((entry as Dictionary).get("kind", "")) \
					== "squad_move" \
					and int((entry as Dictionary) \
						.get("token", -1)) == token \
					and not ready_ids.has(u.unit_id):
				return 0  # a member is still en route
	_squad_queue.erase(token)
	# Discharge each member's entry, preserving orders queued
	# after it (formation execution is not a plain order and
	# must not replace the rest of the queue).
	var tails := {}
	for n in get_tree().get_nodes_in_group("rts_units"):
		var u := n as RTSUnit
		if u != null and ready_ids.has(u.unit_id):
			var q: Array = u.get("_order_queue")
			if not q.is_empty():
				q.pop_front()
			tails[u.unit_id] = q.duplicate()
			q.clear()
	order_move_squad(ready_ids, rec["target"])
	for n in get_tree().get_nodes_in_group("rts_units"):
		var u := n as RTSUnit
		if u != null and tails.has(u.unit_id):
			var q: Array = u.get("_order_queue")
			q.append_array(tails[u.unit_id])
			u.call("_refresh_queue_markers")
	return 1


func order_move_squad(unit_ids: Array, target: Vector3) -> void:
	# Resolve IDs to units.
	# Jesse 2026-10-12: was O(n*m) — `id in unit_ids` linear-scanned the
	# whole order array per unit (~550ms for 1500 units). Dictionary set
	# makes it O(n), plus typed unit_id access instead of .get().
	var id_set := {}
	for id in unit_ids:
		id_set[int(id)] = true
	var units: Array = []
	for n in get_tree().get_nodes_in_group("rts_units"):
		var u := n as RTSUnit
		if u != null and id_set.has(u.unit_id):
			units.append(u)
	# Issue #116: dissolve-before-repartition. Any squad already covering
	# these units must retire before new squads form, or every repeated
	# move order appends fresh squads while the stale ones stay registered
	# for the rest of the session (probe: 5 re-issues grew 3 -> 18).
	# Lossless: dissolve() leaves members' current orders intact, and the
	# partition below (or the individual-order path) re-issues from here.
	dissolve_squads_for(units)
	var new_squads: Array = RTSSquad.partition(units)
	if new_squads.is_empty():
		# Under threshold: individual orders.
		for u in units:
			if u.has_method("order_move"):
				var offset := Vector3(randf_range(-1, 1), 0, randf_range(-1, 1))
				u.order_move(target + offset)
	else:
		# Form squads.
		for s in new_squads:
			(s as RTSSquad).set_target(target)
			squads.append(s)


func _update_squads() -> void:
	var to_remove: Array = []
	for s in squads:
		var squad := s as RTSSquad
		if not squad.is_valid():
			to_remove.append(s)
		elif squad.check_combat(self):
			# Combat: dissolve, units fight individually.
			squad.dissolve()
			to_remove.append(s)
	for s in to_remove:
		squads.erase(s)


func dissolve_squads_for(units: Array) -> void:
	## Call when units are deselected or given individual orders.
	var to_remove: Array = []
	for s in squads:
		var squad := s as RTSSquad
		for u in units:
			if u in squad.units:
				squad.dissolve()
				to_remove.append(s)
				break
	for s in to_remove:
		squads.erase(s)


## Issue #178: the packing half of _broadcast_army_sync, extracted
## into a value-returning helper so the suite can drive the site
## directly. Gathers all living units by faction into packed
## per-faction payloads.
func _pack_army_sync() -> Dictionary:
	var by_faction: Dictionary = {}
	for n in get_tree().get_nodes_in_group("rts_units"):
		# Jesse 2026-10-12: typed access instead of .get() (see unit.gd).
		var u := n as RTSUnit
		if u == null or not u.alive:
			continue
		var f := u.faction
		if not by_faction.has(f):
			by_faction[f] = {"ids": PackedInt32Array(), "pos": PackedVector3Array(),
				"rot": PackedFloat32Array(), "hp": PackedFloat32Array()}
		var d: Dictionary = by_faction[f]
		# Write-back accumulation: packed arrays are VALUE types,
		# so each array is fetched into a local, appended, and
		# stored back. Appending through the Dictionary indexer
		# (the old form) grew a throwaway copy and every payload
		# shipped empty — replicas never moved (issue #178).
		var ids: PackedInt32Array = d["ids"]
		ids.append(u.unit_id)
		d["ids"] = ids
		var pos: PackedVector3Array = d["pos"]
		pos.append(u.global_position)
		d["pos"] = pos
		var rot: PackedFloat32Array = d["rot"]
		rot.append(u.rotation.y)
		d["rot"] = rot
		var hp: PackedFloat32Array = d["hp"]
		hp.append(u.hp)
		d["hp"] = hp
	return by_faction


## Gather all living units by faction and broadcast packed transforms.
func _broadcast_army_sync() -> void:
	var by_faction := _pack_army_sync()
	for f in by_faction:
		rpc("client_sync_army", f, by_faction[f])


## Runtime NetworkManager lookup (the unit.gd pattern — this
## script sits in compile chains where the autoload
## identifier does not resolve at compile time).
func _network_manager() -> Node:
	var loop := Engine.get_main_loop() as SceneTree
	if loop != null:
		return loop.root.get_node_or_null("NetworkManager")
	return null


@rpc("any_peer", "unreliable")
func client_sync_army(faction_id: int, data: Dictionary) -> void:
	if multiplayer.is_server():
		return
	# Issue #165 Part B (D7): server-origin guard — replica-
	# consistency hygiene, not an authoritative-state guard
	# (the server returns above before any write, so this
	# writer reaches client replicas only). Only the server's
	# own sync tick may write them; any other sender is
	# refused and logged. The server peer is resolved through
	# the runtime lookup (this script sits in early compile
	# chains where the autoload identifier does not resolve).
	var sender := multiplayer.get_remote_sender_id()
	var nm := _network_manager()
	var server_peer := int(nm.get("server_peer_id")) if nm != null else 1
	if sender != 0 and sender != server_peer:
		push_warning("[D7] refused army sync from non-server peer %d" % sender)
		return
	# Build a quick id->unit map for this faction.
	var units := {}
	for n in get_tree().get_nodes_in_group("rts_units"):
		if int(n.get("faction")) == faction_id:
			units[int(n.get("unit_id"))] = n
	var ids: PackedInt32Array = data["ids"]
	var pos: PackedVector3Array = data["pos"]
	var rot: PackedFloat32Array = data["rot"]
	var hp: PackedFloat32Array = data["hp"]
	for i in ids.size():
		var u = units.get(ids[i])
		if u != null and is_instance_valid(u):
			(u as Node3D).global_position = pos[i]
			(u as Node3D).rotation.y = rot[i]
			u.set("hp", hp[i])
			if u.has_method("_update_hp_bar"):
				u.call("_update_hp_bar")


## Issue #297 (F5): civ_id is the standalone civ pick (pick-derived
## registration, standalone only). Empty = class-mapped derivation,
## byte-identical to before — Warlord's Domain never passes a pick.
## Issue #315 P3: team is the slot table's team number (1..4 shared
## teams; 0 = free-for-all, every faction its own team). Callers
## that never pass it (the dungeon loop, fixtures) register FFA —
## the pre-P3 game, exactly.
func register_faction(faction_id: int, peer_id: int, class_id: String,
		civ_id: String = "", team: int = 0) -> void:
	var civ := CivData.for_civ_id(civ_id) if civ_id != "" \
		else CivData.for_class(class_id)
	factions[faction_id] = {
		"resources": {
			"wood": RTSTuning.get_int("starting_resources", "wood", 200) + civ.start_wood,
			"food": RTSTuning.get_int("starting_resources", "food", 200) + civ.start_food,
			"gold": RTSTuning.get_int("starting_resources", "gold", 100) + civ.start_gold,
			"stone": RTSTuning.get_int("starting_resources", "stone", 100) + civ.start_stone,
		},
		"age": 0,
		"civ": civ,
		"alive": true,
		# Issue #297: research state, tech_id -> "researching"/"done".
		"techs": {},
		# Issue #315 P3: the shared team number (0 = FFA).
		"team": clampi(team, 0, 4),
	}
	sim_stats[faction_id] = {
		"units_trained": {}, "conversions": 0,
		"trade_deliveries": 0, "trade_gold": 0, "fish_food": 0,
	}
	faction_peers[faction_id] = peer_id
	_sync_resources(faction_id)


## Issue #315 P3: the faction's raw team number (0 = FFA / not
## registered with a team). The display + grouping value.
func get_team(faction_id: int) -> int:
	var f: Dictionary = factions.get(faction_id, {})
	return int(f.get("team", 0))


## Issue #315 P3: the EFFECTIVE team key two factions are
## compared by. Teams 1..4 are shared keys; team 0 (FFA) maps to
## a per-faction unique key in a range no real team can reach,
## so an FFA faction is its own team — the pre-P3 semantics.
func faction_team(faction_id: int) -> int:
	var t := get_team(faction_id)
	return t if t > 0 else faction_id + 1000


## Issue #315 P3: same effective team (a faction is always on
## its own team).
func factions_on_same_team(a: int, b: int) -> bool:
	return a == b or faction_team(a) == faction_team(b)


## Issue #315 P3: THE enemy determination — every targeting
## site (unit auto-acquire, order refusals, conversion, tower
## fire, the AI's finders) consults this one helper so the
## sites can never drift. Rules: a faction is never its own
## enemy; registered factions are enemies unless they share a
## team; an UNREGISTERED id (the -99 mercenary raid, event
## units) is an enemy of every other id — the pre-P3
## "faction != other" rule preserved for ids the registry does
## not know, so the teamless raid stays hostile to all teams
## and never to itself.
func are_enemies(a: int, b: int) -> bool:
	if a == b:
		return false
	if not factions.has(a) or not factions.has(b):
		return true
	return not factions_on_same_team(a, b)


## Sync resources to all peers (server -> clients).
func _sync_resources(faction_id: int) -> void:
	if not multiplayer.is_server():
		return
	var f: Dictionary = factions.get(faction_id, {})
	if f.is_empty():
		return
	var res: Dictionary = f.get("resources", {})
	rpc("client_sync_resources", faction_id, res["wood"], res["food"], res["gold"], res["stone"], int(f.get("age", 0)))
	resources_changed.emit(faction_id)


@rpc("any_peer", "call_local")
func client_sync_resources(faction_id: int, wood: int, food: int, gold: int, stone: int, age: int = -1) -> void:
	# Clients: update local copy.
	if multiplayer.is_server():
		return
	var f: Dictionary = factions.get(faction_id, {})
	if f.is_empty():
		return
	var res: Dictionary = f.get("resources", {})
	res["wood"] = wood
	res["food"] = food
	res["gold"] = gold
	res["stone"] = stone
	if age >= 0 and int(f.get("age", 0)) != age:
		f["age"] = age
		age_changed.emit(faction_id, age)
	# Emit directly: _sync_resources early-returns on clients.
	resources_changed.emit(faction_id)


func get_resources(faction_id: int) -> Dictionary:
	return factions.get(faction_id, {}).get("resources", {"wood": 0, "food": 0, "gold": 0})


func get_age(faction_id: int) -> int:
	return int(factions.get(faction_id, {}).get("age", 0))


func get_civ(faction_id: int) -> CivData:
	return factions.get(faction_id, {}).get("civ") as CivData


## Issue #297 (F5): research state for one faction tech
## ("" = unresearched, "researching", "done").
func tech_state(faction_id: int, tech_id: String) -> String:
	var techs: Dictionary = factions.get(faction_id, {}).get("techs", {})
	return str(techs.get(tech_id, ""))


func has_tech(faction_id: int, tech_id: String) -> bool:
	return tech_state(faction_id, tech_id) == "done"


## Issue #297: start researching a civ tech in the faction's unique
## building. One-time purchase: civ gate, building gate, cost paid
## upfront; the building ticks the research timer and calls
## complete_tech. Returns false on any refusal (no charge).
func start_research(faction_id: int, tech_id: String,
		building: Node) -> bool:
	if not multiplayer.is_server():
		return false
	var def := CivData.tech_def(tech_id)
	if def.is_empty():
		return false
	var civ := get_civ(faction_id)
	if civ == null or str(def.get("civ", "")) != civ.civ_id:
		return false
	if tech_state(faction_id, tech_id) != "":
		return false
	if building == null or not is_instance_valid(building):
		return false
	if int(building.get("faction")) != faction_id:
		return false
	if str(building.get("building_type")) \
			!= CivData.unique_building_for(civ.civ_id):
		return false
	if bool(building.get("under_construction")) \
			or bool(building.get("destroyed")):
		return false
	if str(building.get("research_tech_id")) != "":
		return false
	if not spend(faction_id, def.get("cost", {})):
		return false
	var techs: Dictionary = factions[faction_id].get("techs", {})
	techs[tech_id] = "researching"
	factions[faction_id]["techs"] = techs
	building.set("research_tech_id", tech_id)
	building.set("_research_t", float(def.get("time", 30.0)))
	rpc("client_sync_tech", faction_id, tech_id, "researching")
	return true


## Issue #297: research finished (called by the building's timer).
## Permanent effect; existing units/buildings are updated in place,
## fresh spawns pick the modifier up in apply_tech_to_unit / the
## live has_tech reads at the effect surfaces.
func complete_tech(faction_id: int, tech_id: String) -> void:
	if not multiplayer.is_server():
		return
	if tech_state(faction_id, tech_id) != "researching":
		return
	var techs: Dictionary = factions[faction_id].get("techs", {})
	techs[tech_id] = "done"
	factions[faction_id]["techs"] = techs
	match tech_id:
		"fortified_halls":
			for b in get_tree().get_nodes_in_group("rts_buildings"):
				if int(b.get("faction")) == faction_id \
						and not bool(b.get("destroyed")):
					var old_max := float(b.get("max_hp"))
					b.set("max_hp", old_max * 1.25)
					b.set("hp", float(b.get("hp")) + old_max * 0.25)
		"night_roads", "aether_forges":
			for u in get_tree().get_nodes_in_group("rts_units"):
				if int(u.get("faction")) == faction_id \
						and bool(u.get("alive")):
					apply_tech_to_unit(u, tech_id)
	rpc("client_sync_tech", faction_id, tech_id, "done")


## Issue #297: per-unit researched-tech modifiers. With only_tech
## set, applies just that tech (completion sweep); otherwise every
## completed tech (fresh spawn). Night Roads / Aether Forges are
## the unit-stat techs; the rest read has_tech live at their surface.
func apply_tech_to_unit(u: Node, only_tech: String = "") -> void:
	var fid := int(u.get("faction"))
	if only_tech in ["", "night_roads"] and has_tech(fid, "night_roads"):
		u.set("move_speed", float(u.get("move_speed")) * 1.15)
	if only_tech in ["", "aether_forges"] \
			and has_tech(fid, "aether_forges") \
			and str(u.get("unit_type")) in ["knight", "spellblade"]:
		u.set("damage", float(u.get("damage")) * 1.2)


## Issue #297: client replica of research state (HUD tech buttons).
@rpc("any_peer", "call_local")
func client_sync_tech(faction_id: int, tech_id: String,
		state: String) -> void:
	if multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	var nm := _network_manager()
	var server_peer := int(nm.get("server_peer_id")) if nm != null else 1
	if sender != 0 and sender != server_peer:
		push_warning("[D7] refused tech sync from non-server peer %d" % sender)
		return
	if not factions.has(faction_id):
		return
	var techs: Dictionary = factions[faction_id].get("techs", {})
	techs[tech_id] = state
	factions[faction_id]["techs"] = techs
	resources_changed.emit(faction_id)


## Issue #297: construction gate — unique buildings are civ-gated;
## every other type is buildable by all (age/cost checks stay at
## the construction sites). Both hosts call this.
func can_construct(faction_id: int, btype: String) -> bool:
	var owner := CivData.unique_owner(btype)
	if owner == "":
		return RTSManager.BUILDING_COSTS.has(btype) \
			or not RTSTuning.get_cost("building_costs", btype, {}).is_empty()
	var civ := get_civ(faction_id)
	return civ != null and civ.civ_id == owner


## Issue #297: the one building-cost surface — cfg/base cost with
## the Architect discount applied. Both hosts and the HUD read it.
func building_cost_for(faction_id: int, btype: String) -> Dictionary:
	var cost: Dictionary = RTSTuning.get_cost(
		"building_costs", btype, BUILDING_COSTS.get(btype, {})).duplicate()
	var civ := get_civ(faction_id)
	if civ != null and civ.building_cost_mult != 1.0:
		for k in cost:
			cost[k] = int(round(float(cost[k]) * civ.building_cost_mult))
	return cost


func can_afford(faction_id: int, cost: Dictionary) -> bool:
	var res := get_resources(faction_id)
	for key in cost:
		if int(res.get(key, 0)) < int(cost[key]):
			return false
	return true


func spend(faction_id: int, cost: Dictionary) -> bool:
	if not can_afford(faction_id, cost):
		return false
	var res := get_resources(faction_id)
	for key in cost:
		res[key] = int(res[key]) - int(cost[key])
	_sync_resources(faction_id)
	return true


func add_resource(faction_id: int, res_type: String, amount: int) -> void:
	var res := get_resources(faction_id)
	res[res_type] = int(res.get(res_type, 0)) + amount
	_sync_resources(faction_id)


@rpc("any_peer", "call_local")
func rpc_age_up(faction_id: int) -> void:
	if not multiplayer.is_server():
		return
	# Ownership check: only the faction's owner (or AI) can age up.
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var owner := int(faction_peers.get(faction_id, -2))
		if owner != sender and owner != -1:
			return
	if age_up(faction_id):
		_sync_resources(faction_id)


func age_up(faction_id: int) -> bool:
	var f: Dictionary = factions.get(faction_id, {})
	var current_age := int(f.get("age", 0))
	if current_age >= 2:
		return false
	var cost: Dictionary = RTSTuning.get_cost(
		"age_costs", "age_%d" % (current_age + 1),
		AGE_COSTS[current_age + 1]).duplicate()
	var civ := get_civ(faction_id)
	if civ:
		for key in cost:
			cost[key] = int(float(cost[key]) * civ.age_cost_mult)
	if not spend(faction_id, cost):
		return false
	f["age"] = current_age + 1
	age_changed.emit(faction_id, current_age + 1)
	record_age_up(faction_id, current_age + 1)
	return true


func get_pop_cap(faction_id: int) -> int:
	var caps := RTSTuning.get_array("ages", "pop_caps", POP_CAPS)
	var cap := int(caps[get_age(faction_id)])
	# Jesse 2026-10-11: each completed house adds +5 pop cap.
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) == faction_id \
				and str(b.get("building_type")) == "house" \
				and not bool(b.get("under_construction")) \
				and not bool(b.get("destroyed")):
			cap += 5
	return cap


## Issue #315 P2 (spec §3): the per-faction AI economy
## handicap, registered by the match setup for AI-driven
## factions only (faction_id -> gather multiplier). Absent =
## 1.0, so human factions and every unregistered context
## (dungeon mode included) gather at exactly the pre-P2 rate.
## The registration is server-side, where gathering happens.
var _ai_econ_mult: Dictionary = {}


func set_ai_econ_mult(faction_id: int, mult: float) -> void:
	if is_equal_approx(mult, 1.0):
		_ai_econ_mult.erase(faction_id)
	else:
		_ai_econ_mult[faction_id] = mult


func ai_econ_mult(faction_id: int) -> float:
	return float(_ai_econ_mult.get(faction_id, 1.0))


func get_gather_mult(faction_id: int) -> float:
	var civ := get_civ(faction_id)
	var civ_mult := civ.gather_rate_mult if civ else 1.0
	var bonus := RTSTuning.get_array("ages", "gather_bonus", GATHER_BONUS)
	var mult := float(bonus[get_age(faction_id)]) * civ_mult
	# Issue #297: Ley Lines tech.
	if has_tech(faction_id, "ley_lines"):
		mult *= 1.25
	# Issue #315 P2: the AI difficulty handicap rides the same
	# funnel every gather credit flows through (node gathering
	# and farm yield both scale by this multiplier).
	mult *= ai_econ_mult(faction_id)
	return mult


func get_population(faction_id: int) -> int:
	# Findings #11: population is ALL of the faction's units,
	# villagers included — the old if/elif counted +1 on both
	# branches (a dead split); collapsed to the honest count.
	var count := 0
	for u in get_tree().get_nodes_in_group("rts_units"):
		if u.get("faction") == faction_id:
			count += 1
	return count


## Pop space + affordability check used by RTSBuilding.queue_unit.
func can_train(faction_id: int, unit_type: String) -> bool:
	if get_population(faction_id) >= get_pop_cap(faction_id):
		return false
	var cost: Dictionary = RTSTuning.get_cost(
		"unit_costs", unit_type, UNIT_COSTS.get(unit_type, {}))
	return can_afford(faction_id, cost)


## Issue #296 (RTS F3, spec §3): group training
## distribution. One train click over a building group
## queues at the shortest production queue among the
## group members that can produce the unit — decided
## server-side, where queue lengths are exact on every
## peer (queue sync to clients is F4). Round-robin by
## shortest queue: 3 barracks, 6 spearmen = 2/2/2
## (pin iii). The AI never calls this; it keeps
## queue_unit per building (pin vi).
@rpc("any_peer", "call_local")
func rpc_queue_unit_group(building_ids: Array,
		unit_type: String) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	var candidates: Array = []
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if not int(b.get("building_id")) in building_ids:
			continue
		if bool(b.get("destroyed")) \
				or bool(b.get("under_construction")):
			continue
		# No static RTSBuilding reference here: building.gd
		# names autoloads, and a static ref would pull it
		# into the suite's startup compile chain. Whether
		# the building can produce the unit is queue_unit's
		# own validation — a refusal falls to the next
		# candidate below.
		if sender != 0:
			var owner := int(faction_peers.get(
				int(b.get("faction")), -2))
			if owner != sender and owner != -1:
				continue
		candidates.append(b)
	candidates.sort_custom(func(a, b):
		return (a.get("production_queue") as Array).size() \
			< (b.get("production_queue") as Array).size())
	for b in candidates:
		if bool(b.call("queue_unit", unit_type)):
			return


## Issue #299 (RTS F4, spec §4): villager assignment counts
## derived from live order state (zero new state).
func villager_counts(faction_id: int) -> Dictionary:
	var counts := {"wood": 0, "food": 0, "gold": 0, "stone": 0,
		"farm": 0, "idle": 0}
	for u in get_tree().get_nodes_in_group("rts_units"):
		if int(u.get("faction")) != faction_id \
				or str(u.get("unit_type")) != "villager" \
				or not bool(u.get("alive")):
			continue
		# Issue #305 F2: a farm-posted villager holds a
		# non-idle slot and no _gather_node — without this
		# bucket it fell in no bucket at all.
		var farm = u.get("_farm_target")
		if farm != null and is_instance_valid(farm):
			counts["farm"] = int(counts["farm"]) + 1
			continue
		var node = u.get("_gather_node")
		if node != null and is_instance_valid(node):
			var rt := str(node.get("resource_type"))
			counts[rt] = int(counts.get(rt, 0)) + 1
		elif u.has_method("_is_idle") and bool(u.call("_is_idle")):
			counts["idle"] = int(counts["idle"]) + 1
	return counts


## Issue #305 F2: villagers posted to one farm.
func farm_workers(faction_id: int, farm: Node3D) -> int:
	var n := 0
	for u in get_tree().get_nodes_in_group("rts_units"):
		if int(u.get("faction")) != faction_id \
				or str(u.get("unit_type")) != "villager" \
				or not bool(u.get("alive")):
			continue
		var ft = u.get("_farm_target")
		if ft == farm and is_instance_valid(ft):
			n += 1
	return n


## Issue #305 F2: completed farms of a faction.
func faction_farms(faction_id: int) -> Array:
	var farms: Array = []
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) != faction_id:
			continue
		if not CivData.is_farm_type(str(b.get("building_type"))):
			continue
		if bool(b.get("under_construction")) \
				or bool(b.get("destroyed")):
			continue
		farms.append(b)
	return farms


## Issue #305 F2: farm allocation (the F4 ordering, farm
## flavor). delta > 0 posts villagers to a farm: idle
## first, then longest-gathering of other resources
## (sorted _gather_since ascending); the target farm is the
## given one, or the nearest farm with a free slot when the
## path is empty (gear popup Farms row). delta < 0 pulls
## the newest-posted villagers (sorted _farm_since
## descending) back via order_hold. Returns moved count.
func allocate_farm(faction_id: int, farm_path: NodePath,
		delta: int) -> int:
	var moved := 0
	if delta > 0:
		var farms: Array = []
		if farm_path != NodePath(""):
			var only := get_node_or_null(farm_path) as Node3D
			if only != null and only.is_in_group("rts_buildings") \
					and int(only.get("faction")) == faction_id \
					and CivData.is_farm_type(
						str(only.get("building_type"))) \
					and not bool(only.get("under_construction")) \
					and not bool(only.get("destroyed")):
				farms.append(only)
		else:
			farms = faction_farms(faction_id)
		if farms.is_empty():
			return 0
		var idle: Array = []
		var gatherers: Array = []
		for u in get_tree().get_nodes_in_group("rts_units"):
			if int(u.get("faction")) != faction_id \
					or str(u.get("unit_type")) != "villager" \
					or not bool(u.get("alive")):
				continue
			if u.get("_farm_target") != null:
				continue
			var node = u.get("_gather_node")
			if node != null and is_instance_valid(node):
				gatherers.append(u)
			elif u.has_method("_is_idle") \
					and bool(u.call("_is_idle")):
				idle.append(u)
		gatherers.sort_custom(func(a, b):
			return float(a.get("_gather_since")) \
				< float(b.get("_gather_since")))
		for u in idle + gatherers:
			if moved >= delta:
				break
			var best: Node3D = null
			var best_d := INF
			for f in farms:
				if farm_workers(faction_id, f) >= 3:
					continue
				var d: float = u.global_position.distance_to(
					f.global_position)
				if d < best_d:
					best_d = d
					best = f
			if best == null:
				break
			if u.has_method("order_farm"):
				if bool(u.call("order_farm", best)):
					moved += 1
	elif delta < 0:
		var posted: Array = []
		for u in get_tree().get_nodes_in_group("rts_units"):
			if int(u.get("faction")) != faction_id \
					or str(u.get("unit_type")) != "villager":
				continue
			var ft = u.get("_farm_target")
			if ft == null or not is_instance_valid(ft):
				continue
			if farm_path != NodePath("") \
					and get_node_or_null(farm_path) != ft:
				continue
			posted.append(u)
		posted.sort_custom(func(a, b):
			return float(a.get("_farm_since")) \
				> float(b.get("_farm_since")))
		for u in posted:
			if moved >= -delta:
				break
			u.call("order_hold")
			moved += 1
	return moved


## Issue #299 (ruled §9.5): allocation commands idle
## villagers first, then longest-gathering of other
## resources. delta > 0 sends more to the resource;
## delta < 0 pulls gatherers of it back to idle (hold).
func allocate_villagers(faction_id: int, resource: String,
		delta: int) -> int:
	var moved := 0
	if delta > 0:
		var nodes: Array = []
		for n in get_tree().get_nodes_in_group("rts_resources"):
			if str(n.get("resource_type")) == resource \
					and int(n.get("amount")) > 0:
				nodes.append(n)
		if nodes.is_empty():
			return 0
		var idle: Array = []
		var gatherers: Array = []
		for u in get_tree().get_nodes_in_group("rts_units"):
			if int(u.get("faction")) != faction_id \
					or str(u.get("unit_type")) != "villager" \
					or not bool(u.get("alive")):
				continue
			var node = u.get("_gather_node")
			if node != null and is_instance_valid(node):
				if str(node.get("resource_type")) != resource:
					gatherers.append(u)
			elif u.has_method("_is_idle") \
					and bool(u.call("_is_idle")):
				idle.append(u)
		gatherers.sort_custom(func(a, b):
			return float(a.get("_gather_since")) \
				< float(b.get("_gather_since")))
		for u in idle + gatherers:
			if moved >= delta:
				break
			var best: Node3D = null
			var best_d := INF
			for n in nodes:
				var d: float = u.global_position.distance_to(
					n.global_position)
				if d < best_d:
					best_d = d
					best = n
			u.call("order_gather", best)
			moved += 1
	elif delta < 0:
		var on_it: Array = []
		for u in get_tree().get_nodes_in_group("rts_units"):
			if int(u.get("faction")) != faction_id \
					or str(u.get("unit_type")) != "villager":
				continue
			var node = u.get("_gather_node")
			if node != null and is_instance_valid(node) \
					and str(node.get("resource_type")) == resource:
				on_it.append(u)
		on_it.sort_custom(func(a, b):
			return float(a.get("_gather_since")) \
				> float(b.get("_gather_since")))
		for u in on_it:
			if moved >= -delta:
				break
			u.call("order_hold")
			moved += 1
	return moved


@rpc("any_peer", "call_local")
func rpc_allocate_villagers(faction_id: int, resource: String,
		delta: int) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var owner := int(faction_peers.get(faction_id, -2))
		if owner != sender and owner != -1:
			return
	allocate_villagers(faction_id, resource, delta)


## Issue #305 F2: farm allocation RPC (same shape as
## rpc_allocate_villagers; empty path = nearest farm with
## a free slot, for the gear popup Farms row).
@rpc("any_peer", "call_local")
func rpc_allocate_farm(faction_id: int, farm_path: NodePath,
		delta: int) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var owner := int(faction_peers.get(faction_id, -2))
		if owner != sender and owner != -1:
			return
	allocate_farm(faction_id, farm_path, delta)


## Server-side unit production. The cost was already paid when queued.
func spawn_unit(unit_type: String, faction_id: int, pos: Vector3, civ: CivData) -> void:
	if not multiplayer.is_server():
		return
	var f: Dictionary = factions.get(faction_id, {})
	if f.is_empty() or not bool(f.get("alive", false)):
		return
	var uid := alloc_unit_id()
	_spawn_unit_local(unit_type, faction_id, pos, civ.civ_id, uid)
	rpc("client_spawn_unit", unit_type, faction_id, pos, civ.civ_id, uid)


func _spawn_unit_local(unit_type: String, faction_id: int, pos: Vector3, civ_id: String, unit_id: int) -> void:
	# Issue #266: the holder resolves through the match_host seam
	# (the dungeon's "RTS" child, or the match controller's) — the
	# legacy dungeon-group lookup applies when match_host is null.
	var host := host_node()
	if host == null:
		return
	var holder := host.get_node_or_null("RTS")
	if holder == null:
		return
	var civ := CivData.for_civ_id(civ_id)
	var u := RTSUnit.new()
	u.setup(faction_id, unit_type, civ)
	# Issue #297: researched-tech modifiers for fresh units.
	apply_tech_to_unit(u)
	u.unit_id = unit_id
	u.name = "RTSUnit_%d" % unit_id
	u.position = pos
	holder.add_child(u)
	sim_bump(faction_id, "units_trained", 1, unit_type)
	record_unit_trained(faction_id, unit_type)


@rpc("any_peer", "call_local")
func client_spawn_unit(unit_type: String, faction_id: int, pos: Vector3, civ_id: String, unit_id: int) -> void:
	if multiplayer.is_server():
		return
	_spawn_unit_local(unit_type, faction_id, pos, civ_id, unit_id)


## Called by RTSBuilding when destroyed: re-check elimination/win.
func on_building_destroyed(_b: Node3D) -> void:
	check_elimination()


func check_elimination() -> void:
	#Called when a building/unit dies. Eliminates factions with nothing left.#
	#NOTE: dead units (alive=false) and destroyed buildings are still in their
	#groups until queue_free() processes, so filter them explicitly — otherwise
	#a faction is never eliminated when its last unit/building dies.
	for faction_id in factions:
		var f: Dictionary = factions[faction_id]
		if not bool(f["alive"]):
			continue
		var has_buildings := false
		var has_units := false
		for b in get_tree().get_nodes_in_group("rts_buildings"):
			if b.get("faction") == faction_id and not bool(b.get("destroyed")):
				has_buildings = true
				break
		for u in get_tree().get_nodes_in_group("rts_units"):
			if u.get("faction") == faction_id and bool(u.get("alive")):
				has_units = true
				break
		if not has_buildings and not has_units:
			f["alive"] = false
			# Issue #266: match bookkeeping (no-op outside a match —
			# the faction is only tracked after match_begin). Recorded
			# before the emit so signal handlers see consistent state.
			if match_stats.has(faction_id):
				match_eliminations.append(faction_id)
				var ev := {"event": "faction_eliminated", "t": match_clock_sec,
					"faction": faction_id}
				var by := int(match_last_killer.get(faction_id, -1))
				if by >= 0:
					ev["by"] = by
				match_timeline.append(ev)
			faction_eliminated.emit(faction_id)
			_check_winner()


func _check_winner() -> void:
	var alive_factions := []
	for faction_id in factions:
		if bool(factions[faction_id]["alive"]):
			alive_factions.append(faction_id)
	if alive_factions.is_empty():
		return
	# Issue #315 P3: one-TEAM-alive. The match ends when every
	# surviving faction shares one effective team; the emitted
	# winner is the first surviving faction (its team is the
	# winning team — match_results derives the grouping). Under
	# FFA every faction is its own team, so this reduces to the
	# pre-P3 check exactly: it fires only at exactly one living
	# faction, and the mutual wipe (zero alive) stays a draw.
	var winning_team := faction_team(int(alive_factions[0]))
	for fid in alive_factions:
		if faction_team(int(fid)) != winning_team:
			return
	winner_declared.emit(alive_factions[0])
