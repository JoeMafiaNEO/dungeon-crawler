class_name ProcEffects
extends RefCounted
## Issue #287 (procedural items P4, spec §7 + §12.2): the procedural
## effects vocabulary. An item's visual effects are GENERATED from the
## item itself — its affixes, rarity, and theme — the same way Deep Tree
## §13 generates projectile looks from owned nodes (§1.5). Derivation
## is a pure function of the record: every peer regenerates identical
## effects locally, so no cosmetic data crosses the wire (the tree
## §13.1 property, reused). Effects generate at drop and equip — never
## per-frame, never per-cast — and cache per item (LRU ≤ 32 bundles,
## the tree's discipline). Pure statics over plain dictionaries — no
## autoload identifiers, so the suite can drive every function directly.
## Budgets: per-effect particle amounts at or below today's projectile
## counts (trail amount 24); NO effect ever adds a light (tree §13.3's
## rule, inherited — light count is a renderer budget, not a cosmetic).

## Per-effect particle cap: today's projectile trail amount.
const MAX_PARTICLES_PER_EFFECT := 24
## Continuous aura emitters stay at the status-mote count.
const AURA_PARTICLES := 5
## Bundle cache discipline (DeepTreeLooks' model).
const MAX_BUNDLES := 32
## Hue-shift arc: no two items look identical within a family,
## but a family stays readable (spec §7).
const HUE_ARC_DEG := 30.0
## The lottery drop sound hook. The asset itself is the Sound
## Engineer's lane — AudioManager.sfx() is a silent no-op for
## an unregistered name, so wiring the hook never errors.
const LOTTERY_DROP_SFX := "lottery_drop"
const LOTTERY_GOLD := Color(1.0, 0.84, 0.25)
const STOCK_COLOR := Color(1.0, 0.85, 0.4)

## Per-family palettes (spec §7): fire ember, frost ice, storm
## violet-gold, support warm white/gold, weird shelf odd hues.
const FAMILY_PALETTES := {
	"fire": Color(1.0, 0.55, 0.15),
	"frost": Color(0.65, 0.9, 1.0),
	"storm": Color(0.72, 0.5, 1.0),
	"blood": Color(0.85, 0.15, 0.2),
	"soul": Color(0.4, 0.9, 0.8),
	"war": Color(0.9, 0.25, 0.15),
	"precision": Color(1.0, 0.9, 0.5),
	"thorn": Color(0.45, 0.8, 0.3),
	"stone": Color(0.7, 0.7, 0.75),
	"wind": Color(0.75, 0.95, 1.0),
	"life": Color(0.5, 1.0, 0.5),
	"luck": Color(1.0, 0.85, 0.3),
	"gold": Color(1.0, 0.8, 0.2),
	"time": Color(0.65, 0.45, 1.0),
	"mirror": Color(0.95, 0.95, 1.0),
	"earth": Color(0.7, 0.5, 0.3),
	"support": Color(1.0, 0.95, 0.8),
	"weird": Color(0.9, 0.4, 0.9),
}

## Proc shape per family: the emission shape the family's proc
## look takes (Effects factories + deep_tree_looks make_trail
## kinds, §1.5's split vocabulary). "arc" is the Chain look
## (stormcaller); "thread" is the Lifeline look (a visible
## thread to the healed ally); "bloom" is Detonation.
const FAMILY_SHAPES := {
	"fire": "burst",
	"frost": "burst",
	"storm": "arc",
	"blood": "burst",
	"war": "burst",
	"precision": "burst",
	"thorn": "burst",
	"stone": "burst",
	"mirror": "burst",
	"earth": "bloom",
	"soul": "motes",
	"wind": "motes",
	"life": "motes",
	"luck": "motes",
	"gold": "motes",
	"time": "motes",
	"support": "thread",
	"weird": "motes",
}

## Trail kind per family (DeepTreeLooks.make_trail kinds).
const FAMILY_TRAILS := {
	"fire": "flame",
	"storm": "flame",
	"time": "flame",
	"frost": "embers",
	"wind": "embers",
	"life": "embers",
	"blood": "halo",
	"soul": "halo",
	"support": "halo",
}

static var _cache := {} # canonical record key -> bundle Dictionary
static var _cache_order: Array = []


## splitmix64 finalizer (the tree's arithmetic discipline):
## hex constants above INT64_MAX clamp, so write signed.
static func _mix(x: int) -> int:
	var z := x + (-7046029254386353131)
	z = (z ^ ((z >> 30) & 0x3FFFFFFFF)) * (-4658895280553007687)
	z = (z ^ ((z >> 27) & 0x1FFFFFFFFF)) * (-7723592293110705685)
	return z ^ ((z >> 31) & 0x1FFFFFFFF)


## The hue shift for a record: deterministic from its seed,
## inside the bounded arc, so no two items in a family look
## identical while the family stays readable.
static func hue_shift_for(record: Dictionary) -> float:
	var u := fposmod(float(_mix(int(record.get("seed", 0))) % 100000),
		100000.0) / 100000.0
	return u * HUE_ARC_DEG * 2.0 - HUE_ARC_DEG


## The families a record's affixes belong to, in affix order,
## deduplicated. Unknown affix ids carry no vocabulary.
static func families_of(record: Dictionary) -> Array:
	var out: Array = []
	for a in record.get("affixes", []):
		var def := ProcItems.affix_def(str((a as Dictionary).get("id", "")))
		if def.is_empty():
			continue
		var fam := str(def.get("family", ""))
		if fam != "" and not out.has(fam):
			out.append(fam)
	return out


## Rarity tint: lottery reads gold; otherwise the record's
## rarity color (the same table the pickup label uses).
static func rarity_tint(record: Dictionary) -> Color:
	if bool(record.get("lottery", false)):
		return LOTTERY_GOLD
	return ItemData.rarity_color(int(record.get("rarity", 0)))


## Glow intensity: the pickup's ramp (0.6 + 0.5 * rarity).
static func glow_scale(record: Dictionary) -> float:
	return 0.6 + 0.5 * float(int(record.get("rarity", 0)))


## Derive the effect bundle for a record. PURE: the same
## record always yields the same dictionary (JSON-equal).
## An empty/unknown record yields the stock bundle — the
## fallback rule: cosmetics never block or alter gameplay.
static func derive_bundle(record: Dictionary) -> Dictionary:
	var fams := families_of(record)
	if fams.is_empty():
		return {"stock": true, "families": [], "procs": [
			{"family": "stock", "color": STOCK_COLOR,
			"shape": "burst", "amount": 12}],
			"hue_shift": 0.0, "rarity_tint": Color.WHITE,
			"glow": 0.0, "lottery": false,
			"aura_kind": "none", "trail_kind": "flame"}
	var shift := hue_shift_for(record)
	var procs: Array = []
	for fam in fams:
		var base: Color = FAMILY_PALETTES.get(fam,
			FAMILY_PALETTES["weird"])
		var color := DeepTreeLooks.shifted(base, shift)
		var amount := 16
		procs.append({"family": fam, "color": color,
			"shape": str(FAMILY_SHAPES.get(fam, "burst")),
			"amount": mini(amount, MAX_PARTICLES_PER_EFFECT)})
	var lottery := bool(record.get("lottery", false))
	var rarity := int(record.get("rarity", 0))
	var aura := "none"
	var trail := "flame"
	if lottery or rarity >= 3:
		aura = str(FAMILY_TRAILS.get(str(fams[0]), "halo"))
		trail = aura
	return {"stock": false, "families": fams, "procs": procs,
		"hue_shift": shift, "rarity_tint": rarity_tint(record),
		"glow": glow_scale(record), "lottery": lottery,
		"aura_kind": aura, "trail_kind": trail}


static func _cache_key(record: Dictionary) -> String:
	return "%s|%d|%d|%s|%s" % [str(record.get("base", "")),
		int(record.get("rarity", 0)), int(record.get("seed", 0)),
		JSON.stringify(record.get("affixes", [])),
		str(bool(record.get("lottery", false)))]


## The cached derivation (LRU ≤ 32, DeepTreeLooks' shape).
## Generation happens at drop/equip; callers cache per item.
static func bundle_for(record: Dictionary) -> Dictionary:
	var key := _cache_key(record)
	if _cache.has(key):
		_cache_order.erase(key)
		_cache_order.append(key)
		return _cache[key]
	var bundle := derive_bundle(record)
	_cache[key] = bundle
	_cache_order.append(key)
	while _cache.size() > MAX_BUNDLES:
		_cache.erase(_cache_order.pop_front())
	return bundle


static func cache_size() -> int:
	return _cache.size()


static func clear_cache() -> void:
	_cache.clear()
	_cache_order.clear()


## Build the equipped aura for a bundle: a continuous motes
## emitter in the dominant family's color + the family's trail
## shape. NO lights. Null when the bundle carries no aura
## (stock, or common/uncommon non-lottery).
static func build_aura(bundle: Dictionary) -> Node3D:
	if bool(bundle.get("stock", false)):
		return null
	if str(bundle.get("aura_kind", "none")) == "none":
		return null
	var procs: Array = bundle.get("procs", [])
	if procs.is_empty():
		return null
	var color: Color = (procs[0] as Dictionary).get("color")
	var root := Node3D.new()
	root.name = "ProcAura"
	var motes := Effects.make_status_motes(color)
	motes.amount = AURA_PARTICLES
	motes.position = Vector3(0, 1.0, 0)
	motes.emitting = true
	root.add_child(motes)
	var trail := DeepTreeLooks.make_trail(
		{"trail_kind": str(bundle.get("trail_kind", "flame")),
		"trail_amount": 12}, color)
	trail.position = Vector3(0, 1.0, 0)
	trail.emitting = true
	root.add_child(trail)
	return root


## Attach (or replace) a player's equipped aura from their
## best equipped record: highest rarity wins, ties go to
## the first. No aura for common/uncommon non-lottery gear.
static func apply_equipped_aura(player_node: Node,
		records: Array) -> void:
	if player_node == null or not (player_node is Node):
		return
	var old := (player_node as Node).get_node_or_null("ProcAura")
	if old != null:
		old.free()
	var best: Dictionary = {}
	for rec in records:
		var r := rec as Dictionary
		if r.is_empty():
			continue
		if best.is_empty() or int(r.get("rarity", 0)) \
				> int(best.get("rarity", 0)) \
				or (bool(r.get("lottery", false)) \
				and not bool(best.get("lottery", false))):
			best = r
	if best.is_empty():
		return
	var aura := build_aura(bundle_for(best))
	if aura != null:
		(player_node as Node).add_child(aura)


## Compose the item overlay over a tree-governed projectile
## body (§12.2): tint + proc presence from the item, body and
## base particles from the tree. The overlay is ADDED as a
## child — the body's nodes and materials are never touched,
## so a governed body survives composition byte-for-byte.
## Returns the overlay node, or null without a record.
static func compose_overlay(body_root: Node3D,
		record: Dictionary) -> Node3D:
	if body_root == null or record.is_empty():
		return null
	var bundle := bundle_for(record)
	if bool(bundle.get("stock", false)):
		return null
	var procs: Array = bundle.get("procs", [])
	if procs.is_empty():
		return null
	var color: Color = (procs[0] as Dictionary).get("color")
	var overlay := Node3D.new()
	overlay.name = "ProcOverlay"
	overlay.set_meta("tint", color)
	# Tint shell: a billboarded quad in the item color that
	# reads as a tint over the body without mutating the
	# (possibly shared, cached) tree template.
	var quad := MeshInstance3D.new()
	quad.name = "TintShell"
	var qm := QuadMesh.new()
	qm.size = Vector2(0.7, 0.7)
	var qmat := StandardMaterial3D.new()
	qmat.albedo_color = Color(color.r, color.g, color.b, 0.35)
	qmat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	qmat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	qmat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	qm.material = qmat
	quad.mesh = qm
	overlay.add_child(quad)
	# Proc presence: a small motes emitter in the item color.
	var motes := Effects.make_status_motes(color)
	motes.amount = 8
	motes.emitting = true
	overlay.add_child(motes)
	body_root.add_child(overlay)
	return overlay


## Resolve a projectile owner's best equipped proc record and
## compose the overlay over the projectile. One-liner for the
## projectile _ready sites (fireball / frost shard / meteor).
static func apply_projectile_overlay(projectile: Node3D,
		owner_peer: int) -> void:
	if projectile == null:
		return
	var tree := projectile.get_tree()
	if tree == null:
		return
	var dungeon = tree.get_first_node_in_group("dungeon")
	if dungeon == null or not dungeon.has_method("get_player_node"):
		return
	var caster = dungeon.get_player_node(owner_peer)
	if caster == null:
		return
	var eq: Dictionary = caster.get("equipped_proc")
	if eq.is_empty():
		return
	var best: Dictionary = {}
	for key in eq:
		var r := eq[key] as Dictionary
		if r.is_empty():
			continue
		if best.is_empty() or int(r.get("rarity", 0)) \
				> int(best.get("rarity", 0)):
			best = r
	if not best.is_empty():
		compose_overlay(projectile, best)


## Fire a proc visual at a point (one-shot, auto-frees).
## Shape dispatches to the existing factories: burst for
## ember/frost and friends, lightning arc for Chain, a
## straight thread for Lifeline, burst + scorch for
## Detonation. A record the caller lacks falls back to the
## stock burst — cosmetics never block gameplay.
static func fire_proc(parent: Node, pos: Vector3,
		record: Dictionary, family: String = "",
		target := Vector3.ZERO) -> void:
	if parent == null or not parent.is_inside_tree():
		return
	var bundle := derive_bundle(record)
	var procs: Array = bundle.get("procs", [])
	var entry: Dictionary = {}
	if family == "":
		if not procs.is_empty():
			entry = procs[0]
	else:
		for p in procs:
			if str((p as Dictionary).get("family", "")) == family:
				entry = p
				break
	if entry.is_empty():
		entry = {"family": "stock", "color": STOCK_COLOR,
			"shape": "burst", "amount": 12}
	var color: Color = entry.get("color")
	var amount := int(entry.get("amount", 12))
	match str(entry.get("shape", "burst")):
		"arc":
			var dest := target if target != Vector3.ZERO \
				else pos + Vector3(0, 2.0, 0)
			var pts := PackedVector3Array()
			for k in 4:
				var t := float(k) / 3.0
				var mid := pos.lerp(dest, t)
				mid.x += randf_range(-0.2, 0.2) * (1.0 - absf(t - 0.5) * 2.0)
				mid.z += randf_range(-0.2, 0.2) * (1.0 - absf(t - 0.5) * 2.0)
				pts.append(mid)
			Effects.lightning(parent, pts, color)
		"thread":
			var dest2 := target if target != Vector3.ZERO \
				else pos + Vector3(0, 1.5, 0)
			Effects.lightning(parent,
				PackedVector3Array([pos, dest2]), color)
		"bloom":
			Effects.burst(parent, pos, color, amount + 8, 7.0)
			Effects.scorch(parent, pos, 1.2)
		_:
			Effects.burst(parent, pos, color, amount, 6.0)


## The drop presentation for a procedural pickup (§7): the
## family's motes riding the drop (gold for lottery) plus
## the lottery drop sound hook. Called from ItemPickup._ready
## for proc records; the label/beam/glow the pickup already
## builds stay exactly as P1 shipped them.
static func apply_drop_presentation(pickup: Node) -> void:
	if pickup == null or not (pickup is Node):
		return
	var record: Dictionary = (pickup as Node).get("proc_record")
	if record.is_empty():
		return
	var bundle := bundle_for(record)
	var procs: Array = bundle.get("procs", [])
	var color: Color = LOTTERY_GOLD
	if not procs.is_empty() \
			and not bool(bundle.get("lottery", false)):
		color = (procs[0] as Dictionary).get("color")
	var motes := Effects.make_status_motes(color)
	motes.name = "LotteryMotes" if bool(bundle.get("lottery", false)) \
		else "ProcMotes"
	motes.amount = AURA_PARTICLES
	motes.position = Vector3(0, 0.8, 0)
	motes.emitting = true
	(pickup as Node).add_child(motes)
	if bool(bundle.get("lottery", false)):
		AudioManager.sfx(LOTTERY_DROP_SFX,
			(pickup as Node).global_position)
