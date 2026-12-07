## Issue #285 (procedural items P2, spec §6): the threaded
## proc-chain resolver. A link is one proc firing that can
## trigger another proc; a chain is the cascade from one
## originating event. The cap counts links per chain — at
## 500 the chain stops resolving new links (effects already
## applied stay applied: a resolution bound, not a rollback).
## Only stop infinite loops and crashes; broken-but-fun
## combos ride (ruling 11).
##
## The pattern is #264's, exactly (§1.6): resolve() is a
## PURE function over a detached snapshot (the originating
## event, the affix aggregate, the mob list at chain start)
## — it never reads or writes live record state, so the
## WorkerThreadPool task cannot race a consumer. The main
## thread publishes the detached result and applies it
## bounded, per frame.
class_name ProcChain
extends RefCounted

## The hard cap (spec §6): links per chain.
const MAX_LINKS := 500
## Cascade ranges (P1's values, reused): zap 8 m, worldbreaker 3 m,
## detonation 3.5 m.
const ZAP_RANGE := 8.0
const BREAKER_RANGE := 3.0
const DETONATION_RANGE := 3.5

## The snapshot this worker resolves (its own fields only).
var snapshot: Dictionary = {}
## The detached result: {links, count, stopped_at_cap}.
var result: Dictionary = {}


func work() -> void:
	result = ProcChain.resolve(snapshot)


## Resolve a chain over a detached snapshot. Pure and
## deterministic: no randf, no live nodes; nearest-target
## ties break on mob name. Snapshot shape:
## {origin: {kind: hit|kill, mob: String, pos: Vector3,
##   dmg: float, by: String}, affixes: {id: value},
##   mobs: [{name, pos, hp, slowed}], attacker: int}.
## Returns {links, count, stopped_at_cap}.
static func resolve(snapshot: Dictionary) -> Dictionary:
	var links: Array = []
	var mobs: Array = []
	for m in snapshot.get("mobs", []):
		mobs.append((m as Dictionary).duplicate())
	var affixes: Dictionary = snapshot.get("affixes", {})
	var origin: Dictionary = snapshot.get("origin", {})
	var queue: Array = [{
		"kind": str(origin.get("kind", "hit")),
		"mob": str(origin.get("mob", "")),
		"dmg": float(origin.get("dmg", 0.0)),
		"pos": origin.get("pos", Vector3.ZERO),
		"by": str(origin.get("by", "")),
	}]
	while not queue.is_empty() and links.size() < MAX_LINKS:
		var ev: Dictionary = queue.pop_front()
		if str(ev.get("kind", "hit")) == "kill":
			_resolve_kill(ev, affixes, mobs, links, queue)
		else:
			_resolve_hit(ev, affixes, mobs, links, queue)
	return {"links": links, "count": links.size(),
		"stopped_at_cap": links.size() >= MAX_LINKS \
			and not queue.is_empty()}


static func _mob_named(mobs: Array, mob_name: String) -> Dictionary:
	for m in mobs:
		if str((m as Dictionary).get("name", "")) == mob_name:
			return m
	return {}


## One damage application inside the snapshot: reduces the
## working hp, marks the mob dead at <= 0. Returns true if
## this damage killed the mob.
static func _damage_mob(mobs: Array, mob_name: String,
		amount: float) -> bool:
	var m := _mob_named(mobs, mob_name)
	if m.is_empty() or not bool(m.get("alive", true)):
		return false
	m["hp"] = float(m.get("hp", 0.0)) - amount
	if float(m["hp"]) <= 0.0:
		m["alive"] = false
		return true
	return false


static func _emit(links: Array, link: Dictionary) -> bool:
	if links.size() >= MAX_LINKS:
		return false
	links.append(link)
	return true


static func _queue_hit(queue: Array, mob_name: String,
		pos: Vector3, dmg: float, by: String) -> void:
	queue.append({"kind": "hit", "mob": mob_name,
		"dmg": dmg, "pos": pos, "by": by})


static func _queue_kill(queue: Array, mob_name: String,
		pos: Vector3, by: String) -> void:
	queue.append({"kind": "kill", "mob": mob_name,
		"dmg": 0.0, "pos": pos, "by": by})


## A hit event fires the cascade affixes once each. Every
## damage link queues a further hit event for its target
## (alive after the damage) or a kill event (dead) — that
## is the self-chain, and the cap is its only backstop.
static func _resolve_hit(ev: Dictionary, affixes: Dictionary,
		mobs: Array, links: Array, queue: Array) -> void:
	var mob_name := str(ev.get("mob", ""))
	var mob := _mob_named(mobs, mob_name)
	if mob.is_empty() or not bool(mob.get("alive", true)):
		return
	var pos: Vector3 = ev.get("pos", Vector3.ZERO)
	# Shatter: a slowed target takes bonus damage (the
	# Frostbite -> Shatter step of the emergent combo).
	var shatter := float(affixes.get("shatter", 0.0))
	if shatter > 0.0 and bool(mob.get("slowed", false)):
		var s_amount := shatter * float(ev.get("dmg", 0.0))
		if not _emit(links, {"kind": "damage", "affix": "shatter",
				"target": mob_name, "amount": s_amount, "pos": pos}):
			return
		if _damage_mob(mobs, mob_name, s_amount):
			_queue_kill(queue, mob_name, pos, "shatter")
		else:
			_queue_hit(queue, mob_name, pos, s_amount, "shatter")
	# Stormcaller / overcharge: one zap to the nearest other
	# alive mob (the canonical self-chain).
	var zap := float(affixes.get("stormcaller", 0.0)) \
		+ float(affixes.get("overcharge", 0.0))
	if zap > 0.0:
		var best := _nearest_other(mobs, mob_name, pos, ZAP_RANGE)
		if not best.is_empty():
			var t_name := str(best.get("name", ""))
			var t_pos: Vector3 = best.get("pos", Vector3.ZERO)
			if not _emit(links, {"kind": "damage",
					"affix": "stormcaller", "target": t_name,
					"amount": zap, "pos": t_pos}):
				return
			if _damage_mob(mobs, t_name, zap):
				_queue_kill(queue, t_name, t_pos, "stormcaller")
			else:
				_queue_hit(queue, t_name, t_pos, zap, "stormcaller")
	# Worldbreaker: damage to every other alive mob in range.
	var wb := float(affixes.get("worldbreaker", 0.0))
	if wb > 0.0:
		for m in mobs:
			if links.size() >= MAX_LINKS:
				return
			var m2 := m as Dictionary
			var m_name := str(m2.get("name", ""))
			if m_name == mob_name or not bool(m2.get("alive", true)):
				continue
			var m_pos: Vector3 = m2.get("pos", Vector3.ZERO)
			if m_pos.distance_to(pos) > BREAKER_RANGE:
				continue
			if not _emit(links, {"kind": "damage",
					"affix": "worldbreaker", "target": m_name,
					"amount": wb, "pos": m_pos}):
				return
			if _damage_mob(mobs, m_name, wb):
				_queue_kill(queue, m_name, m_pos, "worldbreaker")
			else:
				_queue_hit(queue, m_name, m_pos, wb, "worldbreaker")


## A kill event fires the on-kill affixes. Detonation damage
## can kill again (recursing); every detonation kill emits
## the refund link (the chain's Refund step: the attacker's
## shortest-remaining special cooldown resets).
static func _resolve_kill(ev: Dictionary, affixes: Dictionary,
		mobs: Array, links: Array, queue: Array) -> void:
	var mob_name := str(ev.get("mob", ""))
	var pos: Vector3 = ev.get("pos", Vector3.ZERO)
	var det := float(affixes.get("detonation", 0.0))
	if det > 0.0:
		for m in mobs:
			if links.size() >= MAX_LINKS:
				return
			var m2 := m as Dictionary
			var m_name := str(m2.get("name", ""))
			if m_name == mob_name or not bool(m2.get("alive", true)):
				continue
			var m_pos: Vector3 = m2.get("pos", Vector3.ZERO)
			if m_pos.distance_to(pos) > DETONATION_RANGE:
				continue
			if not _emit(links, {"kind": "damage",
					"affix": "detonation", "target": m_name,
					"amount": det, "pos": m_pos}):
				return
			if _damage_mob(mobs, m_name, det):
				_queue_kill(queue, m_name, m_pos, "detonation")
			else:
				_queue_hit(queue, m_name, m_pos, det, "detonation")
	var harvest := float(affixes.get("soul_harvest", 0.0))
	if harvest > 0.0:
		_emit(links, {"kind": "heal", "affix": "soul_harvest",
			"amount": harvest})
	var feast := float(affixes.get("bloodfeast", 0.0))
	if feast > 0.0:
		_emit(links, {"kind": "heal", "affix": "bloodfeast",
			"amount": 10.0})
		_emit(links, {"kind": "buff", "affix": "bloodfeast",
			"stat": "damage", "mult": 1.0 + feast, "dur": 5.0})
	var exec_v := float(affixes.get("executioner", 0.0))
	if exec_v > 0.0:
		_emit(links, {"kind": "buff", "affix": "executioner",
			"stat": "damage", "mult": 1.0 + exec_v, "dur": 4.0})
	# The Refund step: this kill was a detonation kill.
	if str(ev.get("by", "")) == "detonation":
		_emit(links, {"kind": "refund", "affix": "refund"})


## Nearest other alive mob in range (name tiebreak: the
## resolver is deterministic).
static func _nearest_other(mobs: Array, self_name: String,
		pos: Vector3, max_range: float) -> Dictionary:
	var best := {}
	var best_d := max_range
	for m in mobs:
		var m2 := m as Dictionary
		var m_name := str(m2.get("name", ""))
		if m_name == self_name or not bool(m2.get("alive", true)):
			continue
		var m_pos: Vector3 = m2.get("pos", Vector3.ZERO)
		var d := m_pos.distance_to(pos)
		if d < best_d or (d == best_d and not best.is_empty()
				and m_name < str(best.get("name", ""))):
			best_d = d
			best = m2
	return best
