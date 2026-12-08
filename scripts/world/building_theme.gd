class_name BuildingTheme
extends RefCounted
## Issue #289 (procedural items P5, spec §9): the building
## theme identity — a pure function of the anchor-lot key +
## WORLD_SEED (the same determinism as building_at), so
## every peer derives the same identity with zero wire
## cost and no cache read. The identity picks the theme
## family (the boss theme pools of spec §3: fire / frost /
## storm, plus the district kinds); floor synthesis derives
## from it, the boss draws from the theme pool, and the
## exterior dressing reads the family from the street, so
## the street read and the loot pool agree by construction.
## Dressing is constant (ruled §14): the same read at a
## glance regardless of building size. The home building
## is the authored exception — it never derives an
## identity here (its record stamps "home"; the standalone
## shell path carries no dressing).

const WorldGen := preload("res://scripts/world/world_gen.gd")

## Identity stream discriminator on the universal seed.
const SALT_THEME := 2891

## Family presentation: facade tint (the exterior palette
## shift target), signage banner color (the SNES-register
## tell; elemental hues match the proc-effects palettes so
## street and loot visuals agree), ground dressing kind +
## color at the doorstep, and the floor palette lean.
const FAMILIES := {
	"fire": {
		"facade_tint": Color(0.85, 0.45, 0.25),
		"banner_color": Color(1.0, 0.55, 0.15),
		"ground_kind": "scorch",
		"ground_color": Color(0.12, 0.09, 0.07),
		"arc_color": Color(1.0, 0.55, 0.15),
		"floor_lean": Color(0.45, 0.30, 0.22),
	},
	"frost": {
		"facade_tint": Color(0.55, 0.75, 0.90),
		"banner_color": Color(0.65, 0.90, 1.0),
		"ground_kind": "rime",
		"ground_color": Color(0.85, 0.92, 1.0),
		"arc_color": Color(0.65, 0.90, 1.0),
		"floor_lean": Color(0.35, 0.45, 0.55),
	},
	"storm": {
		"facade_tint": Color(0.55, 0.45, 0.80),
		"banner_color": Color(0.72, 0.50, 1.0),
		"ground_kind": "arc",
		"ground_color": Color(0.14, 0.11, 0.16),
		"arc_color": Color(0.72, 0.50, 1.0),
		"floor_lean": Color(0.38, 0.33, 0.50),
	},
	"village": {
		"facade_tint": Color(0.62, 0.52, 0.38),
		"banner_color": Color(0.55, 0.45, 0.30),
		"ground_kind": "",
		"ground_color": Color(0.36, 0.33, 0.26),
		"arc_color": Color(0.55, 0.45, 0.30),
		"floor_lean": Color(0.36, 0.33, 0.26),
	},
	"wilderness": {
		"facade_tint": Color(0.45, 0.55, 0.38),
		"banner_color": Color(0.40, 0.52, 0.32),
		"ground_kind": "",
		"ground_color": Color(0.30, 0.34, 0.24),
		"arc_color": Color(0.40, 0.52, 0.32),
		"floor_lean": Color(0.30, 0.34, 0.24),
	},
	"city": {
		"facade_tint": Color(0.50, 0.55, 0.62),
		"banner_color": Color(0.42, 0.48, 0.58),
		"ground_kind": "",
		"ground_color": Color(0.32, 0.33, 0.30),
		"arc_color": Color(0.42, 0.48, 0.58),
		"floor_lean": Color(0.32, 0.33, 0.30),
	},
}


## Memoized identities (pure function; the cache only
## saves recomputation on chunk rebuilds — assembly runs
## inside the streamer's step budget, so derivation must
## stay cheap). Capped: cleared whole past the cap.
static var _identity_cache := {}
const IDENTITY_CACHE_CAP := 4096


## The identity of one anchor lot. The district fallback
## samples density at the lot center — the identity never
## depends on a caller's own kind sample, so the shell,
## the floors, and the boss pool cannot disagree. The
## elemental three-quarters never sample density at all.
static func identity_for(wlx: int, wlz: int) -> Dictionary:
	var ckey := Vector2i(wlx, wlz)
	if _identity_cache.has(ckey):
		return _identity_cache[ckey]
	var roll := WorldGen.rand01(WorldGen.WORLD_SEED, wlx, wlz,
		SALT_THEME)
	var family := ""
	var kind := ""
	if roll < 0.25:
		family = "fire"
	elif roll < 0.5:
		family = "frost"
	elif roll < 0.75:
		family = "storm"
	else:
		kind = str(WorldGen.density_at_world(
			WorldGen.WORLD_SEED,
			(float(wlx) + 0.5) * WorldGen.LOT_SIZE,
			(float(wlz) + 0.5) * WorldGen.LOT_SIZE).get(
				"kind", ""))
		# Open country (no settlement influence) reads as
		# wilderness — the family is always a real family,
		# never "" (which means unthemed elsewhere).
		if not FAMILIES.has(kind):
			kind = "wilderness"
		family = kind
	var pres: Dictionary = FAMILIES.get(family, FAMILIES["city"])
	var identity := {
		"family": family,
		"kind": kind,
		"boss_profile": boss_profile_for_family(family),
		"facade_tint": pres["facade_tint"],
		"banner_color": pres["banner_color"],
		"ground_kind": pres["ground_kind"],
		"ground_color": pres["ground_color"],
		"arc_color": pres["arc_color"],
		"floor_lean": pres["floor_lean"],
	}
	if _identity_cache.size() >= IDENTITY_CACHE_CAP:
		_identity_cache.clear()
	_identity_cache[ckey] = identity
	return identity


## The identity by "wlx,wlz" anchor-lot key. {} on a
## malformed key (callers read family "" = unthemed).
static func identity_for_key(key: String) -> Dictionary:
	var parts := key.split(",")
	if parts.size() != 2:
		return {}
	return identity_for(int(parts[0]), int(parts[1]))


## The boss loot-pool profile a family draws from (P1's
## boss theme profiles). District and home families carry
## no pool — the boss keeps its drop-table profile.
static func boss_profile_for_family(family: String) -> String:
	match family:
		"fire", "frost", "storm":
			return "boss_" + family
	return ""


static func banner_color_for_family(family: String) -> Color:
	var pres: Dictionary = FAMILIES.get(family, {})
	return pres.get("banner_color", Color.WHITE)


static func facade_tint_for_family(family: String) -> Color:
	var pres: Dictionary = FAMILIES.get(family, {})
	return pres.get("facade_tint", Color.WHITE)


static func floor_lean_for_family(family: String) -> Color:
	var pres: Dictionary = FAMILIES.get(family, {})
	return pres.get("floor_lean", Color(0.32, 0.33, 0.30))


## Ground dressing instances one building of this family
## wears at its doorstep (scorch/rime one slab; storm a
## scorch slab plus an arc strip; district none). The
## banner is separate: every dressed building wears one.
static func ground_instances_for_family(family: String) -> int:
	match family:
		"fire", "frost":
			return 1
		"storm":
			return 2
	return 0
