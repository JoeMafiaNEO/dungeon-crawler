class_name RTSProjectile
extends Node3D
## Issue #307 P2 (§3): a traveling RTS projectile — the dungeon
## pattern in RTS form. The server spawns it (spawn RPC carries
## kind/from/target/speed, §3.5); it flies on every peer, homing
## on the target's live position; the server alone resolves the
## damage on arrival, and the impact FX plays from the victim's
## receiver-side hit_fx (P1). Resolution is homing with two
## appearances (§3.3): straight for arrows/bolts/javelins/mage
## bolts/tower/naval shots, arcing for siege shells. It resolves
## against its own target only — one distance check per frame,
## never a group scan (§4.2).

## Live-projectile cap (§4.1): a resolution bound, not a
## rollback — past it the oldest in-flight projectile fizzles
## silently and the new shot spawns.
const MAX_PROJECTILES := 128

static var _live: Array = []
static var _spawned := 0
static var _cap_fizzled := 0
static var _peak_live := 0
static var _mat_cache: Dictionary = {}

var kind := "arrow"
var speed := 14.0
var target: Node3D = null
var attacker: Node3D = null
var attacker_type := ""
## Damage computed at the fire moment. Arrival recomputes from
## the attacker's live state (§3.4); the snapshot is only the
## fallback if the attacker died while the shot was in flight.
var damage_snapshot := 0.0

var _dead := false
var _life := 3.0
var _fuse := 1.0
var _from := Vector3.ZERO
var _initial_dist := 1.0
var _arc_t := 0.0
var _last_target_pos := Vector3.ZERO


## The 10 ranged types (§3.1) and their projectile kinds.
## Melee / non-combat types map to "" (instant, no projectile).
## Ballista flies straight (§3.3 names catapult/trebuchet as
## the arcing pair) at the siege speed (§3.7).
static func kind_for_unit(unit_type: String) -> String:
	match unit_type:
		"archer", "ranger":
			return "arrow"
		"crossbowman":
			return "bolt"
		"javelin_thrower":
			return "javelin"
		"battle_mage":
			return "mage_bolt"
		"ballista":
			return "siege_bolt"
		"catapult", "trebuchet":
			return "siege_shell"
		"war_galley", "fire_ship":
			return "naval"
	return ""


## Per-kind speeds (§3.7) — cfg, Jesse tunes.
static func speed_for_kind(p_kind: String) -> float:
	match p_kind:
		"arrow", "bolt":
			return RTSTuning.get_float("projectiles",
				"arrow_speed", 14.0)
		"javelin":
			return RTSTuning.get_float("projectiles",
				"javelin_speed", 12.0)
		"mage_bolt":
			return RTSTuning.get_float("projectiles",
				"mage_bolt_speed", 12.0)
		"tower_shot":
			return RTSTuning.get_float("projectiles",
				"tower_speed", 16.0)
		"naval":
			return RTSTuning.get_float("projectiles",
				"naval_speed", 14.0)
		"siege_shell", "siege_bolt":
			return RTSTuning.get_float("projectiles",
				"siege_speed", 11.0)
	return 14.0


static func is_arcing(p_kind: String) -> bool:
	return p_kind == "siege_shell"


static func _prune() -> void:
	var kept: Array = []
	for p in _live:
		if is_instance_valid(p) and not bool(p.get("_dead")):
			kept.append(p)
	_live = kept


static func live_count() -> int:
	_prune()
	return _live.size()


## Cap/budget stats for the §7 P2 (viii) pin.
static func stats() -> Dictionary:
	return {"spawned": _spawned, "cap_fizzled": _cap_fizzled,
		"peak_live": _peak_live, "live": live_count(),
		"max": RTSTuning.get_int("projectiles",
			"max_projectiles", MAX_PROJECTILES)}


## Spawn one projectile under `parent`. Enforces the live cap
## (§4.1) identically on every peer (same spawn order).
static func launch(parent: Node, p_kind: String, from_pos: Vector3,
		p_target: Node3D, p_attacker: Node3D, p_speed: float,
		p_damage_snapshot: float) -> RTSProjectile:
	if parent == null or p_target == null:
		return null
	_prune()
	var cap := RTSTuning.get_int("projectiles",
		"max_projectiles", MAX_PROJECTILES)
	while _live.size() >= cap and not _live.is_empty():
		var oldest = _live[0]
		_live.remove_at(0)
		_cap_fizzled += 1
		oldest.call("_fizzle", false)
	var proj := RTSProjectile.new()
	proj.kind = p_kind
	proj.speed = p_speed
	proj.target = p_target
	proj.attacker = p_attacker
	proj.attacker_type = str(p_attacker.get("unit_type")) \
		if p_attacker != null else ""
	proj.damage_snapshot = p_damage_snapshot
	proj._from = from_pos
	proj._last_target_pos = p_target.global_position
	var flat := Vector2(p_target.global_position.x - from_pos.x,
		p_target.global_position.z - from_pos.z)
	proj._initial_dist = maxf(flat.length(), 0.1)
	proj._life = RTSTuning.get_float("projectiles",
		"life_cap", 3.0)
	proj._fuse = RTSTuning.get_float("projectiles", "fuse", 1.0)
	parent.add_child(proj)
	proj.global_position = from_pos
	_live.append(proj)
	_spawned += 1
	if _live.size() > _peak_live:
		_peak_live = _live.size()
	return proj


func _ready() -> void:
	add_to_group("rts_projectiles")
	_build_visual()


static func _mat(key: String, color: Color,
		emission: float = 0.0) -> StandardMaterial3D:
	if _mat_cache.has(key):
		return _mat_cache[key]
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	if emission > 0.0:
		mat.emission_enabled = true
		mat.emission = color
		mat.emission_energy_multiplier = emission
	_mat_cache[key] = mat
	return mat


## Code-built visuals (§3.3): shaft + head for arrows/bolts/
## javelins (the enemy_arrow recipe), glowing spheres for mage
## bolts / tower shots / fire ships, a stone for siege shells.
## Built along -Z so look_at/Basis.looking_at orients the flight.
func _build_visual() -> void:
	match kind:
		"arrow", "bolt", "javelin", "siege_bolt", "naval":
			if kind == "naval" and attacker_type == "fire_ship":
				_add_sphere(0.2, _mat("fire",
					Color(1.0, 0.45, 0.1), 3.0))
				return
			var shaft_len := 0.7
			var thick := 0.06
			if kind == "bolt":
				shaft_len = 0.5
				thick = 0.07
			elif kind == "javelin":
				shaft_len = 1.0
				thick = 0.05
			elif kind == "siege_bolt":
				shaft_len = 0.9
				thick = 0.09
			var shaft := MeshInstance3D.new()
			var shaft_mesh := BoxMesh.new()
			shaft_mesh.size = Vector3(thick, thick, shaft_len)
			shaft_mesh.material = _mat("wood",
				Color(0.5, 0.38, 0.22))
			shaft.mesh = shaft_mesh
			add_child(shaft)
			var head := MeshInstance3D.new()
			var head_mesh := BoxMesh.new()
			head_mesh.size = Vector3(thick * 2.0, thick * 2.0, 0.16)
			head_mesh.material = _mat("steel",
				Color(0.75, 0.75, 0.78))
			head.mesh = head_mesh
			head.position = Vector3(0, 0, -shaft_len * 0.5 - 0.06)
			add_child(head)
			if kind == "arrow":
				var fletch := MeshInstance3D.new()
				var fletch_mesh := BoxMesh.new()
				fletch_mesh.size = Vector3(0.02, 0.2, 0.2)
				fletch_mesh.material = _mat("fletch",
					Color(0.85, 0.25, 0.2))
				fletch.mesh = fletch_mesh
				fletch.position = Vector3(0, 0, shaft_len * 0.42)
				add_child(fletch)
		"mage_bolt":
			_add_sphere(0.18, _mat("mage",
				RTSTuning.get_color("hit_fx", "spell_color",
					Color(0.65, 0.35, 0.95)), 4.0))
		"tower_shot":
			_add_sphere(0.14, _mat("tower",
				RTSTuning.get_color("hit_fx", "tower_color",
					Color(1.0, 0.9, 0.5)), 3.0))
		"siege_shell":
			_add_sphere(0.3, _mat("stone",
				Color(0.45, 0.4, 0.36)))
		_:
			_add_sphere(0.15, _mat("plain",
				Color(1.0, 0.85, 0.3), 2.0))


func _add_sphere(radius: float, mat: Material) -> void:
	var mi := MeshInstance3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = radius
	sphere.height = radius * 2.0
	sphere.radial_segments = 12
	sphere.rings = 8
	sphere.material = mat
	mi.mesh = sphere
	add_child(mi)


func _target_gone() -> bool:
	if target == null or not is_instance_valid(target):
		return true
	var alive_v = target.get("alive")
	if alive_v != null and not bool(alive_v):
		return true
	var destroyed_v = target.get("destroyed")
	if destroyed_v != null and bool(destroyed_v):
		return true
	return false


func _aim_pos() -> Vector3:
	var lift := 1.2 if target.is_in_group("rts_buildings") else 0.5
	return target.global_position + Vector3(0, lift, 0)


func _physics_process(delta: float) -> void:
	if _dead:
		return
	_life -= delta
	if _life <= 0.0:
		# Life cap (§3.4): fizzle where it is, never linger.
		_last_target_pos = global_position
		_fizzle(true)
		return
	if _target_gone():
		# Target died / was destroyed mid-flight (§3.4): puff
		# at its last known position, no damage, no retarget.
		_fizzle(true)
		return
	_last_target_pos = target.global_position
	var aim := _aim_pos()
	var flat := Vector2(target.global_position.x - global_position.x,
		target.global_position.z - global_position.z)
	var flat_dist := flat.length()
	if flat_dist <= _fuse:
		_arrive()
		return
	var prev := global_position
	if is_arcing(kind):
		_arc_t += delta * speed / _initial_dist
		var step := minf(speed * delta, flat_dist)
		var dir := flat.normalized()
		var nx := global_position.x + dir.x * step
		var nz := global_position.z + dir.y * step
		var t := clampf(_arc_t, 0.0, 1.0)
		var arc_h := clampf(_initial_dist * 0.3, 2.0, 7.0)
		var ny := lerpf(_from.y, aim.y, t) \
			+ sin(PI * t) * arc_h
		global_position = Vector3(nx, ny, nz)
		if _arc_t >= 1.0:
			_arrive()
			return
	else:
		var to := aim - global_position
		var step2 := speed * delta
		if to.length() <= step2:
			global_position = aim
			_arrive()
			return
		global_position += to.normalized() * step2
	var moved := global_position - prev
	if moved.length() > 0.001:
		transform.basis = Basis.looking_at(
			moved.normalized(), Vector3.UP)


## Arrival (§3.4): the server applies the damage through the
## attacker's arrival handler (multipliers recomputed from its
## live state); peers just retire their visual copy — the
## impact FX rides the victim's receiver-side hit_fx (P1).
func _arrive() -> void:
	if _dead:
		return
	_dead = true
	_live.erase(self)
	if multiplayer.is_server() and is_instance_valid(target):
		if attacker != null and is_instance_valid(attacker) \
				and attacker.has_method("_projectile_arrive"):
			attacker.call("_projectile_arrive", target,
				damage_snapshot)
		elif target.has_method("take_damage"):
			# Attacker died mid-flight: the snapshot still
			# lands (an arrow in the air does not vanish),
			# without a live attacker identity for FX/credit.
			if target.is_in_group("players"):
				target.call("take_damage", damage_snapshot,
					"RTS " + attacker_type)
			else:
				target.call("take_damage", damage_snapshot, null)
	queue_free()


## Fizzle (§3.4): small puff, no damage. Cap fizzles are
## silent (§4.1).
func _fizzle(puff: bool) -> void:
	if _dead:
		return
	_dead = true
	_live.erase(self)
	if puff and get_parent() != null:
		Effects.burst(get_parent(),
			_last_target_pos + Vector3(0, 0.5, 0),
			Color(0.6, 0.6, 0.6), 4, 2.0)
	queue_free()
