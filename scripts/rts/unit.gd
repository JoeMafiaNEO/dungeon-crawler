class_name RTSUnit
extends Node3D
## Jesse 2026-10-11: converted from CharacterBody3D to Node3D for
## thousands-scale performance. Movement is manual position integration;
## separation uses the spatial hash, building avoidance uses steering.
## The physics engine was the bottleneck at 3000+ units.
## Small-scale RTS unit (~0.6m tall). Villagers gather, troops fight.
## Server-authoritative for HP and state.

var faction: int = 0
var unit_type: String = "villager"
var civ: CivData = null
## Deterministic network ID (Jesse 2026-10-10). Set by the spawner; the node is
## named "RTSUnit_<id>" so client and server paths match for order RPCs.
var unit_id: int = 0

var hp: float = 50.0
var max_hp: float = 50.0
var damage: float = 5.0
var attack_range: float = 1.5
var move_speed: float = 3.0
var alive: bool = true
## Issue #306 P1: sanctuary heal claim — the monastery that last
## claimed this unit for its (non-stacking) heal, and when, in
## seconds (Time.get_ticks_msec() / 1000). -1 = unclaimed.
var _sanctuary_owner: int = -1
var _sanctuary_claim_t: float = -99.0
## Issue #266: faction of the last attacker to damage this unit
## (-1 = unknown/unattributed). Read at _die() for kill attribution.
var last_attacker_faction: int = -1
# Jesse 2026-10-11: manual velocity (was CharacterBody3D.velocity).
var velocity: Vector3 = Vector3.ZERO

# Orders.
var _move_target: Vector3 = Vector3.INF
var _sprite: Sprite3D = null
var _attack_target: Node3D = null
var _gather_node: RTSResourceNode = null
var _gather_tick := 0.0
## Issue #294 (RTS F1, spec §2.1): how the current target got
## there. _target_ordered is set only on the player arrival
## path (rpc_order_attack); AI orders arrive via the plain
## functions, so AI waves are behavior-identical (ruled
## option 3: only auto-acquired chains continue; a
## player-ordered kill goes idle). _held is that idle: no
## proactive acquisition (auto branch + dormancy wake gated),
## return-fire only. Any new order clears both.
var _target_ordered := false
var _held := false
## Issue #295 (RTS F2, spec §2.2): attack-move destination —
## engage en route, resume to the destination after the
## fight. INF = no attack-move. _repair_target is the
## villager repair channel slot (completion = full hp).
var _attack_move_dest: Vector3 = Vector3.INF
var _repair_target: Node3D = null
## Issue #294 (spec §2.3): the order queue — server-side
## state, entries {kind, pos, target, ordered, token}. A
## plain order replaces it; a queued order appends. Cap is
## server-enforced (ruled §9.3).
const ORDER_QUEUE_CAP := 10
var _order_queue: Array = []
var _from_queue := false
var _is_selected := false
var _queue_markers: Array = []
# Jesse 2026-10-11: cached manager + spatial hash (avoid per-frame lookups).
var _rts_mgr: RTSManager = null
# Jesse 2026-10-11: dormancy — idle units skip per-frame work.
var _dormant := false
var _dormant_check := 0.0
# Jesse 2026-10-12: staggered aggro scan — every unit scanning for enemies
# every physics frame was the biggest per-frame cost at 1500 units.
var _aggro_tick := 0.0
# Jesse 2026-10-12: staggered separation — the 3x3-cell neighbor scan every
# frame was the remaining per-frame bottleneck in dense crowds. Separation
# is cached and refreshed ~5x/sec per unit, staggered.
var _sep_cache := Vector3.ZERO
var _sep_tick := 0.0
# Trade route state (trade_cart only).
var _home_market: Node3D = null
var _trade_target: Node3D = null
var _trade_heading_out := true # true = going to target, false = returning home.
# Construction state.
var _build_target: Node3D = null
# Monk conversion state.
var _convert_target: Node3D = null
var _convert_timer := 0.0
var _convert_ring: MeshInstance3D = null
# Fishing ship passive gather.
var _fish_tick := 0.0
## Issue #297 (F5): unique-unit state. stealthed (Ranger stationary
## / Hideout aura) hides the unit from enemy auto-acquire beyond
## 3 m; attacking breaks it briefly. Poison is the Poisoned Tips
## DoT. _burst_cd paces the Spellblade magic burst.
var stealthed := false
var _still_t := 0.0
var _stealth_break_t := 0.0
var _stealth_tick := 0.0
var _near_hideout := false
var _burst_cd := 0.0
var _poison_t := 0.0
var _poison_dps := 0.0
## Issue #307 P1 (§2.3): hit-flash timer (seconds remaining) — set
## by hit_fx, decayed in _process, read by the MultiMesh renderer
## to brighten the unit's instance color toward white.
var _flash_t := 0.0
## Issue #298 (F6): support + transport state. Medic heal
## channel target (convert shape); carrier cargo / carried
## flag (one transport system, siege tower + transport ship).
var _heal_target: Node3D = null
var _heal_tick := 0.0
var _board_target: Node3D = null
var _cargo: Array = []
var _carried := false
var _carrier: Node3D = null
# Selection ring (RTS command view).
var _select_ring: MeshInstance3D = null
var _select_t := 0.0
# Floating HP bar (shared mob/player form, #179): a "HealthBar"
# Node3D holding one billboarded Sprite3D with a code-drawn texture.
var _hb_bar: Node3D = null
var _hb_fill: Sprite3D = null
var _hb_image: Image = null
var _hb_tex: ImageTexture = null
var _hb_last_fill_w := -1  # redraw guard cache (#179)


@rpc("any_peer", "call_local")
## Runtime AudioManager lookup (a bare autoload identifier doesn't resolve
## at compile time in the -s suite's startup window, and the cached failure
## silently hollows the RTS sections — #117). Resolves the same autoload
## instance at call time, headless and in-game; same pattern as
## SpecialData._save_manager. NOTE: Engine.get_singleton() does NOT cover
## autoloads in this engine build (verified: returns null) — the SceneTree
## root lookup is the working mechanism.
func _audio_manager() -> Node:
	var loop := Engine.get_main_loop() as SceneTree
	if loop != null:
		return loop.root.get_node_or_null("AudioManager")
	return null


## Runtime NetworkManager lookup (same compile-time autoload issue).
func _network_manager() -> Node:
	var loop := Engine.get_main_loop() as SceneTree
	if loop != null:
		return loop.root.get_node_or_null("NetworkManager")
	return null


## Issue #266: manager resolution — the cached _rts_mgr when valid,
## else the group lookup (same node either way; the cache exists to
## avoid per-frame group scans).
func _manager() -> RTSManager:
	if _rts_mgr != null and is_instance_valid(_rts_mgr):
		return _rts_mgr
	var m := get_tree().get_first_node_in_group("rts_manager") as RTSManager
	if m != null:
		_rts_mgr = m
	return m


## Issue #315 P3: enemy determination delegates to the manager's
## one helper (team-aware: a teammate is never a target). With
## no manager the pre-P3 rule stands (any other faction).
func _is_enemy(other_faction: int) -> bool:
	if other_faction == faction:
		return false
	var mgr := _manager()
	if mgr != null:
		return mgr.are_enemies(faction, other_faction)
	return true


## Issue #266: ground height at a position from the host terrain
## (0.0 when there is no manager — the flat dungeon floor).
func _ground_height_at(pos: Vector3) -> float:
	var m := _manager()
	if m != null:
		return m.host_ground_height(pos)
	return 0.0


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


## Issue #165 (D5): selection is presentation, not authority —
## replicated so every peer's replica shows the ring; any peer may
## set it (the building.gd precedent). Without the annotation,
## every rpc("set_selected", …) call site errored and the ring
## never appeared on receiving replicas.
@rpc("any_peer", "call_local")
func set_selected(on: bool) -> void:
	if on:
		if _select_ring == null or not is_instance_valid(_select_ring):
			_select_ring = MeshInstance3D.new()
			_select_ring.mesh = _select_mesh()
			_select_ring.material_override = _select_mat()
			# Flat on the ground (not billboarded) so it reads as a ring from top-down.
			_select_ring.rotation = Vector3.ZERO
			_select_ring.position = Vector3(0, 0.08, 0)
			add_child(_select_ring)
		_select_ring.visible = true
		_select_t = 0.0
	elif _select_ring != null and is_instance_valid(_select_ring):
		_select_ring.visible = false
	# Issue #294: queue waypoint markers show while selected.
	_is_selected = on
	_refresh_queue_markers()


## Gentle pulse on the selection ring so it catches the eye.
func _process_select_ring(delta: float) -> void:
	if _select_ring == null or not is_instance_valid(_select_ring) or not _select_ring.visible:
		return
	_select_t += delta
	var s := 1.0 + 0.12 * sin(_select_t * 6.0)
	_select_ring.scale = Vector3(s, 1.0, s)

## Issue #165 (F2): physics layer 3 (bitmask 4) — RTS unit
## picking only. The in-tree bit census (gate-confirmed) puts
## 1 on world bodies, 2/3 on structures, 8 on the departure
## board; 4 is the free value, and nothing else sets or scans it.
const PICK_LAYER := 4

# AoE-style conversion: channel time and leash range (tunable via [monks]).
const CONVERT_TIME := 5.0
const CONVERT_RANGE := 6.0

# Jesse 2026-10-12: shared ring meshes/materials. Creating a unique
# TorusMesh + StandardMaterial3D per unit made selecting 1500 units hitch
# ~450ms; now one mesh/material is built once and reused by every ring.
static var _shared_select_mesh: TorusMesh = null
static var _shared_select_mat: StandardMaterial3D = null
static var _shared_faction_mesh: TorusMesh = null
static var _shared_faction_mats: Dictionary = {}
static var _shared_convert_mesh: TorusMesh = null
static var _shared_convert_mat: StandardMaterial3D = null


static func _select_mesh() -> TorusMesh:
	if _shared_select_mesh == null:
		_shared_select_mesh = TorusMesh.new()
		_shared_select_mesh.inner_radius = 0.42
		_shared_select_mesh.outer_radius = 0.58
	return _shared_select_mesh


static func _select_mat() -> StandardMaterial3D:
	if _shared_select_mat == null:
		_shared_select_mat = StandardMaterial3D.new()
		_shared_select_mat.albedo_color = Color(0.25, 1.0, 0.35)
		_shared_select_mat.emission_enabled = true
		_shared_select_mat.emission = Color(0.25, 1.0, 0.35)
		_shared_select_mat.emission_energy_multiplier = 1.5
		_shared_select_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	return _shared_select_mat


static func _faction_mesh() -> TorusMesh:
	if _shared_faction_mesh == null:
		_shared_faction_mesh = TorusMesh.new()
		_shared_faction_mesh.inner_radius = 0.32
		_shared_faction_mesh.outer_radius = 0.44
	return _shared_faction_mesh


static func _faction_mat(p_faction: int) -> StandardMaterial3D:
	if not _shared_faction_mats.has(p_faction):
		var fcol := RTSManager.faction_color(p_faction)
		var m := StandardMaterial3D.new()
		m.albedo_color = fcol
		m.emission_enabled = true
		m.emission = fcol
		m.emission_energy_multiplier = 0.6
		m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		_shared_faction_mats[p_faction] = m
	return _shared_faction_mats[p_faction]


static func _convert_mesh() -> TorusMesh:
	if _shared_convert_mesh == null:
		_shared_convert_mesh = TorusMesh.new()
		_shared_convert_mesh.inner_radius = 0.3
		_shared_convert_mesh.outer_radius = 0.42
	return _shared_convert_mesh


static func _convert_mat() -> StandardMaterial3D:
	if _shared_convert_mat == null:
		_shared_convert_mat = StandardMaterial3D.new()
		_shared_convert_mat.albedo_color = Color(1.0, 0.85, 0.3)
		_shared_convert_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		_shared_convert_mat.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	return _shared_convert_mat


func _convert_time() -> float:
	return RTSTuning.get_float("monks", "convert_time", CONVERT_TIME)


func _convert_range() -> float:
	var r := RTSTuning.get_float("monks", "convert_range", CONVERT_RANGE)
	# Issue #297: a friendly Spire lets monks convert from range.
	if is_inside_tree():
		for b in get_tree().get_nodes_in_group("rts_buildings"):
			if int(b.get("faction")) == faction \
					and str(b.get("building_type")) == "spire" \
					and not bool(b.get("destroyed")) \
					and not bool(b.get("under_construction")):
				r += 3.0
				break
	return r

# Base stats per type — the FALLBACK defaults for
# RTSTuning.get_dict("unit_stats", ...) in setup(): the cfg
# [unit_stats] section is the live authority and wins
# whenever it carries the type (it carries every type
# below). Findings #2: these values are kept at the cfg's
# scale on purpose — the table once sat at 10x the cfg's
# hp/dmg, so any path that fell back to it silently
# fielded 10x units. Keep the two in step; the suite pins
# them equal.
const BASE_STATS := {
	"villager": {"hp": 40.0, "dmg": 3.0, "range": 1.2, "speed": 3.2},
	"spearman": {"hp": 80.0, "dmg": 8.0, "range": 1.5, "speed": 3.0},
	"archer": {"hp": 50.0, "dmg": 10.0, "range": 8.0, "speed": 3.0},
	"knight": {"hp": 140.0, "dmg": 14.0, "range": 1.8, "speed": 3.8},
	"trade_cart": {"hp": 60.0, "dmg": 0.0, "range": 0.0, "speed": 4.0},
	"catapult": {"hp": 80.0, "dmg": 40.0, "range": 15.0, "speed": 2.0},
	"ram": {"hp": 200.0, "dmg": 25.0, "range": 2.0, "speed": 2.5},
	"monk": {"hp": 40.0, "dmg": 0.0, "range": 0.0, "speed": 2.8},
	"fishing_ship": {"hp": 80.0, "dmg": 0.0, "range": 0.0, "speed": 3.5},
	"war_galley": {"hp": 120.0, "dmg": 15.0, "range": 10.0, "speed": 3.0},
	# Issue #297 (F5): civ-unique units (cfg carries the live scale).
	"legionary": {"hp": 95.0, "dmg": 9.0, "range": 1.5, "speed": 2.6},
	"ranger": {"hp": 55.0, "dmg": 12.0, "range": 11.0, "speed": 3.2},
	"spellblade": {"hp": 150.0, "dmg": 15.0, "range": 1.8, "speed": 3.8},
	"golem_engineer": {"hp": 220.0, "dmg": 12.0, "range": 1.8, "speed": 2.2},
	# Issue #298 (F6): troop type expansion (cfg live scale).
	"swordsman": {"hp": 95.0, "dmg": 11.0, "range": 1.5, "speed": 3.1},
	"pikeman": {"hp": 85.0, "dmg": 9.0, "range": 2.2, "speed": 2.9},
	"berserker": {"hp": 70.0, "dmg": 16.0, "range": 1.5, "speed": 3.6},
	"crossbowman": {"hp": 55.0, "dmg": 16.0, "range": 9.0, "speed": 2.7},
	"javelin_thrower": {"hp": 60.0, "dmg": 10.0, "range": 6.0, "speed": 3.4},
	"ballista": {"hp": 90.0, "dmg": 30.0, "range": 16.0, "speed": 1.8},
	"scout_cavalry": {"hp": 90.0, "dmg": 8.0, "range": 1.8, "speed": 5.0},
	"lancer": {"hp": 130.0, "dmg": 16.0, "range": 2.0, "speed": 4.4},
	"medic": {"hp": 50.0, "dmg": 0.0, "range": 0.0, "speed": 3.2},
	"standard_bearer": {"hp": 100.0, "dmg": 5.0, "range": 1.5, "speed": 3.0},
	"engineer": {"hp": 60.0, "dmg": 4.0, "range": 1.5, "speed": 3.2},
	"trebuchet": {"hp": 100.0, "dmg": 50.0, "range": 22.0, "speed": 1.5},
	"siege_tower": {"hp": 350.0, "dmg": 0.0, "range": 0.0, "speed": 2.0},
	"transport_ship": {"hp": 180.0, "dmg": 0.0, "range": 0.0, "speed": 3.2},
	"fire_ship": {"hp": 140.0, "dmg": 18.0, "range": 6.0, "speed": 3.6},
	"war_hound": {"hp": 60.0, "dmg": 10.0, "range": 1.2, "speed": 4.6},
	"battle_mage": {"hp": 90.0, "dmg": 18.0, "range": 9.0, "speed": 3.0},
}

## Issue #298 (F6): implicit counter vocabulary — unit classes
## for damage multipliers (no invented matrix, spec §6).
const UNIT_CLASSES := {
	"villager": "economic", "trade_cart": "economic",
	"spearman": "infantry", "legionary": "infantry",
	"swordsman": "infantry", "pikeman": "infantry",
	"berserker": "infantry", "golem_engineer": "infantry",
	"war_hound": "infantry", "standard_bearer": "support",
	"archer": "ranged", "ranger": "ranged",
	"crossbowman": "ranged", "javelin_thrower": "ranged",
	"battle_mage": "ranged",
	"knight": "cavalry", "spellblade": "cavalry",
	"scout_cavalry": "cavalry", "lancer": "cavalry",
	"catapult": "siege", "ram": "siege", "ballista": "siege",
	"trebuchet": "siege", "siege_tower": "siege",
	"monk": "support", "medic": "support", "engineer": "support",
	"fishing_ship": "naval", "war_galley": "naval",
	"transport_ship": "naval", "fire_ship": "naval",
}
## Carrier capacities (one transport system, two carriers).
const CARGO_CAP := {"siege_tower": 6, "transport_ship": 8}


static func unit_class(type_id: String) -> String:
	return str(UNIT_CLASSES.get(type_id, "infantry"))

# Unit types that never auto-attack (economic units).
const NO_AUTO_ATTACK := ["villager", "trade_cart", "monk",
	"fishing_ship", "medic", "siege_tower", "transport_ship"]


func _ready() -> void:
	add_to_group("rts_units")
	# setup() already built the visual; only rebuild if it wasn't.
	if _sprite == null or not is_instance_valid(_sprite):
		_build_visual()
	# Jesse 2026-10-11: register in the spatial hash.
	_rts_mgr = get_tree().get_first_node_in_group("rts_manager") as RTSManager
	if _rts_mgr != null and _rts_mgr.spatial_hash != null:
		_rts_mgr.spatial_hash.insert(self)
	# Jesse 2026-10-12: stagger the first aggro scan so all units don't
	# scan on the same frame after a mass order.
	_aggro_tick = float(get_instance_id() % 30) * 0.01
	_sep_tick = float(get_instance_id() % 12) * 0.016
	# Jesse 2026-10-11: register with the MultiMesh renderer.
	var renderer := get_tree().get_first_node_in_group("rts_unit_renderer")
	if renderer != null and renderer.has_method("register_unit"):
		renderer.call("register_unit", self)


func setup(p_faction: int, p_type: String, p_civ: CivData) -> void:
	faction = p_faction
	unit_type = p_type
	civ = p_civ
	var stats: Dictionary = RTSTuning.get_dict(
		"unit_stats", p_type, BASE_STATS.get(p_type, BASE_STATS["villager"]))
	max_hp = float(stats["hp"])
	damage = float(stats["dmg"])
	attack_range = float(stats["range"])
	move_speed = float(stats["speed"])
	# Apply civ bonuses. Issue #297: uniques inherit their base
	# slot's civ multipliers (Legionary=spearman slot, etc.).
	if civ:
		if p_type in ["spearman", "legionary"]:
			max_hp *= civ.spearman_hp_mult
			damage *= civ.spearman_dmg_mult
		elif p_type in ["archer", "ranger"]:
			damage *= civ.archer_dmg_mult
			attack_range *= civ.archer_range_mult
		elif p_type in ["knight", "spellblade"]:
			damage *= civ.knight_dmg_mult
			max_hp *= civ.knight_hp_mult
		move_speed *= civ.move_speed_mult
	hp = max_hp
	# Rebuild visual now that we know the type and civ.
	_build_visual()


func _build_visual() -> void:
	# Remove old visual if rebuilding.
	if _sprite and is_instance_valid(_sprite):
		_sprite.get_parent().remove_child(_sprite)
		_sprite.queue_free()
		_sprite = null
	# Free the old HP bar too (convert_to rebuilds the visual).
	if _hb_bar and is_instance_valid(_hb_bar):
		_hb_bar.get_parent().remove_child(_hb_bar)
		_hb_bar.queue_free()
	_hb_bar = null
	_hb_fill = null
	_hb_image = null
	_hb_tex = null
	_hb_last_fill_w = -1
	# Billboard 3D sprite (~0.9m tall). Civ-specific: iron_vanguard_spearman.png etc.
	var sprite := Sprite3D.new()
	sprite.name = "UnitSprite"
	var tex_path := ""
	if civ:
		tex_path = "res://assets/sprites/rts/%s_%s.png" % [civ.civ_id, unit_type]
	# Fallback to generic sprite. Issue #297: unique units fall
	# back to their base slot's sprite until Art ships uniques
	# (Art Director's lane — generic fallback, spec §5).
	if tex_path == "" or not ResourceLoader.exists(tex_path):
		tex_path = "res://assets/sprites/rts/%s.png" % unit_type
	if not ResourceLoader.exists(tex_path):
		var base_type: String = {
			"legionary": "spearman", "ranger": "archer",
			"spellblade": "knight", "golem_engineer": "spearman",
			# Issue #298 (F6): fallback sprites until Art ships
			# the new types (Art Director's lane).
			"swordsman": "spearman", "pikeman": "spearman",
			"berserker": "spearman", "crossbowman": "archer",
			"javelin_thrower": "archer", "ballista": "catapult",
			"scout_cavalry": "knight", "lancer": "knight",
			"medic": "monk", "standard_bearer": "spearman",
			"engineer": "villager", "trebuchet": "catapult",
			"siege_tower": "ram", "transport_ship": "fishing_ship",
			"fire_ship": "war_galley", "war_hound": "villager",
			"battle_mage": "monk",
		}.get(unit_type, unit_type)
		if civ:
			tex_path = "res://assets/sprites/rts/%s_%s.png" % [civ.civ_id, base_type]
		if not ResourceLoader.exists(tex_path):
			tex_path = "res://assets/sprites/rts/%s.png" % base_type
	if ResourceLoader.exists(tex_path):
		sprite.texture = load(tex_path) as Texture2D
	# Normalize by texture height (~0.9 m tall; Issue #297 uniques
	# read bigger: Legionary 1.1x, Golem-Engineer 1.7x).
	var type_scale: float = {"legionary": 1.1, "golem_engineer": 1.7,
		"spellblade": 1.15, "siege_tower": 2.2, "trebuchet": 1.6,
		"ballista": 1.4, "transport_ship": 1.8, "fire_ship": 1.5,
		"war_hound": 0.8, "standard_bearer": 1.2}.get(unit_type, 1.0)
	if sprite.texture != null and sprite.texture.get_height() > 0:
		sprite.pixel_size = 0.9 * type_scale / sprite.texture.get_height()
	else:
		sprite.pixel_size = 0.0035 * type_scale
	_update_sprite_orientation()
	sprite.position.y = 0.45
	add_child(sprite)
	_sprite = sprite

	# Faction ring: slight visual cue (Jesse 2026-10-10) — unique color per
	# faction, code-generated (no art assets). Sits below the selection ring.
	var fring := MeshInstance3D.new()
	fring.name = "FactionRing"
	fring.mesh = _faction_mesh()
	fring.material_override = _faction_mat(faction)
	fring.rotation = Vector3.ZERO
	fring.position = Vector3(0, 0.05, 0)
	add_child(fring)

	# Collision (small capsule) — only create once.
	if get_node_or_null("UnitCollision") == null:
		var col := CollisionShape3D.new()
		col.name = "UnitCollision"
		var shape := CapsuleShape3D.new()
		shape.radius = 0.15
		shape.height = 0.5
		col.shape = shape
		col.position.y = 0.25
		add_child(col)

	# Issue #165 (F2): the pick proxy. A unit is a plain Node3D —
	# it has no physics body a ray can hit (why FPS click-select
	# could never work). Every peer's replica builds this Area3D
	# in construction, on the dedicated pick layer nothing else
	# sets or scans, so aim/from-above queries find the unit.
	if get_node_or_null("PickArea") == null:
		var area := Area3D.new()
		area.name = "PickArea"
		area.collision_layer = PICK_LAYER
		area.collision_mask = 0
		area.monitoring = false
		var pcol := CollisionShape3D.new()
		var pcyl := CylinderShape3D.new()
		pcyl.radius = 0.45
		pcyl.height = 1.0
		pcol.shape = pcyl
		pcol.position.y = 0.5
		area.add_child(pcol)
		add_child(area)

	# Floating HP bar (shared form, hidden at full HP).
	_build_hp_bar()


## Jesse 2026-10-11: sprite faces the active camera. Command (top-down)
## view lays it flat with feet toward the screen bottom; FPS view stands
## it upright with Y-fixed billboard (matches dungeon mobs).
func _update_sprite_orientation() -> void:
	if _sprite == null or not is_instance_valid(_sprite):
		return
	var command_view := false
	var cam := get_tree().get_first_node_in_group("rts_camera")
	if cam != null and bool(cam.get("active")):
		command_view = true
	if command_view:
		_sprite.billboard = BaseMaterial3D.BILLBOARD_DISABLED
		_sprite.rotation = Vector3(PI / 2, 0, PI)
	else:
		_sprite.billboard = BaseMaterial3D.BILLBOARD_FIXED_Y
		_sprite.rotation = Vector3.ZERO


## Called by the RTS camera when TAB toggles command view.
func _on_command_view_toggled(_active: bool) -> void:
	_update_sprite_orientation()


## Issue #179: the shared health-bar form (mob.gd/player.gd carry
## the same design): a "HealthBar" Node3D above the unit holding
## ONE billboarded, no-depth-test Sprite3D whose 200x22 texture is
## drawn in code — dark border + red gradient fill. Replaces the
## flat quad pair (scale-faked fill, fraction-banded colors).
func _build_hp_bar() -> void:
	var bar := Node3D.new()
	bar.name = "HealthBar"
	bar.position = Vector3(0, 1.15, 0)
	add_child(bar)
	_hb_bar = bar
	_hb_image = Image.create(200, 22, false, Image.FORMAT_RGBA8)
	_hb_tex = ImageTexture.create_from_image(_hb_image)
	var spr := Sprite3D.new()
	spr.texture = _hb_tex
	spr.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	spr.no_depth_test = true
	# Sprite3D pixel_size = 0.01: world size = px * 0.01 * scale.
	# Bar width 1.2 m, height 0.22 m (placeholder, Jesse/Art).
	spr.scale = Vector3(1.2 / (200 * 0.01), 0.22 / (22 * 0.01), 1)
	bar.add_child(spr)
	_hb_fill = spr
	_hb_last_fill_w = -1
	_update_hp_bar()


## Refresh the unit HP bar; hidden at full HP (the RTS rule —
## mobs/players show theirs always). The redraw is guarded
## (#179): client_sync_army calls this at 8 Hz for every unit,
## so the set_pixel pass only runs when the integer fill width
## actually changes; the visibility write stays per-call.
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
	_hb_bar.visible = frac < 1.0 and alive


func order_move(pos: Vector3) -> void:
	_break_auto_gather()
	if _carried:
		return  # Issue #298: cargo unloads via the carrier.
	_replace_queue()
	_wake()
	_move_target = pos
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_build_target = null
	_repair_target = null
	_clear_trade()
	_cancel_convert()


## Verify the RPC sender owns this unit's faction. AI (peer -1) always passes.
func _owns_me() -> bool:
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:  # local call
		return true
	var mgr := get_tree().get_first_node_in_group("rts_manager") as RTSManager
	if mgr == null:
		return false
	var owner := int(mgr.faction_peers.get(faction, -2))
	return owner == sender or owner == -1


## RPC version for the RTS camera (clients can't pass nodes over the network).
@rpc("any_peer", "call_local")
func rpc_order_move(pos: Vector3) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	order_move(pos)


## Issue #295 (spec §2.2): attack-move — move, engage what
## auto-acquire finds en route, resume to the destination
## when the fight ends. Combat types only.
func order_attack_move(pos: Vector3) -> void:
	_break_auto_gather()
	if unit_type in NO_AUTO_ATTACK:
		order_move(pos)
		return
	_replace_queue()
	_wake()
	_held = false
	_attack_move_dest = pos
	_move_target = pos
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_build_target = null
	_repair_target = null
	_clear_trade()
	_cancel_convert()


@rpc("any_peer", "call_local")
func rpc_order_attack_move(pos: Vector3) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	order_attack_move(pos)


## Issue #295 (spec §2.2): hold position — stop, clear the
## queue, return-fire only (the F1 _held state, ordered).
func order_hold() -> void:
	_break_auto_gather()
	_order_queue.clear()
	_refresh_queue_markers()
	_wake()
	_move_target = Vector3.INF
	_attack_move_dest = Vector3.INF
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_build_target = null
	_repair_target = null
	_clear_trade()
	_cancel_convert()
	_target_ordered = false
	_held = true


@rpc("any_peer", "call_local")
func rpc_order_hold() -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	order_hold()


## Issue #295 (spec §2.2): villager repair — channel
## building.repair until full hp (queue completion).
const REPAIR_RATE := 25.0  # hp/sec, placeholder tuning


func order_repair(target: Node3D) -> void:
	_break_auto_gather()
	# Issue #298 (F6): Engineer fast repair, villager-style order.
	if not unit_type in ["villager", "engineer"] or target == null:
		return
	_replace_queue()
	_wake()
	_repair_target = target
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_build_target = null
	_move_target = Vector3.INF
	_attack_move_dest = Vector3.INF
	_clear_trade()
	_cancel_convert()


@rpc("any_peer", "call_local")
func rpc_order_repair(target_path: NodePath) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	var target := get_node_or_null(target_path) as Node3D
	if target != null and target.is_in_group("rts_buildings") \
			and int(target.get("faction")) == faction:
		order_repair(target)


## Issue #299: gather start stamp (allocation ordering only).
var _gather_since := 0.0

## Issue #304: auto-stay resource — the resource type the
## villager was assigned to. While set, depletion retargets
## to the nearest node of the same type; any manual order
## clears it (Ruling 2) so the villager idles instead.
var _auto_gather_resource := ""


## Issue #304: nearest available node of the same resource
## type, or null. Server-side only (clients must not diverge).
func _retarget_auto_gather() -> bool:
	if _auto_gather_resource == "" or not multiplayer.is_server():
		_gather_node = null
		_auto_gather_resource = ""
		return false
	var best: RTSResourceNode = null
	var best_d := INF
	for n in get_tree().get_nodes_in_group("rts_resources"):
		if n == _gather_node:
			continue
		if not is_instance_valid(n):
			continue
		if str(n.get("resource_type")) != _auto_gather_resource:
			continue
		if int(n.get("amount")) <= 0:
			continue
		var d := global_position.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	if best == null:
		_gather_node = null
		_auto_gather_resource = ""
		return false
	_gather_node = best
	_gather_since = Time.get_ticks_msec() / 1000.0
	return true


## Issue #305 F2: farm posting — the building the villager
## is posted to. Holds a NON-IDLE order slot (see
## _slots_idle): neither the AI's _assign_gatherers nor the
## F4 idle-first sweep pulls a posted villager off.
## _farm_since stamps the posting for the newest-first
## pull-back (panel/popup delta < 0).
var _farm_target: Node3D = null
var _farm_since := 0.0
## Plot offsets (F3 assigns them on posting; F2 spreads
## walkers deterministically by unit_id so three workers
## don't stack on one spot).
const FARM_PLOT_OFFSETS := [Vector3(1.5, 0, 1.0),
	Vector3(-1.5, 0, 1.0), Vector3(0, 0, -1.8)]
## Issue #305 F2: villagers per farm.
const FARM_CAP := 3


## Issue #304: a manual order breaks the auto-stay loop.
func _break_auto_gather() -> void:
	_auto_gather_resource = ""


func order_gather(node: RTSResourceNode) -> void:
	if unit_type != "villager":
		return
	_replace_queue()
	_wake()
	_gather_node = node
	_farm_target = null
	_auto_gather_resource = str(node.resource_type)
	_gather_since = Time.get_ticks_msec() / 1000.0
	_attack_target = null
	_build_target = null
	_repair_target = null
	_move_target = Vector3.INF
	_clear_trade()
	_cancel_convert()


## RPC version for the RTS camera.
@rpc("any_peer", "call_local")
func rpc_order_gather(target_path: NodePath) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	var node := get_node_or_null(target_path) as RTSResourceNode
	if node != null:
		order_gather(node)


## Issue #305 F2: post a villager to a farm. The posting
## holds a non-idle slot (spec §1.5 hard requirement) so
## neither the AI's _assign_gatherers nor the F4 idle-first
## sweep pulls the villager off. Returns false on refusal
## (not a villager, not a farm, wrong faction, under
## construction / destroyed, or the 3-cap reached) — the
## issuing UI toasts the cap refusal; the server-side
## refusal stays silent (a forged/racing order is not a
## user-facing event).
func order_farm(building: Node3D) -> bool:
	if unit_type != "villager" or building == null:
		return false
	if not CivData.is_farm_type(str(building.get("building_type"))):
		return false
	if int(building.get("faction")) != faction:
		return false
	if bool(building.get("under_construction")) \
			or bool(building.get("destroyed")):
		return false
	var posted := 0
	for u in get_tree().get_nodes_in_group("rts_units"):
		if str(u.get("unit_type")) != "villager":
			continue
		var ft = u.get("_farm_target")
		if ft == building and is_instance_valid(ft):
			posted += 1
	if posted >= FARM_CAP:
		return false
	_break_auto_gather()
	_replace_queue()
	_wake()
	_farm_target = building
	_farm_since = Time.get_ticks_msec() / 1000.0
	_gather_node = null
	_auto_gather_resource = ""
	_attack_target = null
	_build_target = null
	_repair_target = null
	_move_target = Vector3.INF
	_attack_move_dest = Vector3.INF
	_clear_trade()
	_cancel_convert()
	return true


## RPC version for the RTS camera / HUD allocation paths.
@rpc("any_peer", "call_local")
func rpc_order_farm(target_path: NodePath) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	var target := get_node_or_null(target_path) as Node3D
	if target != null and target.is_in_group("rts_buildings"):
		order_farm(target)


func order_attack(target: Node3D) -> void:
	_break_auto_gather()
	_replace_queue()
	_wake()
	_attack_target = target
	_move_target = Vector3.INF
	_gather_node = null
	_farm_target = null
	_build_target = null
	_repair_target = null
	_clear_trade()
	_cancel_convert()


## RPC version for the RTS camera.
@rpc("any_peer", "call_local")
func rpc_order_attack(target_path: NodePath) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	var target := get_node_or_null(target_path) as Node3D
	if target == null:
		return
	# Issue #181: orders never target the orderer's own faction —
	# (a) a player character whose rts_faction is this unit's
	# faction, or (b) a same-faction unit/building. order_convert's
	# refusal below is the precedent; the camera's pick filters
	# these too, but the handler is the enforcement layer — a
	# forged or stale order must not land either. Enemy players
	# stay targetable (designed PvP); _attack_tick's players
	# branch is how that damage lands and is untouched.
	# Issue #315 P3: the refusal is team-aware — a teammate's
	# units/buildings (and a teammate player character) are not
	# valid attack targets either.
	if target.is_in_group("players"):
		if not _is_enemy(int(target.get("rts_faction"))):
			return
	elif target.is_in_group("rts_units") or target.is_in_group("rts_buildings"):
		if not _is_enemy(int(target.get("faction"))):
			return
	order_attack(target)
	# Issue #294: the player arrival path marks the target
	# ordered — its kill goes idle instead of chaining.
	_target_ordered = true


## Monk conversion: channel on an enemy unit for CONVERT_TIME seconds.
## Monks cannot convert buildings, other monks, or trade carts.
@rpc("any_peer", "call_local")
func order_convert(target_path: NodePath) -> void:
	_break_auto_gather()
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	if unit_type != "monk" or not alive:
		return
	_replace_queue()
	_wake()
	var target := get_node_or_null(target_path) as Node3D
	if target == null or not is_instance_valid(target):
		return
	if not target.is_in_group("rts_units"):
		return
	# Issue #315 P3: team-aware — a teammate is never a
	# conversion target (pre-P3: own faction only).
	if not _is_enemy(int(target.get("faction"))):
		return
	if not bool(target.get("alive")):
		return
	var ttype := str(target.get("unit_type"))
	if ttype == "monk" or ttype == "trade_cart":
		return
	_cancel_convert()
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_move_target = Vector3.INF
	_clear_trade()
	_convert_target = target
	_convert_timer = 0.0
	target.rpc("set_convert_highlight", true)


## Issue #298 (F6): Medic heal channel (convert shape) —
## walk into range, channel hp back. Friendly units only.
const HEAL_RATE := 10.0  # hp/sec — the shipped medic heal rate (findings #11: it was
# mislabeled "placeholder"; this value is what live medics heal at)
const HEAL_RANGE := 4.5


func order_heal(target: Node3D) -> void:
	_break_auto_gather()
	if unit_type != "medic" or target == null or _carried:
		return
	if int(target.get("faction")) != faction:
		return
	_replace_queue()
	_wake()
	_heal_target = target
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_build_target = null
	_move_target = Vector3.INF
	_attack_move_dest = Vector3.INF
	_clear_trade()
	_cancel_convert()


@rpc("any_peer", "call_local")
func rpc_order_heal(target_path: NodePath) -> void:
	if not multiplayer.is_server() or not _owns_me():
		return
	var target := get_node_or_null(target_path) as Node3D
	if target != null and target.is_in_group("rts_units"):
		order_heal(target)


## Server-side heal application (Medic channel + tests).
func heal(amount: float) -> void:
	if not alive or amount <= 0.0:
		return
	hp = minf(max_hp, hp + amount)
	_update_hp_bar()
	rpc("sync_unit_hp", hp)


## Issue #298 (F6): transport — infantry boards a carrier
## (siege tower / transport ship, one system). Cargo rides
## hidden + untargetable; the carrier unloads around itself.
func is_carrier() -> bool:
	return CARGO_CAP.has(unit_type)


func order_board(carrier: Node3D) -> void:
	_break_auto_gather()
	if _carried or carrier == null or carrier == self:
		return
	if unit_class(unit_type) != "infantry":
		return
	if not carrier.has_method("is_carrier") \
			or not bool(carrier.call("is_carrier")):
		return
	if int(carrier.get("faction")) != faction:
		return
	_replace_queue()
	_wake()
	_board_target = carrier
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_build_target = null
	_move_target = Vector3.INF
	_attack_move_dest = Vector3.INF
	_clear_trade()
	_cancel_convert()


@rpc("any_peer", "call_local")
func rpc_order_board(target_path: NodePath) -> void:
	if not multiplayer.is_server() or not _owns_me():
		return
	var target := get_node_or_null(target_path) as Node3D
	if target != null and target.is_in_group("rts_units"):
		order_board(target)


func _embark(carrier: Node3D) -> bool:
	var cargo: Array = carrier.get("_cargo")
	if cargo.size() >= int(CARGO_CAP.get(
			str(carrier.get("unit_type")), 0)):
		return false
	cargo.append(self)
	_carried = true
	_carrier = carrier
	_board_target = null
	_attack_target = null
	_move_target = Vector3.INF
	velocity = Vector3.ZERO
	visible = false
	global_position = carrier.global_position
	rpc("client_set_carried", true)
	return true


func order_unload() -> void:
	if not is_carrier() or _cargo.is_empty():
		return
	_wake()
	var i := 0
	for passenger in _cargo.duplicate():
		if passenger == null or not is_instance_valid(passenger):
			continue
		var ang := TAU * float(i) / float(maxi(_cargo.size(), 1))
		var spot := global_position + Vector3(cos(ang), 0, sin(ang)) * 2.5
		passenger.set("_carried", false)
		passenger.set("_carrier", null)
		passenger.global_position = spot
		passenger.visible = true
		passenger.rpc("client_set_carried", false)
		passenger.call("_wake")
		i += 1
	_cargo.clear()


@rpc("any_peer", "call_local")
func rpc_order_unload() -> void:
	if not multiplayer.is_server() or not _owns_me():
		return
	order_unload()


## Client replica of carried state (hidden while aboard).
@rpc("any_peer", "call_local")
func client_set_carried(on: bool) -> void:
	if multiplayer.is_server():
		return
	_carried = on
	visible = not on


## Called on the conversion target: show/hide the golden channel ring.
@rpc("any_peer", "call_local")
func set_convert_highlight(on: bool) -> void:
	if on:
		if _convert_ring == null or not is_instance_valid(_convert_ring):
			_convert_ring = MeshInstance3D.new()
			_convert_ring.mesh = _convert_mesh()
			_convert_ring.material_override = _convert_mat()
			_convert_ring.position = Vector3(0, 0.15, 0)
			add_child(_convert_ring)
		_convert_ring.visible = true
	elif _convert_ring != null and is_instance_valid(_convert_ring):
		_convert_ring.visible = false


func _cancel_convert() -> void:
	if _convert_target != null and is_instance_valid(_convert_target):
		_convert_target.rpc("set_convert_highlight", false)
	_convert_target = null
	_convert_timer = 0.0


## Switch this unit to a new faction (monk conversion). Server-side.
func convert_to(new_faction: int, new_civ: CivData) -> void:
	if not multiplayer.is_server():
		return
	_apply_convert(new_faction, new_civ.civ_id)
	rpc("client_convert", new_faction, new_civ.civ_id)


@rpc("any_peer", "call_local")
func client_convert(new_faction: int, new_civ_id: String) -> void:
	if multiplayer.is_server():
		return
	_apply_convert(new_faction, new_civ_id)


func _apply_convert(new_faction: int, new_civ_id: String) -> void:
	_cancel_convert()
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_move_target = Vector3.INF
	_clear_trade()
	faction = new_faction
	civ = CivData.for_civ_id(new_civ_id)
	_build_visual()


@rpc("any_peer", "call_local")
func convert_fx() -> void:
	Effects.burst(get_parent(), global_position + Vector3(0, 0.6, 0), Color(1.0, 0.85, 0.3), 24, 5.0)
	var audio := _audio_manager()
	if audio != null:
		audio.call("sfx", "revive", global_position)


## Trade cart: shuttle between home market and target market, generating gold.
func order_trade(target_market: Node3D) -> void:
	_break_auto_gather()
	if unit_type != "trade_cart":
		return
	if target_market == null or not is_instance_valid(target_market):
		return
	# No self-trading: routing a cart to your own market would be a
	# zero-distance loop printing min_payout gold every trip (infinite gold).
	if int(target_market.get("faction")) == faction:
		return
	_replace_queue()
	_wake()
	# Home market = nearest friendly market to current position.
	_home_market = _find_nearest_market(faction)
	_trade_target = target_market
	_trade_heading_out = true
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_build_target = null
	_repair_target = null
	_move_target = Vector3.INF


## RPC version for the RTS camera.
@rpc("any_peer", "call_local")
func rpc_order_trade(target_path: NodePath) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	var market := get_node_or_null(target_path) as Node3D
	if market != null:
		order_trade(market)


## Villager: walk to a building under construction and build it.
func order_build(building: Node3D) -> void:
	_break_auto_gather()
	if not unit_type in ["villager", "engineer"]:
		return
	_replace_queue()
	_wake()
	_build_target = building
	_attack_target = null
	_gather_node = null
	_farm_target = null
	_move_target = Vector3.INF
	_repair_target = null
	_clear_trade()
	_cancel_convert()


## RPC version for construction orders.
@rpc("any_peer", "call_local")
func rpc_order_build(target_path: NodePath) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	var building := get_node_or_null(target_path) as Node3D
	if building != null:
		order_build(building)


## Issue #294 (spec §2.3): a plain order replaces the queue
## and clears the held/ordered state. Queue execution sets
## _from_queue so executing an entry does not clear the rest.
func _replace_queue() -> void:
	if _from_queue:
		return
	_order_queue.clear()
	_held = false
	_target_ordered = false
	# Issue #295: a plain order also ends any attack-move
	# resume and repair channel (order_attack_move /
	# order_repair set theirs after this call).
	_attack_move_dest = Vector3.INF
	_repair_target = null
	_heal_target = null
	_board_target = null
	_refresh_queue_markers()


## Append an order to the queue (server-side core). Returns
## false at the cap. Kinds: move/attack/gather/build/convert
## (trade is a loop that never completes — not queueable).
func queue_order(entry: Dictionary) -> bool:
	if _order_queue.size() >= ORDER_QUEUE_CAP:
		return false
	_order_queue.append(entry)
	_wake()
	_refresh_queue_markers()
	return true


## Queued-order arrival (shift-click): validated like single
## orders — ownership here, #181 target refusal per order.
@rpc("any_peer", "call_local")
func rpc_queue_order(kind: String, pos: Vector3,
		target_path: NodePath) -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	var target: Node3D = null
	if target_path != NodePath(""):
		target = get_node_or_null(target_path) as Node3D
		if target == null:
			return
	if kind == "attack" and target != null:
		if target.is_in_group("players"):
			if not _is_enemy(int(target.get("rts_faction"))):
				return
		elif target.is_in_group("rts_units") \
				or target.is_in_group("rts_buildings"):
			if not _is_enemy(int(target.get("faction"))):
				return
	queue_order({"kind": kind, "pos": pos, "target": target,
		"ordered": kind == "attack"})


## Queue editing v1 (ruled §9.3): clear-all + remove-last.
@rpc("any_peer", "call_local")
func rpc_clear_queue() -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	_order_queue.clear()
	_refresh_queue_markers()


@rpc("any_peer", "call_local")
func rpc_remove_last_queued() -> void:
	if not multiplayer.is_server():
		return
	if not _owns_me():
		return
	if not _order_queue.is_empty():
		_order_queue.pop_back()
		_refresh_queue_markers()


## All order slots empty (the queue-advance precondition;
## _is_idle additionally requires an empty queue).
func _slots_idle() -> bool:
	return _move_target == Vector3.INF and _attack_target == null \
		and _gather_node == null and _build_target == null \
		and _trade_target == null and _convert_target == null \
		and _repair_target == null and _heal_target == null \
		and _board_target == null and not _carried \
		and _attack_move_dest == Vector3.INF \
		and _farm_target == null


## True while the queue head is a squad move still waiting
## for its members (suppresses proactive acquisition).
func _waiting_squad() -> bool:
	return not _order_queue.is_empty() \
		and str((_order_queue[0] as Dictionary).get("kind", "")) \
			== "squad_move"


## Advance the queue: pop entries until one validates and
## executes. An order invalid by execution time (dead
## target, depleted node, finished building) is skipped to
## the next — never an error state (spec §2.3).
func _advance_queue() -> void:
	while not _order_queue.is_empty():
		var entry: Dictionary = _order_queue[0]
		var kind := str(entry.get("kind", ""))
		if kind == "squad_move":
			var mgr := _manager()
			if mgr == null or not mgr.has_method("squad_move_ready"):
				_order_queue.pop_front()
				continue
			var ready := int(mgr.call("squad_move_ready",
				int(entry.get("token", -1)), self))
			if ready == 0:
				return  # still waiting for members
			if ready < 0:
				_order_queue.pop_front()
			# ready == 1: the manager discharged the entry.
			_refresh_queue_markers()
			return
		_order_queue.pop_front()
		if _execute_queued(entry):
			_refresh_queue_markers()
			return
	_refresh_queue_markers()


func _execute_queued(entry: Dictionary) -> bool:
	var kind := str(entry.get("kind", ""))
	var target = entry.get("target")
	_from_queue = true
	var ok := false
	match kind:
		"move":
			order_move(entry.get("pos", Vector3.ZERO))
			ok = true
		"attack_move":
			order_attack_move(entry.get("pos", Vector3.ZERO))
			ok = true
		"hold":
			# Queued hold: hold state without clearing the
			# rest of the queue behind it.
			_move_target = Vector3.INF
			_attack_move_dest = Vector3.INF
			_attack_target = null
			_gather_node = null
			_farm_target = null
			_build_target = null
			_repair_target = null
			_held = true
			ok = true
		"repair":
			if unit_type in ["villager", "engineer"] \
					and target != null \
					and is_instance_valid(target) \
					and target.is_in_group("rts_buildings") \
					and int(target.get("faction")) == faction \
					and float(target.get("hp")) \
						< float(target.get("max_hp")):
				order_repair(target)
				ok = true
		"attack":
			if target != null and is_instance_valid(target) \
					and target.get("alive") != false \
					and not _own_faction_target(target):
				order_attack(target)
				_target_ordered = bool(entry.get("ordered", true))
				ok = true
		"gather":
			if unit_type == "villager" and target != null \
					and is_instance_valid(target) \
					and int(target.get("amount")) > 0:
				order_gather(target)
				ok = true
		"build":
			if unit_type in ["villager", "engineer"] \
					and target != null \
					and is_instance_valid(target) \
					and bool(target.get("under_construction")):
				order_build(target)
				ok = true
		"heal":
			if unit_type == "medic" and target != null \
					and is_instance_valid(target) \
					and target.is_in_group("rts_units") \
					and int(target.get("faction")) == faction \
					and bool(target.get("alive")):
				order_heal(target)
				ok = true
		"board":
			if target != null and is_instance_valid(target) \
					and target.is_in_group("rts_units") \
					and int(target.get("faction")) == faction:
				order_board(target)
				ok = true
		"convert":
			if unit_type == "monk" and target != null \
					and is_instance_valid(target) \
					and target.is_in_group("rts_units") \
					and _is_enemy(int(target.get("faction"))) \
					and bool(target.get("alive")) \
					and str(target.get("unit_type")) != "monk" \
					and str(target.get("unit_type")) != "trade_cart":
				_cancel_convert()
				_attack_target = null
				_gather_node = null
				_farm_target = null
				_move_target = Vector3.INF
				_clear_trade()
				_convert_target = target
				_convert_timer = 0.0
				target.rpc("set_convert_highlight", true)
				ok = true
	_from_queue = false
	if ok:
		_held = false
		_wake()
	return ok


## Issue #181's refusal, shared by queued execution.
## Issue #315 P3: "own" reads team-aware — an allied (same-team)
## target is refused exactly like an own-faction one.
func _own_faction_target(target: Node3D) -> bool:
	if target.is_in_group("players"):
		return not _is_enemy(int(target.get("rts_faction")))
	if target.is_in_group("rts_units") \
			or target.is_in_group("rts_buildings"):
		return not _is_enemy(int(target.get("faction")))
	return false


## Waypoint markers (spec §2.3): flag pips at each queued
## order's position, visible while selected, derived from
## queue state. Children of the unit, positioned in world
## space via top_level.
static var _shared_marker_mesh: SphereMesh = null
static var _shared_marker_mats: Dictionary = {}


func _refresh_queue_markers() -> void:
	for m in _queue_markers:
		if is_instance_valid(m):
			(m as Node).queue_free()
	_queue_markers.clear()
	if not _is_selected or _order_queue.is_empty():
		return
	if _shared_marker_mesh == null:
		_shared_marker_mesh = SphereMesh.new()
		_shared_marker_mesh.radius = 0.18
		_shared_marker_mesh.height = 0.36
	for entry in _order_queue:
		var kind := str((entry as Dictionary).get("kind", ""))
		if not _shared_marker_mats.has(kind):
			var mat := StandardMaterial3D.new()
			mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
			mat.albedo_color = {
				"move": Color(0.3, 1.0, 0.4),
				"attack": Color(1.0, 0.3, 0.25),
				"gather": Color(1.0, 0.85, 0.3),
				"build": Color(0.35, 0.6, 1.0),
				"repair": Color(0.55, 0.95, 0.6),
				"convert": Color(0.85, 0.5, 1.0),
				"squad_move": Color(0.3, 1.0, 0.4),
			}.get(kind, Color.WHITE)
			_shared_marker_mats[kind] = mat
		var marker := MeshInstance3D.new()
		marker.mesh = _shared_marker_mesh
		marker.material_override = _shared_marker_mats[kind]
		marker.top_level = true
		add_child(marker)
		_queue_markers.append(marker)
	_update_queue_marker_positions()


func _update_queue_marker_positions() -> void:
	for i in mini(_queue_markers.size(), _order_queue.size()):
		var entry: Dictionary = _order_queue[i]
		var pos: Vector3 = entry.get("pos", Vector3.ZERO)
		var target = entry.get("target")
		if target != null and is_instance_valid(target):
			pos = (target as Node3D).global_position
		(_queue_markers[i] as Node3D).global_position = \
			pos + Vector3(0, 0.9, 0)


func _clear_trade() -> void:
	_home_market = null
	_trade_target = null
	_trade_heading_out = true


func _find_nearest_market(p_faction: int) -> Node3D:
	var best: Node3D = null
	var best_d := 999999.0
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if int(b.get("faction")) != p_faction:
			continue
		if str(b.get("building_type")) != "market":
			continue
		var d := global_position.distance_to(b.global_position)
		if d < best_d:
			best_d = d
			best = b
	return best


func take_damage(amount: float, attacker: Node3D = null) -> void:
	if not multiplayer.is_server():
		# Client: route to server. (Runtime NetworkManager lookup — #117;
		# falls back to peer 1, the server's id by project convention, if
		# the autoload is somehow unreachable, where the bare-identifier
		# version could not run at all.)
		var nm := _network_manager()
		var server_peer := int(nm.get("server_peer_id")) if nm != null else 1
		rpc_id(server_peer, "rpc_take_damage", amount,
			attacker.get_multiplayer_authority() if attacker != null else 0)
		return
	# Issue #266: kill attribution — the attacker node is available on
	# the server path (RTS-unit attacks call this directly).
	_note_attacker(attacker)
	_apply_damage(amount, attacker)
	_return_fire(attacker)


## Issue #294 (spec §2.1): a held unit defends itself — it
## attacks only a unit that attacks it, within aggro range;
## it never proactively acquires. The return-fire target is
## auto-acquired but _held persists, so its death re-holds
## instead of chaining.
func _return_fire(attacker: Node3D) -> void:
	if not alive or attacker == null \
			or not is_instance_valid(attacker):
		return
	if not _held and not _waiting_squad():
		return
	if _attack_target != null or unit_type in NO_AUTO_ATTACK:
		return
	if _own_faction_target(attacker):
		return
	if global_position.distance_to(attacker.global_position) > 8.0:
		return
	_attack_target = attacker
	_target_ordered = false
	_wake()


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
	# Issue #294: return-fire against the attacking player.
	for p in get_tree().get_nodes_in_group("players"):
		if (p as Node).get_multiplayer_authority() == sender:
			_return_fire(p as Node3D)
			break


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
## Identical shape on RTSBuilding.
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
	if sp.global_position.distance_to(global_position) > attack_range + HIT_RANGE_SLACK:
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
		push_warning("[D7] clamped damage %.1f -> %.1f on unit %s from peer %d" % [amount, cap, name, sender])
		applied = cap
	_hit_last_by[sender] = now
	return applied


## Issue #297 (F5): Legionary shield-wall (frontal reduction) and
## Bastion garrison (friendly units near a Bastion take less).
func _damage_reduction_mult(attacker: Node3D) -> float:
	var mult := 1.0
	# Issue #298 (F6): Crossbowman armor-piercing — ignores
	# half of any damage reduction (computed at the end).
	if unit_type == "legionary" and attacker != null \
			and is_instance_valid(attacker):
		var to_atk := attacker.global_position - global_position
		to_atk.y = 0.0
		if to_atk.length() > 0.01:
			var forward := -global_transform.basis.z
			forward.y = 0.0
			if forward.normalized().dot(to_atk.normalized()) > 0.5:
				mult *= 0.6
	if is_inside_tree():
		for b in get_tree().get_nodes_in_group("rts_buildings"):
			if int(b.get("faction")) == faction \
					and str(b.get("building_type")) == "bastion" \
					and not bool(b.get("destroyed")) \
					and not bool(b.get("under_construction")) \
					and global_position.distance_to(b.global_position) <= 6.0:
				mult *= 0.7
				break
	if attacker != null and is_instance_valid(attacker) \
			and str(attacker.get("unit_type")) == "crossbowman":
		mult = 1.0 - (1.0 - mult) * 0.5
	return mult


func _apply_damage(amount: float, attacker: Node3D = null) -> void:
	if not alive:
		return
	_wake()
	var applied := amount * _damage_reduction_mult(attacker)
	hp -= applied
	if hp <= 0.0:
		hp = 0.0
		alive = false
		_die()
		return
	_update_hp_bar()
	rpc("sync_unit_hp", hp)
	# Issue #307 P1 (§2.1): hit FX fires only for a real attacker
	# node. Plague ticks (take_damage with no attacker) and poison /
	# burn DoT ticks (direct _apply_damage, no attacker) show nothing.
	if attacker != null and is_instance_valid(attacker):
		rpc("hit_fx", applied, _hit_fx_kind(attacker),
			_hit_fx_attacker_faction(attacker))


@rpc("any_peer", "call_local")
func sync_unit_hp(new_hp: float) -> void:
	# Issue #165 Part B (M1): HP syncs are server-originated.
	# The write applies only when the sender is the local path
	# (0) or the server peer; anything else is a forged write —
	# refuse and log.
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var nm := _network_manager()
		var server_peer := int(nm.get("server_peer_id")) if nm != null else 1
		if sender != server_peer:
			push_warning("[D7] refused forged hp sync on unit %s from peer %d" % [name, sender])
			return
	hp = new_hp
	_update_hp_bar()


## Issue #307 P1 (§2.2): per-attack-type hit-effect vocabulary,
## classified on the victim from the attacker node.
func _hit_fx_kind(attacker: Node3D) -> String:
	if attacker.is_in_group("rts_buildings"):
		return "tower"
	var atype := str(attacker.get("unit_type"))
	if atype in ["catapult", "trebuchet", "ballista", "ram"]:
		return "siege"
	if atype in ["spellblade", "battle_mage"]:
		return "spell"
	var ar = attacker.get("attack_range")
	if ar != null and float(ar) > 2.0:
		return "ranged"
	return "melee"


## Attacker faction for the ranged tint (mirrors _note_attacker:
## "faction" first, then "rts_faction", else -1).
func _hit_fx_attacker_faction(attacker: Node3D) -> int:
	var f = attacker.get("faction")
	if f != null:
		return int(f)
	var rf = attacker.get("rts_faction")
	return int(rf) if rf != null else -1


## Issue #307 P1 (§2.1–2.3): receiver-side hit effect — flash +
## burst + damage number. The killing hit shows the poof only
## (via _die), so this early-returns once the victim is dead.
@rpc("any_peer", "call_local")
func hit_fx(amount: float, kind: String, attacker_faction: int) -> void:
	if not alive:
		return
	var pos := global_position + Vector3(0, 0.5, 0)
	_flash_t = RTSTuning.get_float("hit_fx", "flash_time", 0.15)
	match kind:
		"melee":
			Effects.burst(get_parent(), pos,
				RTSTuning.get_color("hit_fx", "melee_color", Color(1.0, 0.8, 0.25)),
				12, 5.0)
		"ranged":
			var rc: Color = RTSTuning.get_color("hit_fx", "ranged_color",
				Color(1.0, 0.85, 0.3))
			if attacker_faction >= 0:
				rc = rc.lerp(RTSManager.faction_color(attacker_faction), 0.5)
			Effects.burst(get_parent(), pos, rc, 12, 5.0)
		"siege":
			Effects.burst(get_parent(), pos,
				RTSTuning.get_color("hit_fx", "siege_color", Color(1.0, 0.55, 0.2)),
				24, 5.0)
		"spell":
			Effects.burst(get_parent(), pos,
				RTSTuning.get_color("hit_fx", "spell_color", Color(0.65, 0.35, 0.95)),
				14, 5.0)
			Effects.lightning(get_parent(),
				PackedVector3Array([pos + Vector3(0, 2, 0), pos]),
				RTSTuning.get_color("hit_fx", "spell_color", Color(0.65, 0.35, 0.95)))
		"tower":
			Effects.burst(get_parent(), pos,
				RTSTuning.get_color("hit_fx", "tower_color", Color(1.0, 0.9, 0.5)),
				4, 2.0)
	Effects.damage_number(get_parent(), pos, amount)


## Issue #307 P1 (§2.6): death poof — shared by _die (server/host
## view) and client_unit_died (client view). Zero new wire.
func _spawn_death_poof() -> void:
	Effects.burst(get_parent(), global_position + Vector3(0, 0.5, 0),
		RTSTuning.get_color("hit_fx", "death_color", Color(0.6, 0.65, 0.6)),
		16, 5.0)


func _die() -> void:
	# Small poof, then free. Broadcast so clients despawn too.
	# Issue #307 P1 (§2.6): the poof is the death effect.
	_spawn_death_poof()
	_cancel_convert()
	# Issue #298 (F6): cargo ejects when the carrier dies;
	# a dying passenger leaves its carrier's manifest.
	if is_carrier() and not _cargo.is_empty():
		order_unload()
	if _carrier != null and is_instance_valid(_carrier):
		(_carrier.get("_cargo") as Array).erase(self)
		_carrier = null
		_carried = false
	# Jesse 2026-10-11: remove from spatial hash.
	var mgr2 := get_tree().get_first_node_in_group("rts_manager") as RTSManager
	if mgr2 != null and mgr2.spatial_hash != null:
		mgr2.spatial_hash.remove(self)
	# Jesse 2026-10-11: unregister from MultiMesh renderer.
	var renderer := get_tree().get_first_node_in_group("rts_unit_renderer")
	if renderer != null and renderer.has_method("unregister_unit"):
		renderer.call("unregister_unit", self)
	rpc("set_selected", false)
	rpc("client_unit_died")
	var mgr := get_tree().get_first_node_in_group("rts_manager") as RTSManager
	if mgr:
		# Issue #266: record the kill (server-side) before the
		# elimination check — the results timeline needs the killer.
		if multiplayer.is_server():
			mgr.record_unit_killed(faction, last_attacker_faction)
		mgr.check_elimination()
	queue_free()


@rpc("any_peer", "call_local")
func client_unit_died() -> void:
	if multiplayer.is_server():
		return
	# Play death FX locally, then free.
	# Issue #307 P1 (§2.6): the poof rides the despawn broadcast.
	_spawn_death_poof()
	_cancel_convert()
	set_selected(false)
	queue_free()


## Jesse 2026-10-11: dormancy helpers.
func _is_idle() -> bool:
	# Issue #294 (spec §7.1): a queued unit is not idle — the
	# AI reads this same predicate.
	return _slots_idle() and _order_queue.is_empty()


func _wake() -> void:
	_dormant = false
	set_physics_process(true)


func _sleep() -> void:
	if _dormant:
		return
	_dormant = true
	_dormant_check = 0.0  # check immediately on next frame
	# Don't disable physics_process entirely — we need the staggered check.
	# The early return in _physics_process handles the skip.


## Jesse 2026-10-11: manual movement integration (replaces move_and_slide).
## Applies velocity, keeps units on the ground plane, clamps to map bounds.
func _apply_movement(delta: float) -> void:
	global_position += velocity * delta
	# Keep on ground plane (ships at water level).
	if _is_ship():
		global_position.y = 0.08
	else:
		# Issue #266: stand on the host terrain — 0.0 on the dungeon's
		# flat floor (identical behavior there), the tier height on a
		# standalone map. Without this the safety clamp below would
		# fight the movement integrator every frame on tiers.
		global_position.y = _ground_height_at(global_position)
	# Clamp to reasonable map bounds (200x200).
	global_position.x = clampf(global_position.x, -100.0, 100.0)
	global_position.z = clampf(global_position.z, -100.0, 100.0)


func _physics_process(delta: float) -> void:
	if not multiplayer.is_server():
		return
	if not alive:
		return
	# Issue #297 (F5): poison DoT, stealth state, golem repair
	# aura — before dormancy, so a sleeping Ranger still stealths
	# and poison still ticks.
	if _poison_t > 0.0:
		_poison_t -= delta
		_apply_damage(_poison_dps * delta)
		if not alive:
			return
	_stealth_break_t = maxf(0.0, _stealth_break_t - delta)
	_burst_cd = maxf(0.0, _burst_cd - delta)
	if unit_type == "ranger" and velocity.length() < 0.1 \
			and _attack_target == null:
		_still_t += delta
	else:
		_still_t = 0.0
	_stealth_tick -= delta
	if _stealth_tick <= 0.0:
		_stealth_tick = 0.3
		_near_hideout = false
		for b in get_tree().get_nodes_in_group("rts_buildings"):
			if int(b.get("faction")) == faction \
					and str(b.get("building_type")) == "hideout" \
					and not bool(b.get("destroyed")) \
					and not bool(b.get("under_construction")) \
					and global_position.distance_to(b.global_position) <= 6.0:
				_near_hideout = true
				break
	stealthed = _stealth_break_t <= 0.0 and (_near_hideout \
		or (unit_type == "ranger" and _still_t >= 2.0))
	if unit_type == "golem_engineer":
		for b in get_tree().get_nodes_in_group("rts_buildings"):
			if int(b.get("faction")) == faction \
					and not bool(b.get("destroyed")) \
					and not bool(b.get("under_construction")) \
					and global_position.distance_to(b.global_position) <= 6.0 \
					and b.has_method("repair"):
				b.repair(2.0 * delta)
	# Issue #298 (F6): cargo rides the carrier; carried units
	# do nothing (hidden, untargetable) until unloaded.
	if _carried:
		if _carrier != null and is_instance_valid(_carrier):
			global_position = _carrier.global_position
		velocity = Vector3.ZERO
		return
	if is_carrier() and not _cargo.is_empty():
		for passenger in _cargo:
			if passenger != null and is_instance_valid(passenger):
				passenger.global_position = global_position
	# Issue #298: Medic auto-heal — staggered scan for the
	# most wounded friendly in range when no channel is set.
	if unit_type == "medic" and _heal_target == null:
		_heal_tick -= delta
		if _heal_tick <= 0.0:
			_heal_tick = 0.5
			var best: Node3D = null
			var best_frac := 0.999
			for n in get_tree().get_nodes_in_group("rts_units"):
				if n == self or int(n.get("faction")) != faction:
					continue
				if not bool(n.get("alive")) or bool(n.get("_carried")):
					continue
				if global_position.distance_to(n.global_position) > 9.0:
					continue
				var frac := float(n.get("hp")) \
					/ maxf(float(n.get("max_hp")), 1.0)
				if frac < best_frac:
					best_frac = frac
					best = n
			if best != null:
				_heal_target = best
				_wake()
	# Jesse 2026-10-11: dormancy — idle units do a cheap staggered
	# enemy check instead of full processing.
	if _dormant:
		_dormant_check -= delta
		if _dormant_check <= 0.0:
			# Stagger by instance id to avoid thundering herd.
			_dormant_check = 0.5 + float(get_instance_id() % 10) * 0.05
			# Issue #294: a held unit does not wake into
			# auto-acquire (return-fire wakes it on damage);
			# a queued unit wakes to advance its queue.
			if not _order_queue.is_empty():
				_wake()
			elif not _held and _find_nearest_enemy(8.0) != null:
				_wake()
		return

	# Issue #294 (ruled option 3): a player-ordered target
	# that died/was freed goes idle — hold, return-fire
	# only. (A freed reference reads == null, so this is
	# checked on validity, not the slot's nullness.) A
	# queued order advances instead of holding.
	if _target_ordered and not is_instance_valid(_attack_target):
		_attack_target = null
		if _order_queue.is_empty():
			_held = true
		_target_ordered = false

	# Issue #295: attack-move resume — fight over (no target,
	# nothing chained), head back to the destination. Arrival
	# clears the destination in the move branch.
	if _attack_move_dest != Vector3.INF \
			and not is_instance_valid(_attack_target) \
			and _move_target == Vector3.INF:
		if global_position.distance_to(_attack_move_dest) < 0.3:
			_attack_move_dest = Vector3.INF
		else:
			_move_target = _attack_move_dest

	# Issue #294 (spec §2.3): advance the queue the moment
	# the current order completes — before auto-acquire can
	# grab a target between queued orders.
	# A queued hold parks the queue behind it until a plain
	# order replaces everything (_held + queue only arises
	# that way; F1 holds only with an empty queue).
	if _slots_idle() and not _order_queue.is_empty() and not _held:
		_advance_queue()

	# Jesse 2026-10-12: refresh the cached separation vector on a stagger.
	if not _dormant:
		_sep_tick -= delta
		if _sep_tick <= 0.0:
			_sep_tick = 0.2
			_sep_cache = _compute_separation()

	# Ships float at water level (river surface is at y=0.08).
	if _is_ship():
		global_position.y = 0.08
	# Safety: the map is flat — never let land units leave the ground plane.
	# Dense crowds can pop units skyward via collision resolution (units have
	# no gravity); without this they'd hover forever, out of attack range.
	# Issue #266: the ground plane is the host terrain height (0.0 in the
	# dungeon — identical behavior there).
	if not _is_ship():
		var gh := _ground_height_at(global_position)
		if global_position.y < gh - 1.0 or global_position.y > gh + 1.5:
			global_position = Vector3(global_position.x, gh, global_position.z)
			velocity.y = 0.0

	# Trade cart behavior: shuttle between markets.
	if unit_type == "trade_cart" and _trade_target != null:
		_process_trade(delta)
		return

	# Monk conversion behavior.
	if _convert_target != null:
		_convert_tick(delta)
		return

	# Villager construction behavior.
	if _build_target != null and is_instance_valid(_build_target):
		var bdist := global_position.distance_to(_build_target.global_position)
		if bdist <= 3.0:
			# In range: build.
			if _build_target.has_method("add_build_work") and bool(_build_target.get("under_construction")):
				# Issue #298: Engineer builds at double rate.
				_build_target.add_build_work(
					delta * (2.0 if unit_type == "engineer" else 1.0))
			else:
				_build_target = null  # done or destroyed
			velocity = Vector3.ZERO
			_apply_movement(delta)
			return
		else:
			# Walk to the site.
			var bdir := (_build_target.global_position - global_position).normalized()
			velocity = Vector3(bdir.x, 0, bdir.z) * move_speed
			_apply_movement(delta)
			return
	elif _build_target != null:
		_build_target = null  # target freed

	# Fishing ships passively gather food while on water.
	if unit_type == "fishing_ship":
		_fish_tick -= delta
		if _fish_tick <= 0.0:
			_fish_tick = RTSTuning.get_float("naval", "fish_interval", 2.0)
			if _is_on_water(global_position):
				var mgr := get_tree().get_first_node_in_group("rts_manager") as RTSManager
				if mgr != null:
					var amt := RTSTuning.get_int("naval", "fish_amount", 5)
					mgr.add_resource(faction, "food", amt)
					mgr.sim_bump(faction, "fish_food", amt)

	# Issue #298 (F6): Medic heal channel.
	if _heal_target != null and is_instance_valid(_heal_target):
		if not bool(_heal_target.get("alive")) \
				or float(_heal_target.get("hp")) \
					>= float(_heal_target.get("max_hp")):
			_heal_target = null
		else:
			var hdist := global_position.distance_to(
				_heal_target.global_position)
			if hdist <= HEAL_RANGE:
				velocity = Vector3.ZERO
				_heal_target.call("heal", HEAL_RATE * delta)
			else:
				_move_toward(_heal_target.global_position, delta)
			_apply_movement(delta)
			return
	elif _heal_target != null:
		_heal_target = null

	# Issue #298 (F6): boarding a carrier.
	if _board_target != null and is_instance_valid(_board_target):
		if not bool(_board_target.get("alive")):
			_board_target = null
		else:
			var bdist2 := global_position.distance_to(
				_board_target.global_position)
			if bdist2 <= 2.5:
				if not _embark(_board_target):
					_board_target = null  # full
				velocity = Vector3.ZERO
			else:
				_move_toward(_board_target.global_position, delta)
			_apply_movement(delta)
			return
	elif _board_target != null:
		_board_target = null

	# Auto-attack nearest enemy (combat units only).
	# Jesse 2026-10-12: staggered — scanning every physics frame for every
	# unit was the dominant per-frame cost at 1500 units (3.7s/frame total).
	# A 0.3s reaction delay is imperceptible in practice.
	if not unit_type in NO_AUTO_ATTACK and _attack_target == null \
			and not _held and not _waiting_squad():
		_aggro_tick -= delta
		if _aggro_tick <= 0.0:
			_aggro_tick = 0.3
			_attack_target = _find_nearest_enemy(8.0)
			# Issue #294: self-acquired — chains continue.
			_target_ordered = false

	# Attack behavior.
	if is_instance_valid(_attack_target):
		var dist := global_position.distance_to(_attack_target.global_position)
		if dist <= attack_range:
			# In range: attack.
			velocity = Vector3.ZERO
			_attack_tick(delta, _attack_target)
		else:
			# Move toward target. If the target is a building, don't let
			# building-avoidance push us away from it (see _move_toward).
			var skip_b: Node3D = _attack_target if _attack_target.is_in_group("rts_buildings") else null
			_move_toward(_attack_target.global_position, delta, skip_b)
		_apply_movement(delta)
		return
	elif _attack_target != null:
		_attack_target = null
		# Issue #294 (ruled option 3): a player-ordered kill
		# goes idle — hold position, return-fire only. An
		# auto-acquired kill chains (the branch above
		# re-acquires). A queued order advances instead of
		# holding (the advance check at the top of physics).
		if _target_ordered and _order_queue.is_empty():
			_held = true
		_target_ordered = false

	# Issue #295: villager repair channel.
	if _repair_target != null and is_instance_valid(_repair_target):
		if float(_repair_target.get("hp")) \
				>= float(_repair_target.get("max_hp")):
			_repair_target = null  # complete (queue advances)
		else:
			var rdist := global_position.distance_to(
				_repair_target.global_position)
			if rdist <= 3.0:
				velocity = Vector3.ZERO
				if _repair_target.has_method("repair"):
					# Issue #298: Engineer fast repair (3x).
					_repair_target.call("repair", REPAIR_RATE * delta
						* (3.0 if unit_type == "engineer" else 1.0))
			else:
				_move_toward(_repair_target.global_position, delta)
			_apply_movement(delta)
			return
	elif _repair_target != null:
		_repair_target = null

	# Gather behavior (villagers).
	if _gather_node != null and is_instance_valid(_gather_node):
		var dist := global_position.distance_to(_gather_node.global_position)
		if dist <= 1.5:
			velocity = Vector3.ZERO
			_gather_tick -= delta
			if _gather_tick <= 0.0:
				_gather_tick = RTSTuning.get_float("economy", "gather_tick", 1.0)
				_do_gather()
		else:
			_move_toward(_gather_node.global_position, delta)
		_apply_movement(delta)
		return
	elif _gather_node != null:
		# Issue #304 (Ruling 1): node freed while en route —
		# retarget to the nearest same-type node, else idle.
		_retarget_auto_gather()

	# Issue #305 F2/F3: farm posting — walk to the farm's
	# plot and stand there (the F3 work cycle yields).
	# The plot index is the posting order among the farm's
	# current workers (smaller unit_id first), so three
	# workers never stack on one spot even when their
	# unit_ids share a residue mod 3. A freed farm
	# unposts the villager.
	if _farm_target != null and is_instance_valid(_farm_target):
		var plot_idx := 0
		for u in get_tree().get_nodes_in_group("rts_units"):
			if u == self:
				continue
			var ft = u.get("_farm_target")
			if ft == _farm_target and is_instance_valid(ft) \
					and int(u.get("unit_id")) < unit_id:
				plot_idx += 1
		var plot: Vector3 = _farm_target.global_position \
			+ FARM_PLOT_OFFSETS[plot_idx % FARM_PLOT_OFFSETS.size()]
		var fdist := global_position.distance_to(plot)
		if fdist <= 2.5:
			velocity = Vector3.ZERO
		else:
			_move_toward(plot, delta, _farm_target)
		_apply_movement(delta)
		return
	elif _farm_target != null:
		_farm_target = null

	# Move behavior.
	if _move_target != Vector3.INF:
		var dist := global_position.distance_to(_move_target)
		if dist < 0.3:
			_move_target = Vector3.INF
			_attack_move_dest = Vector3.INF
			velocity = Vector3.ZERO
		else:
			_move_toward(_move_target, delta)
		_apply_movement(delta)
	else:
		velocity = Vector3.ZERO
		_apply_movement(delta)
	# Replicate transform to clients ~12 Hz (unreliable).
	# Jesse 2026-10-11: per-unit sync removed — RTSManager broadcasts
	# batched army transforms per faction at ~8Hz instead.
	# Jesse 2026-10-11: update spatial hash cell after movement.
	if _rts_mgr != null and _rts_mgr.spatial_hash != null:
		_rts_mgr.spatial_hash.update(self)
	# Jesse 2026-10-11: sleep if idle after processing.
	if _is_idle():
		_sleep()


var _attack_cd := 0.0


## Issue #298 (F6): counter identity in the implicit
## vocabulary — damage multiplier vs the target's class.
func _counter_mult(target: Node3D) -> float:
	if target == null or not target.is_in_group("rts_units"):
		return 1.0
	var ttype := str(target.get("unit_type"))
	var tclass := unit_class(ttype)
	match unit_type:
		"pikeman":
			return 2.5 if tclass == "cavalry" else 1.0
		"swordsman":
			return 1.2 if tclass == "infantry" else 1.0
		"lancer":
			return 1.8 if tclass in ["ranged", "support"] else 1.0
		"javelin_thrower":
			return 1.3 if tclass == "infantry" else 1.0
		"ballista":
			return 2.0 if tclass in ["cavalry", "siege"] else 1.0
		"war_hound":
			return 1.5 if ttype == "villager" \
				or tclass == "ranged" else 1.0
		"fire_ship":
			return 2.0 if tclass == "naval" else 1.0
		"berserker":
			# Frenzy: wounded berserkers hit harder.
			return 1.5 if hp < max_hp * 0.5 else 1.0
	return 1.0


## Issue #298 (F6): Standard bearer radius aura (+15% damage
## for friendly units within 6 m, building-local pattern).
func _standard_aura_mult() -> float:
	if not is_inside_tree():
		return 1.0
	for n in get_tree().get_nodes_in_group("rts_units"):
		if n == self or int(n.get("faction")) != faction:
			continue
		if str(n.get("unit_type")) != "standard_bearer":
			continue
		if not bool(n.get("alive")) or bool(n.get("_carried")):
			continue
		if global_position.distance_to(n.global_position) <= 6.0:
			return 1.15
	return 1.0


func _attack_tick(delta: float, target: Node3D) -> void:
	_attack_cd -= delta
	if _attack_cd > 0.0:
		return
	# Cooldown runs from the fire moment (§3.6): the unit may
	# fire again while a previous projectile is still flying.
	_attack_cd = RTSTuning.get_float("units", "attack_cooldown", 1.0)
	if not target.has_method("take_damage"):
		return
	# Issue #297 (F5): attacking breaks Ranger stealth.
	_stealth_break_t = 3.0
	stealthed = false
	# Issue #307 P2 (§3.1-3.2): REPLACE instant-hit for the 10
	# ranged types — the tick spawns a projectile and damage
	# lands on arrival. Melee stays instant.
	var kind := RTSProjectile.kind_for_unit(unit_type)
	if kind != "":
		rpc("rpc_spawn_rts_projectile", kind,
			global_position + Vector3(0, 0.5, 0),
			target.get_path(),
			RTSProjectile.speed_for_kind(kind),
			_attack_damage_for(target))
	else:
		_apply_attack_hit(target, _attack_damage_for(target))


## Issue #307 P2: spawn this unit's projectile on every peer
## (§3.5 — kind/from/target/speed; each peer simulates the
## flight, the server resolves). Sender-checked like the HP
## sync: only the server (or the trusted local path) spawns.
@rpc("any_peer", "call_local")
func rpc_spawn_rts_projectile(kind: String, from_pos: Vector3,
		target_path: NodePath, speed: float,
		damage_snapshot: float) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0:
		var nm := _network_manager()
		var server_peer := int(nm.get("server_peer_id")) \
			if nm != null else 1
		if sender != server_peer:
			return
	var target := get_node_or_null(target_path) as Node3D
	if target == null or get_parent() == null:
		return
	RTSProjectile.launch(get_parent(), kind, from_pos, target,
		self, speed, damage_snapshot)


## Issue #307 P2 (§3.4): projectile arrival, server-side.
## Multipliers recompute from the attacker's live state; the
## fire-moment snapshot is only the dead-attacker fallback
## (handled in RTSProjectile._arrive).
func _projectile_arrive(target: Node3D,
		_damage_snapshot: float) -> void:
	if target == null or not is_instance_valid(target):
		return
	_apply_attack_hit(target, _attack_damage_for(target))


## The attack tick's damage math (§1.1 multipliers), shared by
## the melee instant path and projectile arrival.
func _attack_damage_for(target: Node3D) -> float:
	var dmg := damage
	var is_bldg := target.is_in_group("rts_buildings")
	# Siege bonuses vs buildings.
	if unit_type == "catapult" and is_bldg:
		dmg *= RTSTuning.get_float("siege", "catapult_vs_building", 3.0)
	elif unit_type == "ram":
		if is_bldg:
			dmg *= RTSTuning.get_float("siege", "ram_vs_building", 4.0)
		else:
			dmg *= RTSTuning.get_float("siege", "ram_vs_unit", 0.25)
	# Issue #298 (F6): counter identity + Standard aura.
	dmg *= _counter_mult(target)
	dmg *= _standard_aura_mult()
	if unit_type == "trebuchet":
		dmg *= 4.0 if is_bldg else 0.25
	elif unit_type == "ballista" and is_bldg:
		dmg *= 1.5
	elif unit_type == "fire_ship" and is_bldg:
		dmg *= 2.0
	# Issue #297 (F5): unique-unit mechanics + tech surfaces.
	if unit_type == "ranger" and target.is_in_group("rts_units") \
			and str(target.get("unit_type")) == "villager":
		dmg *= 1.5
	if unit_type == "golem_engineer" and is_bldg:
		dmg *= 2.0
	if is_bldg and unit_type in ["catapult", "ram", "golem_engineer",
			"trebuchet", "ballista"]:
		if civ != null:
			dmg *= civ.siege_dmg_mult
		var mgr := _manager()
		if mgr != null and mgr.has_method("has_tech") \
				and mgr.has_tech(faction, "siegeworks"):
			dmg *= 1.3
	return dmg


## Apply one landed hit: damage + on-hit riders (poison, burn,
## magic burst). Melee calls this at the tick; ranged calls it
## at projectile arrival, so riders land with the shot.
func _apply_attack_hit(target: Node3D, dmg: float) -> void:
	# Jesse 2026-10-11: RTS units can be ordered to attack players.
	# Player.take_damage expects (float, String); units/buildings take (float, Node3D).
	if target.is_in_group("players"):
		target.take_damage(dmg, "RTS " + unit_type)
	else:
		target.take_damage(dmg, self)
	# Issue #297: Poisoned Tips DoT (archer/ranger hits).
	if unit_type in ["archer", "ranger"] \
			and target.is_in_group("rts_units"):
		var mgr2 := _manager()
		if mgr2 != null and mgr2.has_method("has_tech") \
				and mgr2.has_tech(faction, "poisoned_tips"):
			target.set("_poison_t", 4.0)
			target.set("_poison_dps", 2.0)
	# Issue #298 (F6): Fire ship burn (DoT channel).
	if unit_type == "fire_ship" and target.is_in_group("rts_units"):
		target.set("_poison_t", 4.0)
		target.set("_poison_dps", 3.0)
	# Issue #297/#298: Spellblade + Battle mage magic burst.
	if unit_type in ["spellblade", "battle_mage"] and _burst_cd <= 0.0 \
			and is_instance_valid(target):
		_burst_cd = 5.0
		for n in get_tree().get_nodes_in_group("rts_units"):
			# Issue #315 P3: the burst spares teammates too.
			if n == target or not _is_enemy(int(n.get("faction"))):
				continue
			if not bool(n.get("alive")):
				continue
			if target.global_position.distance_to(
					n.global_position) <= 2.5:
				n.take_damage(damage * 0.5, self)

func _do_gather() -> void:
	if _gather_node == null or not is_instance_valid(_gather_node):
		return
	var mgr := get_tree().get_first_node_in_group("rts_manager") as RTSManager
	if mgr == null:
		return
	var rate := RTSTuning.get_float("economy", "gather_rate", 8.0) * mgr.get_gather_mult(faction)
	var gathered: int = _gather_node.gather(int(rate))
	if gathered > 0:
		mgr.add_resource(faction, _gather_node.resource_type, gathered)
		# Issue #266: gather completions feed match stats (server-side).
		if multiplayer.is_server():
			mgr.record_resource_gathered(faction, _gather_node.resource_type, gathered)
	# Issue #304 (Ruling 1): node depleted — whether the
	# last gather returned resources or not, stay on the
	# assigned resource at the nearest node, else idle.
	if int(_gather_node.get("amount")) <= 0:
		_retarget_auto_gather()


## Trade loop: head to target market, earn gold by distance, return home, repeat.
func _process(_delta: float) -> void:
	# Issue #307 P1 (§2.3): decay the hit-flash timer.
	if _flash_t > 0.0:
		_flash_t = maxf(0.0, _flash_t - _delta)
	_process_select_ring(_delta)
	if _is_selected and not _queue_markers.is_empty():
		_update_queue_marker_positions()


func _process_trade(delta: float) -> void:
	var dest: Node3D = _trade_target if _trade_heading_out else _home_market
	if dest == null or not is_instance_valid(dest):
		# Market destroyed: stop trading.
		_clear_trade()
		velocity = Vector3.ZERO
		_apply_movement(delta)
		return
	var dist := global_position.distance_to(dest.global_position)
	if dist <= 2.5:
		# Arrived.
		if _trade_heading_out:
			# Deliver: gold based on one-way distance (min payout from [trade]).
			var mgr := get_tree().get_first_node_in_group("rts_manager") as RTSManager
			if mgr != null and _home_market != null and is_instance_valid(_home_market):
				var trip := _home_market.global_position.distance_to(_trade_target.global_position)
				if trip >= 1.0:
					var gold := maxi(RTSTuning.get_int("trade", "min_payout", 20),
						int(trip / RTSTuning.get_float("trade", "distance_divisor", 2.0)))
					mgr.add_resource(faction, "gold", gold)
					mgr.sim_bump(faction, "trade_deliveries", 1)
					mgr.sim_bump(faction, "trade_gold", gold)
			_trade_heading_out = false
		else:
			# Back home: head out again.
			_trade_heading_out = true
		velocity = Vector3.ZERO
	else:
		_move_toward(dest.global_position, delta)
	_apply_movement(delta)


## Monk conversion channel. Server-side, called from _physics_process.
func _convert_tick(delta: float) -> void:
	var conv_range := _convert_range()
	var conv_time := _convert_time()
	if _convert_target == null or not is_instance_valid(_convert_target):
		_cancel_convert()
		velocity = Vector3.ZERO
		_apply_movement(delta)
		return
	if not bool(_convert_target.get("alive")):
		_cancel_convert()
		velocity = Vector3.ZERO
		_apply_movement(delta)
		return
	var dist := global_position.distance_to(_convert_target.global_position)
	if dist > conv_range + 2.0:
		# Target escaped the leash: cancel.
		_cancel_convert()
		velocity = Vector3.ZERO
		_apply_movement(delta)
		return
	if dist > 4.5:
		# Chase to stay in channel range.
		_move_toward(_convert_target.global_position, delta)
		_apply_movement(delta)
		return
	velocity = Vector3.ZERO
	_apply_movement(delta)
	if dist <= conv_range:
		_convert_timer += delta
		if _convert_timer >= conv_time:
			_complete_conversion()


func _complete_conversion() -> void:
	var target := _convert_target
	_cancel_convert()
	if target == null or not is_instance_valid(target):
		return
	# Issue #315 P3: completion re-checks team-aware — a target
	# that became a teammate mid-channel is not converted.
	if not _is_enemy(int(target.get("faction"))):
		return
	if not bool(target.get("alive")):
		return
	# Issue #266: the victim's faction before the flip — a conversion
	# counts as "lost" for the victim, never as a kill (gate ruling).
	var from_faction := int(target.get("faction"))
	target.convert_to(faction, civ)
	target.rpc("convert_fx")
	var mgr := get_tree().get_first_node_in_group("rts_manager") as RTSManager
	if mgr != null:
		mgr.sim_bump(faction, "conversions", 1)
		# Issue #266: victim units_lost +1 (server-side).
		if multiplayer.is_server():
			mgr.record_conversion(from_faction, faction)
		mgr.check_elimination()


func _is_ship() -> bool:
	return unit_type in ["fishing_ship", "war_galley",
		"transport_ship", "fire_ship"]


func _is_on_water(pos: Vector3) -> bool:
	# Issue #266: resolve through the manager's host seam (ponds in a
	# standalone match, the river band in the dungeon); the legacy
	# dungeon-group lookup applies when there is no manager.
	var m := _manager()
	if m != null:
		return m.host_is_on_water(pos)
	var d := get_tree().get_first_node_in_group("dungeon")
	if d != null:
		return bool(d.call("is_on_water", pos))
	return false


# Stuck detection: position sampled periodically while moving.
var _stuck_sample_pos := Vector3.ZERO
var _stuck_sample_time := 0.0


func _move_toward(pos: Vector3, delta: float, skip_avoid_building: Node3D = null) -> void:
	var to_goal := pos - global_position
	to_goal.y = 0.0
	if to_goal.length() > 0.1:
		var dir := to_goal.normalized()
		# Steering: separation from nearby units + slide around buildings
		# and resource nodes. The tangent is chosen toward the goal.
		# skip_avoid_building: when attacking a building, don't get pushed
		# away from the very target we're trying to reach (avoidance radius
		# exceeds melee range, so units would otherwise orbit forever).
		var avoid := _building_avoid_steer(dir, skip_avoid_building) + _resource_avoid_steer(dir)
		dir = (dir + _sep_cache * 1.5 + avoid * 2.5).normalized()
		# Stuck? If we barely moved in the last 0.8s, force a hard sidestep.
		_stuck_sample_time += delta
		if _stuck_sample_time >= 0.8:
			if global_position.distance_to(_stuck_sample_pos) < 0.6 and avoid.length() > 0.1:
				var side := Vector3(-dir.z, 0, dir.x)
				dir = (dir * 0.3 + side * 1.5).normalized()
			_stuck_sample_pos = global_position
			_stuck_sample_time = 0.0
		var spd := move_speed
		if _is_ship() and _is_on_water(global_position):
			spd *= RTSTuning.get_float("naval", "water_speed_mult", 1.5)
			# Issue #298 (F6, ruled §9.7): pond-bound on
			# Standard — a ship on water stops at the shore
			# instead of sailing onto land. Ships spawned on
			# land (legacy/dungeon) keep legacy movement;
			# Warlord's Domain river water plays fully.
			var next_pos := global_position + dir * spd * delta
			if not _is_on_water(next_pos):
				velocity = Vector3.ZERO
				return
		velocity = dir * spd
		# Face movement direction.
		var target_yaw := atan2(-dir.x, -dir.z)
		rotation.y = lerp_angle(rotation.y, target_yaw, 10.0 * delta)
	else:
		_stuck_sample_time = 0.0


## Push away from nearby units so groups don't clump into a blob.
## Jesse 2026-10-11: uses spatial hash instead of O(n) group scan.
## Jesse 2026-10-12: result is cached; callers use _sep_cache (refreshed on
## a stagger in _physics_process).
func _compute_separation() -> Vector3:
	var push := Vector3.ZERO
	var count := 0
	var neighbors: Array = []
	if _rts_mgr != null and _rts_mgr.spatial_hash != null:
		neighbors = _rts_mgr.spatial_hash.query(global_position, 1.2)
	else:
		neighbors = get_tree().get_nodes_in_group("rts_units")
	for other in neighbors:
		if other == self:
			continue
		if not is_instance_valid(other):
			continue  # Issue #304: stale group entry (freed unit).
		# Jesse 2026-10-12: typed access (see _find_nearest_enemy).
		var onode := other as RTSUnit
		if onode == null or onode._carried:
			continue  # Issue #298: cargo doesn't push its carrier.
		var diff: Vector3 = global_position - onode.global_position
		diff.y = 0.0
		var d: float = diff.length()
		if d > 0.01 and d < 1.2:
			push += diff.normalized() * (1.2 - d)
			count += 1
	if count > 0:
		push /= float(count)
	return push


## Push away from nearby buildings. The tangential slide picks the side
## that points most toward the unit's goal, so units flow around corners
## instead of grinding into walls or sliding the wrong way.
func _building_avoid_steer(want_dir: Vector3, skip: Node3D = null) -> Vector3:
	var push := Vector3.ZERO
	for b in get_tree().get_nodes_in_group("rts_buildings"):
		if not is_instance_valid(b) or bool(b.get("destroyed")):
			continue
		var bnode := b as Node3D
		if bnode == null or bnode == skip:
			continue
		var diff: Vector3 = global_position - bnode.global_position
		diff.y = 0.0
		var d: float = diff.length()
		if d > 0.01 and d < 4.0:
			var away: Vector3 = diff.normalized() * (4.0 - d)
			# Two tangent options; take the one most aligned with the goal.
			var t1 := Vector3(-away.z, 0, away.x).normalized()
			var tangent := t1 if t1.dot(want_dir) >= -t1.dot(want_dir) else -t1
			push += away + tangent * 1.2
	return push


## Same avoidance for resource nodes — units get wedged between them.
## Skips the node this unit is actively gathering so it can still approach.
func _resource_avoid_steer(want_dir: Vector3) -> Vector3:
	var push := Vector3.ZERO
	for n in get_tree().get_nodes_in_group("rts_resources"):
		if n == _gather_node:
			continue
		var nnode := n as Node3D
		if nnode == null or not is_instance_valid(n):
			continue
		var diff: Vector3 = global_position - nnode.global_position
		diff.y = 0.0
		var d: float = diff.length()
		if d > 0.01 and d < 2.0:
			var away: Vector3 = diff.normalized() * (2.0 - d)
			var t1 := Vector3(-away.z, 0, away.x).normalized()
			var tangent := t1 if t1.dot(want_dir) >= -t1.dot(want_dir) else -t1
			push += away + tangent * 1.0
	return push


func _find_nearest_enemy(max_dist: float) -> Node3D:
	var best: Node3D = null
	var best_d := max_dist
	# Jesse 2026-10-11: spatial hash query instead of O(n) group scan.
	var candidates: Array = []
	if _rts_mgr != null and _rts_mgr.spatial_hash != null:
		candidates = _rts_mgr.spatial_hash.query(global_position, max_dist)
	else:
		candidates = get_tree().get_nodes_in_group("rts_units")
	for n in candidates:
		if n == self:
			continue
		if not is_instance_valid(n):
			continue  # Issue #304: stale group entry (freed unit).
		# Jesse 2026-10-12: typed access — .get("faction") on 270+ dense
		# neighbors every frame was a major cost; direct member access is
		# far cheaper. The spatial hash only holds RTSUnits.
		var u := n as RTSUnit
		if u == null:
			continue
		if not _is_enemy(u.faction):
			continue
		if not u.alive or u._carried:
			continue
		var d := global_position.distance_to(n.global_position)
		# Issue #297: stealthed units are only acquired up close.
		if u.stealthed and d > 3.0:
			continue
		if d < best_d:
			best_d = d
			best = n
	# Also check buildings.
	for n in get_tree().get_nodes_in_group("rts_buildings"):
		if not _is_enemy(int(n.get("faction"))):
			continue
		var d := global_position.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best
