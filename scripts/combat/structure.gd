class_name Structure
extends Node3D
## Architect placeable: walls, turrets, traps, keystones.
## Placed via dungeon RPC on all peers; each peer simulates visuals,
## the server applies damage/effects (totem pattern).

const STRUCTURE_CAP := 6
const KEYSTONE_RADIUS := 6.0
const TURRET_RANGE := 12.0
const TURRET_TICK := 1.2
const TRAP_RADIUS := 2.0
const TRAP_AOE := 2.5
const DEMOLISH_RADIUS := 3.0

const STATS := {
	# Issue #183 (Jesse's ruling): the sentry turret is PERMANENT —
	# a non-positive life never counts down; only damage or
	# Demolish removes it. The other four stay timed, as listed.
	"sentry_turret": {"hp": 100.0, "life": 0.0},
	"bulwark_wall": {"hp": 150.0, "life": 20.0},
	"spike_trap": {"hp": 60.0, "life": 60.0},
	"keystone": {"hp": 200.0, "life": 45.0},
	"mud_mound": {"hp": 120.0, "life": 25.0},
}

var structure_id := ""
var owner_peer := 0
var rank := 1
var max_hp := 100.0
var hp := 100.0
var uid := ""

var _life := 60.0
var _cluster_at := 0
var _pulse_ready := 0
var _heart_tick := 0.0
var _fire_tick := 0.0
var _triggered := false
var _ring: MeshInstance3D = null


func setup(p_id: String, p_owner: int, p_rank: int = 1, hp_mult: float = 1.0, p_uid: String = "", life_add: float = 0.0) -> void:
	structure_id = p_id
	owner_peer = p_owner
	rank = p_rank
	uid = p_uid
	var st: Dictionary = STATS.get(structure_id, {"hp": 100.0, "life": 30.0})
	max_hp = float(st["hp"]) * hp_mult
	hp = max_hp
	_life = float(st["life"])
	# Issue #210 (slice B4): life_add applies only where
	# life > 0 — the turret's 0 is permanent (section 2.7).
	if _life > 0.0:
		_life += life_add


func _ready() -> void:
	add_to_group("structures")
	match structure_id:
		"bulwark_wall":
			_build_wall()
		"sentry_turret":
			_build_turret()
		"spike_trap":
			_build_trap()
		"keystone":
			_build_keystone()
		"mud_mound":
			_build_mound()
		_:
			_build_wall()
	AudioManager.sfx("totem_place", global_position)


func _add_mat(mi: MeshInstance3D, c: Color) -> void:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = c
	mi.set_surface_override_material(0, mat)


func _glow(mi: MeshInstance3D, c: Color, energy: float = 2.0) -> void:
	var mat := mi.get_surface_override_material(0) as StandardMaterial3D
	if mat != null:
		mat.emission_enabled = true
		mat.emission = c
		mat.emission_energy_multiplier = energy


func _billboard(path: String, height_m: float, y_off: float) -> Sprite3D:
	var sp := Sprite3D.new()
	sp.texture = load(path) as Texture2D
	sp.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	sp.pixel_size = height_m / 256.0
	sp.position.y = y_off
	sp.shaded = true
	return sp


func _build_wall() -> void:
	# Mossy stone slab sprite, 3m wide x 2.5m tall (billboarded pixel art).
	add_child(_billboard("res://assets/sprites/structures/wall.png", 2.5, 1.25))
	# Blocks enemies only: physics layer 2. Mobs mask layer 2; players don't.
	var body := StaticBody3D.new()
	body.collision_layer = 2
	body.collision_mask = 0
	var cs := CollisionShape3D.new()
	var shape := BoxShape3D.new()
	shape.size = Vector3(3.0, 2.5, 0.6)
	cs.shape = shape
	cs.position.y = 1.25
	body.add_child(cs)
	add_child(body)


func _build_mound() -> void:
	# Boar mud wall: dirt mound, 2.5m wide x 1.8m tall. Blocks everyone
	# (players and mobs): physics layer 1+2, so the arena gets split up.
	var mound := SphereMesh.new()
	mound.radius = 1.25
	mound.height = 1.8
	var mi := MeshInstance3D.new()
	mi.mesh = mound
	_add_mat(mi, Color(0.42, 0.30, 0.18))
	_glow(mi, Color(0.35, 0.22, 0.12), 0.4)
	add_child(mi)
	mi.position.y = 0.5
	var body := StaticBody3D.new()
	body.collision_layer = 3
	body.collision_mask = 0
	var cs := CollisionShape3D.new()
	var shape := SphereShape3D.new()
	shape.radius = 1.25
	cs.shape = shape
	cs.position.y = 0.9
	body.add_child(cs)
	add_child(body)


func _build_turret() -> void:
	# Brass/wood turret sprite with glowing amber sight (billboarded pixel art).
	add_child(_billboard("res://assets/sprites/structures/turret.png", 1.9, 0.95))
	var light := OmniLight3D.new()
	light.light_color = Color(1.0, 0.5, 0.2)
	light.light_energy = 1.0
	light.omni_range = 4.0
	light.position.y = 1.8
	add_child(light)


func _build_trap() -> void:
	# Dark iron spike-plate sprite (billboarded pixel art), ~1.6m across.
	add_child(_billboard("res://assets/sprites/structures/trap.png", 1.6, 0.15))
	# Hidden: only the owning player sees the shimmer.
	if int(multiplayer.get_unique_id()) == owner_peer:
		var shim := MeshInstance3D.new()
		var sm := CylinderMesh.new()
		sm.top_radius = 0.9
		sm.bottom_radius = 0.9
		sm.height = 0.02
		shim.mesh = sm
		shim.position.y = 0.1
		_add_mat(shim, Color(1.0, 0.85, 0.3))
		_glow(shim, Color(1.0, 0.85, 0.3))
		add_child(shim)


func _build_keystone() -> void:
	# Rune-carved obelisk sprite (billboarded pixel art), ~2.6m tall.
	add_child(_billboard("res://assets/sprites/structures/keystone.png", 2.6, 1.3))
	# Ground ring showing the 6m buff radius.
	_ring = MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = KEYSTONE_RADIUS - 0.12
	torus.outer_radius = KEYSTONE_RADIUS
	var rmat := StandardMaterial3D.new()
	rmat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	rmat.albedo_color = Color(0.5, 0.8, 1.0, 0.5)
	rmat.emission_enabled = true
	rmat.emission = Color(0.5, 0.8, 1.0)
	rmat.emission_energy_multiplier = 1.5
	rmat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	torus.material = rmat
	_ring.mesh = torus
	_ring.position.y = 0.1
	add_child(_ring)
	var light := OmniLight3D.new()
	light.light_color = Color(0.5, 0.8, 1.0)
	light.light_energy = 1.5
	light.omni_range = KEYSTONE_RADIUS + 2.0
	light.position.y = 2.0
	add_child(light)


func _physics_process(delta: float) -> void:
	# Lifetime countdown — timed structures only. A non-positive
	# life is PERMANENT (the sentry turret, #183): it never counts
	# down and never expires. The timed types' path is unchanged.
	if _life > 0.0:
		_life -= delta
		if _life <= 0.0:
			_expire()
			return
	# Issue #210 (Cluster Trap): the second detonation,
	# 0.5 s after the first, on every peer's copy; the
	# damage is server-side.
	if _cluster_at > 0 and Time.get_ticks_msec() >= _cluster_at:
		_cluster_at = 0
		_detonate_cluster()
		return
	# Issue #210 (Heartstone): the keystone heals nearby
	# structures once a second (server-side).
	if structure_id == "keystone" and multiplayer.is_server():
		_heart_tick += delta
		if _heart_tick >= 1.0:
			_heart_tick = 0.0
			_heartstone_tick()
	match structure_id:
		"sentry_turret":
			_tick_turret(delta)
		"spike_trap":
			_tick_trap()


func _tick_turret(delta: float) -> void:
	_fire_tick -= delta
	if _fire_tick > 0.0:
		return
	var interval := TURRET_TICK
	var oc := _caster()
	# Issue #210: the keystone aura's magnitude consumer
	# is this 1.3 divisor — the keystone owner's aura_pct
	# scales it, and their keystone radius_add extends
	# the aura's reach (keystone_near's extra).
	var kextra := 0.0
	if oc != null:
		kextra = oc.tree_structure_mod("keystone",
			"radius_add", 0.0)
	if keystone_near(get_tree(), global_position,
			owner_peer, kextra):
		var kf := 1.3
		if oc != null:
			kf *= 1.0 + oc.tree_structure_mod("keystone",
				"aura_pct", 0.0)
		interval /= kf
	# Issue #184 (Family F): the owner's ATK SPD divides the
	# fire interval, resolved through _caster() and re-evaluated
	# at EVERY shot's reset — mid-life investments apply from
	# the next shot. On a guest's turret the caster copy's
	# atk_spd_mult() reads its snapshot mirror.
	var owner := oc
	if owner != null:
		interval /= owner.atk_spd_mult()
	_fire_tick = interval
	var target := _pick_target()
	var rts_target := _pick_rts_target()
	if target == null and rts_target == null:
		return
	# Issue #283: the nearer hostile wins; a marked mob
	# keeps its priority (Rogue synergy).
	var use_rts := false
	if rts_target != null:
		if target == null:
			use_rts = true
		elif not target.is_marked() and global_position.distance_to(
				rts_target.global_position) < global_position.distance_to(
				target.global_position):
			use_rts = true
	var aim_node: Node3D = rts_target if use_rts else target
	var muzzle := global_position + Vector3(0, 1.6, 0)
	var aim: Vector3 = aim_node.global_position + Vector3(0, 0.9, 0)
	_spawn_tracer(muzzle, aim)
	Effects.burst(get_parent(), aim, Color(1.0, 0.7, 0.3), 6, 3.0)
	AudioManager.sfx("bow_shot", global_position, 1.2, 0.5)
	if not multiplayer.is_server():
		return
	var dmg := _owner_damage() * 0.6 * _rank_mult()
	# Issue #210: dmg_pct, Siege Mind (elites/bosses),
	# Twin Bolts (a second bolt at 60%).
	if oc != null:
		dmg *= oc.tree_structure_mod("sentry_turret",
			"dmg_mult", 1.0)
		var siege := oc.tree_structure_behavior("siege_mind")
		if not use_rts and siege > 0.0 and (target.is_elite or (
				target.data != null and target.data.is_boss)):
			dmg *= 1.0 + siege / 100.0
	if use_rts:
		# Issue #283: RTS targets take the bolt through
		# their server-validated path.
		rts_target.rpc_take_damage(dmg, owner_peer)
		if oc != null and oc.tree_structure_variant(
				"sentry_turret") == "twin_bolts":
			rts_target.rpc_take_damage(dmg * 0.6, owner_peer)
	elif multiplayer.is_server():
		target.take_damage(dmg, owner_peer, target.global_position)
		if oc != null and oc.tree_structure_variant(
				"sentry_turret") == "twin_bolts":
			target.take_damage(dmg * 0.6, owner_peer,
				target.global_position)
	else:
		target.rpc_id(NetworkManager.server_peer_id, "take_damage", dmg, owner_peer, target.global_position)


## Nearest alive mob in range; marked targets (Rogue synergy) win ties.
func _pick_target() -> Mob:
	# Issue #210: range_add extends the turret's reach.
	var rng := TURRET_RANGE
	var oc2 := _caster()
	if oc2 != null:
		rng += oc2.tree_structure_mod("sentry_turret",
			"range_add", 0.0)
	var best: Mob = null
	var best_d := rng
	var marked_best: Mob = null
	var marked_d := rng
	for n in get_tree().get_nodes_in_group("mobs"):
		var m := n as Mob
		if m == null or not m.alive:
			continue
		var d := global_position.distance_to(m.global_position)
		if d > rng:
			continue
		if m.is_marked():
			if d < marked_d:
				marked_d = d
				marked_best = m
		elif d < best_d:
			best_d = d
			best = m
	return marked_best if marked_best != null else best


## Issue #283: nearest hostile RTS unit/building in the
## turret's range (same range_add read; faction skip vs
## the owner's rts_faction, per melee).
func _pick_rts_target() -> Node3D:
	var rng := TURRET_RANGE
	var oc := _caster()
	if oc != null:
		rng += oc.tree_structure_mod("sentry_turret",
			"range_add", 0.0)
	var cf := int(oc.get("rts_faction")) if oc != null else -1
	var best: Node3D = null
	var best_d := rng
	for n in get_tree().get_nodes_in_group("rts_units"):
		if not bool(n.get("alive")) or int(n.get("faction")) == cf:
			continue
		var d: float = global_position.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	for n in get_tree().get_nodes_in_group("rts_buildings"):
		if bool(n.get("destroyed")) or int(n.get("faction")) == cf:
			continue
		var d: float = global_position.distance_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best


## Issue #283: damage hostile RTS units/buildings within
## radius through their server-validated path (direct
## rpc_take_damage — callers are server-side; faction
## skip vs the owner's rts_faction, per melee).
func _damage_rts_in_radius(center: Vector3, radius: float, dmg: float) -> void:
	var oc := _caster()
	var cf := int(oc.get("rts_faction")) if oc != null else -1
	for n in get_tree().get_nodes_in_group("rts_units"):
		if not bool(n.get("alive")) or int(n.get("faction")) == cf:
			continue
		if n.global_position.distance_to(center) < radius:
			n.rpc_take_damage(dmg, owner_peer)
	for n in get_tree().get_nodes_in_group("rts_buildings"):
		if bool(n.get("destroyed")) or int(n.get("faction")) == cf:
			continue
		if n.global_position.distance_to(center) < radius:
			n.rpc_take_damage(dmg, owner_peer)


func _spawn_tracer(from: Vector3, to: Vector3) -> void:
	var length := from.distance_to(to)
	if length < 0.1:
		return
	var beam := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = Vector3(0.06, 0.06, length)
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_color = Color(1.0, 0.8, 0.4)
	bm.material = mat
	beam.mesh = bm
	get_parent().add_child(beam)
	beam.global_position = (from + to) * 0.5
	beam.look_at(to, Vector3.UP)
	get_tree().create_timer(0.12).timeout.connect(beam.queue_free)


func _tick_trap() -> void:
	if _triggered:
		return
	var sprung := false
	for n in get_tree().get_nodes_in_group("mobs"):
		var m := n as Mob
		if m != null and m.alive and m.global_position.distance_to(global_position) <= TRAP_RADIUS:
			sprung = true
			break
	if not sprung:
		# Issue #283: hostile RTS targets spring the
		# trap too.
		var oc0 := _caster()
		var cf0 := int(oc0.get("rts_faction")) if oc0 != null else -1
		for n in get_tree().get_nodes_in_group("rts_units"):
			if bool(n.get("alive")) and int(n.get("faction")) != cf0 \
					and n.global_position.distance_to(global_position) <= TRAP_RADIUS:
				sprung = true
				break
		if not sprung:
			for n in get_tree().get_nodes_in_group("rts_buildings"):
				if not bool(n.get("destroyed")) and int(n.get("faction")) != cf0 \
						and n.global_position.distance_to(global_position) <= TRAP_RADIUS:
					sprung = true
					break
	if not sprung:
		return
	_triggered = true
	Effects.burst(get_parent(), global_position + Vector3(0, 0.5, 0), Color(0.7, 0.7, 0.75), 20, 5.0)
	AudioManager.sfx("explosion", global_position, 1.3, 0.6)
	if multiplayer.is_server():
		var dmg := _owner_damage() * 1.5 * _rank_mult()
		# Issue #210: dmg_pct and the AOE radius_add.
		var oc3 := _caster()
		var aoe := TRAP_AOE
		if oc3 != null:
			dmg *= oc3.tree_structure_mod("spike_trap",
				"dmg_mult", 1.0)
			aoe += oc3.tree_structure_mod("spike_trap",
				"radius_add", 0.0)
		for n2 in get_tree().get_nodes_in_group("mobs"):
			var m2 := n2 as Mob
			if m2 == null or not m2.alive:
				continue
			if m2.global_position.distance_to(global_position) < aoe:
				if multiplayer.is_server():
					m2.take_damage(dmg, owner_peer, global_position)
				else:
					m2.rpc_id(NetworkManager.server_peer_id, "take_damage", dmg, owner_peer, global_position)
				m2.apply_slow(3.0, 0.6)
		# Issue #283: the blast hits hostile RTS targets
		# in the same radius (slow stays mob-only).
		_damage_rts_in_radius(global_position, aoe, dmg)
	# Issue #210 (Cluster Trap): hold for the second
	# detonation instead of freeing.
	var oc4 := _caster()
	if oc4 != null and oc4.tree_structure_variant(
			"spike_trap") == "cluster_trap":
		_cluster_at = Time.get_ticks_msec() + 500
	else:
		queue_free()


## Issue #210 (Cluster Trap): the second detonation at
## 70%, on the same folded radius; frees the trap.
func _detonate_cluster() -> void:
	Effects.burst(get_parent(), global_position + Vector3(0, 0.5, 0), Color(0.7, 0.7, 0.75), 20, 5.0)
	AudioManager.sfx("explosion", global_position, 1.3, 0.6)
	if multiplayer.is_server():
		var dmg := _owner_damage() * 1.5 * _rank_mult() * 0.7
		var oc5 := _caster()
		var aoe := TRAP_AOE
		if oc5 != null:
			dmg *= oc5.tree_structure_mod("spike_trap",
				"dmg_mult", 1.0)
			aoe += oc5.tree_structure_mod("spike_trap",
				"radius_add", 0.0)
		for n in get_tree().get_nodes_in_group("mobs"):
			var m := n as Mob
			if m == null or not m.alive:
				continue
			if m.global_position.distance_to(global_position) < aoe:
				m.take_damage(dmg, owner_peer, global_position)
				m.apply_slow(3.0, 0.6)
		# Issue #283: the second blast hits hostile RTS
		# targets too (slow stays mob-only).
		_damage_rts_in_radius(global_position, aoe, dmg)
	queue_free()


## Issue #210 (Heartstone): heal the owner's other
## structures within the keystone's radius by 5.
func _heartstone_tick() -> void:
	var oc6 := _caster()
	if oc6 == null or oc6.tree_structure_variant("keystone") \
			!= "heartstone":
		return
	var reach := KEYSTONE_RADIUS + oc6.tree_structure_mod(
		"keystone", "radius_add", 0.0)
	var dungeon := get_tree().get_first_node_in_group(
		"dungeon")
	for n in get_tree().get_nodes_in_group("structures"):
		var st := n as Structure
		if st == null or st == self or st.owner_peer \
				!= owner_peer or st.is_queued_for_deletion():
			continue
		if st.global_position.distance_to(global_position) \
				> reach:
			continue
		var nh: float = minf(st.max_hp, st.hp + 5.0)
		if nh > st.hp:
			st.hp = nh
			if dungeon != null:
				dungeon.rpc("structure_repaired", st.uid,
					nh)


## Server-side HP loss. Mobs call this directly (they only run on the server);
## on death the server tells every peer to play rubble FX and free its copy.
func take_structure_damage(amount: float, from_peer: int) -> void:
	if not multiplayer.is_server():
		return
	if hp <= 0.0:
		return
	hp -= amount
	# Amendment 1 section C.3 (Thornwall Pulse): a
	# bulwark wall whose owner's pulse_dmg aggregate is
	# > 0 pulses on a hit taken — enemies within 2.5 m
	# take owner damage x pulse_dmg, on a 1.0 s internal
	# cadence. At zero the intake is exactly stock.
	if structure_id == "bulwark_wall" and hp > 0.0:
		var now := Time.get_ticks_msec()
		if now >= _pulse_ready:
			var oc7 := _caster()
			if oc7 != null:
				var pd: float = oc7.tree_structure_mod(
					"bulwark_wall", "pulse_dmg", 0.0)
				if pd > 0.0:
					_pulse_ready = now + 1000
					var pdmg: float = float(oc7.get(
						"damage")) * pd
					for n in get_tree().get_nodes_in_group("mobs"):
						var pm := n as Mob
						if pm == null or not pm.alive:
							continue
						if pm.global_position.distance_to(global_position) <= 2.5:
							pm.take_damage(pdmg, owner_peer, global_position)
					# Issue #283: the pulse hits hostile
					# RTS targets in the same 2.5 m.
					_damage_rts_in_radius(global_position, 2.5, pdmg)
	if hp <= 0.0:
		# Issue #210 (Salvage): the refund routes to the
		# owner's copy before the break broadcast.
		var oc8 := _caster()
		if oc8 != null:
			oc8.apply_tree_salvage(structure_id)
		var dungeon := get_tree().get_first_node_in_group("dungeon")
		if dungeon != null:
			dungeon.rpc("break_structure", uid)


## Issue #113 Phase 3: player-facing name for the repair prompt.
func display_name() -> String:
	match structure_id:
		"sentry_turret":
			return "Sentry Turret"
		"bulwark_wall":
			return "Bulwark Wall"
		"spike_trap":
			return "Spike Trap"
		"keystone":
			return "Keystone"
		"mud_mound":
			return "Mud Mound"
	return structure_id


## Issue #113 Phase 3: server-side repair (the mirror of
## take_structure_damage). The wrench channel calls this on the server
## only; the dungeon's structure_repaired RPC syncs the new HP to every
## peer's copy and plays the weld FX. Destroyed structures are gone
## (queue_freed on break) — a structure at hp <= 0 is never resurrected.
func repair(amount: float) -> void:
	if not multiplayer.is_server():
		return
	if hp <= 0.0 or hp >= max_hp:
		return
	hp = minf(max_hp, hp + amount)
	var dungeon := get_tree().get_first_node_in_group("dungeon")
	if dungeon != null:
		dungeon.rpc("structure_repaired", uid, hp)
	else:
		Effects.burst(get_parent(), global_position + Vector3(0, 0.9, 0),
			Color(0.55, 0.95, 0.6), 6, 2.5)
		AudioManager.sfx("repair_complete" if hp >= max_hp else "wrench_turn",
			global_position)


## Demolish: big explosion, never the quiet expire path.
func demolish() -> void:
	Effects.burst(get_parent(), global_position + Vector3(0, 1.0, 0), Color(1.0, 0.6, 0.2), 30, 7.0)
	AudioManager.sfx("explosion", global_position)
	queue_free()


func _expire() -> void:
	# Quiet expire: dust puff, no explosion (explosions are Demolish's job).
	AudioManager.sfx("totem_expire", global_position)
	Effects.burst(get_parent(), global_position + Vector3(0, 0.8, 0), Color(0.6, 0.6, 0.6), 10, 3.0)
	queue_free()


## The placing player (server-side authoritative copy).
func _caster() -> Player:
	var dungeon := get_tree().get_first_node_in_group("dungeon")
	if dungeon == null:
		return null
	return dungeon.get_player_node(owner_peer) as Player


func _owner_damage() -> float:
	var c := _caster()
	return c.damage if c != null else 12.0


func _rank_mult() -> float:
	return 1.0 + float(rank - 1) * 0.25


## True if one of owner's keystones is within 6m of pos.
static func keystone_near(tree: SceneTree, pos: Vector3, owner: int, extra: float = 0.0) -> bool:
	for n in tree.get_nodes_in_group("structures"):
		var k := n as Structure
		if k == null or k.structure_id != "keystone":
			continue
		if k.owner_peer != owner or k.is_queued_for_deletion():
			continue
		var d: Vector3 = k.global_position - pos
		d.y = 0.0
		if d.length() <= KEYSTONE_RADIUS + extra:
			return true
	return false
