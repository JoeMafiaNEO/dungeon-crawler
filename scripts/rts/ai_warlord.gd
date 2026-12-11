extends Node
## AIWarlord: solo opponent for the Warlord's Domain.
## Simple state machine: gather -> age up -> build troops -> attack.
## Beatable but threatening (not a stomp, not brutal).

class_name AIWarlord

var manager: RTSManager = null
var faction_id: int = 1
var _think_tick := 0.0
var _attack_wave := 0

# AI tuning: beatable but threatening. All values live in rts_tuning.cfg [ai].
const THINK_INTERVAL := 3.0
const VILLAGER_TARGET := 12
const ARMY_TARGET := [10, 16, 24] # Per age.


func _think_interval() -> float:
	return RTSTuning.get_float("ai", "think_interval", THINK_INTERVAL)


func _villager_target() -> int:
	return RTSTuning.get_int("ai", "villager_target", VILLAGER_TARGET)


func _army_target(age: int) -> int:
	var arr := RTSTuning.get_array("ai", "army_target", ARMY_TARGET)
	return int(arr[clampi(age, 0, arr.size() - 1)])


func _ready() -> void:
	manager = get_tree().get_first_node_in_group("rts_manager") as RTSManager


func _process(delta: float) -> void:
	if not multiplayer.is_server():
		return
	if manager == null:
		return
	_think_tick -= delta
	if _think_tick <= 0.0:
		_think_tick = _think_interval()
		_think()


func _think() -> void:
	var f: Dictionary = manager.factions.get(faction_id, {})
	if f.is_empty() or not bool(f["alive"]):
		return

	var age := manager.get_age(faction_id)
	var civ: CivData = f.get("civ")
	var civ_id := str(civ.civ_id) if civ != null else "iron_vanguard"

	# 0. Assign idle villagers to gather.
	_assign_gatherers()
	# Issue #305 F4: staff completed farms when
	# food-constrained (the food floor — see
	# _assign_farm_workers).
	_assign_farm_workers()
	# Issue #298 (F6): idle Engineers repair damaged buildings.
	_assign_engineers()

	# 1. Train villagers up to target (Vanguard wants more army, fewer vils).
	var vil_target := _villager_target()
	if civ_id == "iron_vanguard":
		vil_target = RTSTuning.get_int("ai", "vanguard_villager_target", 10)
	elif civ_id == "arcane_dominion":
		vil_target = RTSTuning.get_int("ai", "dominion_villager_target", 14)
	var villagers := _count_units("villager")
	if villagers < vil_target:
		_try_train("villager")

	# 2. Age up when we can afford it (Dominion prioritizes).
	if age < 2:
		if civ_id == "arcane_dominion" or villagers >= 8:
			manager.age_up(faction_id)

	# 3. Build production.
	_ensure_buildings(civ_id)

	# 3b. Issue #297 (F5, §7.4): research civ techs in the unique
	# building through the same gate players use.
	_try_research(civ_id)

	# 4. Train army up to target for our age.
	var army := _count_army()
	var army_target := _army_target(age)
	if civ_id == "iron_vanguard":
		army_target += RTSTuning.get_int("ai", "vanguard_army_bonus", 4)  # Vanguard fields larger armies
	if army < army_target:
		_try_train(_pick_unit(civ_id, age))

	# 5. Attack when we have a decent force (Fortress+).
	# Vanguard attacks earlier and more aggressively.
	var attack_threshold := RTSTuning.get_float("ai", "attack_threshold", 0.7)
	if civ_id == "iron_vanguard":
		attack_threshold = RTSTuning.get_float("ai", "vanguard_attack_threshold", 0.5)
	if age >= 1 and army >= army_target * attack_threshold:
		_attack(civ_id)


## Issue #297 (F5, §7.4): civ-flavored compositions field the
## civ unique in its replaced slot.
func _unit_picks(civ_id: String, age: int) -> Array:
	# Issue #298 (F6, §7.3): compositions grow per type,
	# civ-flavored; age gates mirror queue_unit's.
	match civ_id:
		"iron_vanguard":
			# Heavy infantry focus (Legionaries hold the line).
			var picks := ["legionary", "legionary", "knight",
				"swordsman", "pikeman", "war_hound",
				"scout_cavalry", "engineer"]
			if age >= 1:
				picks.append_array(["ram", "standard_bearer",
					"lancer", "medic", "ballista",
					"transport_ship", "fire_ship"])
			if age >= 2:
				picks.append("trebuchet")
			return picks
		"shadow_covenant":
			# Ranged harassment (Rangers raid).
			var picks := ["ranger", "ranger", "spearman",
				"javelin_thrower", "war_hound", "scout_cavalry"]
			if age >= 1:
				picks.append_array(["monk", "berserker",
					"crossbowman"])
			return picks
		"arcane_dominion":
			# Balanced with siege (Spellblades from Fortress).
			var picks := ["spearman", "archer", "javelin_thrower"]
			if age >= 1:
				picks.append_array(["spellblade", "catapult",
					"battle_mage", "crossbowman", "medic"])
			if age >= 2:
				picks.append("trebuchet")
			return picks
		"architect":
			# Golem-Engineers in front, siege behind.
			var picks := ["golem_engineer", "golem_engineer",
				"archer", "pikeman", "engineer"]
			if age >= 1:
				picks.append_array(["catapult", "ram",
					"ballista", "siege_tower", "standard_bearer"])
			return picks
	return ["spearman"]


func _pick_unit(civ_id: String, age: int) -> String:
	var picks := _unit_picks(civ_id, age)
	return str(picks[randi() % picks.size()])


## Issue #297: research the next unresearched civ tech when the
## unique building stands complete. Same manager gate as players.
func _try_research(civ_id: String) -> void:
	if manager == null or not manager.has_method("start_research"):
		return
	var home_type := CivData.unique_building_for(civ_id)
	if home_type == "":
		return
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") != faction_id:
			continue
		if str(b.get("building_type")) != home_type:
			continue
		if bool(b.get("under_construction")) or bool(b.get("destroyed")):
			continue
		if str(b.get("research_tech_id")) != "":
			return
		for tech_id in CivData.tech_ids_for(civ_id):
			if manager.tech_state(faction_id, tech_id) == "":
				manager.start_research(faction_id, tech_id, b)
				return
		return


func _assign_gatherers() -> void:
	# Idle villagers go gather the nearest resource.
	for u in get_tree().get_nodes_in_group("rts_units"):
		if u.get("faction") != faction_id or u.get("unit_type") != "villager":
			continue
		# Skip if busy (has orders). Issue #294 (spec §7.1):
		# the shared idle predicate — a queued unit is not idle.
		if u.has_method("_is_idle") and not bool(u.call("_is_idle")):
			continue
		# Find nearest resource node.
		var best: Node3D = null
		var best_d := 9999.0
		for n in get_tree().get_nodes_in_group("rts_resources"):
			var d: float = u.global_position.distance_to(n.global_position)
			if d < best_d:
				best_d = d
				best = n
		if best != null and u.has_method("order_gather"):
			u.order_gather(best)


## Issue #305 F4: farm staffing. When the AI is
## food-constrained (no villager gathering a food node),
## post villagers to each completed farm up to the 3-cap,
## through the same order_farm primitive players use:
## idle villagers first, then longest-gathering NON-FOOD
## gatherers (a wood/gold/stone gatherer contributes zero
## food; the farm is the food floor, not a replacement for
## a food node). Runs after _assign_gatherers, so the idle
## pool is whatever gathering left — usually the pull path.
## Posted workers hold a non-idle slot, so _assign_gatherers
## never pulls them back off; the 3-cap bounds the pull, so
## the step is stable think-to-think.
func _assign_farm_workers() -> void:
	if manager == null or not _food_constrained():
		return
	if not manager.has_method("faction_farms") \
			or not manager.has_method("farm_workers"):
		return
	var farms: Array = manager.call("faction_farms", faction_id)
	for farm in farms:
		var room := 3 - int(manager.call(
			"farm_workers", faction_id, farm))
		if room <= 0:
			continue
		for u in get_tree().get_nodes_in_group("rts_units"):
			if room <= 0:
				break
			if int(u.get("faction")) != faction_id \
					or str(u.get("unit_type")) != "villager":
				continue
			if u.has_method("_is_idle") \
					and bool(u.call("_is_idle")) \
					and u.has_method("order_farm"):
				if bool(u.call("order_farm", farm)):
					room -= 1
		if room <= 0:
			continue
		var gatherers: Array = []
		for u in get_tree().get_nodes_in_group("rts_units"):
			if int(u.get("faction")) != faction_id \
					or str(u.get("unit_type")) != "villager":
				continue
			if not bool(u.get("alive")):
				continue
			var node = u.get("_gather_node")
			if node == null or not is_instance_valid(node):
				continue
			if str(node.get("resource_type")) == "food":
				continue
			gatherers.append(u)
		var by_since := func(a, b): return float(
			a.get("_gather_since")) < float(b.get("_gather_since"))
		gatherers.sort_custom(by_since)
		for u in gatherers:
			if room <= 0:
				break
			if u.has_method("order_farm") \
					and bool(u.call("order_farm", farm)):
				room -= 1


## Issue #305 F4: food-constrained = no living faction
## villager is gathering a food node (food income from
## nodes is zero). Farm yield is not node income, so a
## staffed farm does not clear the constraint — the farm
## stays staffed as the floor.
func _food_constrained() -> bool:
	for u in get_tree().get_nodes_in_group("rts_units"):
		if int(u.get("faction")) != faction_id \
				or str(u.get("unit_type")) != "villager":
			continue
		if not bool(u.get("alive")):
			continue
		var node = u.get("_gather_node")
		if node != null and is_instance_valid(node) \
				and str(node.get("resource_type")) == "food":
			return false
	return true


## Issue #298 (F6): AI Engineers fast-repair the most
## damaged friendly building (same order players issue).
func _assign_engineers() -> void:
	for u in get_tree().get_nodes_in_group("rts_units"):
		if u.get("faction") != faction_id \
				or u.get("unit_type") != "engineer":
			continue
		if u.has_method("_is_idle") and not bool(u.call("_is_idle")):
			continue
		var best: Node3D = null
		var best_frac := 0.999
		for b in get_tree().get_nodes_in_group("rts_buildings"):
			if int(b.get("faction")) != faction_id \
					or bool(b.get("destroyed")) \
					or bool(b.get("under_construction")):
				continue
			var frac := float(b.get("hp")) \
				/ maxf(float(b.get("max_hp")), 1.0)
			if frac < best_frac:
				best_frac = frac
				best = b
		if best != null and u.has_method("order_repair"):
			u.order_repair(best)


func _count_units(unit_type: String) -> int:
	var count := 0
	for u in get_tree().get_nodes_in_group("rts_units"):
		if u.get("faction") == faction_id and u.get("unit_type") == unit_type:
			count += 1
	return count


func _count_army() -> int:
	var count := 0
	for u in get_tree().get_nodes_in_group("rts_units"):
		if u.get("faction") == faction_id and u.get("unit_type") != "villager":
			count += 1
	return count


func _try_train(unit_type: String) -> void:
	# Find a building that can train this unit.
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") != faction_id:
			continue
		if bool(b.get("under_construction")):
			continue
		var btype := str(b.get("building_type"))
		var can_train := false
		# Issue #298 (F6): every new type routes to its
		# training building (queue_unit enforces civ/age).
		match unit_type:
			"villager", "scout_cavalry", "engineer":
				can_train = btype == "town_hall"
			"spearman", "legionary", "golem_engineer", "swordsman", "pikeman", "standard_bearer", "war_hound":
				can_train = btype == "barracks"
			"berserker":
				can_train = btype in ["barracks", "hideout"]
			"archer", "crossbowman", "javelin_thrower":
				can_train = btype == "archery_range"
			"ranger":
				can_train = btype in ["archery_range", "hideout"]
			"knight", "spellblade", "lancer":
				can_train = btype == "town_hall" and manager.get_age(faction_id) >= 1
			"catapult", "ram", "ballista", "trebuchet", "siege_tower":
				can_train = btype == "siege_workshop"
			"monk", "medic", "battle_mage":
				can_train = btype in ["monastery", "spire"]
			"transport_ship", "fire_ship", "fishing_ship", "war_galley":
				can_train = btype == "dock"
		if can_train and b.has_method("queue_unit"):
			b.queue_unit(unit_type)
			break


## Issue #297 (F5, §7.4): the AI build order per civ, unique
## building included. Covenant skips barracks, rushes archers;
## Dominion wants monastery early; Architect rushes the Guild Hall.
func _building_plan(civ_id: String) -> Array:
	var unique := CivData.unique_building_for(civ_id)
	# Issue #305 F4: the civ farm is 3rd in every plan
	# (index 2). The farm type comes from CivData, so each
	# civ plans its own farm.
	var farm := CivData.farm_building_for(civ_id)
	match civ_id:
		"shadow_covenant":
			return ["archery_range", "barracks", farm, "tower",
				unique, "monastery", "siege_workshop", "dock"]
		"arcane_dominion":
			return ["barracks", "archery_range", farm, "tower",
				"monastery", unique, "siege_workshop", "dock"]
		"architect":
			return ["barracks", unique, farm, "archery_range",
				"tower", "siege_workshop", "monastery", "dock"]
		_:
			return ["barracks", "archery_range", farm, "tower",
				unique, "siege_workshop", "monastery", "dock"]


func _ensure_buildings(civ_id: String) -> void:
	var is_building := false
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") != faction_id:
			continue
		if bool(b.get("under_construction")):
			is_building = true
	if is_building:
		return  # one at a time
	var age := manager.get_age(faction_id)
	for btype in _building_plan(civ_id):
		if _has_building(btype):
			continue
		# Fortress-gated types wait for the age (mirrors the
		# construction gate); everything else builds in plan order.
		if btype in ["siege_workshop", "monastery"] and age < 1:
			continue
		_order_build(btype)
		return


func _has_building(btype: String) -> bool:
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") == faction_id and b.get("building_type") == btype:
			return true
	return false


func _order_build(btype: String) -> void:
	# Find the faction's town hall for a build location.
	var th: Node3D = null
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") == faction_id and b.get("building_type") == "town_hall":
			th = b
			break
	if th == null:
		return
	# Build near the town hall with some randomness.
	var pos := th.global_position + Vector3(randf_range(-8, 8), 0, randf_range(6, 10))
	# Issue #266: the host owns construction — resolve through the
	# manager's match_host seam (dungeon or match controller); the
	# legacy dungeon-group lookup applies when there is no manager.
	# The build height comes from the host terrain (0.0 on the
	# dungeon's flat floor — identical behavior there).
	var host: Node = null
	if manager != null:
		host = manager.host_node()
		pos.y = manager.host_ground_height(pos)
	if host == null:
		host = get_tree().get_first_node_in_group("dungeon")
	if host != null and host.has_method("rpc_start_construction"):
		# Call directly (we're the server). AI picks its own builders:
		# idle villagers first (up to 3), else any villager of the faction.
		var picks: Array = []
		for u in get_tree().get_nodes_in_group("rts_units"):
			if int(u.get("faction")) != faction_id or str(u.get("unit_type")) != "villager":
				continue
			# Issue #294 (spec §7.1): shared idle predicate.
			if u.has_method("_is_idle") and bool(u.call("_is_idle")):
				picks.append(u.get_path())
				if picks.size() >= 3:
					break
		if picks.is_empty():
			for u in get_tree().get_nodes_in_group("rts_units"):
				if int(u.get("faction")) == faction_id and str(u.get("unit_type")) == "villager":
					picks.append(u.get_path())
					break
		host.rpc_start_construction(faction_id, btype, pos, picks)


func _attack(civ_id: String = "") -> void:
	_attack_wave += 1
	# Covenant harasses with a small raiding party; others send everything.
	var target := _find_enemy_townhall()
	if target == null:
		# No town hall? Attack nearest enemy building.
		target = _find_enemy_building()
	if target == null:
		# No buildings left? Hunt down remaining enemy units so the game can end.
		target = _find_enemy_unit()
	if target == null:
		return
	var troops := []
	for u in get_tree().get_nodes_in_group("rts_units"):
		if u.get("faction") == faction_id and u.get("unit_type") != "villager":
			troops.append(u)
	# Covenant sends half as raiders, keeps half home.
	if civ_id == "shadow_covenant" and troops.size() > 4:
		troops = troops.slice(0, troops.size() / 2)
	for u in troops:
		# Issue #298 (F6): support/carriers follow the wave
		# instead of suicide-attacking (Medic auto-heals en
		# route; Standard aura rides along).
		if str(u.get("unit_type")) in ["medic", "engineer",
				"standard_bearer", "siege_tower",
				"transport_ship", "monk"]:
			if u.has_method("order_move"):
				u.order_move(target.global_position)
		elif u.has_method("order_attack"):
			u.order_attack(target)


func _find_enemy_townhall() -> Node3D:
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") != faction_id and b.get("building_type") == "town_hall":
			return b as Node3D
	return null


func _find_enemy_building() -> Node3D:
	# Fallback: nearest enemy building.
	var best: Node3D = null
	var best_d := 9999.0
	var my_pos := Vector3.ZERO
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") == faction_id and b.get("building_type") == "town_hall":
			my_pos = b.global_position
			break
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") == faction_id:
			continue
		var d: float = my_pos.distance_to(b.global_position)
		if d < best_d:
			best_d = d
			best = b
	return best


func _find_enemy_unit() -> Node3D:
	# Last resort: nearest living enemy unit (hunt stragglers so the game ends).
	var best: Node3D = null
	var best_d := 9999.0
	var my_pos := Vector3.ZERO
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if b.get("faction") == faction_id:
			my_pos = b.global_position
			break
	for u in get_tree().get_nodes_in_group("rts_units"):
		if int(u.get("faction")) == faction_id or not bool(u.get("alive")):
			continue
		var d: float = my_pos.distance_to((u as Node3D).global_position)
		if d < best_d:
			best_d = d
			best = u
	return best
