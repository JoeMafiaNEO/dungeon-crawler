extends Node
## AIDirector: Risk of Rain 2-style wave composition.
## Accumulates "credits" over time, spends them on a priced enemy menu.
## Cheap trash → expensive elites. Never rubber-bands to player performance.
##
## Scope split (findings #9): that last sentence is COMPOSITION ONLY —
## WHAT spawns (this Director's credit spends) never adapts to player
## performance. Mob HP scaling DOES adapt to team damage, uncapped,
## but that is a separate system: the dungeon's _hp_scale() (see
## dungeon.gd), not this Director. Read alone, this header once
## implied nothing in the game adapts; only composition doesn't.

# Enemy costs (credits).
const ENEMY_COSTS := {
	"slime": 5,
	"bat": 8,
	"goblin": 10,
	"archer": 12,
	"cultist": 15,
	"splitter": 18,
	"orc": 20,
	"skeleton": 22,
	"shieldbearer": 25,
	"gravewarden": 30,
}

# Role buckets for mixed waves (Jesse 2026-10-10): every wave drafts from
# each role so waves aren't all-trash or all-elite by accident.
const ROLE_MOBS := {
	"ranged": ["archer"],
	"counter": ["shieldbearer"],
	"heavy": ["gravewarden"],
	"fast": ["splitter", "bat"],
	"melee": ["slime", "goblin", "orc", "skeleton", "cultist"],
}
# Repeating draft order; shuffled per wave so the mix isn't mechanical.
const DRAFT_PATTERN := ["melee", "fast", "ranged", "melee", "counter", "fast", "melee", "heavy"]

# Upgrade tiers: each step costs 40 (normal -> elite -> champion).
const TIER_NAMES := ["normal", "elite", "champion"]
const UPGRADE_STEP_COST := 40

var credits: float = 0.0
var credit_rate: float = 10.0  # Credits per second.
var wave_number: int = 0
## Player count multiplier (Jesse 2026-10-10, issue #101): wave credit budget
## scales with the server's player count. Set by the dungeon before each wave.
var player_count: int = 1
## Mob IDs the current theme allows. Empty = all.
var allowed_mobs: Array = []

## Designed-floor budget mode (issue #313 P2 amendment): the
## §4.3 caps converted from validator caps on authored content
## to Director-side budget parameters. When the dungeon loads
## a designed floor it sets this envelope (PROPOSED numbers,
## homed in DesignedLevel); the Director then composes the
## floor's waves under a cumulative per-floor budget — total
## credits (scaled by player count like the wave formula),
## total mobs, total elites, total champions. Generated floors
## never set it and compose exactly as before.
var designed_budget: bool = false
var designed_credit_cap: int = 0
var designed_mob_cap: int = 0
var designed_elite_cap: int = 0
var designed_champion_cap: int = 0
var _designed_spent: float = 0.0
var _designed_spawned: int = 0
var _designed_elites: int = 0
var _designed_champions: int = 0


func set_allowed_mobs(ids: Array) -> void:
	allowed_mobs = ids.duplicate()


func set_designed_budget(credit_cap: int, mob_cap: int,
		elite_cap: int, champion_cap: int) -> void:
	designed_budget = true
	designed_credit_cap = credit_cap
	designed_mob_cap = mob_cap
	designed_elite_cap = elite_cap
	designed_champion_cap = champion_cap
	_designed_spent = 0.0
	_designed_spawned = 0
	_designed_elites = 0
	_designed_champions = 0


func start_wave(wave: int) -> void:
	wave_number = wave
	# Starting budget scales with wave AND player count (Jesse 2026-10-10).
	credits = (50.0 + wave * 25.0) * float(player_count)
	if designed_budget:
		# The floor's remaining credit envelope caps this wave.
		var envelope := float(designed_credit_cap) \
			* float(player_count)
		credits = minf(credits, maxf(0.0, envelope - _designed_spent))


func _process(delta: float) -> void:
	credits += credit_rate * delta * float(player_count)


func get_wave_composition() -> Array:
	# Returns array of {"type": mob_id, "tier": 0/1/2} to spawn this wave.
	# Phase 1 (draft): round-robin through shuffled roles so every wave has
	# a mix — ranged, counters, heavies, fast, melee. Phase 2 (upgrades):
	# leftover credits buy elite/champion tiers (Jesse 2026-10-10).
	var composition: Array = []
	var budget := credits
	var granted := budget

	var available := ENEMY_COSTS.keys()
	if not allowed_mobs.is_empty():
		available = available.filter(func(id): return id in allowed_mobs)
	if available.is_empty():
		credits = budget
		return composition
	var cheapest := 999999.0
	for mob_id in available:
		cheapest = minf(cheapest, float(ENEMY_COSTS[mob_id]))

	# Designed-floor envelope: the draft stops at the floor's
	# remaining mob allowance; upgrades stop at its remaining
	# elite/champion allowances (huge caps when not designed).
	var mob_room := 20
	var elite_room := 1 << 30
	var champion_room := 1 << 30
	if designed_budget:
		mob_room = mini(20, maxi(0,
			designed_mob_cap - _designed_spawned))
		elite_room = maxi(0, designed_elite_cap - _designed_elites)
		champion_room = maxi(0, designed_champion_cap
			- _designed_champions)

	# Phase 1: draft.
	var pattern := DRAFT_PATTERN.duplicate()
	pattern.shuffle()
	var pi := 0
	while budget >= cheapest and composition.size() < mob_room:
		var role: String = pattern[pi % pattern.size()]
		pi += 1
		var mob_id := _pick_in_role(role, available, budget)
		if mob_id == "":
			continue
		composition.append({"type": mob_id, "tier": 0})
		budget -= ENEMY_COSTS[mob_id]

	# Phase 2: upgrades — priciest base mobs first. Pass 1 spreads elites,
	# pass 2 promotes elites to champions.
	composition.sort_custom(
		func(a, b): return ENEMY_COSTS[a["type"]] > ENEMY_COSTS[b["type"]])
	var elites := 0
	var champions := 0
	for entry in composition:
		if entry["tier"] == 0 and budget >= UPGRADE_STEP_COST \
				and elites < elite_room:
			entry["tier"] = 1
			budget -= UPGRADE_STEP_COST
			elites += 1
	for entry in composition:
		if entry["tier"] == 1 and budget >= UPGRADE_STEP_COST \
				and champions < champion_room:
			entry["tier"] = 2
			budget -= UPGRADE_STEP_COST
			elites -= 1
			champions += 1

	credits = budget  # Leftover carries over.
	if designed_budget:
		_designed_spent += granted - budget
		_designed_spawned += composition.size()
		_designed_elites += elites
		_designed_champions += champions
	return composition


func _pick_in_role(role: String, available: Array, budget: float) -> String:
	# Most-expensive-affordable in the role, with some randomness.
	var candidates := []
	for mob_id in ROLE_MOBS[role]:
		if mob_id in available and ENEMY_COSTS[mob_id] <= budget:
			candidates.append(mob_id)
	if candidates.is_empty():
		return ""
	candidates.sort_custom(func(a, b): return ENEMY_COSTS[a] < ENEMY_COSTS[b])
	if randf() < 0.7 and candidates.size() >= 2:
		return candidates[randi_range(candidates.size() - 2, candidates.size() - 1)]
	return candidates[randi() % candidates.size()]


func get_threat_level() -> float:
	# 0.0-1.0 threat for HUD/AI scaling.
	return clampf(credits / 200.0, 0.0, 1.0)
