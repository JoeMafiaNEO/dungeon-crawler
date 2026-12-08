class_name EnemyArrow
extends Node3D
## Enemy projectile (goblin archer). Flies straight on every peer;
## the server owns hit detection against players and opposing-team
## mobs (issue #286 P3), then tells everyone to stick/break.

var velocity := Vector3.ZERO
var damage := 8.0
## Mob display name, passed to the victim's death-cause tracking.
var attacker_name := "Goblin Archer"
## Issue #286 P3: the shooter's team (0 hostile, 1 converted)
## and kill-credit peer (the converting player for allied
## shooters, 0 for hostile ones). Defaults keep old callers
## working — a plain hostile arrow.
var shooter_team := 0
var shooter_attacker := 0
## Issue #292 P8: the shooting mob's id, so on-hit modifiers
## (Venomous/Vampiric/…) fire from the arrow path too. The
## server resolves it against the live mob group at hit time.
var shooter_mob_id := 0

var _life := 3.0
var _dead := false


func setup(p_velocity: Vector3, p_damage: float, p_team: int = 0, p_attacker: int = 0, p_mob_id: int = 0) -> void:
	velocity = p_velocity
	damage = p_damage
	shooter_team = p_team
	shooter_attacker = p_attacker
	shooter_mob_id = p_mob_id


func _ready() -> void:
	# Simple wooden arrow: shaft + head.
	var shaft := MeshInstance3D.new()
	var shaft_mesh := BoxMesh.new()
	shaft_mesh.size = Vector3(0.05, 0.05, 0.7)
	var wood := StandardMaterial3D.new()
	wood.albedo_color = Color(0.5, 0.38, 0.22)
	shaft_mesh.material = wood
	shaft.mesh = shaft_mesh
	add_child(shaft)
	var head := MeshInstance3D.new()
	var head_mesh := BoxMesh.new()
	head_mesh.size = Vector3(0.09, 0.09, 0.16)
	var steel := StandardMaterial3D.new()
	steel.albedo_color = Color(0.75, 0.75, 0.78)
	head_mesh.material = steel
	head.mesh = head_mesh
	head.position = Vector3(0, 0, 0.4)
	add_child(head)
	# Orient along flight direction.
	if velocity.length() > 0.01:
		rotation.y = atan2(velocity.x, velocity.z)


func _physics_process(delta: float) -> void:
	if _dead:
		return
	_life -= delta
	position += velocity * delta
	if _life <= 0.0 or position.y < 0.05:
		_break()
		return
	if multiplayer.is_server():
		# Architect walls block enemy projectiles.
		for node in get_tree().get_nodes_in_group("structures"):
			var st := node as Structure
			if st == null or st.structure_id != "bulwark_wall":
				continue
			var to_w: Vector3 = st.global_position - global_position
			to_w.y = 0.0
			if to_w.length() < 1.6 and global_position.y < 2.5:
				_break()
				return
		# Issue #292 P8: a converted mob's arrow never damages
		# a player (§A2.6 team discipline — the player branch
		# had no team check; a converted archer could hit the
		# party it now fights for).
		if shooter_team == 0:
			for node in get_tree().get_nodes_in_group("players"):
				var p := node as Node3D
				if p == null or p.get("alive") == false:
					continue
				var to: Vector3 = p.global_position + Vector3(0, 1.0, 0) - global_position
				if to.length() < 1.1:
					p.rpc_id(p.get_multiplayer_authority(), "take_damage", damage, attacker_name)
					_notify_shooter_hit(p)
					AudioManager.sfx("arrow_hit", global_position)
					_break()
				return
		# Issue #286 P3: arrows can hit mobs of the opposing
		# team — a converted archer's arrow hurts its former
		# allies, and a hostile arrow can hit a converted mob;
		# the same-team skip (a hostile arrow never damages a
		# team-0 mob) keeps unconverted rooms byte-identical.
		for node in get_tree().get_nodes_in_group("mobs"):
			var mob := node as Mob
			if mob == null or not mob.alive:
				continue
			if mob.team == shooter_team:
				continue
			var to_m: Vector3 = mob.global_position + Vector3(0, 1.0, 0) - global_position
			if to_m.length() < 1.1:
				mob.take_damage(damage, shooter_attacker, global_position, false, _shooter_mob())
				_notify_shooter_hit(mob)
				AudioManager.sfx("arrow_hit", global_position)
				_break()
				return


func _break() -> void:
	if _dead:
		return
	_dead = true
	if is_inside_tree():
		Effects.burst(get_parent(), global_position, Color(0.6, 0.5, 0.35), 6)
	queue_free()


## Issue #292 P8: resolve the shooting mob (server-side) so
## Thorned reflect and on-hit modifiers have their identity.
func _shooter_mob() -> Mob:
	if shooter_mob_id == 0:
		return null
	for node in get_tree().get_nodes_in_group("mobs"):
		var m := node as Mob
		if m != null and m.mob_id == shooter_mob_id:
			return m
	return null


func _notify_shooter_hit(target: Node3D) -> void:
	var shooter := _shooter_mob()
	if shooter != null and shooter.alive:
		shooter._on_hit_dealt(target, damage)
