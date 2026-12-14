class_name RTSBuilding
extends StaticBody3D
## AoE4-style RTS building for the Warlord's Domain level.
## Small scale (~2-3m tall) so FPS players can read the battlefield.
## Server-authoritative: the host sims HP and production; RPCs sync visuals.
##
## Expected RTS manager API (guarded with has_method so the building also
## works standalone in tests):
##   rts_manager.spawn_unit(unit_type: String, faction: int, pos: Vector3, civ: CivData)
##   rts_manager.can_train(faction: int, unit_type: String) -> bool  (pop space etc.)
##   rts_manager.on_building_destroyed(b: RTSBuilding)

const TRAIN_TIMES := {
	"villager": 8.0,
	"spearman": 10.0,
	"archer": 12.0,
	"knight": 15.0,
	"trade_cart": 12.0,
	"catapult": 20.0,
	"ram": 18.0,
	"monk": 12.0,
	"fishing_ship": 14.0,
	"war_galley": 18.0,
	# Issue #297 (F5): civ-unique units.
	"legionary": 12.0,
	"ranger": 13.0,
	"spellblade": 16.0,
	"golem_engineer": 16.0,
	# Issue #298 (F6): troop type expansion.
	"swordsman": 11.0, "pikeman": 11.0, "berserker": 12.0,
	"crossbowman": 14.0, "javelin_thrower": 10.0, "ballista": 22.0,
	"scout_cavalry": 10.0, "lancer": 15.0, "medic": 12.0,
	"standard_bearer": 14.0, "engineer": 10.0, "trebuchet": 30.0,
	"siege_tower": 24.0, "transport_ship": 16.0, "fire_ship": 18.0,
	"war_hound": 8.0, "battle_mage": 18.0,
}
## Issue #298 (F6): per-type age gates (0 Settlement, 1 Fortress,
## 2 Empire). The single gate lookup for queue_unit and the HUD.
const AGE_REQ := {
	"knight": 1, "spellblade": 1, "berserker": 1,
	"crossbowman": 1, "ballista": 1, "lancer": 1, "medic": 1,
	"standard_bearer": 1, "trebuchet": 2, "siege_tower": 1,
	"fire_ship": 1, "battle_mage": 1,
}


static func age_req_for(unit_type: String) -> int:
	return int(AGE_REQ.get(unit_type, 0))
const MAX_QUEUE := 5

## Issue #305 F3: farm yield — one cycle every 5 s,
## deposited directly to the faction stockpile (no carry
## trip, §3.3). Per worker per cycle:
##   rate(type, age, cycle) * get_gather_mult * 5 s.
## The Hollow bursts 2/2/18 per cycle (22 over 3 cycles
## = 7.33/s average — the spec's "8/s" is arithmetic, the
## explicit cycle numbers govern). The Orchard's 4/6/9 is
## its BASE table (its mechanic is base scaling with age);
## get_gather_mult still applies on top (§4.1 unqualified).
const FARM_YIELD_CYCLE := 5.0
const FARM_BURST_RATES := [2.0, 2.0, 18.0]
const FARM_ORCHARD_RATES := [4.0, 6.0, 9.0]


## Issue #305 F3: base yield rate (food/s per posted
## villager, before get_gather_mult) for a farm type at a
## faction age and burst-cycle index.
static func farm_cycle_rate(building_type: String, age: int,
		cycle: int) -> float:
	match building_type:
		"legion_fields":
			return 6.0
		"bloodroot_hollow":
			return FARM_BURST_RATES[cycle % FARM_BURST_RATES.size()]
		"aether_orchard":
			return FARM_ORCHARD_RATES[clampi(age, 0,
				FARM_ORCHARD_RATES.size() - 1)]
		"granary_engine":
			return 7.0
	return 0.0


# Base HP per building type (town hall gets civ.townhall_hp_mult).
const BASE_HP := {
	"town_hall": 15000.0,
	"house": 3000.0,
	"barracks": 6000.0,
	"archery_range": 6000.0,
	"market": 5000.0,
	"siege_workshop": 7000.0,
	"monastery": 7000.0,
	"dock": 5000.0,
	"tower": 8000.0,
	# Issue #297 (F5): civ-unique buildings.
	"bastion": 12000.0,
	"hideout": 4000.0,
	"spire": 7000.0,
	"guild_hall": 8000.0,
	# Issue #305 F1: civ farms (soft targets, raidable).
	"legion_fields": 4000.0,
	"bloodroot_hollow": 4000.0,
	"aether_orchard": 4000.0,
	"granary_engine": 4000.0,
}
# Which unit types each building may train.
const PRODUCTION := {
	"town_hall": ["villager", "knight", "spellblade",
		"scout_cavalry", "lancer", "engineer"],
	"barracks": ["spearman", "legionary", "golem_engineer",
		"swordsman", "pikeman", "berserker", "standard_bearer",
		"war_hound"],
	"archery_range": ["archer", "ranger", "crossbowman",
		"javelin_thrower"],
	"market": ["trade_cart"],
	"siege_workshop": ["catapult", "ram", "ballista",
		"trebuchet", "siege_tower"],
	"monastery": ["monk", "medic", "battle_mage"],
	"dock": ["fishing_ship", "war_galley", "transport_ship",
		"fire_ship"],
	# Issue #297 (F5): unique buildings that also produce.
	"hideout": ["ranger", "berserker"],
	"spire": ["monk", "medic", "battle_mage"],
}

var faction := 0
var building_type := "town_hall"
## Deterministic network ID (Jesse 2026-10-10). Set by the spawner; the node is
## named "RTSBuilding_<id>" so client and server paths match for RPCs.
var building_id: int = 0
var hp := 100.0
var max_hp := 100.0
var civ: CivData = null
var production_queue: Array = [] # Array[String] unit type ids
## Issue #299 (RTS F4, spec §4): repeat/loop production +
## the client replica of the queue (owner-visible sync;
## the server queue above stays authoritative).
var repeat_queue := false
var _synced_queue: Array = []
var _synced_repeat := false
var rally_point := Vector3.ZERO
## Set by the spawner (the RTS manager). Knights need Fortress age+.
var knights_unlocked := false
var rts_manager: Node = null
var destroyed := false
## Issue #266: faction of the last attacker to damage this building
## (-1 = unknown/unattributed). Read at destruction for kill attribution.
var last_attacker_faction: int = -1
# Construction state.
var under_construction := false
var build_progress := 1.0
const BUILD_TIME := 20.0  # seconds of villager channeling to complete
var _select_ring: MeshInstance3D = null
var _select_t := 0.0

var _train_t := 0.0
## Issue #305 F3: farm yield tick state. _farm_cycle is
## the harvest-cycle index (the Hollow's burst lands on
## cycle % 3 == 2); it advances only on a deposit tick
## (workers present). _farm_ripe is true while the
## current cycle is the burst one.
var _farm_yield_t := 0.0
var _farm_cycle := 0
var _farm_ripe := false
## Issue #308 P2 (§3): the age the Orchard glow renders.
## Server-side it tracks the manager's faction age at each
## yield tick; on clients it arrives via sync_farm_glow
## (age is also derivable from client_sync_resources, but
## the glow sync carries it so the emission never waits on
## a resources packet).
var _farm_glow_age := 0
## Issue #308 P3 (§2.6): code-driven farm motion on the
## model's named subnodes — the Granary Engine's Waterwheel
## (pivot at the axle, single rotation.x increment) and the
## Aether Orchard's Canopy* (pivot at each trunk top, sway
## around the authored base rotation). Presentation only, no
## replication: each peer plays its own clock, so farms keep
## _process on clients (the monastery ring pattern). Paused
## under construction and once destroyed; the nodes are
## children of Body, so they free with the building.
var _motion_wheel: Node3D = null
var _motion_canopies: Array = []
var _motion_canopy_base: Array = []
var _motion_t := 0.0
## Issue #297 (F5): research in progress at this unique building
## ("" = idle). The manager owns the faction tech state; this is
## the building-local timer (one research at a time per building).
var research_tech_id := ""
var _research_t := 0.0
var _body_root: Node3D
# Floating HP bar (shared mob/player form, #179): a "HealthBar"
# Node3D holding one billboarded Sprite3D with a code-drawn texture.
var _hb_bar: Node3D = null
var _hb_fill: Sprite3D = null
var _hb_image: Image = null
var _hb_tex: ImageTexture = null
var _hb_last_fill_w := -1  # redraw guard cache (#179)
var _sync_t := 0.0


func setup(p_faction: int, p_type: String, p_civ: CivData) -> void:
	faction = p_faction
	building_type = p_type
	civ = p_civ
	var base: float = RTSTuning.get_float("building_hp", p_type, BASE_HP.get(p_type, 600.0))
	if p_type == "town_hall" and civ != null:
		base *= civ.townhall_hp_mult
	max_hp = base
	hp = max_hp
	if p_type == "monastery":
		# Issue #306 P2: the add-then-setup order ran _ready with
		# the default town_hall type, so build the ring here and
		# re-enable _process on clients for the ring animation.
		# Guarded on is_inside_tree: setup-before-add fixtures
		# have no multiplayer yet, and _ready covers that order.
		if is_inside_tree():
			_build_sanctuary_ring()
			if not multiplayer.is_server():
				set_process(true)
	if CivData.is_farm_type(p_type) and is_inside_tree() \
			and not multiplayer.is_server():
		# Issue #308 P3 (§2.6): farm motion is presentation,
		# played locally on every peer — same add-then-setup
		# re-enable as the monastery ring above.
		set_process(true)


func _ready() -> void:
	add_to_group("rts_buildings")
	# Issue #297: Fortified Halls applies to fresh buildings too
	# (existing ones are scaled at research completion).
	var mgr0 := get_tree().get_first_node_in_group("rts_manager")
	if mgr0 != null and mgr0.has_method("has_tech") \
			and bool(mgr0.call("has_tech", faction, "fortified_halls")):
		max_hp *= 1.25
		hp = max_hp
	if civ == null:
		civ = CivData.new()
	if rally_point == Vector3.ZERO:
		if building_type == "dock":
			# Rally ships onto the water (river at x=0).
			var dir := -signf(global_position.x)
			if dir == 0.0:
				dir = 1.0
			rally_point = Vector3(global_position.x + dir * 6.0, 0, global_position.z)
		else:
			rally_point = global_position + Vector3(0, 0, 3.0)
	_build_visuals()
	# Issue #308 P2 (§3): drive the initial glow state — the
	# authored RipeGlow material ships emissive, so an unripe
	# Hollow must spawn dark and the Orchard at its age energy.
	if CivData.is_farm_type(building_type):
		_update_farm_glow()
	_build_hp_bar()
	_build_select_ring()
	_build_sanctuary_ring()
	# Issue #306 P2: monasteries keep _process on clients for the
	# sanctuary ring animation; every other building keeps the
	# server-only gate (the ring block runs before it in _process).
	# Issue #308 P3 (§2.6): farms likewise keep _process on
	# clients for the model motion tick.
	if not multiplayer.is_server() and building_type != "monastery" \
			and not CivData.is_farm_type(building_type):
		set_process(false)


func _build_select_ring() -> void:
	_select_ring = MeshInstance3D.new()
	var tm := TorusMesh.new()
	# Issue #296: sized to clear the largest roof slab
	# (barracks 5.0x2.8) so the ring reads as a full
	# circle from the command view, group or single.
	tm.inner_radius = 2.7
	tm.outer_radius = 3.1
	_select_ring.mesh = tm
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.25, 1.0, 0.35)
	mat.emission_enabled = true
	mat.emission = Color(0.25, 1.0, 0.35)
	mat.emission_energy_multiplier = 1.5
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_select_ring.material_override = mat
	_select_ring.position = Vector3(0, 0.12, 0)
	_select_ring.visible = false
	add_child(_select_ring)


@rpc("any_peer", "call_local")
func set_selected(on: bool) -> void:
	if _select_ring != null and is_instance_valid(_select_ring):
		_select_ring.visible = on


func _train_time_for(unit_type: String) -> float:
	var base: float = RTSTuning.get_float("train_times", unit_type, TRAIN_TIMES.get(unit_type, 10.0))
	var mult := 1.0
	if civ != null:
		mult = civ.train_time_mult
	# Issue #297: Drill Yards tech; Spire trains monks faster.
	var mgr := _manager()
	if mgr != null and mgr.has_method("has_tech") \
			and mgr.has_tech(faction, "drill_yards"):
		mult *= 0.8
	if building_type == "spire" and unit_type == "monk":
		mult *= 0.6
	return base * mult


## Issue #297 (F5): the production list this building's faction may
## actually queue — uniques only for their civ, and the replaced
## base slot removed for the owning civ (ruled §9.6). The HUD and
## queue_unit share this gate.
func production_types() -> Array:
	var out: Array = []
	var civ_id := civ.civ_id if civ != null else ""
	for unit_type in PRODUCTION.get(building_type, []):
		var owner := CivData.unique_owner(unit_type)
		if owner != "" and owner != civ_id:
			continue
		if unit_type == CivData.replaced_slot_for(civ_id):
			continue
		out.append(unit_type)
	return out


func queue_unit(unit_type: String) -> bool:
	#Add a unit to the production queue. Returns false if rejected.#
	#Payment is taken upfront (standard RTS).
	if destroyed:
		return false
	# Issue #297 (F5): civ gate — uniques only for their civ, and
	# the replaced base slot is closed to the owning civ.
	if not unit_type in production_types():
		return false
	# Issue #298 (F6): generalized age gate (knight/spellblade
	# Fortress as before, plus the new types' gates).
	var age_req := age_req_for(unit_type)
	if age_req > 0:
		# Check live age — the cached knights_unlocked goes stale on age-up.
		var age := 0
		if rts_manager != null and rts_manager.has_method("get_age"):
			age = int(rts_manager.call("get_age", faction))
		if age < age_req:
			return false
	if production_queue.size() >= RTSTuning.get_int("buildings", "max_queue", MAX_QUEUE):
		return false
	# Pop space / cost checks belong to the manager.
	var cost: Dictionary = RTSTuning.get_cost(
		"unit_costs", unit_type, RTSManager.UNIT_COSTS.get(unit_type, {}))
	if rts_manager != null and rts_manager.has_method("can_train"):
		if not bool(rts_manager.call("can_train", faction, unit_type)):
			return false
	if rts_manager != null and rts_manager.has_method("spend"):
		if not bool(rts_manager.call("spend", faction, cost)):
			return false
	production_queue.append(unit_type)
	if _train_t <= 0.0:
		_train_t = _train_time_for(unit_type)
		rpc("train_fx", unit_type)
	_sync_queue()
	return true


## Issue #299 (spec §4): queue sync to the owner client
## (other factions do not need it). Local/solo applies
## directly; the replica feeds the gear popup + panel.
func _sync_queue() -> void:
	_synced_queue = production_queue.duplicate()
	_synced_repeat = repeat_queue
	if not multiplayer.is_server():
		return
	var owner := -1
	if rts_manager != null:
		owner = int(rts_manager.faction_peers.get(faction, -1))
	if owner > 0 and owner != multiplayer.get_unique_id():
		rpc_id(owner, "sync_queue", production_queue.duplicate(),
			repeat_queue)


@rpc("any_peer", "call_local")
func sync_queue(queue: Array, repeat_on: bool) -> void:
	_synced_queue = queue.duplicate()
	_synced_repeat = repeat_on


func _refund(unit_type: String, fraction: float) -> void:
	if rts_manager == null or fraction <= 0.0:
		return
	var cost: Dictionary = RTSTuning.get_cost(
		"unit_costs", unit_type, RTSManager.UNIT_COSTS.get(unit_type, {}))
	for key in cost:
		var amount := int(floor(float(cost[key]) * fraction))
		if amount > 0 and rts_manager.has_method("add_resource"):
			rts_manager.call("add_resource", faction, key, amount)


## Issue #299 (ruled §9.5): cancel refunds full for
## unstarted items, remaining fraction for the in-progress
## head. Money never vanishes silently.
func cancel_queue_item(index: int) -> bool:
	if index < 0 or index >= production_queue.size():
		return false
	var unit_type := str(production_queue[index])
	var fraction := 1.0
	if index == 0 and _train_t > 0.0:
		var full := _train_time_for(unit_type)
		fraction = clampf(_train_t / full, 0.0, 1.0) if full > 0.0 else 0.0
	production_queue.remove_at(index)
	if index == 0:
		_train_t = _train_time_for(str(production_queue[0])) \
			if not production_queue.is_empty() else 0.0
	_refund(unit_type, fraction)
	_sync_queue()
	return true


func reorder_queue_item(index: int, dir: int) -> bool:
	var other := index + dir
	if index < 0 or index >= production_queue.size() \
			or other < 0 or other >= production_queue.size():
		return false
	# The in-progress head keeps its timer; swapping it out
	# restarts the new head's timer.
	var tmp = production_queue[index]
	production_queue[index] = production_queue[other]
	production_queue[other] = tmp
	if index == 0 or other == 0:
		_train_t = _train_time_for(str(production_queue[0]))
	_sync_queue()
	return true


func set_repeat(on: bool) -> void:
	repeat_queue = on
	_sync_queue()


func _owns_me_building() -> bool:
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		return true
	var owner := int(rts_manager.faction_peers.get(faction, -2)) if rts_manager else -2
	return owner == sender or owner == -1


@rpc("any_peer", "call_local")
func rpc_cancel_queue_item(index: int) -> void:
	if multiplayer.is_server() and _owns_me_building():
		cancel_queue_item(index)


@rpc("any_peer", "call_local")
func rpc_reorder_queue_item(index: int, dir: int) -> void:
	if multiplayer.is_server() and _owns_me_building():
		reorder_queue_item(index, dir)


@rpc("any_peer", "call_local")
func rpc_set_repeat(on: bool) -> void:
	if multiplayer.is_server() and _owns_me_building():
		set_repeat(on)


## RPC wrapper so clients can queue units from the training panel.
@rpc("any_peer", "call_local")
func rpc_queue_unit(unit_type: String) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var owner := int(rts_manager.faction_peers.get(faction, -2)) if rts_manager else -2
		if owner != sender and owner != -1:
			return
	queue_unit(unit_type)


## Issue #297 (F5): client research request at this unique
## building. Server validates ownership + the manager's gates.
@rpc("any_peer", "call_local")
func rpc_research(tech_id: String) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var owner := int(rts_manager.faction_peers.get(faction, -2)) if rts_manager else -2
		if owner != sender and owner != -1:
			return
	var mgr := _manager()
	if mgr != null and mgr.has_method("start_research"):
		mgr.start_research(faction, tech_id, self)


## Issue #296 (RTS F3, spec §3): the rally-point setter
## (F2's radial menu calls the same RPC). Rally was
## auto-placed at spawn; it is now player-settable
## building state. The server owns it; sync_rally
## carries it to every peer so the rally display agrees
## everywhere. Trained units spawn at rally_point
## (_spawn_unit), so a set rally is where they appear
## (pin iv).
func set_rally(pos: Vector3) -> void:
	if destroyed:
		return
	rally_point = pos


## RPC version for the RTS camera (group rally set) and
## the F2 radial. Ownership-checked like rpc_queue_unit.
@rpc("any_peer", "call_local")
func rpc_set_rally(pos: Vector3) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var owner := int(rts_manager.faction_peers.get(faction, -2)) if rts_manager else -2
		if owner != sender and owner != -1:
			return
	set_rally(pos)
	rpc("sync_rally", rally_point)


@rpc("any_peer", "call_local")
func sync_rally(pos: Vector3) -> void:
	rally_point = pos


var _tower_cd := 0.0
const TOWER_RANGE := 12.0
const TOWER_DAMAGE := 8.0
const TOWER_COOLDOWN := 1.5


## Issue #306 P1: monastery sanctuary aura (Jesse-ruled: heal
## 1.5 HP/s, plague-only, units only, 9.0 m, non-stacking).
var _sanctuary_t := 0.0
var _sanctuary_cached: Array = []


func sanctuary_aura_radius() -> float:
	return RTSTuning.get_float("sanctuary", "aura_radius", 9.0)


func sanctuary_heal_rate() -> float:
	return RTSTuning.get_float("sanctuary", "heal_rate", 1.5)


## Is a plague active right now (via the season_manager group;
## false when no scheduler is in the tree — the heal then stays off).
func _sanctuary_plague_active() -> bool:
	if not is_inside_tree():
		return false
	var sm := get_tree().get_first_node_in_group("season_manager")
	if sm == null or not sm.has_method("plague_active"):
		return false
	return bool(sm.call("plague_active"))


## Recompute the cached in-range set (0.5 s staggered scan, §2.4).
## A unit joins only if unclaimed, claimed by this monastery, or
## its claim is stale (>0.6 s — a destroyed monastery releases its
## units); otherwise the claiming monastery owns the heal and this
## one skips it, so two overlapping auras heal at 1.5 HP/s, not 3.0.
## Plain method so pins drive it without a frame wait.
func _sanctuary_scan() -> void:
	_sanctuary_cached.clear()
	if under_construction or destroyed:
		return
	var radius := sanctuary_aura_radius()
	var now := Time.get_ticks_msec() / 1000.0
	var mine := get_instance_id()
	for u in get_tree().get_nodes_in_group("rts_units"):
		if u == null or not is_instance_valid(u):
			continue
		if int(u.get("faction")) != faction or not bool(u.get("alive")):
			continue
		if global_position.distance_to((u as Node3D).global_position) > radius:
			continue
		var owner := int(u.get("_sanctuary_owner"))
		var claimed := float(u.get("_sanctuary_claim_t"))
		if owner != -1 and owner != mine and now - claimed <= 0.6:
			continue
		u.set("_sanctuary_owner", mine)
		u.set("_sanctuary_claim_t", now)
		_sanctuary_cached.append(u)


## Heal the cached set (per-frame from the scan; the cap lives in
## unit.heal). No-op when the plague is not active — the heal is
## plague-only per Jesse's ruling, not a standing aura.
func _sanctuary_heal(delta: float) -> void:
	if not _sanctuary_plague_active():
		return
	var amount := sanctuary_heal_rate() * delta
	for u in _sanctuary_cached:
		if is_instance_valid(u) and bool(u.get("alive")):
			u.call("heal", amount)


## Issue #306 P2: sanctuary ring (trigger-only visual, §2.3).
## TorusMesh at the aura radius, same green as the select ring,
## built at _ready (and from setup() for the add-then-setup order —
## _ready runs before setup assigns building_type there).
## Visible only while a friendly unit is inside; gentle
## emission-energy pulse while occupied; fades out when empty.
## Presentation only: the ring never gates gameplay, and its
## occupancy is derived locally on every peer (zero wire cost).
var _sanctuary_ring: MeshInstance3D = null
var _sanctuary_ring_t := 0.0
var _sanctuary_occupied := false
var _sanctuary_ring_alpha := 0.0


func _build_sanctuary_ring() -> void:
	if _sanctuary_ring != null or building_type != "monastery":
		return
	var r := sanctuary_aura_radius()
	var ring := MeshInstance3D.new()
	ring.name = "SanctuaryRing"
	var tm := TorusMesh.new()
	tm.inner_radius = r - 0.2
	tm.outer_radius = r + 0.2
	ring.mesh = tm
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.25, 1.0, 0.35, 0.0)
	mat.emission_enabled = true
	mat.emission = Color(0.25, 1.0, 0.35)
	mat.emission_energy_multiplier = 1.5
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	ring.material_override = mat
	ring.position = Vector3(0, 0.12, 0)
	ring.visible = false
	_sanctuary_ring = ring
	add_child(ring)


## Light local occupancy scan (same distance rule as the heal
## scan, same staggered cadence, but no claim logic and no
## plague gate — the ring shows whenever a friendly unit is
## inside, plague or not). Plain method so pins drive it
## without a frame wait.
func _sanctuary_ring_scan() -> void:
	_sanctuary_occupied = false
	if not is_inside_tree():
		return
	if building_type != "monastery" or under_construction or destroyed:
		return
	var radius := sanctuary_aura_radius()
	for u in get_tree().get_nodes_in_group("rts_units"):
		if u == null or not is_instance_valid(u):
			continue
		if int(u.get("faction")) != faction or not bool(u.get("alive")):
			continue
		if global_position.distance_to((u as Node3D).global_position) <= radius:
			_sanctuary_occupied = true
			return


## Per-frame ring animation: staggered occupancy scan, fade
## toward the occupied/empty target at 2.0/s (0.5 s fade-out,
## not a snap), and a gentle emission-energy pulse while
## occupied — the Gravewarden's sin shape (t * 4.0) as a
## material property (§2.4), not a mesh rebuild.
## now_sec < 0 reads the clock; pins pass explicit times.
func _sanctuary_ring_update(delta: float, now_sec: float = -1.0) -> void:
	if _sanctuary_ring == null:
		_build_sanctuary_ring()
	if _sanctuary_ring == null:
		return
	_sanctuary_ring_t += delta
	var stagger := 0.5 + float(get_instance_id() % 10) * 0.05
	if _sanctuary_ring_t >= stagger:
		_sanctuary_ring_t = 0.0
		_sanctuary_ring_scan()
	var target := 1.0 if _sanctuary_occupied else 0.0
	_sanctuary_ring_alpha = move_toward(_sanctuary_ring_alpha, target, 2.0 * delta)
	var mat := _sanctuary_ring.material_override as StandardMaterial3D
	if mat != null:
		var col := mat.albedo_color
		col.a = _sanctuary_ring_alpha
		mat.albedo_color = col
		var t := now_sec
		if t < 0.0:
			t = Time.get_ticks_msec() / 1000.0
		if _sanctuary_occupied:
			mat.emission_energy_multiplier = 1.5 + 0.3 * sin(t * 4.0)
		else:
			mat.emission_energy_multiplier = 1.5
	_sanctuary_ring.visible = _sanctuary_ring_alpha > 0.01


func sanctuary_ring_visible() -> bool:
	return _sanctuary_ring != null and _sanctuary_ring.visible


func sanctuary_ring_alpha() -> float:
	return _sanctuary_ring_alpha


func sanctuary_ring_energy() -> float:
	if _sanctuary_ring == null:
		return 0.0
	var mat := _sanctuary_ring.material_override as StandardMaterial3D
	if mat == null:
		return 0.0
	return mat.emission_energy_multiplier


func _tower_range() -> float:
	var r := RTSTuning.get_float("buildings", "tower_range", TOWER_RANGE)
	# Issue #297: the Bastion out-ranges a tower.
	if building_type == "bastion":
		r *= 1.2
	return r


func _tower_damage() -> float:
	var dmg := RTSTuning.get_float("buildings", "tower_damage", TOWER_DAMAGE)
	# Issue #297: Bastion stronger attack; Architect tower bonus;
	# Siegeworks tech.
	if building_type == "bastion":
		dmg *= 1.75
	if civ != null:
		dmg *= civ.tower_dmg_mult
	var mgr := _manager()
	if mgr != null and mgr.has_method("has_tech") \
			and mgr.has_tech(faction, "siegeworks"):
		dmg *= 1.3
	return dmg


func _tower_cooldown() -> float:
	return RTSTuning.get_float("buildings", "tower_cooldown", TOWER_COOLDOWN)


func _process(delta: float) -> void:
	# Issue #306 P2: the sanctuary ring is presentation, rendered
	# locally on every peer — it runs before the server gate.
	if building_type == "monastery":
		_sanctuary_ring_update(delta)
	# Issue #308 P3 (§2.6): farm model motion is presentation,
	# each peer on its own clock — before the server gate too.
	if CivData.is_farm_type(building_type):
		_tick_farm_motion(delta)
	# Server-only: production timer.
	if not multiplayer.is_server():
		return
	# Issue #297 (F5): research timer at the unique building.
	if research_tech_id != "" and not under_construction and not destroyed:
		_research_t -= delta
		if _research_t <= 0.0:
			var done_tech := research_tech_id
			research_tech_id = ""
			var mgr := _manager()
			if mgr != null and mgr.has_method("complete_tech"):
				mgr.complete_tech(faction, done_tech)
	# Issue #297: Guild Hall repair aura (building-local radius).
	if building_type == "guild_hall" and not under_construction \
			and not destroyed:
		for b in get_tree().get_nodes_in_group("rts_buildings"):
			if b == self or int(b.get("faction")) != faction:
				continue
			if bool(b.get("destroyed")) or bool(b.get("under_construction")):
				continue
			if global_position.distance_to(b.global_position) <= 12.0 \
					and b.has_method("repair"):
				b.repair(3.0 * delta)
	# Issue #306 P1: monastery sanctuary heal (plague-only, units
	# only, non-stacking). Staggered 0.5 s scan + per-frame heal
	# from the cached set; the heal itself gates on the plague.
	if building_type == "monastery" and not under_construction \
			and not destroyed:
		_sanctuary_t += delta
		var stagger := 0.5 + float(get_instance_id() % 10) * 0.05
		if _sanctuary_t >= stagger:
			_sanctuary_t = 0.0
			if _sanctuary_plague_active():
				_sanctuary_scan()
			else:
				_sanctuary_cached.clear()
		_sanctuary_heal(delta)
	# Tower defense: shoot nearby enemies (Bastion included, #297).
	if building_type in ["tower", "bastion"] and not under_construction and not destroyed:
		_tower_cd -= delta
		if _tower_cd <= 0.0:
			_tower_cd = _tower_cooldown()
			_tower_shoot()
	# Issue #305 F3: farm yield tick (before the queue
	# early return — farms have empty queues).
	if CivData.is_farm_type(building_type) \
			and not under_construction and not destroyed:
		_farm_yield_t += delta
		if _farm_yield_t >= FARM_YIELD_CYCLE:
			_farm_yield_t -= FARM_YIELD_CYCLE
			_farm_yield_tick()
	if production_queue.is_empty():
		_train_t = 0.0
		return
	_train_t -= delta
	# Periodic HP sync for clients (cheap, unreliable).
	_sync_t -= delta
	if _sync_t <= 0.0:
		_sync_t = 1.0
		rpc("sync_hp", hp)
	if _train_t > 0.0:
		return
	var unit_type := str(production_queue.pop_front())
	if not production_queue.is_empty():
		_train_t = _train_time_for(str(production_queue[0]))
	else:
		_train_t = 0.0
	_spawn_unit(unit_type)
	# Issue #299 (ruled §9.5): repeat re-queues the completed
	# type (charged again; unaffordable/full just stops).
	if repeat_queue and not destroyed:
		queue_unit(unit_type)
	_sync_queue()
	# Pulse the selection ring.
	if _select_ring != null and is_instance_valid(_select_ring) and _select_ring.visible:
		_select_t += delta
		var s := 1.0 + 0.06 * sin(_select_t * 6.0)
		_select_ring.scale = Vector3(s, 1.0, s)


func _tower_shoot() -> void:
	var t_range := _tower_range()
	var best: Node3D = null
	var best_d := t_range
	# Issue #315 P3: tower fire is team-aware (the manager's one
	# helper; pre-P3 rule when no manager resolves).
	var mgr := _manager()
	for u in get_tree().get_nodes_in_group("rts_units"):
		var uf := int(u.get("faction"))
		if uf == faction:
			continue
		if mgr != null and not mgr.are_enemies(faction, uf):
			continue
		var d: float = global_position.distance_to(u.global_position)
		if d < best_d:
			best_d = d
			best = u
	if best != null and best.has_method("take_damage"):
		# Issue #307 P2 (§3.1): tower shots travel — REPLACE
		# instant-hit; damage lands on projectile arrival and
		# the generic receiver FX fires from take_damage (P1).
		rpc("rpc_spawn_rts_projectile", "tower_shot",
			global_position + Vector3(0, 1.5, 0),
			best.get_path(),
			RTSProjectile.speed_for_kind("tower_shot"),
			_tower_damage())


## Issue #307 P2: spawn this tower's projectile on every peer
## (§3.5). Sender-checked like sync_hp: only the server (or
## the trusted local path) spawns.
@rpc("any_peer", "call_local")
func rpc_spawn_rts_projectile(kind: String, from_pos: Vector3,
		target_path: NodePath, speed: float,
		damage_snapshot: float) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		return
	var target := get_node_or_null(target_path) as Node3D
	if target == null or get_parent() == null:
		return
	RTSProjectile.launch(get_parent(), kind, from_pos, target,
		self, speed, damage_snapshot)


## Issue #307 P2 (§3.4): tower projectile arrival, server-side.
func _projectile_arrive(target: Node3D,
		_damage_snapshot: float) -> void:
	if target == null or not is_instance_valid(target):
		return
	target.take_damage(_tower_damage(), self)


## Issue #305 F3: one yield cycle. Each posted worker
## deposits rate * get_gather_mult * 5 s of food directly
## (the _do_gather shape: add_resource + match-stat
## record). The cycle index advances only on a deposit
## tick; with no workers posted there is no harvest and
## the cycle waits.
func _farm_yield_tick() -> void:
	var workers := _farm_workers()
	if workers.is_empty():
		return
	var mgr := _manager()
	if mgr == null or not mgr.has_method("get_gather_mult") \
			or not mgr.has_method("add_resource"):
		return
	var mult := float(mgr.call("get_gather_mult", faction))
	var age := 0
	if mgr.has_method("get_age"):
		age = int(mgr.call("get_age", faction))
	for u in workers:
		var amount := int(farm_cycle_rate(building_type, age,
				_farm_cycle) * mult * FARM_YIELD_CYCLE)
		if amount <= 0:
			continue
		mgr.call("add_resource", faction, "food", amount)
		if multiplayer.is_server() \
				and mgr.has_method("record_resource_gathered"):
			mgr.call("record_resource_gathered", faction,
				"food", amount)
	_farm_cycle += 1
	_update_farm_glow()
	# Issue #308 P2 (§3, replication ruled in §8.4): the
	# ripe/age visual state syncs to clients on cycle change
	# — before P2 the glow was host/solo-visible only.
	if multiplayer.is_server():
		rpc("sync_farm_glow", _farm_ripe, _farm_glow_age)


## Issue #305 F3: villagers currently posted to this farm.
func _farm_workers() -> Array:
	var out: Array = []
	for u in get_tree().get_nodes_in_group("rts_units"):
		if str(u.get("unit_type")) != "villager":
			continue
		if not bool(u.get("alive")):
			continue
		var ft = u.get("_farm_target")
		if ft == self and is_instance_valid(ft):
			out.append(u)
	return out


## Issue #305 F3 + #308 P2: ripe-glow. The Hollow glows
## while its current cycle is the burst one (cycle % 3 == 2);
## the Orchard's fruit brightens with age. With a 3D model
## the glow rides the named RipeGlow part's per-instance
## material (§3: Hollow red Color(1.0,0.15,0.1) energy 0.8
## while ripe, emission disabled when not ripe; Orchard
## violet Color(0.55,0.35,0.85) energy [0.2,0.5,0.9] by
## age — the age visual the billboard lost). Without a
## model the F3 fallback stays: red/violet primitive meshes
## pattern-matched by albedo, plus the billboard sprite's
## warm tint. Server computes ripe/age here; clients apply
## the synced state via sync_farm_glow (below).
func _update_farm_glow() -> void:
	var ripe := building_type == "bloodroot_hollow" \
			and _farm_cycle % FARM_BURST_RATES.size() == 2
	_farm_ripe = ripe
	var mgr := _manager()
	if mgr != null and mgr.has_method("get_age"):
		_farm_glow_age = clampi(
			int(mgr.call("get_age", faction)), 0, 2)
	_apply_farm_glow()


## The per-instance materials of the model's named RipeGlow
## part(s) (§2.5/§3). Materials were duplicated per farm at
## spawn (P1), so driving emission here never leaks to
## another farm. Empty when no model / no glow part.
func _ripe_glow_materials() -> Array:
	var out: Array = []
	var model := get_node_or_null("Body/FarmModel")
	if model == null:
		return out
	var stack: Array = [model]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is MeshInstance3D \
				and str(n.name).begins_with("RipeGlow"):
			var mi := n as MeshInstance3D
			if mi.mesh != null:
				for s in mi.mesh.get_surface_count():
					var mat := mi.get_surface_override_material(s)
					if mat == null:
						mat = mi.mesh.surface_get_material(s)
					if mat != null and not out.has(mat):
						out.append(mat)
		for c in n.get_children():
			stack.append(c)
	return out


## Apply _farm_ripe/_farm_glow_age to the visuals. Model
## path first (named part, no albedo pattern-matching);
## primitive/sprite fallback only when no glow part exists
## — with a model the direct Body meshes are the flag's,
## and a red/violet faction flag must not glow.
func _apply_farm_glow() -> void:
	var glow_mats := _ripe_glow_materials()
	if not glow_mats.is_empty():
		for mat in glow_mats:
			var sm := mat as StandardMaterial3D
			if sm == null:
				continue
			if building_type == "bloodroot_hollow":
				sm.emission_enabled = _farm_ripe
				sm.emission = Color(1.0, 0.15, 0.1)
				sm.emission_energy_multiplier = 0.8
			elif building_type == "aether_orchard":
				sm.emission_enabled = true
				sm.emission = Color(0.55, 0.35, 0.85)
				sm.emission_energy_multiplier = [0.2, 0.5, 0.9][
					clampi(_farm_glow_age, 0, 2)]
		return
	var body = get_node_or_null("Body")
	if body != null:
		for ch in body.get_children():
			if not (ch is MeshInstance3D):
				continue
			var mat := (ch as MeshInstance3D).material_override
			if mat == null or not (mat is StandardMaterial3D):
				continue
			var sm := mat as StandardMaterial3D
			var alb := sm.albedo_color
			if building_type == "bloodroot_hollow" and _farm_ripe \
					and alb.r > 0.6 and alb.g < 0.35:
				sm.emission_enabled = true
				sm.emission = Color(1.0, 0.15, 0.1)
				sm.emission_energy_multiplier = 0.8
			elif building_type == "aether_orchard" \
					and alb.r > 0.4 and alb.r < 0.7 \
					and alb.b > 0.7:
				# Fruit brightens with age (0.2 / 0.5 / 0.9).
				sm.emission_enabled = true
				sm.emission = Color(0.55, 0.35, 0.85)
				sm.emission_energy_multiplier = [0.2, 0.5, 0.9][
					clampi(_farm_glow_age, 0, 2)]
			elif building_type == "bloodroot_hollow":
				sm.emission_enabled = false
	var spr = get_node_or_null("Body/BuildingSprite")
	if spr != null and spr is Sprite3D:
		(spr as Sprite3D).modulate = Color(1.0, 0.6, 0.5) \
			if _farm_ripe else Color.WHITE


## Issue #308 P2 (§3): ripe/age replication. The server
## broadcasts on every yield-cycle change (see
## _farm_yield_tick); clients drive the same emission from
## the synced state. Server-origin rule as sync_hp: only
## the server (or the local path, sender 0) may write.
@rpc("any_peer", "call_local")
func sync_farm_glow(ripe: bool, age: int) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		push_warning("[D7] refused forged farm-glow sync on building %s from peer %d" % [name, sender])
		return
	_farm_ripe = ripe
	_farm_glow_age = clampi(age, 0, 2)
	_apply_farm_glow()


func _spawn_unit(unit_type: String) -> void:
	if rts_manager != null and rts_manager.has_method("spawn_unit"):
		rts_manager.call("spawn_unit", unit_type, faction, rally_point, civ)
	else:
		push_warning("[RTSBuilding] No rts_manager.spawn_unit; dropping trained %s." % unit_type)
	rpc("spawn_fx", rally_point)


## Issue #266: the manager for this building — the spawner-set
## rts_manager when present, else the group lookup.
func _manager() -> RTSManager:
	if rts_manager != null and is_instance_valid(rts_manager):
		return rts_manager as RTSManager
	if not is_inside_tree():
		return null
	return get_tree().get_first_node_in_group("rts_manager") as RTSManager


## Issue #266: invert the manager's faction_peers to find the faction
## a peer plays for (-1 when unknown). Used for kill attribution.
func _faction_for_peer(peer_id: int) -> int:
	var m := _manager()
	if m == null:
		return -1
	for fid in m.faction_peers:
		if int(m.faction_peers[fid]) == peer_id:
			return int(fid)
	return -1


## Issue #266: read the attacker faction off a damage-dealing node
## (RTS units carry "faction", player characters "rts_faction").
func _note_attacker(attacker: Node3D) -> void:
	if attacker == null:
		last_attacker_faction = -1
		return
	var af = attacker.get("faction")
	if af != null:
		last_attacker_faction = int(af)
		return
	var rf = attacker.get("rts_faction")
	last_attacker_faction = int(rf) if rf != null else -1


func take_damage(amount: float, attacker: Node3D = null) -> void:
	if not multiplayer.is_server():
		# Client: route to server.
		rpc_id(NetworkManager.server_peer_id, "rpc_take_damage", amount,
			attacker.get_multiplayer_authority() if attacker != null else 0)
		return
	# Issue #266: kill attribution — the attacker node is available on
	# the server path (RTS-unit attacks call this directly).
	_note_attacker(attacker)
	_apply_damage(amount)


@rpc("any_peer", "call_local")
func rpc_take_damage(amount: float, attacker_peer_id: int) -> void:
	if not multiplayer.is_server():
		return
	# Issue #165 Part B (D7): the claimed attacker_peer_id is
	# disregarded — the wire sender is the only identity.
	# Sender 0 is the trusted local path and applies unchanged.
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		# Issue #266: trusted local path — the caller passed the
		# attacker's peer id (player.gd's server branch); resolve it.
		last_attacker_faction = _faction_for_peer(attacker_peer_id)
		_apply_damage(amount)
		return
	var applied := _srv_validate_hit(amount, sender)
	if applied < 0.0:
		return
	# Issue #266: the wire sender is the only identity (D7).
	last_attacker_faction = _faction_for_peer(sender)
	_apply_damage(applied)


## Issue #165 Part B (D7): validation bounds for remote damage
## claims — bounds, not balance numbers.
const MIN_HIT_INTERVAL := 0.25
## Issue #184 (section 4b): the attack-speed-scaled floor never
## divides below this absolute bound. PLACEHOLDER — Jesse's at tuning.
const ABSOLUTE_MIN_HIT_INTERVAL := 0.10
const HIT_RANGE_SLACK := 3.0
## Absolute per-hit ceiling (the amendment's route (b)): the
## audited max legitimate hit is ~500 (damage x buff product
## in _damage_rts_targets; damage/buffs do not replicate
## server-side, so no sender-side referent exists to key to).
const RTS_DAMAGE_CEILING := 1000.0

## Last accepted remote hit per sender peer (seconds), for the
## MIN_HIT_INTERVAL rate floor. Server-side state only.
var _hit_last_by: Dictionary = {}


## Server-side validation of one remote damage claim. Returns
## the amount to apply, or -1.0 to refuse the hit outright.
## Identical shape on RTSUnit.
func _srv_validate_hit(amount: float, sender: int) -> float:
	if amount <= 0.0:
		return -1.0
	# The sender must be a live player on this server.
	var sp: Node3D = null
	for p in get_tree().get_nodes_in_group("players"):
		if p.get_multiplayer_authority() == sender:
			sp = p as Node3D
			break
	if sp == null or not bool(sp.get("alive")):
		return -1.0
	# Faction hostility: a factionless sender (rts_faction -1,
	# the AI/unassigned seat) is a valid attacker for all.
	var sf := int(sp.get("rts_faction"))
	if sf != -1 and sf == faction:
		return -1.0
	# Range: the sender's server-side position must be within
	# this target's attack reach + slack.
	if sp.global_position.distance_to(global_position) > _tower_range() + HIT_RANGE_SLACK:
		return -1.0
	# Rate floor: one sender cannot hit the same target more
	# often than MIN_HIT_INTERVAL; distinct targets unaffected.
	var now := Time.get_ticks_msec() / 1000.0
	var attacker_mult := 1.0
	if sp.has_method("atk_spd_mult"):
		attacker_mult = float(sp.call("atk_spd_mult"))
	var floor_interval := maxf(MIN_HIT_INTERVAL / attacker_mult, ABSOLUTE_MIN_HIT_INTERVAL)
	if float(_hit_last_by.get(sender, -10.0)) + floor_interval > now:
		return -1.0
	# Clamp-and-log at min(ceiling, this target's max_hp) —
	# server-known quantities only (the amendment's route (b));
	# the max_hp term caps any single call at one full bar,
	# and a legit hit at the ceiling is clamped, never refused.
	var applied := amount
	var cap := minf(RTS_DAMAGE_CEILING, max_hp)
	if applied > cap:
		push_warning("[D7] clamped damage %.1f -> %.1f on building %s from peer %d" % [amount, cap, name, sender])
		applied = cap
	_hit_last_by[sender] = now
	return applied


func _apply_damage(amount: float) -> void:
	# Server-authoritative damage.
	if destroyed:
		return
	hp -= amount
	rpc("sync_hp", hp)
	rpc("hit_fx", amount)
	if hp <= 0.0:
		hp = 0.0
		destroyed = true
		# Issue #299 (ruled §9.5): a destroyed building refunds
		# its unstarted queue items in full. Issue #311 (Jesse
		# ruling 2026-12-13): the in-progress head (queue[0]
		# with a live train timer — the unit currently
		# training) refunds 50% of its cost; no in-progress
		# head, no refund. Money never vanishes silently.
		if multiplayer.is_server():
			if not production_queue.is_empty() and _train_t > 0.0:
				_refund(str(production_queue[0]), 0.5)
			for i in range(1, production_queue.size()):
				_refund(str(production_queue[i]), 1.0)
			production_queue.clear()
			_train_t = 0.0
			_sync_queue()
		# Issue #305 F3 (§4.4): a destroyed farm unposts its
		# workers — they idle where they stand, no auto-repost,
		# no auto-return to nodes. order_hold clears the farm
		# slot (and every other order slot) the same way a
		# manual hold does.
		if CivData.is_farm_type(building_type):
			for u in _farm_workers():
				if u.has_method("order_hold"):
					u.call("order_hold")
		rpc("destroy_fx")
		# Issue #266: record the destruction (server-side) before the
		# elimination check — the results timeline needs the killer.
		if multiplayer.is_server():
			var m := _manager()
			if m != null and m.has_method("record_building_destroyed"):
				m.call("record_building_destroyed", faction, last_attacker_faction, building_type)
		if rts_manager != null and rts_manager.has_method("on_building_destroyed"):
			rts_manager.call("on_building_destroyed", self)


## Issue #113 Phase 3: server-side repair (the mirror of _apply_damage).
## The wrench channel calls this on the server only. Destroyed buildings
## are never resurrected; HP syncs through the existing sync_hp path.
func repair(amount: float) -> void:
	if not multiplayer.is_server():
		return
	if destroyed or hp <= 0.0 or hp >= max_hp:
		return
	hp = minf(max_hp, hp + amount)
	rpc("sync_hp", hp)
	rpc("repair_fx", hp >= max_hp)


@rpc("any_peer", "call_local")
func repair_fx(complete: bool = false) -> void:
	Effects.burst(get_parent(), global_position + Vector3(0, 1.2, 0), Color(0.55, 0.95, 0.6), 8, 3.0)
	AudioManager.sfx("repair_complete" if complete else "wrench_turn", global_position)


func display_name() -> String:
	match building_type:
		"town_hall":
			return "Town Hall"
		"house":
			return "House"
		"barracks":
			return "Barracks"
		"archery_range":
			return "Archery Range"
		"market":
			return "Market"
		"siege_workshop":
			return "Siege Workshop"
		"monastery":
			return "Monastery"
		"dock":
			return "Dock"
		"tower":
			return "Tower"
		"bastion", "hideout", "spire", "guild_hall":
			return CivData.type_display_name(building_type)
	return building_type


# --- Visuals (primitives, ~2-3m tall) ---

func _mat(color: Color) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.roughness = 0.9
	return m


func _box(parent: Node3D, size: Vector3, pos: Vector3, color: Color) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	mi.mesh = mesh
	mi.material_override = _mat(color)
	mi.position = pos
	parent.add_child(mi)
	return mi


## Issue #301: civ-unique buildings render their cut sprite as a
## billboard (~2.5 m) instead of code primitives. Path follows the
## unit convention: <civ_id>_<building_type>.png (the Architect
## files are copied as architect_* — the civ id is "architect",
## not "architects_guild"). Returns true when the billboard was
## built; primitives remain the fallback when the texture is absent.
func _build_unique_billboard() -> bool:
	if civ == null:
		return false
	var tex_path := "res://assets/sprites/rts/%s_%s.png" % [civ.civ_id, building_type]
	if not ResourceLoader.exists(tex_path):
		return false
	var spr := Sprite3D.new()
	spr.name = "BuildingSprite"
	spr.texture = load(tex_path) as Texture2D
	spr.billboard = BaseMaterial3D.BILLBOARD_FIXED_Y
	if spr.texture != null and spr.texture.get_height() > 0:
		spr.pixel_size = 2.5 / spr.texture.get_height()
	else:
		spr.pixel_size = 0.01
	spr.position = Vector3(0, 1.25, 0)
	_body_root.add_child(spr)
	return true


## Issue #308 P1: farm 3D model route (spec §2/§5/§6). The
## path mirrors the billboard hook exactly —
## <civ_id>_<building_type>.glb under assets/models/rts/ — so
## no registry table is needed. Each .glb loads once via a
## static cache (the PropBuilder pattern) and instantiates
## per farm under Body; mesh resources stay shared across
## instances. Materials duplicate per farm instance at spawn
## (<= 8 by contract) so construction dim (§4) and the
## RipeGlow emission (§3) never leak across farms. The model
## is authored to the contract (footprint-center origin, base
## y=0, front +Z, meter scale): no offset, no runtime rescale.
## Returns true when the model was built; the caller then
## skips the primitives (chain: model -> primitives — the
## farm billboard retired in P3, §5).
static var _farm_model_cache: Dictionary = {}


func _build_farm_model() -> bool:
	if civ == null:
		return false
	var model_path := "res://assets/models/rts/%s_%s.glb" \
		% [civ.civ_id, building_type]
	if not ResourceLoader.exists(model_path):
		return false
	var scene: PackedScene = _farm_model_cache.get(model_path)
	if scene == null:
		scene = load(model_path) as PackedScene
		if scene == null:
			return false
		_farm_model_cache[model_path] = scene
	var model := scene.instantiate() as Node3D
	if model == null:
		return false
	model.name = "FarmModel"
	_body_root.add_child(model)
	_duplicate_model_materials(model)
	_collect_motion_nodes(model)
	return true


## Issue #308 P3 (§2.5/§2.6): record the model's named
## motion subnodes — Waterwheel (Granary Engine) and
## Canopy* (Aether Orchard) — with each canopy's authored
## base rotation, so the sway oscillates around it.
func _collect_motion_nodes(model: Node) -> void:
	_motion_wheel = null
	_motion_canopies.clear()
	_motion_canopy_base.clear()
	var stack: Array = [model]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is Node3D:
			if n.name == "Waterwheel":
				_motion_wheel = n as Node3D
			elif str(n.name).begins_with("Canopy"):
				_motion_canopies.append(n)
				_motion_canopy_base.append((n as Node3D).rotation)
		for c in n.get_children():
			stack.append(c)


## Issue #308 P3 (§2.6): advance the farm model's motion —
## waterwheel rotation.x increment, canopy sway. Paused
## under construction and once destroyed (the dim/hidden
## states); presentation only, never replicated.
func _tick_farm_motion(delta: float) -> void:
	if under_construction or destroyed:
		return
	if _motion_wheel == null and _motion_canopies.is_empty():
		return
	_motion_t += delta
	if _motion_wheel != null and is_instance_valid(_motion_wheel):
		_motion_wheel.rotation.x = fmod(
			_motion_wheel.rotation.x + 0.6 * delta, TAU)
	for i in _motion_canopies.size():
		var canopy := _motion_canopies[i] as Node3D
		if canopy == null or not is_instance_valid(canopy):
			continue
		var base: Vector3 = _motion_canopy_base[i]
		canopy.rotation.z = base.z \
			+ sin(_motion_t * 1.4 + float(i) * 1.7) * 0.045
		canopy.rotation.x = base.x \
			+ cos(_motion_t * 1.1 + float(i) * 2.3) * 0.03


## Per-instance material duplication for a farm model (§4/§6):
## every surface material is duplicated once per farm (a
## material shared by several surfaces stays shared within
## the instance) and set as the surface override. The mesh
## resources themselves are never duplicated.
func _duplicate_model_materials(model: Node) -> void:
	var dupes: Dictionary = {}
	var stack: Array = [model]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is MeshInstance3D:
			var mi := n as MeshInstance3D
			if mi.mesh != null:
				for s in mi.mesh.get_surface_count():
					var mat := mi.get_surface_override_material(s)
					if mat == null:
						mat = mi.mesh.surface_get_material(s)
					if mat == null:
						continue
					if not dupes.has(mat):
						dupes[mat] = mat.duplicate()
					mi.set_surface_override_material(s, dupes[mat])
		for c in n.get_children():
			stack.append(c)


func _build_visuals() -> void:
	_body_root = Node3D.new()
	_body_root.name = "Body"
	add_child(_body_root)
	var wood := Color(0.45, 0.3, 0.16)
	var stone := Color(0.55, 0.55, 0.58)
	var roof_c := Color(0.5, 0.16, 0.12)
	# Faction banner: unique per-faction color (Jesse 2026-10-10), not the
	# civ color, so every player's buildings are visually distinct.
	var accent: Color = RTSManager.faction_color(faction)

	var col := CollisionShape3D.new()
	var shape := BoxShape3D.new()
	match building_type:
		"town_hall":
			# Large hall: 3.4 x 2.2 x 3.4 + pyramid roof.
			_box(_body_root, Vector3(3.4, 2.2, 3.4), Vector3(0, 1.1, 0), stone)
			_box(_body_root, Vector3(3.7, 0.25, 3.7), Vector3(0, 2.3, 0), wood)
			var pyr := MeshInstance3D.new()
			var cm := CylinderMesh.new()
			cm.radial_segments = 4
			cm.top_radius = 0.05
			cm.bottom_radius = 2.6
			cm.height = 1.2
			pyr.mesh = cm
			pyr.material_override = _mat(roof_c)
			pyr.position = Vector3(0, 3.0, 0)
			pyr.rotation.y = PI / 4.0
			_body_root.add_child(pyr)
			# Faction banner on the front face.
			_box(_body_root, Vector3(0.9, 1.2, 0.08), Vector3(0, 1.4, 1.72), accent)
			shape.size = Vector3(3.4, 2.6, 3.4)
			col.position = Vector3(0, 1.3, 0)
		"barracks":
			# Long hall: 4.6 x 1.7 x 2.4 + flat slab roof.
			_box(_body_root, Vector3(4.6, 1.7, 2.4), Vector3(0, 0.85, 0), wood)
			_box(_body_root, Vector3(5.0, 0.22, 2.8), Vector3(0, 1.8, 0), roof_c)
			# Faction trim along the roof edge.
			_box(_body_root, Vector3(5.0, 0.12, 0.15), Vector3(0, 1.68, 1.35), accent)
			_box(_body_root, Vector3(5.0, 0.12, 0.15), Vector3(0, 1.68, -1.35), accent)
			shape.size = Vector3(4.6, 2.0, 2.4)
			col.position = Vector3(0, 1.0, 0)
		"archery_range":
			# Compact range: 2.6 x 1.6 x 2.6 + target decoration.
			_box(_body_root, Vector3(2.6, 1.6, 2.6), Vector3(0, 0.8, 0), wood)
			_box(_body_root, Vector3(2.9, 0.2, 2.9), Vector3(0, 1.7, 0), roof_c)
			# Target: post + white disc + red center.
			var post := MeshInstance3D.new()
			var pm := CylinderMesh.new()
			pm.top_radius = 0.06
			pm.bottom_radius = 0.06
			pm.height = 1.0
			post.mesh = pm
			post.material_override = _mat(wood)
			post.position = Vector3(0, 2.3, 0)
			_body_root.add_child(post)
			var disc := MeshInstance3D.new()
			var dm := CylinderMesh.new()
			dm.top_radius = 0.45
			dm.bottom_radius = 0.45
			dm.height = 0.08
			disc.mesh = dm
			disc.material_override = _mat(Color(0.92, 0.92, 0.92))
			disc.rotation.x = PI / 2.0
			disc.position = Vector3(0, 2.6, 0.1)
			_body_root.add_child(disc)
			var bull := MeshInstance3D.new()
			var bm := CylinderMesh.new()
			bm.top_radius = 0.16
			bm.bottom_radius = 0.16
			bm.height = 0.1
			bull.mesh = bm
			bull.material_override = _mat(Color(0.85, 0.15, 0.15))
			bull.rotation.x = PI / 2.0
			bull.position = Vector3(0, 2.6, 0.12)
			_body_root.add_child(bull)
			shape.size = Vector3(2.6, 2.0, 2.6)
			col.position = Vector3(0, 1.0, 0)
		"market":
			# Open stall: counter + striped awning on posts + crates beside.
			_box(_body_root, Vector3(3.0, 0.9, 1.6), Vector3(0, 0.45, 0), wood)
			# Awning posts.
			for px in [-1.4, 1.4]:
				for pz in [-0.7, 0.7]:
					var post := MeshInstance3D.new()
					var pm := CylinderMesh.new()
					pm.top_radius = 0.05
					pm.bottom_radius = 0.05
					pm.height = 2.2
					post.mesh = pm
					post.material_override = _mat(wood)
					post.position = Vector3(px, 1.1, pz)
					_body_root.add_child(post)
			# Striped awning: alternating accent/white slats.
			for i in 6:
				var slat_c := accent if i % 2 == 0 else Color(0.93, 0.9, 0.82)
				_box(_body_root, Vector3(0.55, 0.08, 2.0), Vector3(-1.375 + i * 0.55, 2.25, 0), slat_c)
			# Crates stacked beside the stall.
			_box(_body_root, Vector3(0.7, 0.7, 0.7), Vector3(2.0, 0.35, 0.4), wood)
			_box(_body_root, Vector3(0.55, 0.55, 0.55), Vector3(2.0, 0.97, 0.4), wood)
			_box(_body_root, Vector3(0.6, 0.6, 0.6), Vector3(-2.0, 0.3, -0.3), wood)
			shape.size = Vector3(3.2, 2.4, 2.0)
			col.position = Vector3(0, 1.2, 0)
		"siege_workshop":
			# Workshop hall: 3.6 x 2.0 x 2.8 + catapult parts parked outside.
			_box(_body_root, Vector3(3.6, 2.0, 2.8), Vector3(0, 1.0, 0), wood)
			_box(_body_root, Vector3(4.0, 0.22, 3.2), Vector3(0, 2.1, 0), roof_c)
			# Faction trim.
			_box(_body_root, Vector3(4.0, 0.12, 0.15), Vector3(0, 1.98, 1.55), accent)
			# Catapult frame outside: two wheels + arm.
			for wx in [-0.5, 0.5]:
				var wheel := MeshInstance3D.new()
				var wm := CylinderMesh.new()
				wm.top_radius = 0.35
				wm.bottom_radius = 0.35
				wm.height = 0.1
				wheel.mesh = wm
				wheel.material_override = _mat(Color(0.35, 0.25, 0.15))
				wheel.rotation.z = PI / 2.0
				wheel.position = Vector3(2.6 + wx, 0.35, 0.8)
				_body_root.add_child(wheel)
			_box(_body_root, Vector3(1.4, 0.15, 0.5), Vector3(2.6, 0.55, 0.8), wood)
			var arm := MeshInstance3D.new()
			var am := CylinderMesh.new()
			am.top_radius = 0.06
			am.bottom_radius = 0.06
			am.height = 1.6
			arm.mesh = am
			arm.material_override = _mat(wood)
			arm.rotation.z = -0.7
			arm.position = Vector3(2.9, 1.2, 0.8)
			_body_root.add_child(arm)
			shape.size = Vector3(3.6, 2.4, 2.8)
			col.position = Vector3(0, 1.2, 0)
		"monastery":
			# Small chapel: stone nave + steeple tower + gold cross.
			_box(_body_root, Vector3(2.6, 1.8, 3.2), Vector3(0, 0.9, 0), stone)
			_box(_body_root, Vector3(2.9, 0.2, 3.5), Vector3(0, 1.9, 0), roof_c)
			# Steeple tower at the front.
			_box(_body_root, Vector3(1.0, 2.6, 1.0), Vector3(0, 1.3, 1.8), stone)
			var spire := MeshInstance3D.new()
			var sm := CylinderMesh.new()
			sm.radial_segments = 4
			sm.top_radius = 0.05
			sm.bottom_radius = 0.7
			sm.height = 1.0
			spire.mesh = sm
			spire.material_override = _mat(roof_c)
			spire.position = Vector3(0, 3.1, 1.8)
			spire.rotation.y = PI / 4.0
			_body_root.add_child(spire)
			# Gold cross on top of the steeple.
			_box(_body_root, Vector3(0.08, 0.5, 0.08), Vector3(0, 3.85, 1.8), Color(0.95, 0.8, 0.3))
			_box(_body_root, Vector3(0.3, 0.08, 0.08), Vector3(0, 3.95, 1.8), Color(0.95, 0.8, 0.3))
			# Dark arched doorway.
			_box(_body_root, Vector3(0.8, 1.2, 0.1), Vector3(0, 0.6, 1.62), Color(0.15, 0.1, 0.08))
			shape.size = Vector3(2.6, 2.6, 4.4)
			col.position = Vector3(0, 1.3, 0.4)
		"dock":
			# Wooden pier: platform on posts + loading crane.
			_box(_body_root, Vector3(4.0, 0.25, 2.4), Vector3(0, 0.35, 0), wood)
			for px in [-1.8, -0.6, 0.6, 1.8]:
				for pz in [-1.0, 1.0]:
					var post := MeshInstance3D.new()
					var pm2 := CylinderMesh.new()
					pm2.top_radius = 0.09
					pm2.bottom_radius = 0.09
					pm2.height = 0.9
					post.mesh = pm2
					post.material_override = _mat(wood.darkened(0.2))
					post.position = Vector3(px, 0.0, pz)
					_body_root.add_child(post)
			# Loading crane at the corner.
			_box(_body_root, Vector3(0.15, 1.6, 0.15), Vector3(1.6, 1.2, 0.8), wood.darkened(0.1))
			_box(_body_root, Vector3(1.2, 0.12, 0.12), Vector3(1.1, 1.9, 0.8), wood.darkened(0.1))
			# Faction trim on the platform edge.
			_box(_body_root, Vector3(4.0, 0.08, 0.12), Vector3(0, 0.5, 1.15), accent)
			shape.size = Vector3(4.0, 1.0, 2.4)
			col.position = Vector3(0, 0.5, 0)
		"tower":
			# Stone watchtower: tapered shaft + crenellated top + faction banner.
			var shaft := MeshInstance3D.new()
			var sm := CylinderMesh.new()
			sm.top_radius = 0.9
			sm.bottom_radius = 1.2
			sm.height = 3.0
			sm.radial_segments = 8
			shaft.mesh = sm
			shaft.material_override = _mat(stone)
			shaft.position = Vector3(0, 1.5, 0)
			_body_root.add_child(shaft)
			# Top platform.
			_box(_body_root, Vector3(2.4, 0.3, 2.4), Vector3(0, 3.1, 0), stone.darkened(0.1))
			# Crenellations.
			for cx in [-1.0, -0.33, 0.33, 1.0]:
				for cz in [-1.0, 1.0]:
					_box(_body_root, Vector3(0.3, 0.4, 0.3), Vector3(cx, 3.45, cz), stone.darkened(0.15))
				for cx2 in [-1.0, 1.0]:
					_box(_body_root, Vector3(0.3, 0.4, 0.3), Vector3(cx2, 3.45, cx), stone.darkened(0.15))
			# Faction banner.
			_box(_body_root, Vector3(0.7, 0.9, 0.06), Vector3(0, 2.2, 1.15), accent)
			shape.size = Vector3(2.4, 3.6, 2.4)
			col.position = Vector3(0, 1.8, 0)
		"house":
			# Small cottage: 2.2 x 1.4 x 2.0 + gabled roof + chimney.
			_box(_body_root, Vector3(2.2, 1.4, 2.0), Vector3(0, 0.7, 0), wood)
			var roof := MeshInstance3D.new()
			var rm := CylinderMesh.new()
			rm.radial_segments = 4
			rm.top_radius = 0.05
			rm.bottom_radius = 1.7
			rm.height = 0.9
			roof.mesh = rm
			roof.material_override = _mat(roof_c)
			roof.position = Vector3(0, 1.85, 0)
			roof.rotation.y = PI / 4.0
			_body_root.add_child(roof)
			# Chimney.
			_box(_body_root, Vector3(0.3, 0.9, 0.3), Vector3(0.7, 2.0, 0.4), stone.darkened(0.1))
			# Door + window.
			_box(_body_root, Vector3(0.5, 0.9, 0.08), Vector3(-0.4, 0.45, 1.02), Color(0.15, 0.1, 0.08))
			_box(_body_root, Vector3(0.4, 0.4, 0.08), Vector3(0.5, 0.8, 1.02), Color(0.95, 0.9, 0.6))
			# Faction trim along the eaves.
			_box(_body_root, Vector3(2.3, 0.1, 0.1), Vector3(0, 1.42, 1.0), accent)
			shape.size = Vector3(2.2, 1.6, 2.0)
			col.position = Vector3(0, 0.8, 0)
		"bastion":
			# Issue #301: cut-sprite billboard replaces the
			# primitives when the texture exists; the primitives
			# below are the fallback.
			if not _build_unique_billboard():
				# Issue #297: fortified tower variant — wider shaft,
				# double crenellations, iron gate.
				var bshaft := MeshInstance3D.new()
				var bsm := CylinderMesh.new()
				bsm.top_radius = 1.2
				bsm.bottom_radius = 1.6
				bsm.height = 3.4
				bsm.radial_segments = 8
				bshaft.mesh = bsm
				bshaft.material_override = _mat(stone.darkened(0.15))
				bshaft.position = Vector3(0, 1.7, 0)
				_body_root.add_child(bshaft)
				_box(_body_root, Vector3(3.0, 0.35, 3.0), Vector3(0, 3.55, 0), stone.darkened(0.2))
				for cx in [-1.3, -0.45, 0.45, 1.3]:
					for cz in [-1.3, 1.3]:
						_box(_body_root, Vector3(0.4, 0.5, 0.4), Vector3(cx, 3.95, cz), stone.darkened(0.25))
				_box(_body_root, Vector3(0.9, 1.4, 0.1), Vector3(0, 0.7, 1.45), Color(0.2, 0.2, 0.25))
				_box(_body_root, Vector3(0.9, 1.1, 0.06), Vector3(0, 2.5, 1.35), accent)
			shape.size = Vector3(3.0, 4.0, 3.0)
			col.position = Vector3(0, 2.0, 0)
		"hideout":
			# Issue #301: cut-sprite billboard replaces the
			# primitives when the texture exists; the primitives
			# below are the fallback.
			if not _build_unique_billboard():
				# Issue #297: low camouflaged hut under a leaf canopy.
				_box(_body_root, Vector3(2.4, 1.1, 2.2), Vector3(0, 0.55, 0), wood.darkened(0.25))
				var canopy := MeshInstance3D.new()
				var cm2 := SphereMesh.new()
				cm2.radius = 1.9
				cm2.height = 1.6
				canopy.mesh = cm2
				canopy.material_override = _mat(Color(0.2, 0.42, 0.18))
				canopy.position = Vector3(0, 1.7, 0)
				_body_root.add_child(canopy)
				_box(_body_root, Vector3(0.7, 0.9, 0.08), Vector3(0, 0.45, 1.12), Color(0.1, 0.08, 0.06))
				_box(_body_root, Vector3(2.5, 0.1, 0.12), Vector3(0, 1.12, 1.1), accent)
			shape.size = Vector3(2.6, 1.8, 2.4)
			col.position = Vector3(0, 0.9, 0)
		"spire":
			# Issue #301: cut-sprite billboard replaces the
			# primitives when the texture exists; the primitives
			# below are the fallback.
			if not _build_unique_billboard():
				# Issue #297: tall arcane spire with a floating crystal.
				var sshaft := MeshInstance3D.new()
				var ssm := CylinderMesh.new()
				ssm.top_radius = 0.55
				ssm.bottom_radius = 1.1
				ssm.height = 4.2
				ssm.radial_segments = 6
				sshaft.mesh = ssm
				sshaft.material_override = _mat(stone.lightened(0.1))
				sshaft.position = Vector3(0, 2.1, 0)
				_body_root.add_child(sshaft)
				var crystal := MeshInstance3D.new()
				var crm := CylinderMesh.new()
				crm.radial_segments = 4
				crm.top_radius = 0.02
				crm.bottom_radius = 0.45
				crm.height = 1.1
				crystal.mesh = crm
				crystal.material_override = _mat(Color(0.45, 0.65, 1.0))
				crystal.position = Vector3(0, 4.9, 0)
				crystal.rotation.y = PI / 4.0
				_body_root.add_child(crystal)
				_box(_body_root, Vector3(0.8, 1.3, 0.1), Vector3(0, 0.65, 1.0), Color(0.15, 0.12, 0.25))
				_box(_body_root, Vector3(0.7, 0.9, 0.06), Vector3(0, 2.6, 0.82), accent)
			shape.size = Vector3(2.2, 4.4, 2.2)
			col.position = Vector3(0, 2.2, 0)
		"guild_hall":
			# Issue #301: cut-sprite billboard replaces the
			# primitives when the texture exists; the primitives
			# below are the fallback.
			if not _build_unique_billboard():
				# Issue #297: broad hall with a gear-and-hammer sign.
				_box(_body_root, Vector3(4.2, 2.0, 3.0), Vector3(0, 1.0, 0), wood.lightened(0.1))
				_box(_body_root, Vector3(4.6, 0.25, 3.4), Vector3(0, 2.1, 0), Color(0.55, 0.38, 0.14))
				_box(_body_root, Vector3(4.3, 0.14, 0.16), Vector3(0, 1.95, 1.55), accent)
				var gear := MeshInstance3D.new()
				var gm := CylinderMesh.new()
				gm.top_radius = 0.55
				gm.bottom_radius = 0.55
				gm.height = 0.12
				gm.radial_segments = 8
				gear.mesh = gm
				gear.material_override = _mat(Color(0.85, 0.65, 0.25))
				gear.rotation.x = PI / 2.0
				gear.position = Vector3(0, 2.75, 1.2)
				_body_root.add_child(gear)
				_box(_body_root, Vector3(1.0, 1.5, 0.1), Vector3(0, 0.75, 1.52), Color(0.2, 0.13, 0.08))
			shape.size = Vector3(4.2, 2.6, 3.0)
			col.position = Vector3(0, 1.3, 0)
		"legion_fields":
			# Issue #308: 3D model first, then primitives
			# (chain §5; the farm billboard retired in P3).
			# Fenced plot, straight furrows, granary hut,
			# wheat sheaves.
			if not _build_farm_model():
				_box(_body_root, Vector3(4.4, 0.25, 3.4), Vector3(0, 0.12, 0), Color(0.35, 0.25, 0.12))
				for fz in [-1.2, -0.4, 0.4, 1.2]:
					_box(_body_root, Vector3(4.0, 0.12, 0.3), Vector3(0, 0.3, fz), Color(0.75, 0.6, 0.25))
				_box(_body_root, Vector3(1.0, 1.0, 1.0), Vector3(1.8, 0.75, -1.2), wood)
				_box(_body_root, Vector3(1.2, 0.2, 1.2), Vector3(1.8, 1.35, -1.2), roof_c)
				_box(_body_root, Vector3(0.5, 0.5, 0.5), Vector3(-1.8, 0.5, 1.2), Color(0.85, 0.7, 0.3))
				_box(_body_root, Vector3(4.6, 0.3, 0.12), Vector3(0, 0.4, 1.75), Color(0.45, 0.45, 0.48))
				_box(_body_root, Vector3(4.6, 0.3, 0.12), Vector3(0, 0.4, -1.75), Color(0.45, 0.45, 0.48))
			shape.size = Vector3(4.4, 1.6, 3.4)
			col.position = Vector3(0, 0.8, 0)
		"bloodroot_hollow":
			# Issue #308: model -> primitives (chain §5;
			# billboard retired in P3). Shadowed hollow:
			# dark soil mounds, pale mushrooms, blood-red
			# root clusters, totem.
			if not _build_farm_model():
				_box(_body_root, Vector3(4.0, 0.3, 3.2), Vector3(0, 0.15, 0), Color(0.12, 0.08, 0.14))
				for mx in [-1.4, 0.0, 1.4]:
					var mound := MeshInstance3D.new()
					var mm := SphereMesh.new()
					mm.radius = 0.7
					mm.height = 0.8
					mound.mesh = mm
					mound.material_override = _mat(Color(0.2, 0.12, 0.1))
					mound.position = Vector3(mx, 0.4, 0.6)
					_body_root.add_child(mound)
				_box(_body_root, Vector3(0.5, 0.6, 0.5), Vector3(-0.8, 0.6, -1.0), Color(0.75, 0.1, 0.12))
				_box(_body_root, Vector3(0.5, 0.6, 0.5), Vector3(0.9, 0.6, -1.0), Color(0.75, 0.1, 0.12))
				var mush := MeshInstance3D.new()
				var msm := SphereMesh.new()
				msm.radius = 0.35
				msm.height = 0.3
				mush.mesh = msm
				mush.material_override = _mat(Color(0.9, 0.88, 0.8))
				mush.position = Vector3(0.2, 0.9, 0.2)
				_body_root.add_child(mush)
				_box(_body_root, Vector3(0.25, 1.6, 0.25), Vector3(-1.8, 0.8, -1.2), Color(0.15, 0.1, 0.08))
			shape.size = Vector3(4.0, 1.8, 3.2)
			col.position = Vector3(0, 0.9, 0)
		"aether_orchard":
			# Issue #308: model -> primitives (chain §5;
			# billboard retired in P3). Slender mana-fruit
			# trees, stone circle.
			if not _build_farm_model():
				var ring := MeshInstance3D.new()
				var rm := CylinderMesh.new()
				rm.top_radius = 2.0
				rm.bottom_radius = 2.0
				rm.height = 0.15
				rm.radial_segments = 12
				ring.mesh = rm
				ring.material_override = _mat(stone)
				ring.position = Vector3(0, 0.08, 0)
				_body_root.add_child(ring)
				for tx in [-1.2, 0.0, 1.2]:
					var trunk := MeshInstance3D.new()
					var tm2 := CylinderMesh.new()
					tm2.top_radius = 0.12
					tm2.bottom_radius = 0.18
					tm2.height = 1.6
					tm2.radial_segments = 6
					trunk.mesh = tm2
					trunk.material_override = _mat(Color(0.3, 0.2, 0.12))
					trunk.position = Vector3(tx, 0.8, 0.0)
					_body_root.add_child(trunk)
					var fruit := MeshInstance3D.new()
					var fm := SphereMesh.new()
					fm.radius = 0.7
					fm.height = 0.9
					fruit.mesh = fm
					fruit.material_override = _mat(Color(0.55, 0.35, 0.85))
					fruit.position = Vector3(tx, 2.0, 0.0)
					_body_root.add_child(fruit)
			shape.size = Vector3(4.0, 2.6, 3.0)
			col.position = Vector3(0, 1.3, 0)
		"granary_engine":
			# Issue #308: model -> primitives (chain §5;
			# billboard retired in P3). Stone granary,
			# timber mill frame, brass wheel, irrigation
			# channels.
			if not _build_farm_model():
				_box(_body_root, Vector3(3.2, 2.0, 2.6), Vector3(0, 1.0, 0), stone)
				_box(_body_root, Vector3(3.6, 0.25, 3.0), Vector3(0, 2.1, 0), Color(0.55, 0.38, 0.14))
				_box(_body_root, Vector3(0.2, 2.2, 2.8), Vector3(1.7, 1.1, 0), wood.lightened(0.1))
				var wheel := MeshInstance3D.new()
				var wm := CylinderMesh.new()
				wm.top_radius = 0.8
				wm.bottom_radius = 0.8
				wm.height = 0.2
				wm.radial_segments = 8
				wheel.mesh = wm
				wheel.material_override = _mat(Color(0.85, 0.65, 0.25))
				wheel.rotation.x = PI / 2.0
				wheel.position = Vector3(-1.7, 1.0, 0)
				_body_root.add_child(wheel)
				for cz in [-1.0, 1.0]:
					_box(_body_root, Vector3(4.4, 0.1, 0.3), Vector3(0, 0.15, cz), Color(0.4, 0.55, 0.65))
			shape.size = Vector3(3.6, 2.4, 3.0)
			col.position = Vector3(0, 1.2, 0)
	add_child(col)
	# Faction flag on top of every building.
	_build_flag(accent)
	# Jesse 2026-10-11: billboarded name label above the building.
	_build_name_label()


func _build_flag(accent: Color) -> void:
	var top_y := 3.6
	match building_type:
		"barracks":
			top_y = 2.1
		"archery_range":
			top_y = 2.9
		"market":
			top_y = 2.4
		"siege_workshop":
			top_y = 2.4
		"monastery":
			top_y = 4.2
		"dock":
			top_y = 2.2
		"tower":
			top_y = 3.9
		"house":
			top_y = 2.5
	var pole := MeshInstance3D.new()
	var pm := CylinderMesh.new()
	pm.top_radius = 0.03
	pm.bottom_radius = 0.03
	pm.height = 1.0
	pole.mesh = pm
	pole.material_override = _mat(Color(0.3, 0.22, 0.14))
	pole.position = Vector3(0, top_y + 0.5, 0)
	_body_root.add_child(pole)
	# Waving banner: thin faction-colored box.
	_box(_body_root, Vector3(0.55, 0.35, 0.04), Vector3(0.3, top_y + 0.78, 0), accent)


func _build_hp_bar() -> void:
	# Floating HP bar above the building: the shared form (#179) —
	# a "HealthBar" Node3D holding ONE billboarded, no-depth-test
	# Sprite3D with a 200x22 code-drawn texture (dark border + red
	# gradient fill), replacing the flat quad pair.
	var h := 3.8
	match building_type:
		"barracks":
			h = 2.6
		"archery_range":
			h = 3.2
		"market":
			h = 2.8
		"siege_workshop":
			h = 3.0
		"monastery":
			h = 4.6
		"dock":
			h = 2.6
		"tower":
			h = 4.4
	# Bar width by footprint class (placeholder sizes for
	# Jesse/Art, tracker item 33): the wide-footprint types get
	# the town-hall-class bar (2.6 m, under the town hall's 3.4 m
	# footprint); the rest get the tower-class bar (1.7 m, the
	# width every building carried before the migration).
	var full_w := 1.7
	match building_type:
		"town_hall", "barracks", "siege_workshop", "monastery", "dock":
			full_w = 2.6
	var bar := Node3D.new()
	bar.name = "HealthBar"
	bar.position = Vector3(0, h, 0)
	add_child(bar)
	_hb_bar = bar
	_hb_image = Image.create(200, 22, false, Image.FORMAT_RGBA8)
	_hb_tex = ImageTexture.create_from_image(_hb_image)
	var spr := Sprite3D.new()
	spr.texture = _hb_tex
	spr.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	spr.no_depth_test = true
	# Sprite3D pixel_size = 0.01: world size = px * 0.01 * scale.
	spr.scale = Vector3(full_w / (200 * 0.01), 0.22 / (22 * 0.01), 1)
	bar.add_child(spr)
	_hb_fill = spr
	_hb_last_fill_w = -1
	_update_hp_bar()


## Jesse 2026-10-11: billboarded building name above the HP bar.
func _build_name_label() -> void:
	var h := 4.4
	match building_type:
		"town_hall":
			h = 4.6
		"house":
			h = 3.1
		"barracks":
			h = 3.2
		"archery_range":
			h = 3.8
		"market":
			h = 3.4
		"siege_workshop":
			h = 3.6
		"monastery":
			h = 5.2
		"dock":
			h = 3.2
		"tower":
			h = 5.0
	var label := Label3D.new()
	label.text = display_name()
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	label.font_size = 48
	label.pixel_size = 0.008
	label.outline_size = 8
	label.outline_modulate = Color(0, 0, 0, 0.9)
	label.modulate = Color(1.0, 0.95, 0.85)
	label.position = Vector3(0, h, 0)
	add_child(label)


## Refresh the building HP bar; hidden at full HP (the RTS
## rule). Redraw guarded exactly as the unit's (#179): the
## set_pixel pass only runs when the integer fill width changes.
func _update_hp_bar() -> void:
	if _hb_fill == null or not is_instance_valid(_hb_fill) or _hb_image == null:
		return
	var frac := clampf(hp / maxf(max_hp, 1.0), 0.0, 1.0)
	var border := 3
	var iw := 200 - border * 2
	var ih := 22 - border * 2
	var fill_w := int(iw * frac)
	if fill_w != _hb_last_fill_w:
		_hb_last_fill_w = fill_w
		_hb_image.fill(Color(0.05, 0.05, 0.07, 0.92))
		if fill_w > 0:
			# Vertical gradient: brighter top, darker bottom.
			for y in range(ih):
				var t := float(y) / float(maxi(ih - 1, 1))
				var col := Color(0.85, 0.12, 0.10).lerp(Color(0.55, 0.05, 0.05), t)
				for x in range(fill_w):
					_hb_image.set_pixel(border + x, border + y, col)
		_hb_tex.update(_hb_image)
	_hb_bar.visible = frac < 1.0 and not destroyed


# --- Networked visuals ---

@rpc("any_peer", "call_local")
func sync_hp(new_hp: float) -> void:
	# Issue #165 Part B (M1): HP syncs are server-originated.
	# The write applies only when the sender is the local path
	# (0) or the server peer; anything else is a forged write —
	# refuse and log.
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		push_warning("[D7] refused forged hp sync on building %s from peer %d" % [name, sender])
		return
	hp = new_hp
	_update_hp_bar()


@rpc("any_peer", "call_local")
func hit_fx(amount: float) -> void:
	Effects.burst(get_parent(), global_position + Vector3(0, 1.2, 0), Color(1.0, 0.8, 0.25), 10, 5.0)
	Effects.damage_number(get_parent(), global_position + Vector3(0, 2.0, 0), amount)


@rpc("any_peer", "call_local")
func train_fx(unit_type: String) -> void:
	AudioManager.sfx("ui_click", global_position)
	Effects.burst(get_parent(), rally_point + Vector3(0, 0.4, 0), Color(0.4, 0.8, 1.0), 8, 3.0)


## Begin construction: building starts at 10% HP, completes via villager work.
func start_construction() -> void:
	under_construction = true
	build_progress = 0.0
	hp = max_hp * 0.1
	_set_construction_dim(true)


## Apply an authoritative build state (server broadcast on
## completion, Issue #251; late-join replay, D9). Sets the
## progress / HP / under-construction flag together and
## dims or undims the meshes to match.
func apply_build_state(new_hp: float, new_progress: float, new_under: bool) -> void:
	build_progress = clampf(new_progress, 0.0, 1.0)
	under_construction = new_under
	hp = new_hp
	_set_construction_dim(new_under)
	_update_hp_bar()


## The server's completion broadcast: when the server's
## building finishes (add_build_work reaches 1.0), every
## peer applies the finished state — this is what heals
## the client's stuck dim copy (Issue #251).
@rpc("any_peer", "call_local")
func sync_build_complete() -> void:
	# Same D7 server-origin rule as sync_hp: only the
	# server (or the local path, sender 0) may complete a
	# building; anything else is a forged write.
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		push_warning("[D7] refused forged build-complete on building %s from peer %d" % [name, sender])
		return
	apply_build_state(max_hp, 1.0, false)


## Villager work tick: advance construction.
func add_build_work(amount: float) -> void:
	if not under_construction or destroyed:
		return
	var build_time := RTSTuning.get_float("buildings", "build_time", BUILD_TIME)
	# Issue #297: Architect build speed, Master Masons tech, and
	# the Guild Hall construction aura (radius-local).
	var speed := civ.build_speed_mult if civ != null else 1.0
	var mgr := _manager()
	if mgr != null and mgr.has_method("has_tech") \
			and mgr.has_tech(faction, "master_masons"):
		speed *= 1.5
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b != self and int(b.get("faction")) == faction \
				and str(b.get("building_type")) == "guild_hall" \
				and not bool(b.get("destroyed")) \
				and not bool(b.get("under_construction")) \
				and global_position.distance_to(b.global_position) <= 12.0:
			speed *= 1.5
			break
	build_progress = minf(1.0, build_progress + amount * speed / build_time)
	hp = max_hp * lerpf(0.1, 1.0, build_progress)
	if build_progress >= 1.0:
		under_construction = false
		_set_construction_dim(false)
		# Issue #266: construction completions feed match stats.
		# Server side only — never in sync_build_complete (the
		# client-side apply, which would double-count).
		if multiplayer.is_server():
			var m := _manager()
			if m != null and m.has_method("record_building_built"):
				m.call("record_building_built", faction, building_type)
		rpc("build_complete_fx")
		# Issue #251: the FX rpc alone told the client
		# nothing about the state — its copy stayed at
		# progress 0, 10% HP, dimmed, forever. Broadcast
		# the finished state with it.
		rpc("sync_build_complete")


# Original albedo colors, for restoring after construction completes.
var _orig_albedos: Dictionary = {}


## Dim (or restore) all meshes under Body while under construction.
## Node3D has no modulate, so we fade each mesh's own material instead.
## Issue #308 P1 (§4): the walk also drives per-surface override
## materials, so an imported farm model dims like the primitives
## (its materials are duplicated per instance at spawn, so the
## dim never leaks to another farm). Original albedos are keyed
## by material, since one model mesh carries several surfaces.
func _set_construction_dim(dim: bool) -> void:
	var body := get_node_or_null("Body")
	if body == null:
		return
	var stack: Array = [body]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		if n is MeshInstance3D:
			for mat in _dim_materials_of(n as MeshInstance3D):
				if dim:
					if not _orig_albedos.has(mat):
						_orig_albedos[mat] = mat.albedo_color
					var c: Color = mat.albedo_color
					c.a = 0.55
					mat.albedo_color = c
					mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
				else:
					if _orig_albedos.has(mat):
						mat.albedo_color = _orig_albedos[mat]
					mat.transparency = BaseMaterial3D.TRANSPARENCY_DISABLED
		for c in n.get_children():
			stack.append(c)
	if not dim:
		_orig_albedos.clear()


## Materials the construction dim drives on one mesh: the
## material_override (primitives, flag) plus any per-surface
## override materials (imported farm models, §4).
func _dim_materials_of(mi: MeshInstance3D) -> Array:
	var mats: Array = []
	var over := mi.material_override as StandardMaterial3D
	if over != null:
		mats.append(over)
	if mi.mesh != null:
		for s in mi.mesh.get_surface_count():
			var sm := mi.get_surface_override_material(s) \
				as StandardMaterial3D
			if sm != null and not mats.has(sm):
				mats.append(sm)
	return mats


@rpc("any_peer", "call_local")
func build_complete_fx() -> void:
	AudioManager.sfx("ui_click", global_position)
	Effects.burst(get_parent(), global_position + Vector3(0, 1.0, 0), Color(0.5, 1.0, 0.5), 16, 4.0)


@rpc("any_peer", "call_local")
func spawn_fx(pos: Vector3) -> void:
	Effects.burst(get_parent(), pos + Vector3(0, 0.4, 0), Color(0.5, 0.9, 0.5), 12, 4.0)
	AudioManager.sfx("revive", pos)


@rpc("any_peer", "call_local")
func destroy_fx() -> void:
	var base := global_position
	# Rubble poof: dust + stone chunks + faction-colored banner shreds.
	Effects.burst(get_parent(), base + Vector3(0, 1.0, 0), Color(0.55, 0.5, 0.45), 40, 8.0)
	Effects.burst(get_parent(), base + Vector3(0, 1.6, 0), Color(0.35, 0.33, 0.32), 24, 6.0)
	if civ != null:
		Effects.burst(get_parent(), base + Vector3(0, 2.2, 0), civ.color, 16, 7.0)
	AudioManager.sfx("explosion", base)
	if _body_root != null:
		_body_root.visible = false
	if _hb_bar != null:
		_hb_bar.visible = false
	# Let the poof play, then remove the husk.
	var t := get_tree().create_timer(1.2)
	t.timeout.connect(queue_free)
