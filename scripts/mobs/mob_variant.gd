class_name MobVariant
extends RefCounted
## Issue #292 (procedural items P8, spec Amendment 1 §A2): the
## per-spawn mob variant record — server-rolled at spawn from a
## server-allocated seed, synced as data on spawn_mob, applied
## in Mob.setup() on every peer. Pure statics over plain
## dictionaries, no autoload identifiers, so the suite can drive
## every function directly (the ProcItems pattern). The roll is
## a pure function of (seed, mob type, tier, drop context), so
## the server can re-derive any mob's record from its seed and
## compare (regeneration validation, §A2.1). Magnitudes are
## PLACEHOLDERS (Jesse owns balance; §A4 fork 5 ruled the band
## widths, counts are proposed).

## Tiers: 0 regular, 1 elite, 2 champion, 3 boss (bosses roll
## no bands — authored fights, §A2.2).
const TIER_REGULAR := 0
const TIER_ELITE := 1
const TIER_CHAMPION := 2
const TIER_BOSS := 3

## Band half-widths by tier [hp, dmg] (§A4 fork 5 ruled:
## ±15% hp / ±10% dmg regulars, wider elites/champions).
const BAND_WIDTHS := {
	0: [0.15, 0.10],
	1: [0.25, 0.18],
	2: [0.35, 0.25],
}
## Size / speed band ranges (§A2.2 proposed widths).
const SIZE_RANGE := [0.85, 1.2]
const SPEED_RANGE := [0.9, 1.15]
## Modifier counts by tier (§A2.3 proposed): regulars bands
## only, elite 1, champion 2. The roll happens GIVEN the tier,
## never for it — elite frequency is unchanged (ruled §A4.2).
const MODIFIER_COUNTS := {0: 0, 1: 1, 2: 2}
## Theme weighting: a modifier whose theme matches the floor's
## theme family rolls at this multiple of its base weight
## (§A2.4; Act 1 flavor + Act 2 building identity, #293).
const THEME_WEIGHT_MULT := 4.0

## The starter modifier vocabulary (§A2.3), data-driven like
## the affix pool (§2.4): id, nameplate prefix, behavior hook,
## value band, theme affinity (""|fire|frost|storm), family
## (presentation), tint (per-spawn sprite tint, composing with
## data.tint), motes (permanent effect-tell color). Behaviors
## are server-decided in mob.gd; clients render the tells.
const MODIFIERS: Array = [
	{"id": "thorned", "prefix": "Thorned", "hook": "when_hit",
		"theme": "", "family": "thorn", "band": [0.15, 0.35],
		"tint": Color(0.85, 1.0, 0.75), "motes": Color(0.55, 0.9, 0.4)},
	{"id": "swift", "prefix": "Swift", "hook": "passive",
		"theme": "storm", "family": "wind", "band": [0.15, 0.35],
		"tint": Color(0.9, 0.95, 1.1), "motes": Color(0.75, 0.85, 1.0)},
	{"id": "venomous", "prefix": "Venomous", "hook": "on_hit",
		"theme": "", "family": "venom", "band": [0.3, 0.6],
		"tint": Color(0.8, 1.05, 0.7), "motes": Color(0.49, 0.91, 0.23)},
	{"id": "regenerating", "prefix": "Regenerating", "hook": "passive",
		"theme": "", "family": "life", "band": [0.01, 0.03],
		"tint": Color(0.85, 1.1, 0.9), "motes": Color(0.5, 1.0, 0.6)},
	{"id": "armored", "prefix": "Armored", "hook": "when_hit",
		"theme": "", "family": "stone", "band": [0.15, 0.35],
		"tint": Color(0.95, 0.92, 0.85), "motes": Color(0.8, 0.78, 0.7)},
	{"id": "volatile", "prefix": "Volatile", "hook": "on_death",
		"theme": "fire", "family": "fire", "band": [1.5, 3.0],
		"tint": Color(1.1, 0.85, 0.7), "motes": Color(1.0, 0.5, 0.2)},
	{"id": "vampiric", "prefix": "Vampiric", "hook": "on_hit",
		"theme": "", "family": "blood", "band": [0.25, 0.5],
		"tint": Color(1.1, 0.75, 0.8), "motes": Color(0.9, 0.25, 0.35)},
	{"id": "frostbound", "prefix": "Frostbound", "hook": "on_hit",
		"theme": "frost", "family": "frost", "band": [0.2, 0.4],
		"tint": Color(0.75, 0.9, 1.1), "motes": Color(0.44, 0.83, 1.0)},
	{"id": "ember_touched", "prefix": "Ember-touched", "hook": "on_hit",
		"theme": "fire", "family": "fire", "band": [0.3, 0.6],
		"tint": Color(1.1, 0.8, 0.65), "motes": Color(1.0, 0.48, 0.2)},
	{"id": "storm_touched", "prefix": "Storm-touched", "hook": "on_hit",
		"theme": "storm", "family": "storm", "band": [0.3, 0.6],
		"tint": Color(0.95, 0.85, 1.1), "motes": Color(0.7, 0.55, 1.0)},
]

## Named mini-boss title generation (§A4 fork 4 ruled:
## champion + generated title + one special on top floors).
## The special reuses the boss special machinery (slam/charge
## are the generic, team-aware pair).
const MINI_BOSS_SPECIALS: Array = ["slam", "charge"]
const TITLE_FIRST: Array = [
	"Gorefang", "Maw", "Threnody", "Vex", "Hollow", "Ruin",
	"Sable", "Grimjaw", "Pale", "Thorn", "Ash", "Woe",
]
const TITLE_SECOND: Array = [
	"the Patient", "the Ravenous", "the Unbowed", "the Listener",
	"the Twice-Buried", "the Doorwarden", "the Howling",
	"the Keeper", "the Scarred", "the Last",
]


## The neutral record: bands 1.0, no modifiers — today's game
## (pin vi). Bosses roll this (§A2.2).
static func neutral() -> Dictionary:
	return {"seed": 0, "hp_band": 1.0, "dmg_band": 1.0,
		"size_band": 1.0, "speed_band": 1.0,
		"modifiers": [], "theme": "", "title": "", "special": ""}


## Roll a variant record. Pure function of (seed, mob type,
## tier, drop context): ctx carries "theme" (floor theme
## family, "" = unthemed), "top_floor" (mini-boss gate) and
## "level" (drop context depth; reserved in the hash so the
## same seed on a deeper floor is a different mob).
static func roll(seed_v: int, type_id: String, tier: int, ctx: Dictionary) -> Dictionary:
	var theme := str(ctx.get("theme", ""))
	if tier >= TIER_BOSS:
		var rec := neutral()
		rec["seed"] = seed_v
		rec["theme"] = theme
		return rec
	var stream := _stream_seed(seed_v, type_id, tier, ctx)
	var widths: Array = BAND_WIDTHS.get(tier, BAND_WIDTHS[0])
	var hp_band := 1.0 + (_next01(stream, 0) * 2.0 - 1.0) * float(widths[0])
	var dmg_band := 1.0 + (_next01(stream, 1) * 2.0 - 1.0) * float(widths[1])
	var size_band := lerpf(SIZE_RANGE[0], SIZE_RANGE[1], _next01(stream, 2))
	var speed_band := lerpf(SPEED_RANGE[0], SPEED_RANGE[1], _next01(stream, 3))
	var modifiers: Array = []
	var count := int(MODIFIER_COUNTS.get(tier, 0))
	var pool: Array = MODIFIERS.duplicate()
	for i in count:
		if pool.is_empty():
			break
		var pick := _weighted_pick(stream, 10 + i, pool, theme)
		var def: Dictionary = pool[pick]
		pool.remove_at(pick)
		var band: Array = def["band"]
		var value := lerpf(float(band[0]), float(band[1]), _next01(stream, 20 + i))
		modifiers.append({"id": str(def["id"]), "value": value})
	var title := ""
	var special := ""
	if tier == TIER_CHAMPION and bool(ctx.get("top_floor", false)):
		title = "%s %s" % [
			str(TITLE_FIRST[int(_next01(stream, 30) * TITLE_FIRST.size()) % TITLE_FIRST.size()]),
			str(TITLE_SECOND[int(_next01(stream, 31) * TITLE_SECOND.size()) % TITLE_SECOND.size()]),
		]
		special = str(MINI_BOSS_SPECIALS[int(_next01(stream, 32) * MINI_BOSS_SPECIALS.size()) % MINI_BOSS_SPECIALS.size()])
	return {"seed": seed_v, "hp_band": hp_band, "dmg_band": dmg_band,
		"size_band": size_band, "speed_band": speed_band,
		"modifiers": modifiers, "theme": theme,
		"title": title, "special": special}


## Regeneration validation (§A2.1): re-derive the record from
## its seed + context and compare. A record that does not
## regenerate is a server bug, never a client choice.
static func validate(record: Dictionary, type_id: String, tier: int, ctx: Dictionary) -> bool:
	if record.is_empty() or not record.has("seed"):
		return false
	return roll(int(record["seed"]), type_id, tier, ctx) == record


static func modifier_def(mod_id: String) -> Dictionary:
	for def in MODIFIERS:
		if str(def["id"]) == mod_id:
			return def
	return {}


static func has_modifier(record: Dictionary, mod_id: String) -> bool:
	return modifier_value(record, mod_id) != 0.0 or _modifier_entry(record, mod_id).size() > 0


static func modifier_value(record: Dictionary, mod_id: String) -> float:
	var entry := _modifier_entry(record, mod_id)
	return float(entry.get("value", 0.0))


static func _modifier_entry(record: Dictionary, mod_id: String) -> Dictionary:
	for entry in record.get("modifiers", []):
		if str(entry.get("id", "")) == mod_id:
			return entry
	return {}


## Nameplate prefix ("Thorned ", "Thorned Swift ") from the
## record's modifiers, in roll order (§A2.3 readable tells).
static func name_prefix(record: Dictionary) -> String:
	var out := ""
	for entry in record.get("modifiers", []):
		var def := modifier_def(str(entry.get("id", "")))
		if not def.is_empty():
			out += str(def["prefix"]) + " "
	return out


## Per-spawn tint: the modifiers' family tints composed
## (multiplied) — setup multiplies this with data.tint.
static func tint_for(record: Dictionary) -> Color:
	var tint := Color.WHITE
	for entry in record.get("modifiers", []):
		var def := modifier_def(str(entry.get("id", "")))
		if not def.is_empty():
			tint = tint * (def["tint"] as Color)
	return tint


## Permanent effect-tell color: the first modifier's motes
## color (the tell rides spawn data, never the status mask).
static func tell_color(record: Dictionary) -> Color:
	var mods: Array = record.get("modifiers", [])
	if mods.is_empty():
		return Color.WHITE
	var def := modifier_def(str(mods[0].get("id", "")))
	return def.get("motes", Color.WHITE)


## Weighted modifier pick: theme-family modifiers roll at
## THEME_WEIGHT_MULT on a themed floor (§A2.4).
static func _weighted_pick(stream: int, salt: int, pool: Array, theme: String) -> int:
	var total := 0.0
	for def in pool:
		total += THEME_WEIGHT_MULT if theme != "" and str(def["theme"]) == theme else 1.0
	var needle := _next01(stream, salt) * total
	for i in pool.size():
		needle -= THEME_WEIGHT_MULT if theme != "" and str(pool[i]["theme"]) == theme else 1.0
		if needle < 0.0:
			return i
	return pool.size() - 1


## Stream seed: fold (seed, type, tier, context) into one
## int64 so the same server seed on a different mob/context is
## a different variant, and regeneration needs exactly the
## documented inputs.
static func _stream_seed(seed_v: int, type_id: String, tier: int, ctx: Dictionary) -> int:
	var h := seed_v
	h = _mix(h ^ type_id.hash())
	h = _mix(h ^ (tier * 2654435761))
	h = _mix(h ^ str(ctx.get("theme", "")).hash())
	h = _mix(h ^ (int(ctx.get("level", 1)) * 40503))
	h = _mix(h ^ (1 if bool(ctx.get("top_floor", false)) else 0))
	return h


## The n-th uniform [0,1) draw from the stream (splitmix64
## finalizer, the tree's arithmetic discipline: signed-decimal
## constants, masked logical shifts).
static func _next01(stream: int, n: int) -> float:
	var z := _mix(stream + n * (-7046029254386353131))
	# Top 53 bits -> [0, 1).
	return float((z >> 11) & 0x1FFFFFFFFFFFFF) / 9007199254740992.0


static func _mix(x: int) -> int:
	var z := x + (-7046029254386353131)
	z = (z ^ ((z >> 30) & 0x3FFFFFFFF)) * (-4658895280553007687)
	z = (z ^ ((z >> 27) & 0x1FFFFFFFFF)) * (-7723592293110705685)
	return z ^ ((z >> 31) & 0x1FFFFFFFF)
