## Issue #290 (procedural items P6, spec §10): the
## mode-independent character record — the build. A character
## build earned in solo can be taken into a multiplayer game;
## world state (dungeon progress, world record, buildings
## cleared) stays per-mode and never ports (build-only
## portability is ruled).
##
## The record is the build subset of a player_state: level +
## spent stat points, Deep Tree owned set + tree seed,
## affinity collections (traits/signatures), equipped and
## carried items (including lottery items), and the equipped
## relic. Run saves reference the one character record
## instead of embedding a second copy of the inventory
## (no-duplication: items exist once, on the character).
##
## Join validation is by regeneration from the record's own
## seeds: tree purchases recompute from (seed, coordinates,
## lifetime counters); each procedural item's affixes
## re-roll from its stored seed and check against legal
## pools/bands. A build the server cannot regenerate does
## not enter. Handmade items validate by ItemDB id — an
## unresolvable id is dropped and recorded, not a refusal.
class_name CharacterRecord
extends RefCounted

## The build keys (§10). Everything else in a player_state
## is run state and never ports.
const BUILD_KEYS: Array[String] = [
	"level", "xp", "xp_next", "stat_points", "bonus_damage",
	"bonus_health", "bonus_speed", "bonus_aura", "bonus_atk_spd",
	"specialization", "affinity", "family_collection",
	"run_signatures", "tree_seed", "tree_owned", "tree_lifetime",
	"inventory", "equipped_special",
]

## The marker a run save carries in place of the build keys:
## the run references the one character record by class.
const REF_KEY := "character_ref"


static func _dup(v: Variant) -> Variant:
	if v is Dictionary:
		return (v as Dictionary).duplicate(true)
	if v is Array:
		return (v as Array).duplicate(true)
	return v


## Extract the build record from a player_state. Absent keys
## stay absent (additive: a pre-#290 state extracts exactly
## the build keys it carries, nothing is invented).
static func extract_build(state: Dictionary) -> Dictionary:
	var record := {}
	for k in BUILD_KEYS:
		if state.has(k):
			record[k] = _dup(state[k])
	return record


## The run-save shape: the state with build keys removed and
## a character_ref marker in their place. Run keys and
## unknown keys (the _state_extras discipline) ride along.
static func strip_build(state: Dictionary, class_id: String) -> Dictionary:
	var out := {}
	for k in state.keys():
		if not BUILD_KEYS.has(k):
			out[k] = _dup(state[k])
	out[REF_KEY] = class_id
	return out


## Rehydrate: merge the character record's build back into a
## run state. The record wins for build keys; run keys and
## unknown keys are untouched. The reference marker is
## consumed (the merged state is a full player_state again).
static func merge_build(state: Dictionary, record: Dictionary) -> Dictionary:
	var out := {}
	for k in state.keys():
		if k != REF_KEY:
			out[k] = _dup(state[k])
	for k in BUILD_KEYS:
		if record.has(k):
			out[k] = _dup(record[k])
	return out


## A fresh build: created in-session shape — level 1, no
## tree purchases, no carried items, no spent points. The
## "fresh builds only" host option (§10) refuses anything
## beyond this.
static func is_fresh(record: Dictionary) -> bool:
	if int(record.get("level", 1)) > 1:
		return false
	if not (record.get("tree_owned", []) as Array).is_empty():
		return false
	if not (record.get("inventory", []) as Array).is_empty():
		return false
	for k in ["bonus_damage", "bonus_health", "bonus_speed",
			"bonus_aura", "bonus_atk_spd"]:
		if float(record.get(k, 0.0)) > 0.0:
			return false
	return true


## Validation by regeneration (§10). Returns
## {ok: bool, reason: String, dropped: Array} — dropped
## holds handmade entries whose ItemDB id no longer resolves
## (dropped and recorded, the last_restore_dropped behavior);
## a proc item or tree purchase that does not regenerate is
## a refusal (ok=false with the named reason).
static func validate_build(record: Dictionary,
		class_id: String) -> Dictionary:
	var dropped: Array = []
	if int(record.get("level", 1)) < 1:
		return {"ok": false, "reason": "level", "dropped": dropped}
	if int(record.get("stat_points", 0)) < 0:
		return {"ok": false, "reason": "stat_points", "dropped": dropped}
	for entry in record.get("inventory", []):
		if not (entry is Dictionary):
			return {"ok": false, "reason": "inventory", "dropped": dropped}
		var e := entry as Dictionary
		var item_id := str(e.get("id", ""))
		var proc: Dictionary = e.get("proc", {})
		if not proc.is_empty():
			if not ProcItems.validate_record(proc):
				return {"ok": false,
					"reason": "item does not regenerate",
					"dropped": dropped}
		elif ItemDB.get_item(item_id) == null:
			dropped.append({"id": item_id,
				"count": int(e.get("count", 1))})
	var tree_check := _validate_tree(record, class_id)
	if not bool(tree_check.get("ok", false)):
		tree_check["dropped"] = dropped
		return tree_check
	return {"ok": true, "reason": "", "dropped": dropped}


## Tree purchases recompute from (seed, coordinates, lifetime
## counters) exactly as the purchase validator checks them:
## every owned node regenerates (exists, not inert), its
## prereq is met by the owned prefix, its branch is
## unlocked, and the branch's spent total never exceeds the
## lifetime wallet.
static func _validate_tree(record: Dictionary,
		class_id: String) -> Dictionary:
	var owned: Array = record.get("tree_owned", [])
	if owned.is_empty():
		return {"ok": true, "reason": ""}
	var seed := int(record.get("tree_seed", 0))
	var lifetime: Dictionary = record.get("tree_lifetime", {})
	var collection: Dictionary = record.get("family_collection", {})
	var level := int(record.get("level", 1))
	var prefix: Array = []
	var branches := {}
	for id_v in owned:
		var node_id := int(id_v)
		var branch := DeepTree.id_branch(node_id)
		var node := DeepTree.node_for(seed, class_id, branch,
			DeepTree.id_ring(node_id), DeepTree.id_index(node_id))
		if node.is_empty() or bool(node.get("inert", false)):
			return {"ok": false,
				"reason": "tree purchase does not regenerate"}
		if not DeepTree.branch_unlocked(collection, class_id,
				branch, lifetime, level):
			return {"ok": false,
				"reason": "tree purchase does not regenerate"}
		if not DeepTree.prereq_met(seed, class_id, node_id, prefix):
			return {"ok": false,
				"reason": "tree purchase does not regenerate"}
		prefix.append(node_id)
		branches[branch] = true
	for branch in branches.keys():
		var spent := DeepTree.spent_total(seed, class_id, owned,
			int(branch))
		if float(spent) > DeepTree.lifetime_total(lifetime,
				class_id, int(branch)):
			return {"ok": false,
				"reason": "tree purchase does not regenerate"}
	return {"ok": true, "reason": ""}
