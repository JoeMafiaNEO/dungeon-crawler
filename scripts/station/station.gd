class_name Station
extends Node3D
## Station annex content (issue #2): the station lives inside the
## dungeon's annex hall as a child node. The dungeon owns players + HUD;
## the station contributes the vendor, heal pad, bounty board, relic
## vault, and the elevator cab departure, and emits
## departure_resolved for the dungeon's hop. (Issue #281: the Act 1
## train — departure board, vote, timer, lobby lever — is removed;
## the cab is the only vehicle.)
##
## Run handoff (set before add_child, i.e. before _ready):
##   Station.next_level_number (this class; drives the rotation default) /
##   station.dungeon / station.annex (instance vars)

const VaultDoorScript := preload("res://scripts/station/vault_door.gd")
const CabButtonScript := preload("res://scripts/station/cab_button.gd")
const VendorStallScript := preload("res://scripts/station/vendor_stall.gd")
const BountyBoardScript := preload("res://scripts/station/bounty_board.gd")
const RelicVaultScript := preload("res://scripts/station/relic_vault.gd")

const HEAL_TICK := 0.5
const HEAL_RADIUS := 2.2
## Door-close animation window after the depart lever is pulled (issue #93
## Phase 3): doors shut, then departure_resolved fires and the ride begins.
const DEPART_CLOSE_TIME := 2.0

## Vendor stock (server-authoritative, picked fresh every station visit).
const VENDOR_POTIONS := [
	{"id": "health_potion", "price": 50},
	{"id": "swift_potion", "price": 75},
	{"id": "power_elixir", "price": 100},
]
const VENDOR_POTION_IDS := ["health_potion", "swift_potion", "power_elixir"]
var vendor_stock: Array = [] # [{id, price}]
## Issue #142: vendor purchases awaiting their grant outcome, keyed
## by purchase tag (see buy_vendor_item / report_claim). A purchase
## whose outcome never reports refunds by default after a timeout.
var _pending_vendor: Dictionary = {}
var _vendor_seq := 0

## Per-theme station dressing: platform lamp tint (Phase 5).
const DRESSING_LAMPS := {
	"village": Color(0.6, 1.0, 0.6),
	"dungeon": Color(0.5, 0.7, 1.0),
	"depths": Color(0.8, 0.4, 0.9),
	"supermarket": Color(1.0, 1.0, 0.95),
	"warlord": Color(1.0, 0.55, 0.25),
	"apex": Color(1.0, 0.25, 0.2),
	"misty_docks": Color(0.45, 0.7, 0.9),
	"mason_vault": Color(0.85, 0.78, 0.58),
}

## Owning dungeon: player roster + departure hop target.
var dungeon: Node = null
## Issue #201: the theme of the level this station lives in,
## handed off by the dungeon before _ready (the linear successor
## rule is theme-keyed). "" = unknown (tooling) — linear mode
## stays off, exactly the legacy behavior.
var current_theme_id := ""
## The annex shell built by StationAnnex: provides floor, walls, roof, and
## the 4 lamp posts that apply_dressing tints.
var annex: StationAnnex = null
## Emitted (server) when a departure completes. The dungeon saves + hops.
signal departure_resolved(theme_id: String)

static var next_level_number: int = 1

## Seed for the upcoming level, rolled once by the server on station load so
## Save & Quit and the departure hop agree on it.
var departure_seed := 0

var _departing := false
## The armed departure destination (issue #201: the linear
## successor; issue #281: the rotation default in an
## axis-closed hub). The cab button / vault door completes
## the departure via departure_resolved.
var _depart_theme := ""
var _depart_requested := false
var _ring: MeshInstance3D
var _heal_pad: Area3D
var _heal_tick := 0.0
## Phase 5 dressing: platform lamps, per-theme prop sets.
var _lamps: Array = []
var _dressing: Node3D
## Issue #201 (spec section 5): the Mason's Vault hub door.
## Built only in linear mode; visible only while the vault gate
## is open — closed, there is no door, no sign, no trace.
var _vault_door: Node3D = null
## Walk-in elevator cab (Jesse 2026-10-27, linear hubs only):
## door state, panels, shapes, and the cab volume (station-local).
var _cab_doors_open := true
var _cab_door_panels: Array = []
var _cab_door_shapes: Array = []
var _cab_tween: Tween = null
const CAB_DOOR_TRAVEL := 1.12
const CAB_X_MIN := -3.0
const CAB_X_MAX := 0.0
const CAB_Z_MIN := -7.75
const CAB_Z_MAX := -5.3


## Issue #201 (P1 Slice 1): the Act 1 linear flow. The axis is
## open (Dungeon.act1_step >= 0) and this level is not Warlord's.
## (Issue #281: the spec section 10 interim board flow is gone —
## Warlord's hub has no departure; the clear is the exit.)
func _linear_mode() -> bool:
	return Dungeon.act1_step >= 0 and _current_theme() != "" \
		and _current_theme() != "warlord"


func _current_theme() -> String:
	if current_theme_id != "":
		return current_theme_id
	return Dungeon.next_theme_id


## Where the depart lever goes in linear mode: the current
## theme's successor in the six — or, inside the Vault, the
## successor the detour deferred (vault_return_theme).
func linear_destination() -> String:
	if not _linear_mode():
		return ""
	if _current_theme() == "mason_vault":
		return Dungeon.vault_return_theme
	return Dungeon.act1_successor(_current_theme())


## The cab button's prompt (issue #201 fork 2): the destination is
## named only here, at the moment of use. Reads the armed
## destination — the linear successor, the rotation default, or
## the Vault — whichever _ready/record_vault_entry armed.
func depart_prompt_text() -> String:
	if _depart_theme != "":
		return "Depart for " + theme_display_name(_depart_theme)
	return "{interact} — Press the button"


func _ready() -> void:
	add_to_group("station")
	randomize()
	if multiplayer.is_server():
		departure_seed = randi()
		_roll_vendor_stock()
	# Annex hall content only: no own floor/environment, lamps, player
	# spawning, or HUD — the dungeon and the annex shell provide those.
	# (Issue #2 Phase 5: the standalone station scene is gone.)
	_build_station_embedded()
	# Dress for the rotation default: THEME_ORDER directly, with
	# warlord swapped for the APEX ARENA on apex cycles (issue #5).
	var rot_idx := (next_level_number - 1) % Dungeon.THEME_ORDER.size()
	var rot_id: String = Dungeon.THEME_ORDER[rot_idx]
	var rot_cycle := int((next_level_number - 1) / Dungeon.THEME_ORDER.size()) + 1
	if Dungeon.is_apex_cycle(rot_cycle):
		rot_id = "apex"
	if _linear_mode():
		# Issue #201 (spec section 2): the hub keeps the CURRENT
		# level's own dressing in linear mode — re-dressing to the
		# departure theme is legacy-only.
		rot_id = _current_theme()
	apply_dressing(rot_id)
	if _linear_mode() and linear_destination() != "":
		# Issue #201 (spec section 2): no vote, no timer — the
		# cab departure is armed with the successor from the
		# start; the cab button completes it.
		_depart_theme = linear_destination()
		_departing = true
	elif not _linear_mode() and _current_theme() != "warlord" \
			and not Dungeon.revealed:
		# Issue #281: an axis-closed hub (legacy save) departs
		# by cab to the rotation default — the same theme the
		# dressing above resolved. Warlord's hub arms nothing
		# (the clear is the exit); a revealed run's departures
		# are retired.
		_depart_theme = rot_id
		_departing = true


func _process(delta: float) -> void:
	# Gold doorway-ring pulse (all peers, pure ambience).
	if _ring != null:
		var s := 1.0 + sin(Time.get_ticks_msec() / 300.0) * 0.04
		_ring.scale = Vector3(s, 1, s)
	# Heal pad (all peers, Jesse 2026-10-10 fix): each peer checks its OWN
	# player locally. The old server-only version couldn't see client bodies
	# in the server's physics space, so clients never got healed.
	_heal_tick -= delta
	if _heal_tick <= 0.0:
		_heal_tick = HEAL_TICK
		_process_heal_pad()
	# Issue #201 (spec section 5): the hub door exists exactly
	# while the gate is open (the static is the lan_sync mirror).
	if _vault_door != null:
		_vault_door.visible = Dungeon.vault_gate_open
	if not multiplayer.is_server():
		return
	_process_pending_vendor()


## Heal pad: every tick, living players on the pad get 15% max HP.
## Heal pad (Jesse 2026-10-10 fix): each peer checks its OWN player against
## the pad's local physics overlap. The old server-only loop used the
## server's get_overlapping_bodies(), which can't see client bodies, so
## clients never got healed. heal() is any_peer + call_local, so a direct
## local call is safe on all peers (co-op trust model).
func _process_heal_pad() -> void:
	if _heal_pad == null:
		return
	var me := _my_player()
	if me == null:
		return
	if not bool(me.get("alive")):
		return
	if float(me.get("hp")) >= float(me.get("max_hp")):
		return
	var on_pad := false
	for b in _heal_pad.get_overlapping_bodies():
		if b == me:
			on_pad = true
			break
	if not on_pad:
		return
	me.heal(heal_tick_amount(float(me.get("max_hp"))))


## Heal tick amount: 15% of max HP per 0.5s tick (~3.3s to full from empty).
static func heal_tick_amount(max_hp: float) -> float:
	return max_hp * 0.15


## Vendor buy price: 3x sell value, $50 floor (potions have fixed prices).
static func vendor_price(sell_value: int) -> int:
	return maxi(50, sell_value * 3)


## Pure purchase resolution (static for testability).
## Returns {ok, price, new_cash} or {ok:false, reason}.
static func resolve_purchase(cash: int, stock: Array, item_id: String) -> Dictionary:
	var price := -1
	for entry in stock:
		if str(entry.get("id")) == item_id:
			price = int(entry.get("price"))
			break
	if price < 0:
		return {"ok": false, "reason": "not_in_stock"}
	if cash < price:
		return {"ok": false, "reason": "broke", "price": price}
	return {"ok": true, "price": price, "new_cash": cash - price}


## Peer ids of living players.
func _living_peer_ids() -> Array:
	var out := []
	for n in get_tree().get_nodes_in_group("players"):
		var p := n as Node3D
		if p == null or not bool(p.get("alive")):
			continue
		out.append(int(p.get_multiplayer_authority()))
	return out


## Theme display name from its .tres (falls back to capitalized id).
static func theme_display_name(theme_id: String) -> String:
	var t = load("res://data/levels/theme_%s.tres" % theme_id)
	if t != null and str(t.get("display_name")) != "":
		return str(t.get("display_name"))
	# Issue #182: until P2 lands the vault's theme resource, the
	# name shows its proper name (the capitalize fallback would
	# read "Mason Vault"). The .tres wins the day it exists.
	if theme_id == "mason_vault":
		return "The Mason's Vault"
	return theme_id.capitalize()


func _roll_vendor_stock() -> void:
	vendor_stock = build_vendor_stock()
	rpc("sync_vendor_stock", vendor_stock)


## Pure stock builder (static for testability).
static func build_vendor_stock() -> Array:
	var stock: Array = VENDOR_POTIONS.duplicate(true)
	var pool: Array = []
	for id in ItemDB.items.keys():
		if id in VENDOR_POTION_IDS:
			continue
		var item: ItemData = ItemDB.items[id]
		if item == null:
			continue
		if bool(item.get("supermarket_loot")):
			continue
		# Issue #102 Phase 4: dock-economy goods are balance-isolated —
		# run cash ("gold") never buys them and they never convert to it.
		if bool(item.get("dock_good")):
			continue
		# Issue #113 Phase 3: starting gear is never purchasable.
		if bool(item.get("starting_gear")):
			continue
		if bool(item.get("meta_locked")) and not SaveManager.is_item_unlocked(id):
			continue
		pool.append(id)
	pool.shuffle()
	for i in mini(3, pool.size()):
		var item: ItemData = ItemDB.items[pool[i]]
		stock.append({"id": pool[i], "price": vendor_price(int(item.get("sell_value")))})
	return stock


## Sync vendor stock to every peer (also called for late joiners).
@rpc("any_peer", "call_local")
func sync_vendor_stock(stock: Array) -> void:
	vendor_stock = stock.duplicate(true)


## Buy a vendor item. Server validates stock + cash; mirrors buy_potion.
@rpc("any_peer", "call_local")
func buy_vendor_item(item_id: String) -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	var player := get_player_node(sender)
	if player == null or not bool(player.get("alive")):
		return
	var res := resolve_purchase(int(player.get("supermarket_cash")), vendor_stock, item_id)
	if not bool(res.get("ok")):
		if str(res.get("reason")) == "broke":
			player.rpc_id(sender, "on_buy_failed", int(res.get("price")))
		return
	player.set("supermarket_cash", int(res.get("new_cash")))
	# Issue #142: the purchase stays pending until the grant reports
	# its outcome (receive_item's report leg). The success tell fires
	# in report_claim; a grant that lands nothing refunds in full —
	# money never vanishes silently.
	_vendor_seq += 1
	_pending_vendor[_vendor_seq] = {"peer": sender, "item_id": item_id,
		"price": int(res.get("price")), "since": Time.get_ticks_msec() / 1000.0}
	player.rpc_id(sender, "receive_item", item_id, -1, str(get_path()), 1, _vendor_seq)


## Issue #142: the grant outcome for a vendor purchase (called by
## the buyer's own receive_item via the report leg). Success moves
## the on_bought tell here; failure refunds in full.
@rpc("any_peer", "call_local")
func report_claim(taken: int, tag: int = 0) -> void:
	if not multiplayer.is_server():
		return
	var rec: Dictionary = _pending_vendor.get(tag, {})
	if rec.is_empty():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	if int(rec.get("peer", -1)) != sender:
		return
	_pending_vendor.erase(tag)
	if taken >= 1:
		var player := get_player_node(sender)
		if player != null:
			player.rpc_id(sender, "on_bought", str(rec.get("item_id", "")), int(rec.get("price", 0)))
	else:
		_refund_vendor(sender, rec)


## Issue #142: refund a vendor purchase whose grant landed nothing
## (or whose outcome never arrived — _process_pending_vendor).
func _refund_vendor(peer: int, rec: Dictionary) -> void:
	var player := get_player_node(peer)
	if player == null:
		return
	player.set("supermarket_cash", int(player.get("supermarket_cash")) + int(rec.get("price", 0)))
	if peer == multiplayer.get_unique_id() or multiplayer.get_peers().has(peer):
		player.rpc_id(peer, "on_buy_refunded", int(rec.get("price", 0)))


## Issue #142: vendor purchases with no outcome after the timeout
## refund by default.
func _process_pending_vendor() -> void:
	if not multiplayer.is_server() or _pending_vendor.is_empty():
		return
	var now := Time.get_ticks_msec() / 1000.0
	for tag in _pending_vendor.keys():
		var rec: Dictionary = _pending_vendor[tag]
		if now - float(rec.get("since", now)) > 3.0:
			_pending_vendor.erase(tag)
			_refund_vendor(int(rec.get("peer", 0)), rec)


## Is a station-local point inside the cab volume?
func _point_in_cab(local: Vector3) -> bool:
	return local.x >= CAB_X_MIN and local.x <= CAB_X_MAX \
		and local.z >= CAB_Z_MIN and local.z <= CAB_Z_MAX \
		and local.y >= -0.5 and local.y <= 3.1


## Living players (peer ids) currently outside the cab.
func _living_outside_cab(living: Array) -> Array:
	var out := []
	for n in get_tree().get_nodes_in_group("players"):
		var p := n as Node3D
		if p == null or not bool(p.get("alive")):
			continue
		var pid := int(p.get_multiplayer_authority())
		if not pid in living:
			continue
		if not _point_in_cab(to_local(p.global_position)):
			out.append(pid)
	return out


## Record a cab-button press from a peer. Pure logic (no RPC):
## the lever's validations plus Jesse's cab rule (2026-10-27)
## — every living player must be inside the cab.
## outside_override lets tests drive the rule without a scene
## tree of players. Returns {"ok": bool, ...}.
func record_cab_depart(peer_id: int, living_override: Array = [], outside_override: Variant = null) -> Dictionary:
	# Issue #281: the cab is the only vehicle. At Warlord's the
	# button stays inert (Jesse 2026-10-28: the way out is the
	# clear, never a ride); a revealed run has no departures.
	if _current_theme() == "warlord" or Dungeon.revealed:
		return {"ok": false, "reason": "not_linear"}
	if not _departing or _depart_requested:
		return {"ok": false, "reason": "not_ready"}
	var living := living_override if not living_override.is_empty() else _living_peer_ids()
	if not peer_id in living:
		return {"ok": false, "reason": "not_living"}
	var outside: Array = outside_override if outside_override != null else _living_outside_cab(living)
	if not outside.is_empty():
		return {"ok": false, "reason": "not_all_inside", "outside": outside}
	_depart_requested = true
	return {"ok": true}


## Record a Vault-door use from a peer. Pure logic (no RPC): the
## request_vault_entry RPC wrapper handles networking. Linear
## mode only, gate open only, one departure in flight at most.
## On success the deferred successor is recorded and the door
## resolves a mason_vault departure through the identical chain
## (door close -> departure_resolved) the lever uses.
func record_vault_entry(peer_id: int, living_override: Array = []) -> Dictionary:
	if not _linear_mode():
		return {"ok": false, "reason": "not_linear"}
	if not Dungeon.vault_gate_open:
		return {"ok": false, "reason": "gate_closed"}
	if _depart_requested or _current_theme() == "mason_vault":
		return {"ok": false, "reason": "not_ready"}
	var living := living_override if not living_override.is_empty() else _living_peer_ids()
	if not peer_id in living:
		return {"ok": false, "reason": "not_living"}
	# Issue #201 (spec section 5): boarding to the Vault records
	# the successor the party is deferring; the Vault's own
	# departure goes there (see linear_destination).
	Dungeon.vault_return_theme = Dungeon.act1_successor(_current_theme())
	_depart_theme = "mason_vault"
	_depart_requested = true
	return {"ok": true}


## Vault door used in the hub. Server validates; any living
## player may use it (the lever pattern).
@rpc("any_peer", "call_local")
func request_vault_entry() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	var res: Dictionary = record_vault_entry(sender)
	if not bool(res.get("ok", false)):
		return
	_begin_departure_close()


## Cab button pressed (Jesse 2026-10-27). Server validates;
## on success the cab doors close and the departure resolves
## through the same chain the lever uses. A press with
## someone still outside tells the presser — never a
## silent no-op.
@rpc("any_peer", "call_local")
func request_cab_depart() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	var res: Dictionary = record_cab_depart(sender)
	if not bool(res.get("ok", false)):
		if str(res.get("reason", "")) == "not_all_inside":
			rpc_id(sender, "cab_wait_notice")
		return
	AudioManager.sfx("board_chime")
	_begin_cab_departure_close()


## Presser feedback for a blocked cab press (server -> presser).
@rpc("any_peer", "call_local")
func cab_wait_notice() -> void:
	var hud := get_tree().get_first_node_in_group("hud")
	if hud != null and hud.has_method("announce"):
		hud.announce("Everyone in the elevator")


## Button accepted: close the cab doors, wait out the 2s
## door-close window, then complete the departure.
func _begin_cab_departure_close() -> void:
	_apply_cab_close()
	await get_tree().create_timer(DEPART_CLOSE_TIME).timeout
	_complete_departure()


## Cab door-close half of the departure (split out so tests
## can drive the door state without the 2s timer).
func _apply_cab_close() -> void:
	set_cab_doors(false)


## Departure accepted (vault door): wait out the 2s window,
## then complete the departure and hand off to the dungeon's
## hop chain.
func _begin_departure_close() -> void:
	_apply_depart_close()
	await get_tree().create_timer(DEPART_CLOSE_TIME).timeout
	_complete_departure()


## Door-close half of the departure (split out so tests can drive the door
## state without the 2s timer). Issue #281: the lobby is gone —
## nothing closes here; the wait in _begin_departure_close is the
## whole beat.
func _apply_depart_close() -> void:
	pass


## Doors are shut: lock up, resolve the departure. The dungeon
## saves and hops to the elevator cab.
## Split out so tests can drive completion without the 2s timer.
func _complete_departure() -> void:
	AudioManager.sfx("door_lock")
	departure_resolved.emit(_depart_theme)


# --- Players (the dungeon owns spawning; the station only looks players up) ---


func get_player_node(peer_id: int) -> Node:
	# The dungeon owns players — delegate to it.
	if dungeon != null and dungeon.has_method("get_player_node"):
		return dungeon.get_player_node(peer_id)
	return null


func _my_player() -> Player:
	for n in get_tree().get_nodes_in_group("players"):
		var p := n as Player
		if p != null and p.get_multiplayer_authority() == multiplayer.get_unique_id():
			return p
	return null


# --- Station construction (static shell; all procedural meshes) ---

func _mat(c: Color, emission: Color = Color(0, 0, 0, 1), energy: float = 0.0) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	if energy > 0.0:
		m.emission_enabled = true
		m.emission = emission
		m.emission_energy_multiplier = energy
	return m


func _box(parent: Node3D, size: Vector3, pos: Vector3, mat: Material) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = size
	bm.material = mat
	mi.mesh = bm
	mi.position = pos
	parent.add_child(mi)
	return mi


## Invisible physics slab so players can actually stand in the station.
func _static_box(size: Vector3, pos: Vector3) -> void:
	var body := StaticBody3D.new()
	body.collision_layer = 1
	body.collision_mask = 0
	var cs := CollisionShape3D.new()
	var shape := BoxShape3D.new()
	shape.size = size
	cs.shape = shape
	body.position = pos
	body.add_child(cs)
	add_child(body)


func _cyl(parent: Node3D, r_top: float, r_bot: float, h: float, pos: Vector3, mat: Material) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var cm := CylinderMesh.new()
	cm.top_radius = r_top
	cm.bottom_radius = r_bot
	cm.height = h
	cm.material = mat
	mi.mesh = cm
	mi.position = pos
	parent.add_child(mi)
	return mi


## Annex-hall content layout (issue #2 Phase 2): elevator bank along
## the north side, vendor east, heal pad
## west. All coordinates are local to the station node, which the dungeon
## places at the hall center. No floor/environment/lamps/Players of its own
## — the annex shell and the dungeon provide those.
func _build_station_embedded() -> void:
	var dark := _mat(Color(0.16, 0.15, 0.17))
	var steel := _mat(Color(0.35, 0.36, 0.40))
	var lamp_glow := _mat(Color(1.0, 0.85, 0.55), Color(1.0, 0.75, 0.40), 3.0)
	var heal_glow := _mat(Color(0.25, 0.95, 0.45), Color(0.20, 0.90, 0.40), 2.0)
	var ring_gold := _mat(Color(1.0, 0.80, 0.30), Color(1.0, 0.70, 0.20), 1.8)

	# North strip. Legacy: two steel rails + wooden sleepers.
	# Issue #201 (spec section 4): a plain elevator bank stands
	# in an unadorned wall where the tracks were. Issue #281:
	# every hub — the rails/sleepers dressing is gone.
	_build_elevator_bank()

	# Gold pulse ring at the cab doorway — pure ambience.
	_ring = MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = 2.2
	torus.outer_radius = 2.5
	torus.material = ring_gold
	_ring.mesh = torus
	# Issue #239: the ring sits at the cab doorway, centered on
	# the cab with its north arc at the threshold (issue #281:
	# the lobby doorway spot is gone with the lobby).
	_ring.position = Vector3(-1.5, 0.06, -3.6)
	add_child(_ring)
	# Heal pad (Phase 4): glowing green disc + REST sign + heal trigger.
	_cyl(self, 2.0, 2.0, 0.10, Vector3(-9.5, 0.06, 3.5), heal_glow)
	var rest_label := Label3D.new()
	rest_label.text = "REST"
	rest_label.font_size = 72
	rest_label.modulate = Color(0.45, 1.0, 0.55)
	rest_label.outline_size = 10
	rest_label.position = Vector3(-9.5, 2.4, 3.5)
	rest_label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	add_child(rest_label)
	var pad := Area3D.new()
	pad.name = "HealPad"
	pad.collision_layer = 0
	pad.collision_mask = 1 # players (default layer 1)
	pad.position = Vector3(-9.5, 1.0, 3.5)
	var pcs := CollisionShape3D.new()
	var pcyl := CylinderShape3D.new()
	pcyl.radius = HEAL_RADIUS
	pcyl.height = 3.0
	pcs.shape = pcyl
	pad.add_child(pcs)
	add_child(pad)
	_heal_pad = pad

	# Vendor stall (Phase 4): E-interact opens the vendor panel.
	var stall := VendorStallScript.new()
	stall.name = "VendorStall"
	stall.position = Vector3(10, 0, -0.5)
	add_child(stall)

	# Relic Vault locker (issue #6 Phase 2): E-interact opens the vault panel.
	var vault := RelicVaultScript.new()
	vault.name = "RelicVault"
	vault.position = Vector3(-10, 0, -0.5)
	add_child(vault)

	# Issue #201 (spec section 5): Mason's Vault hub door — a
	# plain, unsigned door in the hub's north wall, present only
	# while the gate is open (visibility follows the verdict in
	# _process; the player's interact scan skips invisible nodes,
	# so a closed gate leaves no trace at all).
	if _linear_mode():
		var vdoor := VaultDoorScript.new()
		vdoor.name = "VaultDoor"
		vdoor.position = Vector3(-6, 0, -6.5)
		vdoor.visible = Dungeon.vault_gate_open
		add_child(vdoor)
		_vault_door = vdoor

	# Bounty board (issue #7 Phase 2): E-interact opens the bounty panel.
	var bounty_board := BountyBoardScript.new()
	bounty_board.name = "BountyBoard"
	bounty_board.position = Vector3(3.2, 0, 4.2)
	add_child(bounty_board)

	# Per-theme dressing props (Phase 5); only the active set is visible.
	_build_dressing()


## Issue #201 (spec section 4): the Act 1 north strip — a plain bank
## of closed doors in an unadorned wall panel, where the tracks were.
## No signage, no text, no theme tint: three identical door pairs with
## a small indicator lamp each. Visual only, like the tracks were.
## Jesse 2026-10-27: in a linear hub the middle pair is a real
## walk-in cab whose button departs (see _build_cab).
func _build_elevator_bank() -> void:
	var bank := Node3D.new()
	bank.name = "ElevatorBank"
	add_child(bank)
	var panel_mat := _mat(Color(0.44, 0.42, 0.46))
	var steel := _mat(Color(0.58, 0.59, 0.62))
	var dark := _mat(Color(0.22, 0.21, 0.24))
	var lamp_glow := _mat(Color(1.0, 0.75, 0.35), Color(1.0, 0.62, 0.22), 2.0)
	# The unadorned wall panel spanning the strip.
	_box(bank, Vector3(15.0, 3.4, 0.4), Vector3(-1.5, 1.7, -5.55), panel_mat)
	for dx in [-6.5, -1.5, 3.5]:
		# Frame + indicator lamp for every pair.
		_box(bank, Vector3(2.7, 2.95, 0.14), Vector3(dx, 1.475, -5.32), dark)
		_box(bank, Vector3(0.18, 0.18, 0.06), Vector3(dx, 3.12, -5.28), lamp_glow)
		# Closed slabs — except the middle pair, whose doors
		# are the walk-in cab's real sliding doors.
		if dx == -1.5:
			continue
		_box(bank, Vector3(1.16, 2.75, 0.10), Vector3(dx - 0.60, 1.375, -5.26), steel)
		_box(bank, Vector3(1.16, 2.75, 0.10), Vector3(dx + 0.60, 1.375, -5.26), steel)
	_build_cab(bank)


## One cab solid: a collision shape on the given body plus an
## optional visual box (null material = collision only).
func _cab_solid(body: StaticBody3D, size: Vector3, pos: Vector3, mat: Material, visual_parent: Node) -> void:
	var shape := CollisionShape3D.new()
	var bs := BoxShape3D.new()
	bs.size = size
	shape.shape = bs
	shape.position = pos
	body.add_child(shape)
	if mat != null:
		_box(visual_parent, size, pos, mat)


## The walk-in cab behind the bank's middle pair (Jesse
## 2026-10-27): a plain car whose sliding doors stand open,
## panel collision so the fake pairs stay solid, and the
## button that departs (issue #281: every hub). At
## Warlord's the button is unarmed furniture (Jesse
## 2026-10-28). No text anywhere (the bank's no-signage
## rule stands; the button's prompt is dynamic, at the
## moment of use).
func _build_cab(bank: Node3D) -> void:
	var cab := Node3D.new()
	cab.name = "ElevatorCab"
	bank.add_child(cab)
	var wall_mat := _mat(Color(0.50, 0.48, 0.52))
	var trim := _mat(Color(0.58, 0.59, 0.62))
	var glow := _mat(Color(1.0, 0.85, 0.55), Color(1.0, 0.78, 0.45), 1.4)
	var body := StaticBody3D.new()
	body.name = "CabBody"
	cab.add_child(body)
	# Car walls: interior x [CAB_X_MIN, CAB_X_MAX], back wall
	# at CAB_Z_MIN (station-local).
	_cab_solid(body, Vector3(0.15, 2.95, 2.55), Vector3(CAB_X_MIN + 0.075, 1.475, -6.56), wall_mat, cab)
	_cab_solid(body, Vector3(0.15, 2.95, 2.55), Vector3(CAB_X_MAX - 0.075, 1.475, -6.56), wall_mat, cab)
	_cab_solid(body, Vector3(3.15, 2.95, 0.15), Vector3(-1.5, 1.475, CAB_Z_MIN - 0.075), wall_mat, cab)
	# Ceiling + light strip (visual only).
	_box(cab, Vector3(3.15, 0.15, 2.7), Vector3(-1.5, 3.02, -6.56), wall_mat)
	_box(cab, Vector3(1.6, 0.06, 0.3), Vector3(-1.5, 2.93, -6.56), glow)
	# Bank panel collision either side of the doorway (the
	# panel run is x [-9, 6]; the doorway is [-2.85, -0.15]).
	_cab_solid(body, Vector3(6.15, 3.4, 0.4), Vector3(-5.925, 1.7, -5.55), null, cab)
	_cab_solid(body, Vector3(6.15, 3.4, 0.4), Vector3(2.925, 1.7, -5.55), null, cab)
	# Sliding doors: two steel panels that stand open.
	_cab_doors_open = true
	for side in [-1.0, 1.0]:
		var door := Node3D.new()
		door.name = "CabDoorL" if side < 0.0 else "CabDoorR"
		door.position = Vector3(-1.5 + side * (0.60 + CAB_DOOR_TRAVEL), 0, 0)
		door.set_meta("closed_x", -1.5 + side * 0.60)
		door.set_meta("open_x", -1.5 + side * (0.60 + CAB_DOOR_TRAVEL))
		cab.add_child(door)
		var panel := MeshInstance3D.new()
		var pm := BoxMesh.new()
		pm.size = Vector3(1.16, 2.75, 0.10)
		pm.material = trim
		panel.mesh = pm
		panel.position = Vector3(0, 1.375, -5.26)
		door.add_child(panel)
		var dbody := StaticBody3D.new()
		door.add_child(dbody)
		var shape := CollisionShape3D.new()
		var bs := BoxShape3D.new()
		bs.size = Vector3(1.16, 2.75, 0.3)
		shape.shape = bs
		shape.position = Vector3(0, 1.375, -5.26)
		shape.disabled = true  # doors stand open
		dbody.add_child(shape)
		_cab_door_panels.append(door)
		_cab_door_shapes.append(shape)
	# The button on the right interior wall, by the door.
	# Armed only where the button departs (linear hubs); at
	# Warlord's it is furniture — set before add_child so the
	# button's _ready keeps it out of the interact scan.
	var button = CabButtonScript.new()
	button.set("depart_armed", _linear_mode())
	button.position = Vector3(-0.32, 1.25, -5.95)
	cab.add_child(button)
	# NOTE (Phase 1 naming gotcha): .name AFTER add_child.
	button.name = "CabButton"


## Cab door state (mirrors the lobby doors' trio): the server
## sets state through set_cab_doors -> _rpc_cab_doors (all
## peers) -> _apply_cab_doors (tween locally, snap off-tree).
func set_cab_doors(open: bool) -> void:
	rpc("_rpc_cab_doors", open)


@rpc("any_peer", "call_local")
func _rpc_cab_doors(open: bool) -> void:
	_apply_cab_doors(open)


func _apply_cab_doors(open: bool) -> void:
	if _cab_doors_open == open:
		return
	_cab_doors_open = open
	AudioManager.sfx("door_open" if open else "door_close")
	if _cab_tween != null and _cab_tween.is_valid():
		_cab_tween.kill()
	_cab_tween = null
	for i in _cab_door_panels.size():
		var door := _cab_door_panels[i] as Node3D
		var shape := _cab_door_shapes[i] as CollisionShape3D
		var tx: float = float(door.get_meta("open_x" if open else "closed_x"))
		if is_inside_tree():
			if _cab_tween == null:
				_cab_tween = create_tween().set_parallel()
			_cab_tween.tween_property(door, "position:x", tx, 1.2)
		else:
			door.position.x = tx
		shape.set_deferred("disabled", open)


## Dress the station for a theme: tint the lamps, show that
## theme's prop set. Unknown ids fall back to village. Called on
## load (the current level's theme in linear mode, else the
## rotation default).
func apply_dressing(theme_id: String) -> void:
	# The apex arena (issue #5) and misty docks (issue #102) are board
	# destinations, not THEME_ORDER entries — allow them explicitly.
	# Unknown ids fall back to village.
	var tid := theme_id if (theme_id in Dungeon.THEME_ORDER or theme_id == "apex" or theme_id == "misty_docks") else "village"
	var tint: Color = DRESSING_LAMPS.get(tid, Color.WHITE)
	# The station lives in the annex hall: tint the annex shell's lamps.
	var lamp_list: Array = annex.lamps if annex != null else _lamps
	for lamp in lamp_list:
		(lamp as OmniLight3D).light_color = tint
	if _dressing != null:
		for child in _dressing.get_children():
			child.visible = (child.name == tid)


## Prop set builder: one Node3D per theme under Dressing. All procedural,
## a few boxes each — no new textures. Hall coordinates (issue #2).
func _build_dressing() -> void:
	_dressing = Node3D.new()
	_dressing.name = "Dressing"
	add_child(_dressing)
	_dressing_props_embedded()


## Hall prop coordinates (issue #2): all props sit
## on the hall floor (y=0) along the south strip and corners, clear of the
## train (north strip), board, vendor, and heal pad.
func _dressing_props_embedded() -> void:
	var hay := _mat(Color(0.85, 0.70, 0.40))
	var leaf := _mat(Color(0.30, 0.55, 0.28))
	var trunk_m := _mat(Color(0.40, 0.28, 0.16))
	var torch_tip := _mat(Color(1.0, 0.55, 0.15), Color(1.0, 0.45, 0.10), 3.0)
	var chain_m := _mat(Color(0.18, 0.18, 0.20))
	var rock := _mat(Color(0.30, 0.28, 0.34))
	var crystal := _mat(Color(0.55, 0.30, 0.85), Color(0.45, 0.20, 0.80), 2.5)
	var crate_r := _mat(Color(0.75, 0.25, 0.20))
	var crate_b := _mat(Color(0.20, 0.40, 0.75))
	var crate_y := _mat(Color(0.85, 0.75, 0.25))
	var cart_m := _mat(Color(0.55, 0.58, 0.62))
	var banner_m := _mat(Color(0.70, 0.12, 0.12))
	var steel_dark := _mat(Color(0.25, 0.25, 0.28))

	# village: hay bales + a low-poly tree (SE corner / SW corner).
	var v := Node3D.new()
	v.name = "village"
	_dressing.add_child(v)
	_box(v, Vector3(0.9, 0.9, 0.9), Vector3(10.8, 0.45, 5.8), hay)
	_box(v, Vector3(0.9, 0.9, 0.9), Vector3(9.7, 0.45, 5.9), hay)
	_box(v, Vector3(0.9, 0.9, 0.9), Vector3(10.3, 1.32, 5.8), hay)
	_cyl(v, 0.18, 0.24, 1.6, Vector3(-11.0, 0.8, 5.8), trunk_m)
	_box(v, Vector3(1.6, 1.4, 1.6), Vector3(-11.0, 2.2, 5.8), leaf)

	# dungeon: torch posts flanking the south strip.
	var d := Node3D.new()
	d.name = "dungeon"
	_dressing.add_child(d)
	for tx in [11.0, -11.0]:
		_box(d, Vector3(0.14, 1.8, 0.14), Vector3(tx, 0.9, 5.8), trunk_m)
		_box(d, Vector3(0.30, 0.22, 0.30), Vector3(tx, 1.9, 5.8), torch_tip)

	# depths: crystal clusters on rock bases (both south corners).
	var de := Node3D.new()
	de.name = "depths"
	_dressing.add_child(de)
	for cx in [11.0, -11.0]:
		_box(de, Vector3(1.4, 0.5, 1.4), Vector3(cx, 0.25, 5.8), rock)
		var c1 := _box(de, Vector3(0.35, 1.1, 0.35), Vector3(cx - 0.2, 1.0, 5.8), crystal)
		c1.rotation.z = 0.18
		var c2 := _box(de, Vector3(0.30, 0.8, 0.30), Vector3(cx + 0.3, 0.85, 5.6), crystal)
		c2.rotation.z = -0.22

	# supermarket: product crates + a shopping cart.
	var s := Node3D.new()
	s.name = "supermarket"
	_dressing.add_child(s)
	_box(s, Vector3(1.0, 1.0, 1.0), Vector3(11.0, 0.5, 5.8), crate_r)
	_box(s, Vector3(1.0, 1.0, 1.0), Vector3(9.8, 0.5, 5.9), crate_b)
	_box(s, Vector3(1.0, 1.0, 1.0), Vector3(10.5, 1.5, 5.8), crate_y)
	_box(s, Vector3(1.2, 0.7, 0.8), Vector3(-10.5, 0.55, 5.5), cart_m)
	for wx in [-10.85, -10.15]:
		for wz in [5.25, 5.75]:
			var wheel := _cyl(s, 0.12, 0.12, 0.08, Vector3(wx, 0.12, wz), chain_m)
			wheel.rotation_degrees.x = 90.0
	var handle := _box(s, Vector3(0.08, 0.08, 0.9), Vector3(-9.85, 1.0, 5.5), chain_m)
	handle.rotation_degrees.z = -25.0

	# warlord: war banners + a weapon rack.
	var w := Node3D.new()
	w.name = "warlord"
	_dressing.add_child(w)
	for bx in [11.3, -11.3]:
		_box(w, Vector3(0.14, 2.8, 0.14), Vector3(bx, 1.4, 5.5), trunk_m)
		_box(w, Vector3(0.80, 1.5, 0.06), Vector3(bx, 1.9, 5.5), banner_m)
	_box(w, Vector3(0.14, 1.4, 0.14), Vector3(4.5, 0.7, -6.3), trunk_m)
	_box(w, Vector3(0.14, 1.4, 0.14), Vector3(5.5, 0.7, -6.3), trunk_m)
	_box(w, Vector3(1.3, 0.12, 0.12), Vector3(5.0, 1.3, -6.3), trunk_m)
	var ews1 := _box(w, Vector3(0.10, 1.2, 0.10), Vector3(5.0, 0.75, -6.25), steel_dark)
	ews1.rotation_degrees.z = 28.0
	var ews2 := _box(w, Vector3(0.10, 1.2, 0.10), Vector3(5.0, 0.75, -6.25), steel_dark)
	ews2.rotation_degrees.z = -28.0

	# apex: crimson war banners + braziers flanking the south strip.
	var a := Node3D.new()
	a.name = "apex"
	_dressing.add_child(a)
	var ember := _mat(Color(1.0, 0.35, 0.1), Color(1.0, 0.3, 0.08), 2.5)
	for bx in [11.3, -11.3]:
		_box(a, Vector3(0.14, 2.8, 0.14), Vector3(bx, 1.4, 5.5), steel_dark)
		_box(a, Vector3(0.80, 1.5, 0.06), Vector3(bx, 1.9, 5.5), banner_m)
		# Brazier: iron bowl on a stand with an ember glow.
		_cyl(a, 0.35, 0.25, 0.25, Vector3(bx * 0.85, 0.9, 5.6), steel_dark)
		_box(a, Vector3(0.12, 0.9, 0.12), Vector3(bx * 0.85, 0.45, 5.6), steel_dark)
		_box(a, Vector3(0.30, 0.18, 0.30), Vector3(bx * 0.85, 1.08, 5.6), ember)

	# misty_docks (issue #102): dock lantern posts + crates + a rope coil.
	var md := Node3D.new()
	md.name = "misty_docks"
	_dressing.add_child(md)
	var lamp_glow := _mat(Color(1.0, 0.75, 0.35), Color(1.0, 0.6, 0.25), 2.5)
	for lx in [11.0, -11.0]:
		_box(md, Vector3(0.14, 2.2, 0.14), Vector3(lx, 1.1, 5.8), trunk_m)
		_box(md, Vector3(0.5, 0.08, 0.08), Vector3(lx, 2.2, 5.8), trunk_m)
		_box(md, Vector3(0.28, 0.34, 0.28), Vector3(lx + 0.22, 1.95, 5.8), lamp_glow)
	_box(md, Vector3(1.0, 1.0, 1.0), Vector3(9.8, 0.5, 5.9), crate_b)
	_box(md, Vector3(1.0, 1.0, 1.0), Vector3(-9.8, 0.5, 5.9), crate_r)
	_cyl(md, 0.45, 0.35, 0.18, Vector3(10.6, 0.18, 5.2), chain_m)


## Save the multiplayer run from the station (host only).
## Mirrors Dungeon.save_multiplayer_run but synchronous — the station has
## all player nodes locally, so no RPC round-trip is needed.
func save_multiplayer_run(theme_id: String, level_number: int, level_seed: int) -> void:
	if not multiplayer.is_server():
		return
	# Issue #70: LAN has no saves.
	if NetworkManager.transport == NetworkManager.Transport.LAN:
		return
	var roster: Array = []
	var my_sid := SteamManager.steam_id if SteamManager.initialized else multiplayer.get_unique_id()
	for n in get_tree().get_nodes_in_group("players"):
		var sid := int(n.get("steam_id")) if n.get("steam_id") != null else my_sid
		roster.append({
			"steam_id": sid,
			"player_name": NetworkManager.member_name(sid),
			"class_id": str(n.get("class_id")),
			"player_state": n.get_state(),
			"rts_faction": -1,
			"is_host": sid == my_sid,
		})
	# Issue #111 PF Phase 2: loaded-dict-first (the _save_base pattern,
	# mirroring Dungeon.save_multiplayer_run) — unknown top-level keys
	# survive this write-back; roster entries gain the previous entry's
	# unknown keys by steam_id (fresh fields win).
	# Issue #112: carry absent roster members forward by Steam64 before
	# the key merge, matching the dungeon path's post-M-4 behavior.
	# Carried entries are already complete, so the merge is a no-op for
	# them and their saved entries survive verbatim.
	var base: Dictionary = SaveManager.load_run(SaveManager.MODE_MP,
		NetworkManager.active_run_slot).duplicate(true)
	roster = Dungeon.carry_forward_roster(roster, base.get("roster", []))
	var prev_by_sid := {}
	for e in base.get("roster", []):
		prev_by_sid[int((e as Dictionary).get("steam_id", 0))] = e
	for entry in roster:
		var prev_e: Dictionary = prev_by_sid.get(int(entry.get("steam_id", 0)), {})
		for k in prev_e.keys():
			if not entry.has(k):
				entry[k] = prev_e[k]
	base["theme_id"] = theme_id
	base["level_number"] = level_number
	base["seed"] = level_seed
	base["is_multiplayer"] = true
	base["at_station"] = true
	base["host_difficulty"] = NetworkManager.host_difficulty
	base["host_loot_mult"] = NetworkManager.host_loot_mult
	var lobby: Dictionary = (base.get("lobby", {}) as Dictionary).duplicate(true)
	# Findings #3: the host's chosen cap, not the hard max
	# (see dungeon.gd's stamp note).
	lobby["max_players"] = NetworkManager.lobby_player_cap
	lobby["lobby_name"] = ("%s's Dungeon" % SteamManager.persona_name) \
		if SteamManager.initialized else "Dungeon"
	# Issue #110 (M-5) parity with the dungeon producer: persist the
	# lobby visibility so station saves don't drop it.
	lobby["visibility"] = NetworkManager.lobby_visibility
	base["lobby"] = lobby
	base["roster"] = roster
	SaveManager.save_run(base, SaveManager.MODE_MP, NetworkManager.active_run_slot)
