class_name ProcItems
extends RefCounted
## Issue #284 (procedural items P1, spec §2): the per-instance
## procedural item record, server-side generation, affix
## vocabulary, generated names, stacking aggregation, drop
## profiles, and the reroll math. Pure statics over plain
## dictionaries — no autoload identifiers, so the suite can
## drive every function directly. Magnitudes are PLACEHOLDERS
## (Jesse owns balance; spec §13 P1 pins bands, not constants).

## Affix counts by rarity (spec §2.3 proposal): COMMON rolls
## 0 or 1 (the count roll decides), the rest are fixed.
const AFFIX_COUNT := {0: 1, 1: 1, 2: 2, 3: 3, 4: 4}
## Value multiplier by rarity.
const RARITY_MULT := {0: 0.7, 1: 1.0, 2: 1.35, 3: 1.8, 4: 2.4}
## Lottery band break (spec §2.3a).
const LOTTERY_BAND_MULT := 1.5
## Off-theme surprise rate inside a profile (ruling 6: rare).
const OFF_THEME_RATE := 0.10

## The starter affix pool (spec §2.4: every hook covered)
## plus the lottery-only pool. Fields: id, hook, family
## (presentation/weighting), theme (""|fire|frost|storm),
## flavor (""|rogue|mage|warrior|architect), channel (for
## passive/cooldown stat folds), band [lo, hi], prefix/suffix
## (name generation), lottery_only.
const AFFIXES: Array = [
	# --- on-hit ---
	{"id": "ember", "hook": "on_hit", "family": "fire",
		"theme": "fire", "flavor": "mage", "channel": "",
		"band": [2.0, 5.0], "prefix": "Ember", "suffix": "Embers",
		"lottery_only": false},
	{"id": "frostbite", "hook": "on_hit", "family": "frost",
		"theme": "frost", "flavor": "mage", "channel": "",
		"band": [0.10, 0.25], "prefix": "Frostbite", "suffix": "the Rime",
		"lottery_only": false},
	{"id": "lifesteal", "hook": "on_hit", "family": "blood",
		"theme": "", "flavor": "rogue", "channel": "",
		"band": [0.03, 0.08], "prefix": "Vampiric", "suffix": "the Leech",
		"lottery_only": false},
	# --- on-kill ---
	{"id": "soul_harvest", "hook": "on_kill", "family": "soul",
		"theme": "", "flavor": "", "channel": "",
		"band": [3.0, 8.0], "prefix": "Soulbound", "suffix": "the Harvest",
		"lottery_only": false},
	{"id": "executioner", "hook": "on_kill", "family": "war",
		"theme": "", "flavor": "warrior", "channel": "",
		"band": [0.10, 0.25], "prefix": "Executioner's", "suffix": "the Headsman",
		"lottery_only": false},
	# Issue #286 P3: Conversion (weird shelf, spec Appendix A) —
	# on kill, a chance to turn the nearest other living hostile
	# mob to the killer's side for 15 s (Mob.CONVERT_DURATION).
	# The band is a placeholder chance; Jesse owns balance.
	{"id": "conversion", "hook": "on_kill", "family": "weird",
		"theme": "", "flavor": "", "channel": "",
		"band": [0.05, 0.15], "prefix": "Converting", "suffix": "the Turncoat",
		"lottery_only": false},
	# --- on-crit ---
	{"id": "deadeye", "hook": "on_crit", "family": "precision",
		"theme": "", "flavor": "rogue", "channel": "",
		"band": [0.15, 0.40], "prefix": "Deadeye", "suffix": "the Marksman",
		"lottery_only": false},
	# --- when-hit ---
	{"id": "thorns", "hook": "when_hit", "family": "thorn",
		"theme": "", "flavor": "warrior", "channel": "",
		"band": [0.10, 0.30], "prefix": "Thorned", "suffix": "Thorns",
		"lottery_only": false},
	{"id": "bulwark_skin", "hook": "when_hit", "family": "stone",
		"theme": "", "flavor": "architect", "channel": "",
		"band": [0.05, 0.15], "prefix": "Bulwark", "suffix": "the Bastion",
		"lottery_only": false},
	# --- on-move ---
	{"id": "momentum", "hook": "on_move", "family": "wind",
		"theme": "storm", "flavor": "rogue", "channel": "",
		"band": [0.02, 0.05], "prefix": "Swiftwind", "suffix": "the Gale",
		"lottery_only": false},
	# --- passive (stat channels) ---
	{"id": "might", "hook": "passive", "family": "war",
		"theme": "", "flavor": "warrior", "channel": "damage",
		"band": [2.0, 6.0], "prefix": "Mighty", "suffix": "Might",
		"lottery_only": false},
	{"id": "vitality", "hook": "passive", "family": "life",
		"theme": "", "flavor": "", "channel": "health",
		"band": [8.0, 24.0], "prefix": "Vital", "suffix": "the Ox",
		"lottery_only": false},
	{"id": "swiftness", "hook": "passive", "family": "wind",
		"theme": "storm", "flavor": "rogue", "channel": "speed",
		"band": [0.05, 0.15], "prefix": "Fleet", "suffix": "the Wind",
		"lottery_only": false},
	{"id": "fortune", "hook": "passive", "family": "luck",
		"theme": "", "flavor": "", "channel": "luck",
		"band": [1.0, 3.0], "prefix": "Fortunate", "suffix": "Fortune",
		"lottery_only": false},
	{"id": "greed", "hook": "passive", "family": "gold",
		"theme": "", "flavor": "", "channel": "xp",
		"band": [0.05, 0.15], "prefix": "Gilded", "suffix": "Greed",
		"lottery_only": false},
	{"id": "warding", "hook": "passive", "family": "stone",
		"theme": "", "flavor": "architect", "channel": "health_mult",
		"band": [0.03, 0.08], "prefix": "Warded", "suffix": "the Ward",
		"lottery_only": false},
	# --- cooldown family ---
	{"id": "hourglass", "hook": "cooldown", "family": "time",
		"theme": "storm", "flavor": "mage", "channel": "cooldown",
		"band": [0.05, 0.15], "prefix": "Hourglass", "suffix": "the Hourglass",
		"lottery_only": false},
	# --- lottery-only pool (spec §2.4) ---
	{"id": "infinite_engine", "hook": "cooldown", "family": "time",
		"theme": "", "flavor": "", "channel": "no_cooldown",
		"band": [1.0, 1.0], "prefix": "Infinite", "suffix": "the Infinite Engine",
		"lottery_only": true},
	{"id": "bloodfeast", "hook": "on_kill", "family": "blood",
		"theme": "", "flavor": "", "channel": "",
		"band": [0.05, 0.12], "prefix": "Bloodfeast", "suffix": "the Bloodfeast",
		"lottery_only": true},
	{"id": "stormcaller", "hook": "on_hit", "family": "storm",
		"theme": "storm", "flavor": "", "channel": "",
		"band": [4.0, 10.0], "prefix": "Stormcaller", "suffix": "the Stormcaller",
		"lottery_only": true},
	{"id": "mirror_image", "hook": "when_hit", "family": "mirror",
		"theme": "", "flavor": "", "channel": "",
		"band": [0.10, 0.25], "prefix": "Mirrored", "suffix": "the Mirror Image",
		"lottery_only": true},
	{"id": "worldbreaker", "hook": "on_hit", "family": "earth",
		"theme": "", "flavor": "", "channel": "",
		"band": [3.0, 8.0], "prefix": "Worldbreaker", "suffix": "the Worldbreaker",
		"lottery_only": true},
	# --- theme jackpots (boss pools, ruling 5) ---
	{"id": "detonation", "hook": "on_kill", "family": "fire",
		"theme": "fire", "flavor": "", "channel": "",
		"band": [6.0, 14.0], "prefix": "Detonating", "suffix": "the Detonation",
		"lottery_only": true},
	{"id": "shatter", "hook": "on_hit", "family": "frost",
		"theme": "frost", "flavor": "", "channel": "",
		"band": [0.20, 0.45], "prefix": "Shattering", "suffix": "the Shatter",
		"lottery_only": true},
	{"id": "overcharge", "hook": "on_hit", "family": "storm",
		"theme": "storm", "flavor": "", "channel": "",
		"band": [3.0, 8.0], "prefix": "Overcharged", "suffix": "the Overcharge",
		"lottery_only": true},
]

## Mob-oriented drop profiles (ruling 6): the affix weighting
## a mob type's procedural drops roll under. flavor = the
## class-flavored subset weighted up; theme = boss pools.
const PROFILES := {
	"rogue": {"flavor": "rogue", "theme": ""},
	"mage": {"flavor": "mage", "theme": ""},
	"warrior": {"flavor": "warrior", "theme": ""},
	"architect": {"flavor": "architect", "theme": ""},
	"generic": {"flavor": "", "theme": ""},
	"boss_fire": {"flavor": "", "theme": "fire"},
	"boss_frost": {"flavor": "", "theme": "frost"},
	"boss_storm": {"flavor": "", "theme": "storm"},
}

## splitmix64 finalizer (the tree's arithmetic discipline):
## hex constants above INT64_MAX clamp, so write signed.
static func _mix(x: int) -> int:
	var z := x + (-7046029254386353131)
	z = (z ^ ((z >> 30) & 0x3FFFFFFFF)) * (-4658895280553007687)
	z = (z ^ ((z >> 27) & 0x1FFFFFFFFF)) * (-7723592293110705685)
	return z ^ ((z >> 31) & 0x1FFFFFFFF)


static func _roll_seed(seed: int, base_id: String, rarity: int,
		ctx: Dictionary) -> int:
	var h := _mix(seed)
	h = _mix(h ^ base_id.hash())
	h = _mix(h ^ (rarity * 2654435761))
	h = _mix(h ^ int(ctx.get("cycle", 1)) * 40503)
	h = _mix(h ^ int(ctx.get("buildings", 0)) * 65599)
	h = _mix(h ^ int(ctx.get("depth", 1)) * 12207031)
	h = _mix(h ^ str(ctx.get("mob_id", "")).hash())
	h = _mix(h ^ str(ctx.get("profile", "")).hash())
	h = _mix(h ^ str(ctx.get("theme", "")).hash())
	return h


static func affix_def(affix_id: String) -> Dictionary:
	for a in AFFIXES:
		if str(a["id"]) == affix_id:
			return a
	return {}


static func is_lottery_affix(affix_id: String) -> bool:
	var d := affix_def(affix_id)
	return not d.is_empty() and bool(d.get("lottery_only", false))


## Power scaling (spec §2.6): monotone in cycle, buildings
## cleared, and floor depth. Magnitudes are placeholders.
static func power_scale(ctx: Dictionary) -> float:
	return 1.0 + 0.05 * float(maxi(0, int(ctx.get("cycle", 1)) - 1)) \
		+ 0.02 * float(maxi(0, int(ctx.get("buildings", 0)))) \
		+ 0.01 * float(maxi(0, int(ctx.get("depth", 1)) - 1))


## Player luck -> lottery chance (spec §4): monotone,
## diminishing, bounded well below 1.0. Luck never touches
## rarity weights or gold — this is its only consumer.
static func lottery_chance(luck: float) -> float:
	return 0.02 + 0.10 * (1.0 - exp(-maxf(luck, 0.0) / 10.0))


## The affix pool a roll draws from: profile-weighted.
## Boss-theme profiles draw lottery affixes only from their
## theme pool (pin vi); flavor profiles weight their
## class-flavored affixes up, with rare off-theme surprises.
## Issue #293 (§A2.4): a ctx theme with no profile theme
## (a themed variant's drop) weights that family's affixes
## up the same way — weighting, never a separate table;
## the boss-profile filter above is unchanged.
static func _pool_for(profile: String, lottery: bool,
		ctx_theme: String = "") -> Array:
	var prof: Dictionary = PROFILES.get(profile, PROFILES["generic"])
	var theme := str(prof.get("theme", ""))
	var flavor := str(prof.get("flavor", ""))
	var lean := ctx_theme if theme == "" else ""
	var out: Array = []
	for a in AFFIXES:
		var lot := bool(a.get("lottery_only", false))
		if lottery and not lot:
			continue
		if not lottery and lot:
			continue
		if theme != "" and str(a.get("theme", "")) != theme:
			continue
		var w := 1.0
		if flavor != "" and str(a.get("flavor", "")) == flavor:
			w = 4.0
		if lean != "" and str(a.get("theme", "")) == lean:
			w = maxf(w, 4.0)
		out.append({"def": a, "weight": w})
	return out


static func _pick_weighted(rng: RandomNumberGenerator,
		pool: Array, exclude: Array) -> Dictionary:
	var total := 0.0
	for e in pool:
		if exclude.has(str(e["def"]["id"])):
			continue
		total += float(e["weight"])
	if total <= 0.0:
		return {}
	var roll := rng.randf() * total
	for e in pool:
		if exclude.has(str(e["def"]["id"])):
			continue
		roll -= float(e["weight"])
		if roll <= 0.0:
			return e["def"]
	return pool[pool.size() - 1]["def"]


## Roll a procedural item record (spec §2.2): a pure
## function of (seed, base, rarity, ctx) — the same inputs
## always regenerate the same affixes (pin iii). The
## lottery tier is decided by the ctx luck through
## lottery_chance (pin vii); a lottery record's last affix
## slot draws from the lottery pool with a broken band.
static func roll_record(seed: int, base_id: String, rarity: int,
		ctx: Dictionary) -> Dictionary:
	var rng := RandomNumberGenerator.new()
	rng.seed = _roll_seed(seed, base_id, rarity, ctx)
	var profile := str(ctx.get("profile", "generic"))
	var luck := float(ctx.get("luck", 0.0))
	var lottery := rng.randf() < lottery_chance(luck)
	var count := int(AFFIX_COUNT.get(rarity, 1))
	if rarity == 0:
		count = rng.randi_range(0, 1)
	var scale := float(RARITY_MULT.get(rarity, 1.0)) * power_scale(ctx)
	var affixes: Array = []
	var picked: Array = []
	for i in count:
		var want_lottery := lottery and i == count - 1
		var pool := _pool_for(profile, want_lottery,
			str(ctx.get("theme", "")))
		if pool.is_empty():
			pool = _pool_for(profile, false,
				str(ctx.get("theme", "")))
			want_lottery = false
		var def := _pick_weighted(rng, pool, picked)
		if def.is_empty():
			break
		picked.append(str(def["id"]))
		var band: Array = def["band"]
		var v := rng.randf_range(float(band[0]), float(band[1])) * scale
		if want_lottery:
			v *= LOTTERY_BAND_MULT
		affixes.append({"id": str(def["id"]),
			"value": snappedf(v, 0.01)})
	return {"kind": "proc", "base": base_id, "rarity": rarity,
		"affixes": affixes, "seed": seed, "lottery": lottery,
		"ctx": ctx.duplicate(true)}


## Regeneration validation (spec §2.2/§10): re-roll from the
## stored seed + ctx and compare affix ids and values. A
## rerolled record no longer regenerates whole (one affix
## was re-rolled), so it validates by band legality instead:
## every affix exists and its value sits inside its legal
## band for the record's rarity/ctx.
static func validate_record(record: Dictionary) -> bool:
	if str(record.get("kind", "")) != "proc":
		return false
	if bool(record.get("rerolled", false)):
		var rarity := int(record.get("rarity", 0))
		var scale := float(RARITY_MULT.get(rarity, 1.0)) \
			* power_scale(record.get("ctx", {}) as Dictionary)
		for a in record.get("affixes", []):
			var def := affix_def(str((a as Dictionary).get("id", "")))
			if def.is_empty():
				return false
			var band: Array = def["band"]
			var hi := float(band[1]) * scale
			if bool(def.get("lottery_only", false)):
				hi *= LOTTERY_BAND_MULT
			var v := float((a as Dictionary).get("value", -1.0))
			if v < float(band[0]) * scale * 0.99 or v > hi * 1.01:
				return false
		return true
	var again := roll_record(int(record.get("seed", 0)),
		str(record.get("base", "")), int(record.get("rarity", 0)),
		record.get("ctx", {}) as Dictionary)
	return JSON.stringify(again.get("affixes", [])) \
		== JSON.stringify(record.get("affixes", [])) \
		and bool(again.get("lottery", false)) == bool(record.get("lottery", false))


## Generated name (spec §2.5): derived, never stored.
## Lottery items take the jackpot affix's title.
static func name_for(record: Dictionary, base_name: String) -> String:
	var affixes: Array = record.get("affixes", [])
	if affixes.is_empty():
		return base_name
	if bool(record.get("lottery", false)):
		var last: Dictionary = affixes[affixes.size() - 1]
		var ld := affix_def(str(last.get("id", "")))
		if not ld.is_empty():
			return "%s %s" % [base_name, str(ld.get("suffix", ""))]
	var first := affix_def(str((affixes[0] as Dictionary).get("id", "")))
	var name := base_name
	if not first.is_empty():
		name = "%s %s" % [str(first.get("prefix", "")), name]
	if affixes.size() >= 2:
		var second := affix_def(str((affixes[1] as Dictionary).get("id", "")))
		if not second.is_empty():
			name = "%s of %s" % [name, str(second.get("suffix", ""))]
	return name


## Aggregate equipped records (spec §2.3, pin ix): the same
## affix stacking across items diminishes (sorted desc,
## weights 1, 1/2, 1/4...), different affixes multiply on
## mult channels. Returns {affix_id: effective_value} plus
## channel sums under "channel:<name>".
static func aggregate(records: Array) -> Dictionary:
	var by_id := {}
	for rec in records:
		for a in (rec as Dictionary).get("affixes", []):
			var aid := str((a as Dictionary).get("id", ""))
			if aid == "":
				continue
			if not by_id.has(aid):
				by_id[aid] = []
			(by_id[aid] as Array).append(float((a as Dictionary).get("value", 0.0)))
	var out := {}
	for aid in by_id:
		var vals: Array = by_id[aid]
		vals.sort()
		vals.reverse()
		var eff := 0.0
		var w := 1.0
		for v in vals:
			eff += float(v) * w
			w *= 0.5
		out[aid] = eff
		var def := affix_def(aid)
		var ch := str(def.get("channel", ""))
		if ch != "":
			out["channel:" + ch] = float(out.get("channel:" + ch, 0.0)) + eff
	return out


## Reroll destruction odds (spec §5, ruled): scaled by how
## many lottery items the player OWNS. Monotone increasing,
## starts low. Placeholder curve.
static func reroll_odds(owned_lottery: int) -> float:
	return minf(0.60, 0.02 + 0.03 * float(maxi(owned_lottery, 0)))


## Reroll gold cost (spec §5 recommendation, ruled): scaled
## by rarity; the swap option costs triple.
static func reroll_cost(rarity: int, swap: bool) -> int:
	var base := 25 * (rarity + 1)
	return base * 3 if swap else base


## Re-roll one affix of a record in place (spec §5): value
## mode re-rolls the value within its band; swap mode
## re-rolls the affix itself within its hook family. The
## record's seed advances so regeneration still validates
## against the NEW roll inputs (the caller stores the
## returned record). rng_seed is caller-allocated.
static func reroll_record(record: Dictionary, affix_index: int,
		swap: bool, rng_seed: int) -> Dictionary:
	var out := record.duplicate(true)
	var affixes: Array = out.get("affixes", [])
	if affix_index < 0 or affix_index >= affixes.size():
		return out
	var rng := RandomNumberGenerator.new()
	rng.seed = _mix(rng_seed ^ int(out.get("seed", 0)) ^ affix_index)
	var cur: Dictionary = affixes[affix_index]
	var def := affix_def(str(cur.get("id", "")))
	if def.is_empty():
		return out
	var rarity := int(out.get("rarity", 0))
	var scale := float(RARITY_MULT.get(rarity, 1.0)) \
		* power_scale(out.get("ctx", {}) as Dictionary)
	if swap:
		var pool: Array = []
		for a in AFFIXES:
			if str(a["hook"]) == str(def["hook"]) \
					and bool(a.get("lottery_only", false)) \
						== bool(def.get("lottery_only", false)) \
					and str(a["id"]) != str(def["id"]):
				pool.append({"def": a, "weight": 1.0})
		var nd := _pick_weighted(rng, pool, [])
		if not nd.is_empty():
			def = nd
			cur["id"] = str(def["id"])
	var band: Array = def["band"]
	var v := rng.randf_range(float(band[0]), float(band[1])) * scale
	if bool(def.get("lottery_only", false)):
		v *= LOTTERY_BAND_MULT
	cur["value"] = snappedf(v, 0.01)
	affixes[affix_index] = cur
	out["affixes"] = affixes
	out["seed"] = rng_seed
	out["rerolled"] = true
	return out
