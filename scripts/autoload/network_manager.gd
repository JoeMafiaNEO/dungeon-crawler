extends Node
## Steam P2P lobby hosting / joining built on SteamMultiplayerPeer.
## No dedicated servers: the lobby host is the game server.

signal lobby_list_updated(lobbies: Array) # Array of Dictionaries {id, name, players, max_players}
signal lobby_created_success
signal continue_staging_ready
signal lobby_join_succeeded
signal lobby_members_changed
signal lobby_ready_changed
signal connection_failed(reason: String)
## Issue #133: the session ended underneath a connected CLIENT (the
## host process died or left mid-run). Emitted exactly once per session
## by _note_session_lost; the in-world HUD and the lobby-phase main
## menu each present it and run the shared leave_lobby() teardown.
signal session_lost
## Issue #138 Phase 2: a transition payload named a baked-scene
## content hash this build does not ship (version skew). Presented
## by the main menu (lobby phase) and the HUD (in-world), mirroring
## session_lost; the loading peer does NOT change scene.
signal baked_version_mismatch(message: String)
## Issue #266: a Warlord map failed validation on receipt or load
## (tampered bytes, unknown version, or a hash mismatch). Presented
## by the main menu, mirroring baked_version_mismatch; the loading
## peer does NOT change scene.
signal warlord_map_rejected(message: String)
## Issue #312 (ASCEND P2): the server broadcast a new vote
## snapshot (open, voted peer ids, living peer ids, initiator).
## The HUD renders the banner from it; emitted locally on every
## peer by client_ascend_vote_state.
signal ascend_vote_changed(open: bool, votes: Array, living: Array, initiator: int)
## Issue #312 (ASCEND P2): a refusal that must reach the
## pressing player's ears (vote refused / local execute refused).
signal ascend_refusal_spoken(reason: String)
## Issue #312 (ASCEND P2): this peer just executed its own
## ascend — the HUD refreshes its ascension indicator.
signal ascend_execution_done

const GAME_TAG := "dungeon-crawler"
const MAX_PLAYERS := 12
const LAN_PORT := 7777

## Issue #70: transport enum — STEAM (default) or LAN (ENet).
enum Transport { STEAM, LAN }
var transport: Transport = Transport.STEAM
## LAN: cosmetic player name (entered on join, never verified).
var lan_player_name: String = ""
## LAN: peer IDs mapped to cosmetic names (host tracks these).
var lan_names: Dictionary = {}

var peer: MultiplayerPeer
var lobby_id: int = 0
var is_host: bool = false
## Host-configurable game settings (synced to clients via lobby data).
var host_difficulty: float = 1.0
var host_loot_mult: float = 1.0
## Advanced mode multipliers (Jesse 2026-10-11 host rework).
var adv_mob_hp_mult: float = 1.0
var adv_mob_dmg_mult: float = 1.0
var adv_mob_max_spawn: int = 12
var adv_boss_hp_mult: float = 1.0
var adv_boss_dmg_mult: float = 1.0
var adv_wave_credits_mult: float = 1.0
var host_difficulty_preset: String = "normal"  # easy, normal, hard, advanced
## Custom loot rarity distribution (percentages, must sum to 100).
## Empty = default distribution.
var custom_rarity: Dictionary = {}
## Lobby settings.
var lobby_password: String = ""
var lobby_visibility: String = "public"  # public, friends, private
var lobby_player_cap: int = 4
## Allow strangers to join a continued save (fresh level-1 characters).
var lobby_open_roster: bool = false
## Issue #290 (spec §10): "fresh builds only" host option — a
## PvP host can require builds created in-session instead of
## a ported solo build. Published to Steam lobby data like
## the other host options; the server refuses a ported build
## at join with a named message.
var host_fresh_builds_only: bool = false
## Issue #266: Warlord Standalone hosting. host_mode selects the
## hosted game ("dungeon" default / "warlord"); a warlord lobby
## carries the picked map (canonical JSON + its hash) and the
## faction/AI-fill choices, published to Steam lobby data in
## _on_lobby_created. Standalone matches write no run save, so
## there is deliberately NO new SaveManager mode constant.
var host_mode: String = "dungeon"  # dungeon, warlord
var warlord_map_name: String = "standard"
var warlord_map_json: String = ""
var warlord_map_hash: String = ""
var warlord_faction_count: int = 4:
	set(value):
		warlord_faction_count = value
		if not _warlord_slots_syncing:
			_rebuild_warlord_slots_from_legacy()
var warlord_ai_fill: bool = true:
	set(value):
		warlord_ai_fill = value
		if not _warlord_slots_syncing:
			_rebuild_warlord_slots_from_legacy()
## Issue #315 (PvAI P1): the Warlord slot table — the source of
## truth the two vars above are DERIVED from (count = non-closed
## slots, fill = any AI slot; the setters on those vars rebuild
## the table from a legacy count/fill pair, so the editor's
## count/fill writes and the table can never disagree). 12 slots,
## each {"type": "human"|"ai"|"closed", "difficulty": tier name,
## "team": 0..4}. Slot 0 is the host's — Human, locked. The
## initial table reproduces the legacy default exactly: 1 Human
## + 3 AI at NORMAL + 8 closed == 4 factions, AI fill on.
## Difficulty tiers apply in P2; the team field lands in P3
## (0 = "—", free-for-all: every faction its own team; 1..4 =
## shared team numbers). Slot editing is host-phase only (the
## menu's Factions tab); clients receive the table via lobby
## data + the launch RPC and show it read-only.
const WARLORD_SLOT_COUNT := 12
const WARLORD_DIFFICULTIES: Array[String] = ["EASY", "NORMAL", "HARD", "EXTREME"]
var warlord_slots: Array = default_warlord_slots()
var _warlord_slots_syncing := false


## Issue #315: the default slot table — today's default match
## (host + 3 AI-filled factions) expressed per-slot.
static func default_warlord_slots() -> Array:
	var slots: Array = []
	for i in WARLORD_SLOT_COUNT:
		if i == 0:
			slots.append({"type": "human", "difficulty": "NORMAL", "team": 0})
		elif i < 4:
			slots.append({"type": "ai", "difficulty": "NORMAL", "team": 0})
		else:
			slots.append({"type": "closed", "difficulty": "NORMAL", "team": 0})
	return slots


## Issue #315: normalize an arbitrary table into the stored
## shape: exactly 12 slots, valid types/difficulties, slot 0
## forced Human (the host's seat is locked).
static func _normalize_warlord_slots(raw: Array) -> Array:
	var out: Array = []
	for i in WARLORD_SLOT_COUNT:
		var type := "closed"
		var difficulty := "NORMAL"
		var team := 0
		if i < raw.size() and raw[i] is Dictionary:
			var d: Dictionary = raw[i]
			type = str(d.get("type", "closed"))
			difficulty = str(d.get("difficulty", "NORMAL"))
			team = int(d.get("team", 0))
		if type not in ["human", "ai", "closed"]:
			type = "closed"
		if difficulty not in WARLORD_DIFFICULTIES:
			difficulty = "NORMAL"
		if team < 0 or team > 4:
			team = 0
		if type == "closed":
			# A closed slot is out of the match — its team is
			# inert, and zeroing it keeps the codec total (the
			# "C" token carries no team digit).
			team = 0
		if i == 0:
			type = "human"
		out.append({"type": type, "difficulty": difficulty, "team": team})
	return out


## Issue #315: replace the slot table and re-derive the legacy
## mirrors (faction count / AI fill) from it.
func set_warlord_slots(slots: Array) -> void:
	warlord_slots = _normalize_warlord_slots(slots)
	_sync_warlord_mirrors()


## Issue #315: the derived counts the guards, the lobby cap and
## the menu's derived line all read.
func warlord_slot_counts() -> Dictionary:
	var humans := 0
	var ai := 0
	for s in warlord_slots:
		var t := str((s as Dictionary).get("type", "closed"))
		if t == "human":
			humans += 1
		elif t == "ai":
			ai += 1
	return {"factions": humans + ai, "humans": humans, "ai": ai}


## Issue #315 P3: the team grouping of the table — team number
## (1..4) -> the slot indices (0-based) on it, non-closed slots
## only. Empty when every slot is FFA. The menu's derived line,
## the lobby summary and the co-op preset detection all read
## this one grouping.
func warlord_team_groups() -> Dictionary:
	var groups := {}
	for i in warlord_slots.size():
		var d: Dictionary = warlord_slots[i]
		if str(d.get("type", "closed")) == "closed":
			continue
		var team := int(d.get("team", 0))
		if team <= 0:
			continue
		if not groups.has(team):
			groups[team] = []
		(groups[team] as Array).append(i)
	return groups


## Issue #315: the Steam lobby member cap, decoupled from the
## faction count — one seat per Human slot, clamped to the
## lobby's own 2..12 range.
func warlord_member_cap() -> int:
	return clampi(int(warlord_slot_counts()["humans"]), 2, 12)


func _sync_warlord_mirrors() -> void:
	var counts := warlord_slot_counts()
	_warlord_slots_syncing = true
	warlord_faction_count = int(counts["factions"])
	warlord_ai_fill = int(counts["ai"]) > 0
	_warlord_slots_syncing = false


## Issue #315: legacy count/fill writes (the editor's playtest
## prep, older call sites) rebuild the equivalent table: slot 0
## Human, then AI-filled or Human slots up to the count, the
## rest closed — the pre-#315 meaning of the pair, exactly.
func _rebuild_warlord_slots_from_legacy() -> void:
	var slots: Array = []
	for i in WARLORD_SLOT_COUNT:
		var type := "closed"
		if i == 0:
			type = "human"
		elif i < warlord_faction_count:
			type = "ai" if warlord_ai_fill else "human"
		slots.append({"type": type, "difficulty": "NORMAL", "team": 0})
	warlord_slots = slots


## Issue #315: the compact lobby-data / launch-RPC form — one
## token per slot, comma-joined: "H" human, "C" closed, "A"+tier
## letter for AI (EASY E, NORMAL N, HARD H, EXTREME X). Example
## (the default table): "H,AN,AN,AN,C,C,C,C,C,C,C,C".
## Issue #315 P3: a slot on a team (1..4) appends the team digit
## to its token ("H1", "AH2"); team 0 (FFA) appends nothing, so
## every pre-P3 string parses to the identical table and the
## default table's form is unchanged. Closed slots carry no
## digit (normalize zeroes a closed slot's team).
func serialize_warlord_slots() -> String:
	var tokens: Array[String] = []
	for s in warlord_slots:
		var d: Dictionary = s
		var team := int(d.get("team", 0))
		var suffix := str(team) if team > 0 else ""
		match str(d.get("type", "closed")):
			"human":
				tokens.append("H" + suffix)
			"ai":
				var letter := "N"
				match str(d.get("difficulty", "NORMAL")):
					"EASY":
						letter = "E"
					"HARD":
						letter = "H"
					"EXTREME":
						letter = "X"
				tokens.append("A" + letter + suffix)
			_:
				tokens.append("C")
	return ",".join(tokens)


## Issue #315: parse the serialized form back into the table
## (through the same normalize + mirror sync as any other
## write). False on a malformed string — the table is untouched.
func apply_warlord_slots_string(serialized: String) -> bool:
	var tokens := serialized.split(",")
	if tokens.size() != WARLORD_SLOT_COUNT:
		return false
	var slots: Array = []
	for tok in tokens:
		var t := tok.strip_edges()
		if t == "C":
			slots.append({"type": "closed", "difficulty": "NORMAL", "team": 0})
		elif t.begins_with("H") and (t.length() == 1
				or (t.length() == 2 and t[1] in "1234")):
			var hteam := 0 if t.length() == 1 else int(t[1])
			slots.append({"type": "human", "difficulty": "NORMAL",
				"team": hteam})
		elif t.begins_with("A") and (t.length() == 2 or t.length() == 3):
			if t.length() == 3 and not (t[2] in "1234"):
				return false
			var difficulty := "NORMAL"
			match t[1]:
				"E":
					difficulty = "EASY"
				"H":
					difficulty = "HARD"
				"X":
					difficulty = "EXTREME"
				"N":
					difficulty = "NORMAL"
				_:
					return false
			var ateam := 0 if t.length() == 2 else int(t[2])
			slots.append({"type": "ai", "difficulty": difficulty,
				"team": ateam})
		else:
			return false
	set_warlord_slots(slots)
	return true
## Joined clients that acked the map (peer id -> true). Cleared on
## every fresh host / leave — a stale ack must never satisfy the
## launch guard for a new peer reusing the id.
var warlord_map_acks: Dictionary = {}
## The picked map, parsed (stamped by the menu's picker; the host
## falls back to Standard in _ensure_warlord_map).
var warlord_map: Dictionary = {}
## The last Warlord launch refusal (start_warlord_match's bool +
## error shape); the menu presents it in the lobby.
var warlord_launch_error: String = ""
## Issue #266 P2: the editor's solo-skirmish playtest. Set by the
## editor at launch; the match controller's teardown returns to the
## editor scene (not the lobby/menu) while it is set, and clears it.
## warlord_editor_map stashes the editor's working map across the
## scene hop so the editor restores it as it was (the skirmish
## writes nothing to the map file).
var warlord_editor_playtest: bool = false
var warlord_editor_map: Dictionary = {}
## Issue #266: set by the match controller on Return to Lobby —
## the lobby stays alive, so the menu reopens it instead of the
## title phase. Cleared by the menu when consumed.
var return_to_lobby: bool = false
## Issue #140: the continued run's roster, held by the session owner for
## the whole session. The dungeon captures its own copy from here at
## _ready; this store is set when a continued run launches and cleared
## when a session ends or a fresh one begins — never mid-session.
var continued_session_roster: Array = []
## Continued-run reselect: saved-class notices, keyed by Steam ID.
## The host records an entry when it delivers a roster member's
## notice (and its own at arm time); a guest records only its own on
## receipt. An entry's presence is the session's proof the member
## was told their saved class — the dungeon's register rule and the
## host's own continued load consult it: no notice, no reset (the
## race default — a session can never reset by a timing accident).
## Cleared wherever continued_session_roster is cleared.
var saved_class_notices: Dictionary = {}
signal saved_class_notice_received
## Issue #182 (Mason's Vault P1): per-peer cipher-complete records
## — peer id -> the ONE boolean that peer reported, computed from
## its OWN profile. Fragments, counts and identity are never
## stored here (or anywhere in session state). Cleared wherever
## saved_class_notices is cleared.
var peer_cipher_complete: Dictionary = {}
## Remote peers currently connected (the local peer is folded in
## by the gate computation itself). Maintained by the vault
## lifecycle hooks in the peer connect/disconnect handlers.
var vault_remote_peers: Array = []
## The vault gate verdict. Host-computed; clients only mirror it
## (lan_sync_vault_gate). True iff at least one peer is connected
## (the local peer counts) AND every connected peer's record is
## true. Unknown = not complete, always.
var vault_gate_open := false
## Save file hosting: -1 = fresh run, else the slot index.
var host_save_slot: int = -1
## Ready states for the lobby (Jesse 2026-10-11): peer_id -> bool.
var lobby_ready: Dictionary = {}
## Whether the lobby's class selection is locked (hosting from a save).
var lobby_class_locked: bool = false
var server_id: int = 1
## Multiplayer peer ID of the server. ALWAYS 1 (Godot convention; the
## SteamMultiplayerPeer docs confirm create_host() sets unique_id to 1).
## Use this — NOT server_id — for rpc_id() targets and
## get_remote_sender_id() comparisons. server_id is the 64-bit Steam ID on
## Steam (used for Steam API calls and lobby UI); peer IDs are a separate
## 32-bit namespace, so comparing or rpc'ing with server_id silently breaks
## on Steam (Jesse 2026-10-10: R never started waves because the sender check
## compared peer id 1 against the 64-bit Steam ID).
var server_peer_id: int = 1
## Join timeout (Jesse 2026-10-08): if the P2P connection doesn't establish
## within JOIN_TIMEOUT_S, fail with an error instead of hanging on "Joining..."
## forever. Reset on every join attempt; cancelled on successful connect.
const JOIN_TIMEOUT_S := 15.0
var _join_timeout: float = 0.0
## Issue #133: client session-loss detection. _session_established is
## set when a CLIENT finishes connecting (_on_connected_to_server) and
## cleared on teardown; the host and solo play never set it, so this
## path cannot fire outside a joined session. The engine's
## server_disconnected signal is the primary trigger; because the
## 2026-10-14 host-kill evidence cannot distinguish "signal never
## fired under Steam abrupt-kill" from "fired unhandled", a ~1 Hz
## connection-status poll in _process backstops it.
const SESSION_POLL_S := 1.0
var _session_established: bool = false
var _session_lost_handled: bool = false
var _session_poll_t: float = 0.0
var selected_class_id: String = "warrior"
var lobby_members: Array[int] = []
## Active run slot (issue #4): every in-run save/clear targets this
## (mode, slot). Set by play_solo / host_lobby / continue_run.
## Phase 5's slot picker will choose the slot; until then slot 0.
var active_run_mode: String = "solo"
var active_run_slot: int = 0


func _ready() -> void:
	# Issue #86 Bug 1: the old code took the LAN branch if Steam wasn't
	# initialized yet at _ready() time, never connecting the Steam lobby
	# signals. Joining a Steam lobby then hung on "Joining..." forever
	# because _on_lobby_joined never fired. Fix: always connect the
	# multiplayer signals; connect Steam signals now if initialized, or
	# when SteamManager emits steam_ready.
	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	multiplayer.connected_to_server.connect(_on_connected_to_server)
	multiplayer.connection_failed.connect(_on_connection_failed)
	# Issue #133: until now NOTHING connected server_disconnected, so a
	# guest whose host vanished got no signal at all (the Oct 14 log
	# contained zero disconnect-handling lines).
	multiplayer.server_disconnected.connect(_on_server_disconnected)
	# Issue #272 (transfer hardening): the re-entry guard
	# releases on scene arrival, whichever transfer queued
	# it (see the guard block at the transfer family below).
	get_tree().scene_changed.connect(_on_tree_scene_changed)
	if transport == Transport.LAN:
		# LAN mode: bypass Steam lobby signals.
		return
	if SteamManager.initialized:
		_connect_steam_signals()


func _process(delta: float) -> void:
	# Join timeout: fail loudly instead of hanging on "Joining..." forever.
	if _join_timeout > 0.0:
		_join_timeout -= delta
		if _join_timeout <= 0.0:
			_join_timeout = 0.0
			_reset_peer()
			connection_failed.emit("Couldn't reach the host (timed out).")
	else:
		if not SteamManager.steam_ready.is_connected(_connect_steam_signals):
			SteamManager.steam_ready.connect(_connect_steam_signals)
	# Issue #133: session-loss backstop poll (~1 Hz). Only an
	# established client session is polled — the join handshake has its
	# own timeout above, and hosts/solo have no server to lose.
	if _client_session_active():
		_session_poll_t += delta
		if _session_poll_t >= SESSION_POLL_S:
			_session_poll_t = 0.0
			if peer.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED:
				_note_session_lost()
	else:
		_session_poll_t = 0.0
	# Issue #272: the transfer guard's bounded failsafe —
	# a claimed transfer that never lands must not wedge
	# the family (see TRANSFER_FAILSAFE_MSEC).
	if _transfer_in_flight:
		_update_transfer_failsafe(Time.get_ticks_msec())
	# Issue #313 P5: the scatter pending-entry machine's
	# timeouts (the barrier's 60 s and the fetch's escalation
	# to the host-bytes path) tick here.
	_scatter_tick(Time.get_ticks_msec())
	# Issue #244 T3: the train's arrival beat is the
	# server's, whichever scene the server's player is in.
	_train_tick()
	# Issue #264: reap and publish finished network
	# derivations (this autoload is present in every
	# scene), and retry a departure that deferred for
	# an unpublished record.
	TrainNetwork.pump_bundle()
	if _depart_owed and multiplayer.is_server():
		_depart_owed = false
		_train_depart_leg()


## Connect the Steam lobby signals (idempotent).
func _connect_steam_signals() -> void:
	if transport == Transport.LAN:
		return
	if Steam.lobby_created.is_connected(_on_lobby_created):
		return
	Steam.lobby_created.connect(_on_lobby_created)
	Steam.lobby_match_list.connect(_on_lobby_match_list)
	Steam.lobby_joined.connect(_on_lobby_joined)
	Steam.lobby_chat_update.connect(_on_lobby_chat_update)


# --- Hosting ---

## Host a fresh lobby in the given MP slot (issue #4 Phase 5).
func host_lobby(slot: int = 0) -> void:
	if not SteamManager.initialized:
		connection_failed.emit("Steam isn't running. Open Steam, then try again.")
		return
	continued_session_roster = []  # Issue #140: a fresh lobby owns no roster.
	saved_class_notices = {}
	_reset_vault_gate_state()  # Issue #182: a fresh session owns no cipher records.
	active_run_mode = SaveManager.MODE_MP
	if host_mode == "warlord":
		# Issue #266: a Warlord lobby is its own run mode (NOT
		# MODE_MP — standalone matches write no run save).
		active_run_mode = "warlord"
		_ensure_warlord_map()
		warlord_map_acks = {}
		warlord_launch_error = ""
		# Issue #315: the member cap decouples from the faction
		# count — one Steam seat per Human slot, written here
		# where lobby_player_cap is consumed (createLobby).
		lobby_player_cap = warlord_member_cap()
	active_run_slot = slot
	_reset_peer()
	peer = SteamMultiplayerPeer.new()
	if peer.create_host() != OK:
		connection_failed.emit("Couldn't start a host peer.")
		return
	multiplayer.multiplayer_peer = peer
	is_host = true
	server_id = SteamManager.steam_id
	var lobby_type := Steam.LOBBY_TYPE_PUBLIC
	match lobby_visibility:
		"friends":
			lobby_type = Steam.LOBBY_TYPE_FRIENDS_ONLY
		"private":
			lobby_type = Steam.LOBBY_TYPE_PRIVATE
	Steam.createLobby(lobby_type, lobby_player_cap)


func _on_lobby_created(connect_result: int, new_lobby_id: int) -> void:
	if connect_result != 1:
		connection_failed.emit("Steam lobby creation failed.")
		return
	lobby_id = new_lobby_id
	if not _continued_run.is_empty():
		_on_continue_lobby_created()
		return
	Steam.setLobbyData(lobby_id, "game", GAME_TAG)
	Steam.setLobbyData(lobby_id, "name", "%s's Dungeon" % SteamManager.persona_name)
	Steam.setLobbyData(lobby_id, "difficulty", str(host_difficulty))
	Steam.setLobbyData(lobby_id, "loot_mult", str(host_loot_mult))
	Steam.setLobbyData(lobby_id, "difficulty_preset", host_difficulty_preset)
	Steam.setLobbyData(lobby_id, "player_cap", str(lobby_player_cap))
	Steam.setLobbyData(lobby_id, "visibility", lobby_visibility)
	Steam.setLobbyData(lobby_id, "fresh_builds_only",
		"1" if host_fresh_builds_only else "0")
	if host_mode == "warlord":
		# Issue #266: the Warlord lobby advertises its mode, map
		# (name + hash only — the map itself travels by RPC on
		# peer connect), faction count, and AI-fill choice.
		Steam.setLobbyData(lobby_id, "mode", "warlord")
		Steam.setLobbyData(lobby_id, "warlord_map_name", warlord_map_name)
		Steam.setLobbyData(lobby_id, "warlord_map_hash", warlord_map_hash)
		Steam.setLobbyData(lobby_id, "warlord_faction_count", str(warlord_faction_count))
		Steam.setLobbyData(lobby_id, "warlord_ai_fill", "1" if warlord_ai_fill else "0")
		# Issue #315: the slot table, published at creation so a
		# joiner can show the match's shape before launch.
		Steam.setLobbyData(lobby_id, "warlord_slots", serialize_warlord_slots())
	if not lobby_password.is_empty():
		Steam.setLobbyData(lobby_id, "has_password", "1")
		# Findings #4: the join side enforces the password
		# application-level (Steam lobbies have no native
		# password), comparing the joiner's attempt against
		# this published hash — the plaintext never travels
		# as lobby data.
		Steam.setLobbyData(lobby_id, "password_hash",
			lobby_password.sha256_text())
	if host_difficulty_preset == "advanced":
		Steam.setLobbyData(lobby_id, "adv_mob_hp", str(adv_mob_hp_mult))
		Steam.setLobbyData(lobby_id, "adv_mob_dmg", str(adv_mob_dmg_mult))
		Steam.setLobbyData(lobby_id, "adv_mob_spawn", str(adv_mob_max_spawn))
		Steam.setLobbyData(lobby_id, "adv_boss_hp", str(adv_boss_hp_mult))
		Steam.setLobbyData(lobby_id, "adv_boss_dmg", str(adv_boss_dmg_mult))
		Steam.setLobbyData(lobby_id, "adv_credits", str(adv_wave_credits_mult))
	if not custom_rarity.is_empty():
		Steam.setLobbyData(lobby_id, "custom_rarity", JSON.stringify(custom_rarity))
	Steam.setLobbyJoinable(lobby_id, true)
	_refresh_members()
	lobby_created_success.emit()


# --- LAN hosting (issue #70) ---

## Host a LAN game via ENet. No Steam lobby, no saves.
func host_lan(port: int = LAN_PORT) -> void:
	continued_session_roster = []  # Issue #140: fresh session owns no roster.
	saved_class_notices = {}
	_reset_vault_gate_state()  # Issue #182: a fresh session owns no cipher records.
	transport = Transport.LAN
	active_run_mode = "lan"
	if host_mode == "warlord":
		# Issue #266: same run mode as the Steam path; the
		# transport stays LAN (no code keys on "lan").
		active_run_mode = "warlord"
		_ensure_warlord_map()
		warlord_map_acks = {}
		warlord_launch_error = ""
		# Issue #315: same cap decoupling as the Steam path.
		lobby_player_cap = warlord_member_cap()
	active_run_slot = 0
	_reset_peer()
	var enet := ENetMultiplayerPeer.new()
	if enet.create_server(port, MAX_PLAYERS) != OK:
		connection_failed.emit("Couldn't start a LAN host on port %d." % port)
		return
	peer = enet
	multiplayer.multiplayer_peer = peer
	is_host = true
	# server_id from the actual host peer (never hardcoded).
	server_id = multiplayer.get_unique_id()
	lan_names.clear()
	lan_names[server_id] = lan_player_name if lan_player_name != "" else "Host"
	_refresh_members()
	lobby_created_success.emit()


## Get the site-local IP for the LAN join display.
func get_lan_ip() -> String:
	for addr in IP.get_local_addresses():
		# Site-local: 192.168.x.x, 10.x.x.x, 172.16-31.x.x
		if addr.begins_with("192.168.") or addr.begins_with("10."):
			return addr
		if addr.begins_with("172."):
			var parts := addr.split(".")
			if parts.size() >= 2:
				var second := int(parts[1])
				if second >= 16 and second <= 31:
					return addr
	# Fallback: first non-loopback IPv4.
	for addr in IP.get_local_addresses():
		if not addr.begins_with("127.") and addr.contains(".") and not addr.contains(":"):
			return addr
	return "127.0.0.1"


## Join a LAN game via ENet.
func join_lan(address: String, port: int = LAN_PORT, player_name: String = "") -> void:
	transport = Transport.LAN
	lan_player_name = player_name if player_name != "" else "Player"
	active_run_mode = "lan"
	active_run_slot = 0
	_reset_peer()
	var enet := ENetMultiplayerPeer.new()
	if enet.create_client(address, port) != OK:
		connection_failed.emit("Couldn't connect to %s:%d." % [address, port])
		return
	peer = enet
	multiplayer.multiplayer_peer = peer
	is_host = false
	# server_id is set by the handshake (host's actual peer ID).
	server_id = 1
	_join_timeout = JOIN_TIMEOUT_S


## Host -> client: sync difficulty/loot config on LAN join (single RPC).
@rpc("authority", "call_remote", "reliable")
func lan_sync_config(difficulty: float, loot_mult: float, host_name: String) -> void:
	host_difficulty = difficulty
	host_loot_mult = loot_mult
	lan_names[server_id] = host_name
	_refresh_members()


## Client -> host: announce cosmetic name on join.
@rpc("any_peer", "call_remote", "reliable")
func lan_announce_name(player_name: String) -> void:
	var sender := multiplayer.get_remote_sender_id()
	lan_names[sender] = player_name
	_refresh_members()
	lobby_members_changed.emit()
	_broadcast_lan_roster()


## Client -> host: sync ready state (Jesse 2026-10-11 lobby rework).
@rpc("any_peer", "call_remote", "reliable")
func sync_ready_state(lobby_id: int, is_ready: bool) -> void:
	if not is_host:
		return
	lobby_ready[lobby_id] = is_ready
	lobby_ready_changed.emit()
	# Broadcast to all so every client sees the update.
	rpc("broadcast_ready_state", lobby_id, is_ready)


## Host -> all: relay a player's ready state.
@rpc("any_peer", "call_remote", "reliable")
func broadcast_ready_state(lobby_id: int, is_ready: bool) -> void:
	lobby_ready[lobby_id] = is_ready
	lobby_ready_changed.emit()


## Host -> all LAN clients: broadcast the full cosmetic-name roster.
## Keeps every client's lobby menu current on join/leave/kick.
@rpc("authority", "call_remote", "reliable")
func lan_sync_roster(names: Dictionary) -> void:
	lan_names = names.duplicate()
	_refresh_members()
	lobby_members_changed.emit()


## Host -> all (addressed): a continued roster member's saved class.
## Broadcast-shaped like the other lobby relays — every client hears
## every notice but records only its own. Carries the saved class_id
## and level the lobby warning presents.
@rpc("authority", "call_remote", "reliable")
func receive_saved_class_notice(for_steam_id: int, class_id: String, level: int) -> void:
	if for_steam_id != 0 and for_steam_id == SteamManager.steam_id:
		saved_class_notices[for_steam_id] = {"class_id": class_id, "level": level}
		saved_class_notice_received.emit()


## This peer's own saved-class notice ({} when none arrived).
func my_saved_class_notice() -> Dictionary:
	return saved_class_notices.get(SteamManager.steam_id, {})


## Host-side: deliver saved-class notices for the armed continued
## run — the host's own is computed locally from the save it armed;
## each roster-matched member now in the lobby gets theirs pushed
## (and the delivery recorded here, which is what the register rule
## and the host's continued load consult). Idempotent per member;
## called when the continued lobby is created and on every
## membership change while the run is armed.
func _push_saved_class_notices() -> void:
	if not is_host or _continued_run.is_empty():
		return
	var my_id := SteamManager.steam_id if SteamManager.initialized else 0
	for entry in _continued_run.get("roster", []):
		if not (entry is Dictionary):
			continue
		var sid := int(entry.get("steam_id", 0))
		if sid == 0 or saved_class_notices.has(sid):
			continue
		if sid != my_id and not lobby_members.has(sid):
			continue
		var ps: Dictionary = entry.get("player_state", {})
		var payload := {"class_id": str(entry.get("class_id", "")),
			"level": int(ps.get("level", 1))}
		saved_class_notices[sid] = payload
		if sid != my_id:
			rpc("receive_saved_class_notice", sid,
				str(payload["class_id"]), int(payload["level"]))


## Issue #182 (Mason's Vault P1): recompute the vault gate from
## the records + the connected set, syncing host -> all on any
## change (or when forced, so a fresh connect hears the current
## verdict). Host-only: clients mirror via lan_sync_vault_gate.
## Solo folds to the local record alone (no remote peers, the
## unique id is the whole connected set).
func recompute_vault_gate(force_sync := false) -> void:
	if not multiplayer.is_server():
		return
	var connected: Array = vault_remote_peers.duplicate()
	var me := multiplayer.get_unique_id()
	if not connected.has(me):
		connected.append(me)
	var open := not connected.is_empty()
	for pid in connected:
		if not bool(peer_cipher_complete.get(pid, false)):
			open = false
			break
	if open != vault_gate_open or force_sync:
		vault_gate_open = open
		rpc("lan_sync_vault_gate", open)


## Host -> all: the vault gate verdict (lan_sync family). Mirrors
## into the Dungeon static the departure board reads, and
## (Issue #281: the departure board it used to re-render is gone.)
@rpc("authority", "call_local", "reliable")
func lan_sync_vault_gate(open: bool) -> void:
	vault_gate_open = open
	Dungeon.vault_gate_open = open


## Vault lifecycle, called from the peer handlers below: a fresh
## peer has no record, so the gate recomputes closed until they
## report (unknown = not complete).
func vault_peer_connected(id: int) -> void:
	if not vault_remote_peers.has(id):
		vault_remote_peers.append(id)
	recompute_vault_gate(true)


## A departed peer's record AND seat leave the computation — a
## party blocked only by the departed peer's missing/false
## record can open (the settled rule's plain meaning).
func vault_peer_disconnected(id: int) -> void:
	peer_cipher_complete.erase(id)
	vault_remote_peers.erase(id)
	recompute_vault_gate()


## Session start/end: the record starts empty and the gate
## closed, on every peer. Called wherever saved_class_notices
## is cleared.
func _reset_vault_gate_state() -> void:
	peer_cipher_complete = {}
	vault_remote_peers = []
	vault_gate_open = false
	Dungeon.vault_gate_open = false


## Host-side: push the current LAN roster to every connected client.
func _broadcast_lan_roster() -> void:
	if not is_host or transport != Transport.LAN:
		return
	rpc("lan_sync_roster", lan_names)


func _on_lan_peer_connected(id: int) -> void:
	# Host sends config to the new client.
	if is_host and transport == Transport.LAN:
		rpc_id(id, "lan_sync_config", host_difficulty, host_loot_mult,
			lan_names.get(server_id, "Host"))


## Host kick: server-side disconnect (issue #70).
func kick_peer(peer_id: int) -> void:
	if not is_host:
		return
	if transport == Transport.LAN and peer != null:
		peer.disconnect_peer(peer_id)
		lan_names.erase(peer_id)
		_refresh_members()
		lobby_members_changed.emit()
		_broadcast_lan_roster()
	# Steam: no kick API in Phase 1 (lobby owner can use Steam UI).


func start_game() -> void:
	if not is_host:
		return
	# Issue #138 Phase 2: a fresh game always enters village level 1;
	# when a baked village ships, the entry carries its pinned seed
	# and content hash so every peer loads the same baked scene and
	# can verify it before changing scene.
	var seed := Dungeon.fresh_seed_for("village", 1, randi())
	var baked_hash := Dungeon.expected_baked_hash("village", 1, seed)
	if transport == Transport.LAN:
		# LAN has no Steam lobby: broadcast the dungeon load directly.
		Dungeon.saved_player_state = {}
		rpc("load_dungeon", "village", seed, 1, baked_hash)
		return
	if lobby_id == 0:
		return
	Steam.setLobbyJoinable(lobby_id, false)
	Dungeon.saved_player_state = {}
	rpc("load_dungeon", "village", seed, 1, baked_hash)


# --- Issue #266: Warlord Standalone ----------------
# The host's picked map is stamped by the menu's picker, but a host
# that never touched the picker (or whose pick was cleared) still
# needs a map — fall back to Standard. Cheap (canonical JSON + hash
# only, no terrain build).
func _ensure_warlord_map() -> void:
	if warlord_map_json != "" and not warlord_map.is_empty():
		return
	var std := WarlordMap.standard_map()
	if std.is_empty():
		return
	warlord_map_name = "standard"
	warlord_map = std
	warlord_map_json = WarlordMap.canonical_json(std)
	warlord_map_hash = WarlordMap.map_hash(std)


## Issue #315: the Warlord launch guards, evaluated against the
## slot table. Returns "" when the match may launch, else the
## refusal the menu presents. Factored out of start_warlord_match
## so the guard shapes are drivable without the broadcast (the
## broadcast itself changes scene on every peer).
func warlord_launch_refusal() -> String:
	if not is_host:
		return "only the host can start the match"
	if host_mode != "warlord":
		return "not a Warlord lobby"
	var counts := warlord_slot_counts()
	var factions := int(counts["factions"])
	var ai_slots := int(counts["ai"])
	if factions < 2:
		return "a match needs at least 2 factions — open another slot in the Factions tab"
	# The pre-#315 >=2 rule restated per-slot: the factions that
	# will actually take the field are the joined humans plus the
	# AI slots (an unclaimed Human slot stands driverless, so a
	# lone host with no AI has a one-faction match).
	var humans := 1 + multiplayer.get_peers().size()
	if humans + ai_slots < 2:
		return "a match needs at least 2 factions — turn AI fill on or wait for another player"
	for pid in multiplayer.get_peers():
		if not warlord_map_acks.has(pid):
			return "waiting for all players to receive the map"
	var err := WarlordMap.validate(warlord_map)
	if err != "":
		return err
	var starts := WarlordMap.start_count(warlord_map)
	if starts < factions:
		return "The %s map has %d starts — fewer than the %d factions chosen." % [warlord_map_name, starts, factions]
	return ""


## Host-only Warlord launch. Guards in order (warlord_launch_
## refusal); each refusal sets warlord_launch_error and returns
## false (the menu presents it). On pass the match load
## broadcasts with the map + the slot table.
func start_warlord_match() -> bool:
	var refusal := warlord_launch_refusal()
	if refusal != "":
		warlord_launch_error = refusal
		return false
	if transport == Transport.STEAM and lobby_id != 0:
		Steam.setLobbyJoinable(lobby_id, false)
	rpc("load_warlord_match", warlord_map_json, warlord_map_hash, warlord_faction_count, warlord_ai_fill, serialize_warlord_slots())
	return true


## Shared map validation for the Warlord RPCs (load_warlord_match
## + client_receive_map). {"ok": bool, "map": Dictionary,
## "error": String}. Order: parse, version, hash, full validation.
func _validate_warlord_map(map_json: String, map_hash: String) -> Dictionary:
	var parsed := WarlordMap.parse_map(map_json)
	if not bool(parsed.get("ok", false)):
		return {"ok": false, "map": {}, "error": "warlord map refused: %s" % str(parsed.get("error", "?"))}
	var map_data: Dictionary = parsed["map"]
	var ver := int(map_data.get("format_version", -1))
	if ver not in WarlordMap.SUPPORTED_VERSIONS:
		return {"ok": false, "map": {}, "error": "warlord map refused: unsupported format_version %d" % ver}
	if WarlordMap.map_hash(map_data) != map_hash:
		return {"ok": false, "map": {}, "error": "warlord map refused: hash mismatch (map bytes do not match the advertised hash)"}
	var err := WarlordMap.validate(map_data)
	if err != "":
		return {"ok": false, "map": {}, "error": "warlord map refused: %s" % err}
	return {"ok": true, "map": map_data, "error": ""}


# --- Issue #272 (transfer hardening): the scene-transfer
# re-entry guard ---------------------------------------------
# Two host CTDs (Dec 12 exit-to-street; Dec 26 elevator —
# "I may have double clicked the elevator button") share
# one shape: a transfer RPC handler ran TWICE in quick
# succession — capture, stamps, server saves and the scene
# change all executed twice, because nothing latched the
# first swap. The guard is ONE latch for the whole
# NetworkManager transfer family (load_warlord_match,
# load_dungeon, load_world, load_floor,
# load_world_from_floor, load_station, train_board_granted,
# client_ascend_execute): the first invocation claims it;
# any further family invocation while it is held is ignored
# BEFORE any capture/stamp/save work, with a named log
# line — never silently. The scene change itself is
# deferred (the standing callback rule) through
# _run_scene_transfer. The latch releases when the new
# scene arrives (SceneTree.scene_changed); a bounded
# failsafe force-releases it if no arrival ever comes, so
# a failed or aborted load cannot wedge transfers. The
# latch is per-peer local state: every peer guards its
# own swap (host double-click and client shapes alike),
# and it is claimed by the handler's own run — in
# solo/offline the caller IS the server instance, so the
# claim sits inside the handler, never before the rpc.
# Local menu flows (play_solo / play_daily / continue_run /
# _continue_load_level) are NOT family members: they are
# not RPC handlers, and start_continued_run deliberately
# pairs a local load with an rpc broadcast of the family
# handlers — latching the local side would fight the
# family's own claim. (The pairing still collapses to one
# engine swap: a direct change_scene_to_file and the
# deferred executor's call land in the same pending
# change, verified at the bench for this twin.)

## How long a claimed transfer may stay unlanded before
## the failsafe releases the latch. Generous against real
## load times (a heavy floor builds in seconds); the bound
## exists only so a lost load cannot wedge the family.
const TRANSFER_FAILSAFE_MSEC := 30000

var _transfer_in_flight := false
## The handler that claimed the latch (for the log lines).
var _transfer_claimed_by := ""
## The destination the claimed transfer queued.
var _transfer_pending_path := ""
var _transfer_claim_msec := 0
## The most recent family invocation the guard ignored
## ("" = none yet). The guard's own record; the suite
## reads it to prove which call was turned away.
var _transfer_last_ignored := ""
## Test seam (the _ascend_execute_hook pattern): when
## set, the deferred executor routes through the hook
## instead of change_scene_to_file, so the suite can
## count executions without swapping the harness's scene.
var _transfer_execute_hook := Callable()

## --- Lobby size + password enforcement (findings #3/#4) ---
## Steam lobbies carry no native size-beyond-creation or
## password mechanism the joiner can consult, so both checks
## are application-level over the data the host publishes:
## the host's chosen cap rides as "player_cap" (published at
## creation by both the fresh-host and continue paths) and a
## passworded lobby publishes "has_password" + a SHA-256 of
## the password. join_lobby reads both back through the two
## transport reads below and refuses BEFORE Steam.joinLobby.
## Test seam (the _transfer_execute_hook pattern):
## lobby_test_data stands in for those transport reads —
## {lobby_id: {"data": {key: value}, "members": int}} — and
## _join_lobby_hook, when set, receives an ADMITTED join in
## place of the Steam call, so the suite can drive the real
## join path (and the real match-list handler) headless.
var lobby_test_data: Dictionary = {}
var _join_lobby_hook := Callable()


## One lobby-data read: the seam table first, else Steam.
func _lobby_data(id: int, key: String) -> String:
	if lobby_test_data.has(id):
		return str((lobby_test_data[id].get("data", {})
			as Dictionary).get(key, ""))
	return Steam.getLobbyData(id, key)


## One member-count read: the seam table first, else Steam.
func _lobby_member_count(id: int) -> int:
	if lobby_test_data.has(id):
		return int(lobby_test_data[id].get("members", 0))
	return Steam.getNumLobbyMembers(id)


## The cap a lobby published, as an int: absent or malformed
## data falls back to the hard MAX_PLAYERS (a legacy lobby
## that never published a cap), and any value clamps into
## [1, MAX_PLAYERS].
static func published_player_cap(raw: String) -> int:
	var n := raw.to_int()
	if n <= 0:
		return MAX_PLAYERS
	return clampi(n, 1, MAX_PLAYERS)


## The join gate: "" admits; anything else is the refusal
## reason shown to the joiner. Order matters — a full lobby
## refuses before the password is judged, so the password is
## never probed against a lobby that cannot take the player
## anyway. A passworded lobby that published no hash (a host
## build older than the enforcement) admits any NON-EMPTY
## password and still refuses an empty one.
func lobby_join_refusal(id: int, password: String) -> String:
	var cap := published_player_cap(_lobby_data(id, "player_cap"))
	var members := _lobby_member_count(id)
	if members >= cap:
		return "That lobby is full (%d/%d players)." % [members, cap]
	if _lobby_data(id, "has_password") == "1":
		if password.is_empty():
			return "That lobby requires a password."
		var want := _lobby_data(id, "password_hash")
		if not want.is_empty() \
				and password.sha256_text() != want:
			return "Wrong password for that lobby."
	return ""


## Entry check for every family handler: true when this
## invocation must be ignored (a transfer is already in
## flight). The ignored call is logged by name — a double
## click is a benign event, but it is never silent.
func _transfer_blocked(handler: String) -> bool:
	if not _transfer_in_flight:
		return false
	_transfer_last_ignored = handler
	push_warning("[Net] Transfer already in flight (%s -> %s) — ignoring %s (re-entry guard)" % [
		_transfer_claimed_by, _transfer_pending_path, handler])
	return true


## Claim the latch at a handler's commit point: the first
## statement after which a scene transfer is inevitable —
## past every refusal path, so a refused load never holds
## the latch. Handlers without refusal paths check +
## claim together via _begin_transfer.
func _claim_transfer(handler: String, path: String) -> void:
	_transfer_in_flight = true
	_transfer_claimed_by = handler
	_transfer_pending_path = path
	_transfer_claim_msec = Time.get_ticks_msec()


## Check + claim in one call, for handlers whose transfer
## is unconditional once entered. Returns false when the
## invocation was ignored (the caller returns at once,
## before any capture/stamp/save work).
func _begin_transfer(handler: String, path: String) -> bool:
	if _transfer_blocked(handler):
		return false
	_claim_transfer(handler, path)
	return true


## Queue the claimed transfer's scene change, deferred
## (the standing callback rule: no change_scene_to_file
## from inside an RPC handler).
func _queue_scene_transfer() -> void:
	call_deferred("_run_scene_transfer")


## The deferred executor: performs the claimed transfer's
## scene change, once.
func _run_scene_transfer() -> void:
	var path := _transfer_pending_path
	if path == "":
		return
	if _transfer_execute_hook.is_valid():
		_transfer_execute_hook.call(path)
		return
	get_tree().change_scene_to_file(path)


## SceneTree.scene_changed: the new scene has arrived —
## the transfer is complete, release the latch.
func _on_tree_scene_changed() -> void:
	if _transfer_in_flight:
		_release_transfer()


func _release_transfer() -> void:
	_transfer_in_flight = false
	_transfer_claimed_by = ""
	_transfer_pending_path = ""


## The bounded failsafe, ticked from _process: a claimed
## transfer whose scene never arrives (the deferred
## change errored, the load aborted) force-releases past
## the bound, with its own log line. A deferred
## change_scene_to_file failure returns an Error the
## deferred call cannot surface back to the handler —
## this bound is what covers it.
func _update_transfer_failsafe(now_msec: int) -> void:
	if not _transfer_in_flight:
		return
	if now_msec - _transfer_claim_msec \
			>= TRANSFER_FAILSAFE_MSEC:
		push_warning("[Net] Transfer guard failsafe: %s -> %s never arrived within %d ms — releasing the latch" % [
			_transfer_claimed_by, _transfer_pending_path,
			TRANSFER_FAILSAFE_MSEC])
		_release_transfer()


## Host broadcasts the match load with the map + its hash; every
## peer validates before changing scene. ANY failure refuses LOUDLY
## (the baked_version_mismatch pattern) and the peer never loads
## an unverifiable map.
@rpc("any_peer", "call_local")
func load_warlord_match(map_json: String, map_hash: String, faction_count: int, ai_fill: bool, slots_serialized: String = "") -> void:
	if _transfer_blocked("load_warlord_match"):
		return
	var res := _validate_warlord_map(map_json, map_hash)
	if not bool(res.get("ok", false)):
		push_error("[Net] %s" % str(res.get("error", "?")))
		warlord_map_rejected.emit(str(res.get("error", "?")))
		return
	_claim_transfer("load_warlord_match",
		"res://scenes/rts/warlord_match.tscn")
	warlord_map_json = map_json
	warlord_map_hash = map_hash
	warlord_map = res["map"]
	# Issue #315: the slot table travels authoritatively with the
	# launch. The count/fill params remain for older callers; when
	# no table rides along they rebuild it (the legacy setters).
	if slots_serialized != "":
		apply_warlord_slots_string(slots_serialized)
	else:
		warlord_faction_count = faction_count
		warlord_ai_fill = ai_fill
	active_run_mode = "warlord"
	_queue_scene_transfer()


## Host -> one joining client: the picked map's canonical JSON +
## its hash, sent on peer connect before any scene load. Same
## validation as the load; a failure refuses WITHOUT acking, so
## the host's launch guard keeps waiting for this client.
@rpc("any_peer", "call_local")
func client_receive_map(map_json: String, map_hash: String) -> void:
	var res := _validate_warlord_map(map_json, map_hash)
	if not bool(res.get("ok", false)):
		push_error("[Net] %s" % str(res.get("error", "?")))
		warlord_map_rejected.emit(str(res.get("error", "?")))
		return
	warlord_map_json = map_json
	warlord_map_hash = map_hash
	warlord_map = res["map"]
	warlord_map_name = WarlordMap.display_name(res["map"])
	rpc_id(server_peer_id, "warlord_map_ack")


## Client -> host: this peer received + validated the map.
@rpc("any_peer")
func warlord_map_ack() -> void:
	if not is_host:
		return
	warlord_map_acks[multiplayer.get_remote_sender_id()] = true


@rpc("any_peer", "call_local")
func load_dungeon(theme_id: String, level_seed: int, level_number: int, baked_hash: String = "", act1_step_next: int = -2) -> void:
	if _transfer_blocked("load_dungeon"):
		return
	# Issue #138 Phase 2: MP content-hash handshake (spec section 8).
	# A peer whose shipped baked scene differs from the host's (or
	# who ships none) refuses the load LOUDLY instead of desyncing
	# silently (the #135 lesson). "" = procgen level, no check.
	if baked_hash != "":
		var mine := LevelData.shipped_hash(theme_id)
		if mine != baked_hash:
			var msg := "Level version mismatch (%s): the host's game build differs from yours. Update the game to play this run." % theme_id
			push_error("[Net] %s host=%s local=%s" % [msg, baked_hash, mine])
			baked_version_mismatch.emit(msg)
			return
	_claim_transfer("load_dungeon",
		"res://scenes/dungeon/dungeon.tscn")
	Dungeon.saved_player_state = {}
	Dungeon.next_theme_id = theme_id
	Dungeon.next_seed = level_seed
	Dungeon.next_level_number = level_number
	# Issue #201: the Act 1 axis state rides the level load like
	# the other handoff statics — level generation runs per-peer,
	# so every peer's axis must agree. -2 = not carried (a fresh
	# start): derive from the destination's identity.
	if act1_step_next != -2:
		Dungeon.act1_step = act1_step_next
	else:
		Dungeon.act1_step = Dungeon.derive_act1_step(theme_id, level_number)
	_queue_scene_transfer()


## Jesse 2026-10-11: clients load the station for continued station saves.
## Issue #201: an Act 1 station save resumes in the elevator cab, not
## the train car — the host says which via the cab flag.
## Issue #204 (P4): clients load the world scene for a
## continued Act 2 run.
@rpc("any_peer", "call_local")
func load_world() -> void:
	if not _begin_transfer("load_world", Dungeon.WORLD_SCENE):
		return
	_queue_scene_transfer()


## This peer's own progression state, captured from whichever
## scene it currently stands in (issue #205): the floor hops
## are direct scene transfers (no vehicle interior), so each
## peer captures its own state before the hop — the train's
## per-peer capture pattern without the car.
func _capture_own_state() -> void:
	var scene := get_tree().current_scene
	if scene == null:
		return
	var me := scene.find_child(
		"Player_%d" % multiplayer.get_unique_id(), true, false)
	if me != null and me.has_method("get_state"):
		Dungeon.saved_player_state = me.get_state()
		Dungeon.act2_local_class = str(me.get("class_id"))


## Issue #205 (P5): the party transfer into (or between)
## building floors. Party-together (F0): the broadcast lands
## on every peer; each captures its own state, stamps the
## floor statics identically (the floor itself is synthesized
## locally from the pure FloorGen functions), and loads the
## dungeon scene as that floor. `entry` marks a street entry:
## the respawn anchor moves to this building (P4 semantics —
## the anchor updates on every building ENTRY).
@rpc("any_peer", "call_local")
func load_floor(building_key: String, floor_idx: int,
		entry: bool = false) -> void:
	if not _begin_transfer("load_floor",
			"res://scenes/dungeon/dungeon.tscn"):
		return
	_capture_own_state()
	Dungeon.floor_key = building_key
	Dungeon.floor_index = floor_idx
	Dungeon.act2_context = "building"
	var rec := FloorGen.record_for(building_key, Dungeon.home_anchor)
	if not rec.is_empty():
		# Issue #244 rider: the transition point in the
		# record's canonical [x, y, z] array form (the
		# arrival reader's required shape), not the raw
		# Vector3 this line once stamped.
		var step: Vector3 = rec["doorstep"]
		Dungeon.act2_last_transition = {
			"building": building_key, "floor": floor_idx,
			"point": [step.x, step.y, step.z]}
		if entry:
			Dungeon.act2_anchor_building = building_key
			Dungeon.act2_anchor_doorstep = step
	if multiplayer.is_server():
		Dungeon.save_act2_clock()
		# Issue #209: a street entry starts the attempt
		# clock (server wall-clock). Floor transfers, wipe
		# respawns and continues pass entry=false and never
		# restart it.
		if entry:
			Dungeon.attempt_begin(building_key,
				Time.get_ticks_msec())
			# Issue #291: a fresh visit starts with no boss
			# clock (the attempt lifecycle).
			Dungeon.boss_timer_clear()
	# Issue #313 P5: a fetched scatter lock stages its
	# designed payload from the verified cache, so in-building
	# hops (stairs, the cab, a wipe respawn) build the designed
	# floor too. A non-fetched lock stages nothing — the
	# generated floor builds, and the fetch retry goes through
	# the pending-entry flow, never a cache shortcut.
	_scatter_stash_for_floor(building_key)
	_queue_scene_transfer()


# =====================================================================
# Issue #313 P5: the scatter runtime (spec sections 3 + 6 +
# Amendment 3's ledger half). ScatterLock owns the pure math
# (eligibility, the roll, designation, the cache, the credit
# lines); this autoload owns the stateful machine:
#
# - section 6.1: at world entry the pool manifest refreshes
#   via PoolClient (manifest-only, never the pool; Finding A:
#   a not-yet-visible manifest is retry-later, never an empty
#   pool and never an error);
# - section 6.2: the pending-entry state machine. A street
#   door on a scattered building asks the server to open a
#   pending entry instead of loading the floor at once. The
#   server designates on first attempt (the ledger write),
#   broadcasts the pending entry + descriptor, and every peer
#   readies from its hash-verified cache, a Workshop download,
#   or the host's exact pinned bytes (the Warlord pattern).
#   The barrier: all peers ready -> the designed entry; any
#   fallback vote or cancel -> the party-wide generated entry;
#   the 60 s barrier timeout -> the same generated entry
#   (section 9.6's recommendation, followed: party-wide
#   generated on timeout/cancel-vote; stay-on-street only when
#   the initiator cancels before anyone commits). A disconnect
#   re-evaluates the barrier without the departed peer. Solo
#   runs through the same machine with a one-peer barrier.
# - section 6.4: fallback is a visit OUTCOME recorded in the
#   ledger, never a re-roll — the next entry retries the fetch.
#
# The final entries ride the transfer latch like every other
# scene move: the finalize handlers call load_floor locally on
# each peer (the designed payload is already staged through
# the P1 seam by then, or deliberately not staged).
# =====================================================================

const ScatterLock := preload("res://scripts/dungeon/scatter_lock.gd")
const PoolClient := preload("res://scripts/dungeon/pool_client.gd")

## The barrier timeout (spec section 6.2 proposes 60 s;
## section 9.6's outcome governs what fires when it lapses).
const SCATTER_PENDING_TIMEOUT_MSEC := 60000
## A peer's own download gets this long before it escalates
## to the host-bytes path.
const SCATTER_FETCH_TIMEOUT_MSEC := 30000

var _pool_client: Node = null
var _scatter_surface: Object = null
var _scatter_screen: CanvasLayer = null
var _scatter_manifest_hooked := false
# Server-side pending entry: {key, floor_idx, entry, initiator,
# descriptor, expected: Array[int], ready: Dictionary,
# states: Dictionary, mismatch: bool, started_msec: int}.
var _scatter_pending: Dictionary = {}
# This peer's local leg: {key, floor_idx, descriptor, phase
# ("fetching" | "host_wait" | "ready" | "done"), ...}.
var _scatter_local: Dictionary = {}
# The fallback line waiting for the dungeon scene to pick up
# at entry: {key, line}.
var _scatter_notice: Dictionary = {}


## The one PoolClient this peer consults (created lazily; the
## suite injects its surface through the client's own seam).
func scatter_pool_client() -> Object:
	if _pool_client == null:
		_pool_client = PoolClient.new()
		_pool_client.name = "PoolClient"
		add_child(_pool_client)
	return _pool_client


## Test/venue seam: the UGC surface the scatter fetch rides
## (the P3 production surface by default).
func scatter_set_surface(s: Object) -> void:
	if _scatter_surface != null \
			and _scatter_surface.has_signal("item_downloaded") \
			and _scatter_surface.is_connected("item_downloaded",
				_on_scatter_item_downloaded):
		_scatter_surface.disconnect("item_downloaded",
			_on_scatter_item_downloaded)
	_scatter_surface = s
	if _scatter_surface != null \
			and _scatter_surface.has_signal("item_downloaded"):
		_scatter_surface.connect("item_downloaded",
			_on_scatter_item_downloaded)


func _scatter_get_surface() -> Object:
	if _scatter_surface == null:
		var adapter = LevelPublisher.SteamUGCSurface.new()
		adapter.name = "ScatterUGCSurface"
		add_child(adapter)
		scatter_set_surface(adapter)
	return _scatter_surface


func _scatter_surface_available() -> bool:
	var s := _scatter_get_surface()
	return s != null and bool(s.call("available"))


## The download screen (created lazily, one per peer).
func scatter_screen() -> CanvasLayer:
	if _scatter_screen == null:
		_scatter_screen = load(
			"res://scenes/ui/scatter_download.tscn").instantiate()
		_scatter_screen.name = "ScatterDownload"
		add_child(_scatter_screen)
		_scatter_screen.connect("cancel_pressed",
			scatter_cancel_local)
	return _scatter_screen


## Section 6.1: at world entry, refresh the manifest if stale
## — never the pool. No designated floor, no fetch: nothing
## else happens here.
func scatter_world_entered() -> void:
	var client := scatter_pool_client()
	if not _scatter_manifest_hooked:
		_scatter_manifest_hooked = true
		client.connect("manifest_state_changed",
			_on_scatter_manifest_state)
	client.call("refresh")


func _on_scatter_manifest_state(state: String,
		message: String) -> void:
	# Finding A: a fresh pool's manifest item is invisible to
	# tag queries for ~30-40 minutes. Not found YET is a
	# retry-later posture, never an empty pool, never an error.
	if state == "failed" and message.contains(
			"no pool manifest item found"):
		print("[Scatter] Pool manifest not visible yet — "
			+ "retrying at the next world entry (fresh pools "
			+ "take ~30-40 min to appear in Workshop queries).")


# --- The door / request entry points ---

## The street door's entry (TransferTrigger routes here):
## floor 0, entry=true, through the pending-entry machine.
func scatter_door_entry(building_key: String) -> void:
	scatter_request_entry(building_key, 0, true)


## Ask for an entry. The server resolves directly; a client
## asks the server (the train-family request pattern). The
## server decides: not scattered -> today's normal broadcast;
## scattered -> the pending-entry flow.
func scatter_request_entry(building_key: String, floor_idx: int,
		entry_flag: bool) -> void:
	if multiplayer.is_server():
		_scatter_server_resolve(multiplayer.get_unique_id(),
			building_key, floor_idx, entry_flag)
	else:
		rpc_id(server_peer_id, "scatter_entry_request",
			building_key, floor_idx, entry_flag)


@rpc("any_peer", "call_remote", "reliable")
func scatter_entry_request(building_key: String, floor_idx: int,
		entry_flag: bool) -> void:
	if not multiplayer.is_server():
		return
	_scatter_server_resolve(
		multiplayer.get_remote_sender_id(), building_key,
		floor_idx, entry_flag)


## Server: resolve one entry request.
func _scatter_server_resolve(peer: int, key: String,
		floor_idx: int, entry_flag: bool) -> void:
	if not _scatter_pending.is_empty():
		push_warning("[Scatter] Entry request for %s while a "
			% key + "pending entry is open — ignoring.")
		return
	var existing: Dictionary = ScatterLock.locked_entry(
		Dungeon.scatter_ledger, key)
	if not existing.is_empty():
		# Amendment 3: the entered building's lock governs —
		# never recomputed against a newer manifest.
		if str(existing.get("outcome", "")) == "tombstoned":
			_scatter_server_finalize_generated(key, floor_idx,
				entry_flag, "tombstoned", "")
			return
		# Issue #313 P6 (§9.9 cache policy, the spec's
		# recommendation implemented as the design default):
		# a MANIFEST tombstone kills the lock at entry. The
		# pinned pool's tombstone list is consulted BEFORE
		# the pending entry opens, so a cached copy of a
		# tombstoned level stops being served — the lock
		# dies here, to the spoken fallback, never to a
		# silent reshuffle, and the death is recorded on
		# the lock. (A fetch-time hash mismatch is a
		# different signal and keeps its own
		# tombstone-for-this-lock outcome in the barrier.)
		var lock_fid := int(existing.get("file_id", 0))
		var pclient := scatter_pool_client()
		var tombs: Array = pclient.call("tombstones")
		for t in tombs:
			if t is Dictionary and int(t.get("file_id", 0)) \
					== lock_fid:
				_scatter_server_finalize_generated(key,
					floor_idx, entry_flag, "tombstoned",
					ScatterLock.OUTCOME_TOMBSTONED)
				return
		_scatter_server_open(peer, key, floor_idx, entry_flag,
			ScatterLock.descriptor_for(existing))
		return
	if not ScatterLock.is_eligible_now(key):
		# Not scattered: today's path, unchanged.
		rpc("load_floor", key, floor_idx, entry_flag)
		return
	var client := scatter_pool_client()
	if not bool(client.call("has_cache")):
		# Finding A posture: no verified manifest yet — the
		# building simply takes the normal entry; designation
		# waits for a later visit with a pinned pool.
		print("[Scatter] No pinned pool manifest yet — %s "
			% key + "takes the normal entry (retry-later).")
		rpc("load_floor", key, floor_idx, entry_flag)
		return
	var winner: Dictionary = ScatterLock.designate(
		client.call("entries"), key)
	if winner.is_empty():
		rpc("load_floor", key, floor_idx, entry_flag)
		return
	var entry := ScatterLock.make_ledger_entry(winner,
		int(client.call("pinned_version")))
	_scatter_write_ledger(key, entry)
	_scatter_server_open(peer, key, floor_idx, entry_flag,
		ScatterLock.descriptor_for(entry))


## Server: open the pending entry and broadcast it.
func _scatter_server_open(initiator: int, key: String,
		floor_idx: int, entry_flag: bool,
		descriptor: Dictionary) -> void:
	var expected: Array = [multiplayer.get_unique_id()]
	for p in multiplayer.get_peers():
		expected.append(int(p))
	var states: Dictionary = {}
	for p in expected:
		states[p] = "fetching"
	_scatter_pending = {
		"key": key, "floor_idx": floor_idx, "entry": entry_flag,
		"initiator": initiator, "descriptor": descriptor,
		"expected": expected, "ready": {}, "states": states,
		"mismatch": false,
		"started_msec": Time.get_ticks_msec()}
	rpc("scatter_pending_open", key, floor_idx, entry_flag,
		descriptor)
	_scatter_broadcast_states()


# --- The local leg (every peer) ---

## The pending entry opens on this peer: cache first (the
## offline path — no surface touched on a hit), then the
## Workshop download behind the download screen, then the
## host-bytes path when Steam cannot serve the fetch.
@rpc("any_peer", "call_local")
func scatter_pending_open(key: String, floor_idx: int,
		entry_flag: bool, descriptor: Dictionary) -> void:
	_scatter_local = {
		"key": key, "floor_idx": floor_idx, "entry": entry_flag,
		"descriptor": descriptor, "phase": "fetching",
		"fetch_started_msec": Time.get_ticks_msec(),
		"host_requested": false, "saw_mismatch": false,
		"peer_states": {}}
	var fid := int(descriptor.get("file_id", 0))
	var sha := str(descriptor.get("content_sha256", ""))
	var hit := ScatterLock.cache_read(fid, sha)
	if bool(hit.get("ok", false)):
		_scatter_report_ready()
		return
	if _scatter_surface_available():
		scatter_screen().call("show_fetch", descriptor, "")
		_scatter_get_surface().call("download_item", fid)
	else:
		# Offline/no-Steam with no cache: the host may still
		# hold the pinned bytes; if it does not, the vote is
		# the offline fallback — spoken, never silent.
		_scatter_request_host_bytes("Steam is unreachable — "
			+ "asking the host for the level…")


func _scatter_close_local() -> void:
	if not _scatter_local.is_empty():
		_scatter_local["phase"] = "done"
	if _scatter_screen != null:
		_scatter_screen.call("close_screen")


func _scatter_report_ready() -> void:
	_scatter_local["phase"] = "ready"
	if multiplayer.is_server():
		_scatter_server_note_ready(multiplayer.get_unique_id())
	else:
		rpc_id(server_peer_id, "scatter_peer_ready")


func _scatter_report_fallback(reason: String) -> void:
	_scatter_local["phase"] = "done"
	if multiplayer.is_server():
		_scatter_server_note_fallback(
			multiplayer.get_unique_id(), reason)
	else:
		rpc_id(server_peer_id, "scatter_fallback_vote", reason)


## The screen's Cancel button (and the suite) land here: a
## cancel is a vote like any other — the SERVER decides what
## it means (section 9.6: abort only before anyone commits).
func scatter_cancel_local() -> void:
	if _scatter_local.is_empty():
		return
	if multiplayer.is_server():
		_scatter_server_note_cancel(multiplayer.get_unique_id())
	else:
		rpc_id(server_peer_id, "scatter_cancel_vote")


@rpc("any_peer", "call_remote", "reliable")
func scatter_peer_ready() -> void:
	if multiplayer.is_server():
		_scatter_server_note_ready(
			multiplayer.get_remote_sender_id())


@rpc("any_peer", "call_remote", "reliable")
func scatter_fallback_vote(reason: String) -> void:
	if multiplayer.is_server():
		_scatter_server_note_fallback(
			multiplayer.get_remote_sender_id(), reason)


@rpc("any_peer", "call_remote", "reliable")
func scatter_cancel_vote() -> void:
	if multiplayer.is_server():
		_scatter_server_note_cancel(
			multiplayer.get_remote_sender_id())


# --- The server barrier ---

func _scatter_server_note_ready(peer: int) -> void:
	if _scatter_pending.is_empty():
		return
	var expected: Array = _scatter_pending["expected"]
	if not expected.has(peer):
		return
	(_scatter_pending["ready"] as Dictionary)[peer] = true
	(_scatter_pending["states"] as Dictionary)[peer] = "ready"
	_scatter_broadcast_states()
	_scatter_barrier_check()


func _scatter_server_note_fallback(peer: int,
		reason: String) -> void:
	if _scatter_pending.is_empty():
		return
	if reason == "hash_mismatch":
		_scatter_pending["mismatch"] = true
	var outcome := ScatterLock.OUTCOME_FALLBACK
	if bool(_scatter_pending.get("mismatch", false)):
		outcome = ScatterLock.OUTCOME_TOMBSTONED
	_scatter_server_finalize_generated(
		str(_scatter_pending["key"]),
		int(_scatter_pending["floor_idx"]),
		bool(_scatter_pending["entry"]), reason, outcome)


func _scatter_server_note_cancel(peer: int) -> void:
	if _scatter_pending.is_empty():
		return
	# Section 9.6: the initiator cancelling before anyone has
	# committed (readied) aborts back to the street; after a
	# commit, a cancel is a party-wide generated entry.
	if peer == int(_scatter_pending.get("initiator", -1)) \
			and (_scatter_pending.get("ready", {})
				as Dictionary).is_empty():
		var key := str(_scatter_pending.get("key", ""))
		_scatter_pending = {}
		_scatter_write_outcome(key,
			ScatterLock.OUTCOME_FALLBACK)
		rpc("scatter_pending_aborted", key,
			ScatterLock.fallback_line("cancelled"))
		return
	_scatter_server_finalize_generated(
		str(_scatter_pending.get("key", "")),
		int(_scatter_pending.get("floor_idx", 0)),
		bool(_scatter_pending.get("entry", false)), "cancelled",
		ScatterLock.OUTCOME_FALLBACK)


func _scatter_barrier_check() -> void:
	if _scatter_pending.is_empty():
		return
	var expected: Array = _scatter_pending["expected"]
	var ready: Dictionary = _scatter_pending["ready"]
	for p in expected:
		if not ready.has(p):
			return
	_scatter_server_finalize_designed()


func _scatter_server_finalize_designed() -> void:
	var key := str(_scatter_pending.get("key", ""))
	var floor_idx := int(_scatter_pending.get("floor_idx", 0))
	var entry_flag := bool(_scatter_pending.get("entry", false))
	_scatter_pending = {}
	_scatter_write_outcome(key, ScatterLock.OUTCOME_FETCHED)
	rpc("scatter_enter_designed", key, floor_idx, entry_flag)


## Robust to no open pending (the continue path's tombstoned
## lock resolves without ever opening one).
func _scatter_server_finalize_generated(key: String,
		floor_idx: int, entry_flag: bool, reason: String,
		outcome: String) -> void:
	if not _scatter_pending.is_empty() \
			and str(_scatter_pending.get("key", "")) == key:
		_scatter_pending = {}
	if outcome != "":
		_scatter_write_outcome(key, outcome)
	rpc("scatter_enter_generated", key, floor_idx, entry_flag,
		reason)


@rpc("any_peer", "call_local")
func scatter_enter_designed(key: String, floor_idx: int,
		entry_flag: bool) -> void:
	_scatter_close_local()
	load_floor(key, floor_idx, entry_flag)


@rpc("any_peer", "call_local")
func scatter_enter_generated(key: String, floor_idx: int,
		entry_flag: bool, reason: String) -> void:
	_scatter_close_local()
	_scatter_notice = {"key": key,
		"line": ScatterLock.fallback_line(reason)}
	load_floor(key, floor_idx, entry_flag)


@rpc("any_peer", "call_local")
func scatter_pending_aborted(key: String, line: String) -> void:
	_scatter_close_local()
	if _scatter_screen != null and _scatter_screen.visible:
		_scatter_screen.call("show_message", line)


## The dungeon scene picks the fallback line up at entry
## (Dungeon._ready): the honest line at the arrival toast,
## never a credit, never silent.
func scatter_take_notice(key: String) -> Dictionary:
	if str(_scatter_notice.get("key", "")) != key:
		return {}
	var out: Dictionary = _scatter_notice
	_scatter_notice = {}
	return out


# --- Per-peer status ---

func _scatter_broadcast_states() -> void:
	if _scatter_pending.is_empty():
		return
	rpc("scatter_peer_status", _scatter_pending["states"])


@rpc("any_peer", "call_local")
func scatter_peer_status(states: Dictionary) -> void:
	if _scatter_local.is_empty():
		return
	_scatter_local["peer_states"] = states
	if _scatter_screen != null and _scatter_screen.visible:
		var lines: Array = []
		var ids: Array = states.keys()
		ids.sort()
		for p in ids:
			var who := "You" if int(p) == multiplayer \
				.get_unique_id() else member_name(int(p))
			lines.append("%s — %s" % [who,
				"ready" if str(states[p]) == "ready"
				else "fetching…"])
		_scatter_screen.call("set_peers", "\n".join(lines))


# --- The download + the host-bytes fallback ---

func _on_scatter_item_downloaded(result: int,
		file_id: int) -> void:
	if _scatter_local.is_empty() \
			or str(_scatter_local.get("phase", "")) != "fetching":
		return
	var descriptor: Dictionary = _scatter_local["descriptor"]
	if file_id != int(descriptor.get("file_id", 0)):
		return
	if result != 1:
		_scatter_request_host_bytes("The download failed — "
			+ "asking the host for the level…")
		return
	var folder := str(_scatter_get_surface().call(
		"install_folder", file_id))
	var path := folder + "/" + ScatterLock.LEVEL_FILENAME
	if folder == "" or not FileAccess.file_exists(path):
		_scatter_request_host_bytes("The download delivered "
			+ "no files — asking the host for the level…")
		return
	var text := FileAccess.get_file_as_string(path)
	var verdict := ScatterLock.verify_download(text,
		str(descriptor.get("content_sha256", "")))
	if bool(verdict.get("ok", false)):
		ScatterLock.cache_write(file_id,
			str(descriptor.get("content_sha256", "")), text)
		if _scatter_screen != null:
			_scatter_screen.call("set_status",
				"Ready — waiting for the party…")
		_scatter_report_ready()
		return
	if bool(verdict.get("mismatch", false)):
		_scatter_local["saw_mismatch"] = true
	_scatter_request_host_bytes("The downloaded level did not "
		+ "match its pin — asking the host for the level…")


## Ask the host for the exact pinned bytes (the Warlord
## pattern). The host answers from its own verified cache or
## says it does not have them.
func _scatter_request_host_bytes(status: String) -> void:
	if _scatter_local.is_empty():
		return
	_scatter_local["phase"] = "host_wait"
	_scatter_local["host_requested"] = true
	if _scatter_screen != null and _scatter_screen.visible:
		_scatter_screen.call("set_status", status)
	if multiplayer.is_server():
		# The host IS this peer: its cache is this peer's
		# cache, which just missed — the vote is honest. A
		# mismatch this peer already saw still names itself:
		# the pinned bytes exist nowhere reachable, which is
		# the tombstone-for-this-lock outcome.
		if bool(_scatter_local.get("saw_mismatch", false)):
			_scatter_report_fallback("hash_mismatch")
		else:
			_scatter_report_fallback("offline" if status
				.begins_with("Steam is unreachable")
				else "host_lacks")
	else:
		rpc_id(server_peer_id, "scatter_host_bytes_request")


@rpc("any_peer", "call_remote", "reliable")
func scatter_host_bytes_request() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if _scatter_pending.is_empty():
		return
	var descriptor: Dictionary = _scatter_pending["descriptor"]
	var hit := ScatterLock.cache_read(
		int(descriptor.get("file_id", 0)),
		str(descriptor.get("content_sha256", "")))
	if bool(hit.get("ok", false)):
		var text := FileAccess.get_file_as_string(
			ScatterLock.cache_path(
				int(descriptor.get("file_id", 0)),
				str(descriptor.get("content_sha256", ""))))
		rpc_id(sender, "scatter_host_bytes", text)
	else:
		rpc_id(sender, "scatter_host_bytes_missing")


@rpc("any_peer", "call_remote", "reliable")
func scatter_host_bytes(text: String) -> void:
	if _scatter_local.is_empty() \
			or str(_scatter_local.get("phase", "")) != "host_wait":
		return
	var descriptor: Dictionary = _scatter_local["descriptor"]
	var verdict := ScatterLock.verify_download(text,
		str(descriptor.get("content_sha256", "")))
	if bool(verdict.get("ok", false)):
		ScatterLock.cache_write(
			int(descriptor.get("file_id", 0)),
			str(descriptor.get("content_sha256", "")), text)
		_scatter_report_ready()
	elif bool(verdict.get("mismatch", false)) \
			or bool(_scatter_local.get("saw_mismatch", false)):
		_scatter_report_fallback("hash_mismatch")
	else:
		_scatter_report_fallback("host_bytes_invalid")


@rpc("any_peer", "call_remote", "reliable")
func scatter_host_bytes_missing() -> void:
	if _scatter_local.is_empty() \
			or str(_scatter_local.get("phase", "")) != "host_wait":
		return
	if bool(_scatter_local.get("saw_mismatch", false)):
		_scatter_report_fallback("hash_mismatch")
	else:
		_scatter_report_fallback("host_lacks")


# --- Disconnects + timeouts ---

## Server: a departed peer leaves the barrier (the Warlord
## ack-guard precedent) — the barrier re-evaluates without
## them, and completes when only ready peers remain.
func scatter_on_peer_disconnected(id: int) -> void:
	if _scatter_pending.is_empty():
		return
	var expected: Array = _scatter_pending["expected"]
	if not expected.has(id):
		return
	expected.erase(id)
	(_scatter_pending["states"] as Dictionary).erase(id)
	(_scatter_pending["ready"] as Dictionary).erase(id)
	if expected.is_empty():
		print("[Scatter] Every peer left the pending entry "
			+ "for %s — clearing it." % str(
				_scatter_pending["key"]))
		_scatter_pending = {}
		return
	_scatter_broadcast_states()
	_scatter_barrier_check()


## The machine's clocks. The server's barrier timeout is
## checked FIRST (its finalize closes the local leg, so a
## stale local fetch clock can never pre-empt the spoken
## timeout outcome).
func _scatter_tick(now_msec: int) -> void:
	if multiplayer.is_server() and not _scatter_pending.is_empty():
		if now_msec - int(_scatter_pending["started_msec"]) \
				>= SCATTER_PENDING_TIMEOUT_MSEC:
			_scatter_server_finalize_generated(
				str(_scatter_pending["key"]),
				int(_scatter_pending["floor_idx"]),
				bool(_scatter_pending["entry"]), "timeout",
				ScatterLock.OUTCOME_FALLBACK)
			return
	if _scatter_local.is_empty():
		return
	if str(_scatter_local.get("phase", "")) == "fetching" \
			and now_msec - int(_scatter_local.get(
				"fetch_started_msec", now_msec)) \
				>= SCATTER_FETCH_TIMEOUT_MSEC:
		_scatter_request_host_bytes("The download timed out — "
			+ "asking the host for the level…")


# --- The ledger write/sync + the load_floor stash ---

## Server: write (or outcome-update) a ledger entry, sync it
## on the sync_floor_cleared server-origin pattern, and stamp
## the Act 2 clock so the run file carries it.
func _scatter_write_ledger(key: String, entry: Dictionary) -> void:
	if not multiplayer.is_server():
		return
	Dungeon.scatter_ledger[key] = entry.duplicate(true)
	rpc("sync_scatter_ledger", key, entry)
	Dungeon.save_act2_clock()


func _scatter_write_outcome(key: String, outcome: String) -> void:
	if not multiplayer.is_server():
		return
	var entry: Dictionary = ScatterLock.locked_entry(
		Dungeon.scatter_ledger, key)
	if entry.is_empty():
		return
	if str(entry.get("outcome", "")) == outcome:
		return
	entry["outcome"] = outcome
	_scatter_write_ledger(key, entry)


@rpc("any_peer", "call_local")
func sync_scatter_ledger(key: String, entry: Dictionary) -> void:
	# Server-origin only (the sync_floor_cleared discipline).
	if multiplayer.get_remote_sender_id() not in [0, 1]:
		return
	if int(entry.get("file_id", 0)) <= 0:
		return
	Dungeon.scatter_ledger[key] = entry.duplicate(true)


## load_floor's stash (called from the handler itself): a
## fetched lock stages its designed payload from the verified
## cache, so every transfer into the building — street entry,
## stairs, the cab, a continue — builds the designed floor
## through the P1 seam. Any other outcome stages nothing.
func _scatter_stash_for_floor(building_key: String) -> void:
	var entry: Dictionary = ScatterLock.locked_entry(
		Dungeon.scatter_ledger, building_key)
	if entry.is_empty():
		return
	if str(entry.get("outcome", "")) != ScatterLock.OUTCOME_FETCHED:
		return
	var hit := ScatterLock.cache_read(
		int(entry.get("file_id", 0)),
		str(entry.get("content_sha256", "")))
	if bool(hit.get("ok", false)):
		DesignedLevel.set_pending(hit["data"])
	else:
		push_warning("[Scatter] Fetched lock for %s but the "
			% building_key + "verified cache copy is gone — "
			+ "the generated floor builds instead.")


## Issue #205: the party transfer OUT of a building, back to
## the street at the anchor building's doorstep.
@rpc("any_peer", "call_local")
func load_world_from_floor() -> void:
	if not _begin_transfer("load_world_from_floor",
			Dungeon.WORLD_SCENE):
		return
	_capture_own_state()
	Dungeon.floor_key = ""
	Dungeon.floor_index = 0
	Dungeon.act2_context = "world"
	Dungeon.act2_spawn_at = "doorstep"
	if multiplayer.is_server():
		Dungeon.save_act2_clock()
		# Issue #209: leaving the building abandons the
		# attempt — no post; re-entry starts a fresh one.
		Dungeon.attempt_clear()
		# Issue #291: the boss clock abandons with it.
		Dungeon.boss_timer_clear()
	_queue_scene_transfer()


@rpc("any_peer", "call_local")
func load_station(level_number: int) -> void:
	if not _begin_transfer("load_station",
			"res://scenes/station/elevator_cab.tscn"):
		return
	Station.next_level_number = level_number
	_queue_scene_transfer()


# --- Issue #244 Phase T3: the Act 2 train ----------------
# The train's state lives in Dungeon.train_state and is
# server-owned; this autoload carries its rpcs because it
# is the only host present in every scene a peer can be in
# (world, building, or the train interior itself). Motion
# is parametric (spec §4.3): the server broadcasts state +
# its elapsed msec, every peer stamps a local departure
# tick and computes position from TrainNetwork — no
# per-frame position RPCs. All addressing is by peer id.

const TrainNetwork := preload("res://scripts/world/train_network.gd")
const WorldGen := preload("res://scripts/world/world_gen.gd")
const TRAIN_SCENE := "res://scenes/station/train_interior.tscn"

## The server's own departure tick (its clock only).
var _train_departed_msec := 0

## Issue #264: a leg departure deferred because the
## set's threaded derivation was unpublished when it
## was attempted; _process retries it on publication.
var _depart_owed := false

## The server's arrival tick at an intermediate stop
## (issue #244 T6): the dwell clock starts here.
var _train_stopped_msec := 0


## Elapsed msec of the current leg on the server's clock.
func train_elapsed_msec() -> int:
	if str(Dungeon.train_state.get("status", "")) != "moving":
		return 0
	return Time.get_ticks_msec() - _train_departed_msec


## This peer's elapsed msec (its own stamped tick).
func train_local_elapsed_msec() -> int:
	if str(Dungeon.train_state.get("status", "")) != "moving":
		return 0
	return Time.get_ticks_msec() - Dungeon.train_local_departed_msec


## A fresh session starts the train at home (server, at
## world begin). Session state only — never saved.
func train_ensure_state() -> void:
	if Dungeon.train_state.is_empty():
		Dungeon.train_state = TrainNetwork.initial_state()


## Broadcast the state with the server's elapsed stamp.
func _train_broadcast() -> void:
	rpc("rpc_train_state", Dungeon.train_state,
		train_elapsed_msec())


## Apply a received state (the rpc below, the world
## snapshot, and the server's own local applications all
## land here): stamp the local tick, then fire the beats —
## interior forwarding for riders, positional cues for
## world peers (the departure whistle at the origin
## station, the brake at the destination; riders hear both
## through the interior's own machinery).
func train_apply_state(state: Dictionary, elapsed_msec: int) -> void:
	var prev := str(Dungeon.train_state.get("status", "idle"))
	Dungeon.train_state = state.duplicate(true)
	if str(state.get("status", "")) == "moving":
		Dungeon.train_local_departed_msec = \
			Time.get_ticks_msec() - elapsed_msec
	var interiors := get_tree().get_nodes_in_group("train_interior")
	var now_status := str(state.get("status", "idle"))
	if interiors.size() > 0:
		var car := interiors[0]
		if now_status == "moving" and prev != "moving":
			car.call("apply_world_departure",
				_train_dest_label(state),
				maxf((int(state.get("duration_msec", 0))
					- elapsed_msec) / 1000.0, 0.0))
		elif (now_status == "idle" or now_status == "stopped") \
				and prev == "moving":
			# Final settle AND intermediate stops (T6)
			# both run the car's arrival beat: doors,
			# brake, the disembark body at this station.
			car.call("apply_world_arrival")
		car.call("apply_world_riders", state.get("riders", {}))
		return
	# World-context cues (positioned at the stations).
	var wr := get_tree().get_first_node_in_group("world_root")
	if wr == null:
		return
	var hb: Dictionary = Dungeon.home_building()
	var hc := Vector2((hb["origin"] as Vector3).x,
		(hb["origin"] as Vector3).z)
	var hs := Vector2((hb["doorstep"] as Vector3).x,
		(hb["doorstep"] as Vector3).z)
	if now_status == "moving" and prev != "moving":
		var path: Array = state.get("path", [])
		if not path.is_empty():
			var p0 := TrainNetwork.train_position(
				WorldGen.WORLD_SEED, Dungeon.act2_train_cities,
				hc, hs, state, 0)
			AudioManager.sfx("train_whistle", p0["pos"])
	elif (now_status == "idle" or now_status == "stopped") \
			and prev == "moving":
		# Issue #264: the arrival beat just grew the
		# set (expansion), so its bundle may still be
		# deriving. The brake sound's position falls
		# back to the arrival station's pure frame
		# point (bundle-free) while unpublished.
		var brake_pos: Vector3
		if TrainNetwork.bundle_ready(WorldGen.WORLD_SEED,
				Dungeon.act2_train_cities, hc, hs):
			var p1 := TrainNetwork.train_position(
				WorldGen.WORLD_SEED,
				Dungeon.act2_train_cities, hc, hs, state, 0)
			brake_pos = p1["pos"]
		else:
			TrainNetwork.request_bundle(WorldGen.WORLD_SEED,
				Dungeon.act2_train_cities, hc, hs)
			var fr := TrainNetwork.station_frame(
				WorldGen.WORLD_SEED,
				Dungeon.act2_train_cities, hc, hs,
				str(state.get("at", "home")))
			var fp: Vector2 = fr["pt"]
			brake_pos = Vector3(fp.x,
				WorldGen.height_at(WorldGen.WORLD_SEED,
					fp.x, fp.y) + TrainNetwork.RAIL_TOP,
				fp.y)
		AudioManager.sfx("train_brake", brake_pos)


func _train_dest_label(state: Dictionary) -> String:
	var path: Array = state.get("path", [])
	if path.is_empty():
		return ""
	var dest := str(path[path.size() - 1])
	return "HOME" if dest == "home" else dest


@rpc("any_peer", "call_local", "reliable")
func rpc_train_state(state: Dictionary, elapsed_msec: int) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		return
	train_apply_state(state, elapsed_msec)


# --- Server logic (peer-explicit; the suite drives these
# --- directly, the wrappers below route live calls). -----

## Boarding (spec §4.4): individual, any time the train
## stands idle. The boarder's own client checked the train
## is at their station (the consist is the interactable);
## the server owns the roster.
func train_board_server(peer: int, class_id: String,
		steam_id: int) -> bool:
	if not multiplayer.is_server():
		return false
	train_ensure_state()
	if str(Dungeon.train_state.get("status", "")) == "moving":
		return false
	var riders: Dictionary = Dungeon.train_state.get("riders", {})
	riders[peer] = [class_id, steam_id]
	Dungeon.train_state["riders"] = riders
	_train_broadcast()
	_train_grant(peer)
	return true


func _train_grant(peer: int) -> void:
	var classes := {}
	var steams := {}
	var riders: Dictionary = Dungeon.train_state.get("riders", {})
	for pid in riders:
		var info: Array = riders[pid]
		classes[pid] = str(info[0])
		steams[pid] = int(info[1])
	if peer == multiplayer.get_unique_id():
		train_board_granted(classes, steams)
	else:
		rpc_id(peer, "train_board_granted", classes, steams)


@rpc("any_peer", "call_remote", "reliable")
func train_board_request(class_id: String, steam_id: int) -> void:
	if not multiplayer.is_server():
		return
	train_board_server(multiplayer.get_remote_sender_id(),
		class_id, steam_id)


## The boarder's hop: handoff statics in the legacy shape,
## world_ride set, then the interior scene.
@rpc("any_peer", "call_remote", "reliable")
func train_board_granted(classes: Dictionary,
		steams: Dictionary) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != NetworkManager.server_peer_id:
		return
	if not _begin_transfer("train_board_granted", TRAIN_SCENE):
		return
	TrainInterior.passenger_classes = classes
	TrainInterior.passenger_steam_ids = steams
	TrainInterior.ride_theme_id = "village"
	TrainInterior.doors_locked = false
	TrainInterior.world_ride = true
	_queue_scene_transfer()


## Departure (F6): the course confirmation, validated on
## the server — idle train, plotter aboard, course starts
## at the train, every node discovered, route exists.
## Carries whoever is aboard; nobody else is consulted.
func train_confirm_server(peer: int, course: Array) -> bool:
	if not multiplayer.is_server():
		return false
	train_ensure_state()
	var st := Dungeon.train_state
	if str(st.get("status", "")) != "idle":
		return false
	var riders: Dictionary = st.get("riders", {})
	if not riders.has(peer):
		return false
	return _train_depart(course, false)


## Summon (F4): a station whose train stands idle
## elsewhere calls it in — the run is empty, same motion.
## Aboard riders block a summon (they hold the train).
func train_summon_server(peer: int, station: String) -> bool:
	if not multiplayer.is_server():
		return false
	train_ensure_state()
	var st := Dungeon.train_state
	if str(st.get("status", "")) != "idle":
		return false
	if not (st.get("riders", {}) as Dictionary).is_empty():
		return false
	if station == str(st.get("at", "")):
		return false
	return _train_depart([str(st.get("at", "home")), station],
		true)


## Shared departure: validate the course, then depart
## its FIRST leg (issue #244 T6: the ride is leg-wise —
## the train stops at every plotted node, §5). The full
## course is validated up front (any unroutable leg
## refuses the whole confirm); each leg's motion is
## routed as it departs. Course-locked from this moment
## (§9-T3: mid-ride course lock is the moving state
## itself — confirms and summons both refuse).
func _train_depart(course: Array, empty_run: bool) -> bool:
	var st := Dungeon.train_state
	if course.size() < 2:
		return false
	if str(course[0]) != str(st.get("at", "")):
		return false
	for k in course:
		if str(k) != "home" and not Dungeon.act2_train_cities.has(str(k)):
			return false
	var hb: Dictionary = Dungeon.home_building()
	var hc := Vector2((hb["origin"] as Vector3).x,
		(hb["origin"] as Vector3).z)
	var hs := Vector2((hb["doorstep"] as Vector3).x,
		(hb["doorstep"] as Vector3).z)
	# Issue #264: the course validation reads the
	# set's bundle; while the threaded derivation is
	# unpublished the confirm/summon refuses WITHOUT
	# consuming anything (the draft stands, no course
	# is locked) — the rider re-confirms once the
	# chart's plotting bar clears. The leg departure
	# below additionally defers-and-retries, for the
	# continuation path that has no draft to protect.
	if not TrainNetwork.bundle_ready(WorldGen.WORLD_SEED,
			Dungeon.act2_train_cities, hc, hs):
		TrainNetwork.request_bundle(WorldGen.WORLD_SEED,
			Dungeon.act2_train_cities, hc, hs)
		return false
	var whole := TrainNetwork.route_path(WorldGen.WORLD_SEED,
		Dungeon.act2_train_cities, hc, hs, course)
	if float(whole["length"]) <= 0.0:
		return false
	st["course"] = course.duplicate()
	st["legs"] = course.slice(1)
	st["empty_run"] = empty_run
	if empty_run:
		st["riders"] = {}
	# The plotted draft is consumed by the departure
	# (issue #244 T4, §5 locking).
	Dungeon.train_draft = []
	rpc("rpc_train_draft", [])
	return _train_depart_leg()


## Depart the current leg: from the train's node to the
## head of the remaining legs. Shared by the initial
## departure and by a stop's continuation (T6).
func _train_depart_leg() -> bool:
	var st := Dungeon.train_state
	var legs: Array = st.get("legs", [])
	if legs.is_empty():
		return false
	var hb: Dictionary = Dungeon.home_building()
	var hc := Vector2((hb["origin"] as Vector3).x,
		(hb["origin"] as Vector3).z)
	var hs := Vector2((hb["doorstep"] as Vector3).x,
		(hb["doorstep"] as Vector3).z)
	# Issue #264: the leg's route reads the set's
	# bundle; while the threaded derivation is
	# unpublished the departure DEFERS — course and
	# legs stand — and _process retries it on
	# publication. (The chart's own pending state
	# means a rider normally never reaches this gate;
	# the train physically cannot leave before its
	# track record exists.)
	if not TrainNetwork.bundle_ready(WorldGen.WORLD_SEED,
			Dungeon.act2_train_cities, hc, hs):
		TrainNetwork.request_bundle(WorldGen.WORLD_SEED,
			Dungeon.act2_train_cities, hc, hs)
		_depart_owed = true
		return false
	var rp := TrainNetwork.route_path(WorldGen.WORLD_SEED,
		Dungeon.act2_train_cities, hc, hs,
		[str(st.get("at", "home")), str(legs[0])])
	if float(rp["length"]) <= 0.0:
		return false
	st["status"] = "moving"
	st["path"] = rp["nodes"]
	st["duration_msec"] = TrainNetwork.duration_msec_for(
		float(rp["length"]))
	_train_departed_msec = Time.get_ticks_msec()
	_train_broadcast()
	return true


## Continue from an intermediate stop (issue #244 T6):
## depart the course's next leg. Jesse's dwell ruling
## (2026-11-02): the train departs a stop ONLY when a
## rider confirms — no timed auto-continue. Confirm
## requires the sender aboard (F6, as for courses).
func train_continue_server(peer: int) -> bool:
	if not multiplayer.is_server():
		return false
	var st := Dungeon.train_state
	if str(st.get("status", "")) != "stopped":
		return false
	if not (st.get("riders", {}) as Dictionary).has(peer):
		return false
	return _train_depart_leg()


## A rider leaves the car (disembark or voluntary exit).
func train_leave_server(peer: int) -> void:
	if not multiplayer.is_server():
		return
	var riders: Dictionary = Dungeon.train_state.get("riders", {})
	if riders.erase(peer):
		Dungeon.train_state["riders"] = riders
		_train_broadcast()


## The arrival beat (server tick): the leg has ended at
## a plotted node. The §6 expansion loop (issue #244
## T5) fires at EVERY plotted-city arrival: the hook
## applies the arrival city's ring locally, and any NEW
## keys ride the discovery sync so every peer's set (and
## chart) grows at once; the record stamps itself
## through the act2_record funnel. If the course has
## legs left, this arrival is a STOP (issue #244 T6,
## §5: stops are the plotted nodes) — the train stands
## at the station, boardable, until the continuation
## departs the next leg; the final plotted node settles
## idle exactly as before.
func train_arrive_server() -> void:
	var st := Dungeon.train_state
	var path: Array = st.get("path", [])
	if path.is_empty():
		return
	var dest := str(path[path.size() - 1])
	var legs: Array = st.get("legs", [])
	if not legs.is_empty() and str(legs[0]) == dest:
		legs = legs.slice(1)
	st["legs"] = legs
	st["at"] = dest
	st["path"] = []
	st["duration_msec"] = 0
	if legs.is_empty():
		st["status"] = "idle"
		st["course"] = []
		st["empty_run"] = false
	else:
		st["status"] = "stopped"
		_train_stopped_msec = Time.get_ticks_msec()
	_train_broadcast()
	if dest != "home":
		var added: Array = Dungeon.train_expand_at(dest)
		if not added.is_empty():
			rpc("rpc_train_discovered_sync", added)


## Issue #244 T5: the discovery sync transport. The
## discovered set is server-owned (§7), so only the
## server's sends apply — the train family's sender
## guard. The transport rides THIS autoload (like every
## train rpc) because the beat lives here and Dungeon
## is a scene class, not an autoload: its own
## rpc_train_discovered (T1) remains the scene-local
## surface. The server's copy already applied inside
## train_expand_at; the applier is idempotent.
@rpc("any_peer", "call_local")
func rpc_train_discovered_sync(added: Array) -> void:
	if multiplayer.get_remote_sender_id() \
			!= server_peer_id:
		return
	Dungeon.apply_train_discovered(added)


func _train_tick() -> void:
	if not multiplayer.is_server():
		return
	if str(Dungeon.train_state.get("status", "")) != "moving":
		return
	if train_elapsed_msec() >= int(Dungeon.train_state.get(
			"duration_msec", 0)):
		train_arrive_server()


# --- Client wrappers (local-or-rpc routing) ---------------

func train_board(class_id: String, steam_id: int) -> void:
	if multiplayer.is_server():
		train_board_server(multiplayer.get_unique_id(),
			class_id, steam_id)
	else:
		rpc_id(NetworkManager.server_peer_id,
			"train_board_request", class_id, steam_id)


func train_confirm(course: Array) -> void:
	if multiplayer.is_server():
		train_confirm_server(multiplayer.get_unique_id(), course)
	else:
		rpc_id(NetworkManager.server_peer_id,
			"train_confirm_request", course)


@rpc("any_peer", "call_remote", "reliable")
func train_confirm_request(course: Array) -> void:
	if multiplayer.is_server():
		train_confirm_server(multiplayer.get_remote_sender_id(),
			course)


func train_summon(station: String) -> void:
	if multiplayer.is_server():
		train_summon_server(multiplayer.get_unique_id(), station)
	else:
		rpc_id(NetworkManager.server_peer_id,
			"train_summon_request", station)


@rpc("any_peer", "call_remote", "reliable")
func train_summon_request(station: String) -> void:
	if multiplayer.is_server():
		train_summon_server(multiplayer.get_remote_sender_id(),
			station)


## Continue from an intermediate stop (issue #244 T6):
## the chart's Confirm while stopped lands here — a
## rider's confirm departs the leg. (Amendment 2: the
## chart is now the sole continuation path.)
func train_continue() -> void:
	if multiplayer.is_server():
		train_continue_server(multiplayer.get_unique_id())
	else:
		rpc_id(NetworkManager.server_peer_id,
			"train_continue_request")


@rpc("any_peer", "call_remote", "reliable")
func train_continue_request() -> void:
	if multiplayer.is_server():
		train_continue_server(
			multiplayer.get_remote_sender_id())


func train_leave() -> void:
	if multiplayer.is_server():
		train_leave_server(multiplayer.get_unique_id())
	else:
		rpc_id(NetworkManager.server_peer_id, "train_leave_request")


@rpc("any_peer", "call_remote", "reliable")
func train_leave_request() -> void:
	if multiplayer.is_server():
		train_leave_server(multiplayer.get_remote_sender_id())


## Issue #255: the chart's Refresh — a manual rescan
## for granted-but-missing cities. Returns the added
## keys when it runs locally (server/solo); a client's
## press is a request the server answers through the
## existing discovery sync, so the client seat returns
## empty here and its chart updates from the sync.
func train_refresh() -> Array:
	if multiplayer.is_server():
		return train_refresh_server()
	rpc_id(NetworkManager.server_peer_id,
		"train_refresh_request")
	return []


@rpc("any_peer", "call_remote", "reliable")
func train_refresh_request() -> void:
	if multiplayer.is_server():
		train_refresh_server()


## The server leg: compute + apply the rescan;
## additions ride the existing discovery sync (the
## arrival beat's transport). Nothing missing -> no
## sync is sent; the rescan is a silent no-op.
func train_refresh_server() -> Array:
	if not multiplayer.is_server():
		return []
	var added: Array = Dungeon.train_rescan_granted()
	if not added.is_empty():
		rpc("rpc_train_discovered_sync", added)
	return added


## The world-mode ride-state pull (#135's pattern, NM
## hosted): a late-loading rider asks; the server answers
## with the state + its elapsed stamp.
func train_pull_state() -> void:
	if multiplayer.is_server():
		train_apply_state(Dungeon.train_state,
			train_elapsed_msec())
	else:
		rpc_id(NetworkManager.server_peer_id,
			"train_state_request")


@rpc("any_peer", "call_remote", "reliable")
func train_state_request() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		return
	rpc_id(sender, "rpc_train_state", Dungeon.train_state,
		train_elapsed_msec())


## --- Issue #244 T4: the shared course draft (§7 — any
## rider drafts, last editor wins; the server validates
## only at confirm). The draft holds destination keys;
## the train's node is the implicit origin.

func train_publish_draft(course: Array) -> void:
	if multiplayer.is_server():
		Dungeon.train_draft = course.duplicate()
		rpc("rpc_train_draft", course)
	else:
		rpc_id(NetworkManager.server_peer_id,
			"train_draft_request", course)


@rpc("any_peer", "call_remote", "reliable")
func train_draft_request(course: Array) -> void:
	if not multiplayer.is_server():
		return
	Dungeon.train_draft = course.duplicate()
	rpc("rpc_train_draft", course)


@rpc("any_peer", "call_remote", "reliable")
func rpc_train_draft(course: Array) -> void:
	# The server also lands here when a departure clears
	# the draft (its own broadcast loops back off-peer).
	Dungeon.train_draft = course.duplicate()


# --- Joining ---

func refresh_lobby_list() -> void:
	if not SteamManager.initialized:
		return
	Steam.addRequestLobbyListStringFilter("game", GAME_TAG, Steam.LOBBY_COMPARISON_EQUAL)
	Steam.addRequestLobbyListDistanceFilter(Steam.LOBBY_DISTANCE_FILTER_WORLDWIDE)
	Steam.requestLobbyList()


func _on_lobby_match_list(lobbies: Array) -> void:
	var out: Array = []
	for id in lobbies:
		out.append({
			"id": id,
			"name": _lobby_data(id, "name"),
			"players": _lobby_member_count(id),
			# Findings #3: the browser reports the host's
			# chosen size (the published player_cap), not a
			# blanket MAX_PLAYERS for every lobby.
			"max_players": published_player_cap(
				_lobby_data(id, "player_cap")),
			"has_password": _lobby_data(id, "has_password") == "1",
		})
	lobby_list_updated.emit(out)


## Join a lobby (findings #3/#4): the published size and
## password are enforced HERE, before Steam.joinLobby —
## a refused join emits connection_failed with the reason
## and never touches the transport. The suite seam's hook
## receives an admitted join in place of the Steam call.
func join_lobby(id: int, password: String = "") -> void:
	var refusal := lobby_join_refusal(id, password)
	if not refusal.is_empty():
		connection_failed.emit(refusal)
		return
	if _join_lobby_hook.is_valid():
		_join_lobby_hook.call(id)
		return
	if not SteamManager.initialized:
		connection_failed.emit("Steam isn't running. Open Steam, then try again.")
		return
	continued_session_roster = []  # Issue #140: a joiner owns no roster.
	saved_class_notices = {}
	_reset_vault_gate_state()  # Issue #182: a fresh session owns no cipher records.
	_join_timeout = JOIN_TIMEOUT_S
	Steam.joinLobby(id)


func _on_lobby_joined(joined_id: int, _permissions: int, _locked: bool, response: int) -> void:
	if response != 1:
		_join_timeout = 0.0
		connection_failed.emit("Couldn't join that lobby.")
		return
	lobby_id = joined_id
	var owner: int = Steam.getLobbyOwner(lobby_id)
	if owner == SteamManager.steam_id:
		# Host echo (Jesse 2026-10-10): Steam fires lobby_joined for the lobby
		# owner too after createLobby. The server peer from host_lobby() /
		# continue_multiplayer() is already running — keep it and keep is_host
		# (otherwise start_game/kick silently no-op on `if not is_host`).
		# Just refresh the roster.
		_refresh_members()
		lobby_members_changed.emit()
		return
	_reset_peer()
	peer = SteamMultiplayerPeer.new()
	# Jesse 2026-10-08: use connect_to_lobby(lobby_id), not create_client(owner).
	# create_client hangs forever on "Joining..." — the lobby-based connect
	# is the correct Steam P2P flow (LAN/ENet path is unaffected).
	# (Renamed 2026-10-10: this GodotSteam build only exports connect_to_lobby.)
	if peer.connect_to_lobby(lobby_id) != OK:
		_join_timeout = 0.0
		connection_failed.emit("Couldn't connect to the host.")
		return
	multiplayer.multiplayer_peer = peer
	is_host = false
	server_id = owner
	# Pull the host's game settings from lobby data.
	var diff_str := Steam.getLobbyData(lobby_id, "difficulty")
	var loot_str := Steam.getLobbyData(lobby_id, "loot_mult")
	host_difficulty = float(diff_str) if diff_str != "" else 1.0
	host_loot_mult = float(loot_str) if loot_str != "" else 1.0
	host_fresh_builds_only = Steam.getLobbyData(
		lobby_id, "fresh_builds_only") == "1"
	# Issue #315: a Warlord lobby's joiner reads the warlord keys
	# for the first time — mode, map name, and the slot table —
	# so the in-lobby panel can show the match's shape. (The map
	# itself still travels by RPC on peer connect; the launch RPC
	# re-stamps the table authoritatively.)
	if Steam.getLobbyData(lobby_id, "mode") == "warlord":
		host_mode = "warlord"
		warlord_map_name = Steam.getLobbyData(lobby_id, "warlord_map_name")
		var slots_str := Steam.getLobbyData(lobby_id, "warlord_slots")
		if slots_str != "":
			apply_warlord_slots_string(slots_str)


func _on_connected_to_server() -> void:
	_join_timeout = 0.0
	# Issue #133: a client session now exists — arm session-loss
	# detection for it (fresh latch for this session).
	_session_established = true
	_session_lost_handled = false
	_session_poll_t = 0.0
	if transport == Transport.LAN:
		# ENet: server is always peer 1. Announce our cosmetic name.
		server_id = 1
		rpc_id(server_id, "lan_announce_name", lan_player_name)
	_refresh_members()
	lobby_join_succeeded.emit()


func _on_connection_failed() -> void:
	_join_timeout = 0.0
	connection_failed.emit("Connection to host failed.")


## Issue #133: true only while this peer is a CLIENT in an established
## session — the one state that can lose a host. Solo play (peer null,
## is_host set by play_solo) and hosting can never satisfy this.
func _client_session_active() -> bool:
	return _session_established and not is_host and peer != null


func _on_server_disconnected() -> void:
	_note_session_lost()


## Issue #133: single funnel for session loss (engine signal + poll
## backstop). Latched per session so the two triggers can't double-fire,
## and guarded so it can only ever fire for a client holding a peer —
## never for the host, never in solo, never after our own leave_lobby()
## (which sets the latch as it tears down).
func _note_session_lost() -> void:
	if _session_lost_handled or is_host or peer == null:
		return
	_session_lost_handled = true
	_session_established = false
	session_lost.emit()


# --- Members ---

## Issue #309: where a connecting peer is directed —
## "floor" mid-building (issue #205), "world" while the
## host stands on the street, "" otherwise (lobby, Act 1,
## mid-transition: the run's own broadcasts direct then).
## Pure, so the pins drive it VM-locally.
func peer_connect_direction(floor_on: bool, context: String,
		scene_path: String) -> String:
	if floor_on:
		return "floor"
	if context == "world" and scene_path == Dungeon.WORLD_SCENE:
		return "world"
	return ""


func _on_peer_connected(id: int) -> void:
	if transport == Transport.LAN:
		_on_lan_peer_connected(id)
	vault_peer_connected(id)  # Issue #182: the gate's connected set.
	# Issue #205: a joiner mid-building pulls to the party's
	# current floor (the #135 pattern) — the server directs
	# the new peer straight into the floor scene; the
	# dungeon's register/pull machinery does the rest.
	# Issue #309: the street leg of the same direction — a
	# peer connecting/reconnecting while the host stands
	# in the world scene is directed load_world (path 2);
	# the world pull + presence re-announce do the rest.
	if multiplayer.is_server():
		var scene := get_tree().current_scene
		var direction := peer_connect_direction(
			Dungeon.floor_active(), Dungeon.act2_context,
			scene.scene_file_path if scene != null else "")
		if direction == "floor":
			rpc_id(id, "load_floor", Dungeon.floor_key,
				Dungeon.floor_index, false)
		elif direction == "world":
			rpc_id(id, "load_world")
	# Issue #266: a joiner to a Warlord lobby receives the map
	# before any scene load; the host does not start until every
	# joined client has acked it (start_warlord_match guard 3).
	if multiplayer.is_server() and active_run_mode == "warlord" and warlord_map_json != "":
		rpc_id(id, "client_receive_map", warlord_map_json, warlord_map_hash)
	_refresh_members()
	lobby_members_changed.emit()
	_push_saved_class_notices()


func _on_peer_disconnected(id: int) -> void:
	if transport == Transport.LAN:
		# Drop the name so ghosts don't linger in the lobby list.
		lan_names.erase(id)
		_broadcast_lan_roster()
	vault_peer_disconnected(id)  # Issue #182: record + seat leave the gate.
	# Issue #126 Phase 2: a dropped peer's fishing session ends — the
	# dungeon's FishingDirector force-ends it (visuals clear on every
	# peer via the fx broadcast).
	if multiplayer.is_server():
		# Issue #312 P2: a departure can complete or clear an
		# open ASCEND vote (departed-voter cleanup).
		ascend_on_peer_disconnected(id)
		# Issue #313 P5: a departure mid-pending re-evaluates
		# the scatter barrier without the departed peer.
		scatter_on_peer_disconnected(id)
		for n in get_tree().get_nodes_in_group("fishing_director"):
			if n.has_method("force_end_peer"):
				n.call("force_end_peer", id)
		for n in get_tree().get_nodes_in_group("farm_plots"):
			if n.has_method("force_release_peer"):
				n.call("force_release_peer", id)
	_refresh_members()
	lobby_members_changed.emit()


func _on_lobby_chat_update(_lobby: int, _changed: int, _maker: int, _state: int) -> void:
	_refresh_members()
	lobby_members_changed.emit()
	_push_saved_class_notices()


func _refresh_members() -> void:
	lobby_members.clear()
	if transport == Transport.LAN:
		# ENet: track connected peers (host=1 + clients).
		if multiplayer.multiplayer_peer != null:
			# Host is always in the list.
			if is_host:
				lobby_members.append(server_id)
			# Add known peers from lan_names (excluding host if already added).
			for pid in lan_names:
				if int(pid) != server_id or not is_host:
					if not lobby_members.has(int(pid)):
						lobby_members.append(int(pid))
		return
	if lobby_id != 0 and SteamManager.initialized:
		var count: int = Steam.getNumLobbyMembers(lobby_id)
		for i in count:
			var m = Steam.getLobbyMemberByIndex(lobby_id, i)
			var sid := 0
			if m is Dictionary:
				sid = int(m.get("steam_id", 0))
			else:
				sid = int(m)
			if sid != 0:
				lobby_members.append(sid)


## Issue #164: peer -> Steam64 mapping, recorded by the dungeon's
## register handshake (the only place both ids meet). Some
## member_name callers pass a peer id, others a Steam64.
var peer_steam_ids: Dictionary = {}


func member_name(peer_id: int) -> String:
	if transport == Transport.LAN:
		return str(lan_names.get(peer_id, "Player %d" % peer_id))
	if SteamManager.initialized:
		# Issue #164: Steam.getFriendPersonaName takes a Steam64 —
		# translate a peer id through the recorded mapping first;
		# an unmapped value is treated as a Steam64 (the roster /
		# bounty callers pass one directly).
		var sid := int(peer_steam_ids.get(peer_id, 0))
		if sid == 0:
			sid = peer_id
		var n := Steam.getFriendPersonaName(sid)
		if n != "":
			return n
	return "Player %d" % peer_id


# --- Leaving / solo ---

func leave_lobby() -> void:
	# Issue #133: our own teardown is not a session loss — disarm the
	# detector (and latch it, so a server_disconnected raised by
	# closing our own peer below can't present as one). A future
	# client session re-arms in _on_connected_to_server.
	_session_established = false
	_session_lost_handled = true
	_session_poll_t = 0.0
	if transport == Transport.LAN:
		lobby_id = 0
		is_host = false
		lobby_members.clear()
		lan_names.clear()
		transport = Transport.STEAM  # Reset to default.
		Dungeon.continued_roster = []
		continued_session_roster = []  # Issue #140: session store ends too.
		saved_class_notices = {}
		warlord_map_acks = {}  # Issue #266: acks die with the session.
		warlord_launch_error = ""
		_reset_vault_gate_state()  # Issue #182: the cipher record ends with the session.
		_reset_peer()
		multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
		server_id = 1
		return
	if lobby_id != 0 and SteamManager.initialized:
		Steam.leaveLobby(lobby_id)
	lobby_id = 0
	is_host = false
	warlord_map_acks = {}  # Issue #266: acks die with the session.
	warlord_launch_error = ""
	lobby_members.clear()
	# Issue #4 Phase 4: a stale continued roster must never leak into the next
	# session's rejoin matching (wrong slot's seats, phantom roster-lock).
	Dungeon.continued_roster = []
	continued_session_roster = []  # Issue #140: session store ends too.
	saved_class_notices = {}
	_reset_peer()
	multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
	server_id = 1


## Start a fresh solo run in the given solo slot (issue #4 Phase 5).
func play_solo(slot: int = 0) -> void:
	leave_lobby()
	is_host = true
	host_difficulty = 1.0
	host_loot_mult = 1.0
	active_run_mode = SaveManager.MODE_SOLO
	active_run_slot = slot
	SaveManager.clear_run(active_run_mode, active_run_slot)
	Dungeon.saved_player_state = {}
	# Issue #201: a fresh run opens the Act 1 axis at step 0.
	Dungeon.act1_step = 0
	Dungeon.reset_reveal_state()
	Dungeon.reset_act2_state()
	Dungeon.vault_return_theme = ""
	Dungeon.next_theme_id = "village"
	# Issue #138 Phase 2: fresh solo entry takes the pinned seed
	# when a baked village ships (the baked path engages in _ready).
	Dungeon.next_seed = Dungeon.fresh_seed_for("village", 1, randi())
	Dungeon.next_level_number = 1
	get_tree().change_scene_to_file("res://scenes/dungeon/dungeon.tscn")


## Issue #312 (ASCEND P1): the fresh-run statics reset for an
## ascend — the play_solo recipe minus the lobby / mode / slot /
## scene parts. An ascend keeps its mode and slot (a LAN ascend
## stays a LAN run, still never saved, #70) and restarts the run
## at village level 1; the player state resets by construction
## at the fresh spawn, and the portable build (#290) ports back
## in there. The scene change is the caller's step, so the suite
## can drive this reset alone.
func ascend_reset_statics() -> void:
	Dungeon.saved_player_state = {}
	# Issue #201: a fresh run opens the Act 1 axis at step 0.
	Dungeon.act1_step = 0
	Dungeon.reset_reveal_state()
	Dungeon.reset_act2_state()
	Dungeon.vault_return_theme = ""
	Dungeon.next_theme_id = "village"
	Dungeon.next_seed = Dungeon.fresh_seed_for("village", 1, randi())
	Dungeon.next_level_number = 1


## --- Issue #312 (ASCEND P2): the MP unanimous vote ------------
## Server-authoritative vote state over the P1 execution path.
## Pressing ASCEND with peers connected casts a vote; pressing
## again withdraws it. Voters are the LIVING players only: a
## dead (or downed) player can neither vote nor block, but a
## dead-but-connected peer still executes when unanimity lands.
## On unanimity every connected peer executes on its OWN
## profile (own +1, own slot cleared — the host's count is
## never inherited). No vote timer. A departed voter's vote is
## removed and unanimity re-evaluated; the initiator's
## departure clears the vote. The resolver and the vote
## application are pure statics so the suite drives them
## scene-tree-free; _ascend_living_override is the test seam
## for the living set (empty = compute from the scene), and
## _ascend_execute_hook is the test seam for the per-peer
## execution (mirrors the P1 HUD hook).

var _ascend_vote_open := false
var _ascend_votes: Dictionary = {}
var _ascend_initiator := 0
var _ascend_living_override: Array = []
var _ascend_execute_hook := Callable()


## Pure: unanimity = a non-empty living set whose every peer
## has a vote recorded. Votes from non-living peers (dead,
## departed leftovers) never count toward or against it.
static func ascend_resolve(votes: Dictionary, living: Array) -> bool:
	if living.is_empty():
		return false
	for peer in living:
		if not votes.has(int(peer)):
			return false
	return true


## Pure: returns a NEW dict with peer_id's vote set (want) or
## withdrawn (not want); the input dict is never mutated.
static func ascend_apply_vote(votes: Dictionary, peer_id: int, want: bool) -> Dictionary:
	var out := votes.duplicate()
	if want:
		out[peer_id] = true
	else:
		out.erase(peer_id)
	return out


## The living electorate: connected peers whose player node is
## alive. A peer with no player node yet (mid-join) is not
## required — it inherits nothing and blocks nothing.
func ascend_living_peers() -> Array:
	if not _ascend_living_override.is_empty():
		return _ascend_living_override.duplicate()
	var connected: Array = [multiplayer.get_unique_id()]
	for p in multiplayer.get_peers():
		connected.append(int(p))
	var alive_by_peer: Dictionary = {}
	for n in get_tree().get_nodes_in_group("players"):
		alive_by_peer[int(n.get_multiplayer_authority())] = bool(n.get("alive"))
	var living: Array = []
	for peer in connected:
		if bool(alive_by_peer.get(int(peer), false)):
			living.append(int(peer))
	return living


## HUD entry (any peer): my press toggles my vote on the server.
func ascend_press_local() -> void:
	if multiplayer.is_server():
		_ascend_cast(multiplayer.get_unique_id())
	else:
		rpc_id(server_peer_id, "rpc_ascend_press")


@rpc("any_peer")
func rpc_ascend_press() -> void:
	if not multiplayer.is_server():
		return
	var sender := multiplayer.get_remote_sender_id()
	if sender == 0:
		sender = multiplayer.get_unique_id()
	var refusal := SaveManager.ascend_refusal(active_run_mode)
	if refusal != "":
		rpc_id(sender, "client_ascend_refused", refusal)
		return
	if not ascend_living_peers().has(sender):
		rpc_id(sender, "client_ascend_refused",
			"You must be living to vote on ASCEND.")
		return
	_ascend_cast(sender)


## Server: toggle one living peer's vote, then publish and
## re-evaluate. The first cast opens the vote (and names its
## initiator); withdrawing the last vote closes it.
func _ascend_cast(peer_id: int) -> void:
	if _ascend_votes.has(peer_id):
		_ascend_votes = ascend_apply_vote(_ascend_votes, peer_id, false)
		if _ascend_votes.is_empty():
			_ascend_vote_open = false
			_ascend_initiator = 0
	else:
		if not _ascend_vote_open:
			_ascend_vote_open = true
			_ascend_initiator = peer_id
		_ascend_votes = ascend_apply_vote(_ascend_votes, peer_id, true)
	_ascend_evaluate_or_publish()


func _ascend_evaluate_or_publish() -> void:
	if _ascend_vote_open and ascend_resolve(
			_ascend_votes, ascend_living_peers()):
		_ascend_execute_party()
	else:
		_ascend_publish()


func _ascend_publish() -> void:
	var voted: Array = []
	for peer in _ascend_votes:
		voted.append(int(peer))
	rpc("client_ascend_vote_state", _ascend_vote_open, voted,
		ascend_living_peers(), _ascend_initiator)


## Server: unanimity landed — clear the vote, close the banner
## everywhere, then every connected peer executes its own
## ascend (P1 path, own profile / own slot).
func _ascend_execute_party() -> void:
	_ascend_vote_open = false
	_ascend_votes = {}
	_ascend_initiator = 0
	rpc("client_ascend_vote_state", false, [], [], 0)
	rpc("client_ascend_execute")


## Server cleanup (the Warlord break vote's departed-voter
## rule, which the old ASCEND vote lacked): a departed voter's
## vote is removed and unanimity re-evaluated over who remains;
## the initiator's departure clears the vote outright.
func ascend_on_peer_disconnected(peer_id: int) -> void:
	if not multiplayer.is_server() or not _ascend_vote_open:
		return
	if peer_id == _ascend_initiator:
		_ascend_vote_open = false
		_ascend_votes = {}
		_ascend_initiator = 0
		_ascend_publish()
		return
	if _ascend_votes.has(peer_id):
		_ascend_votes = ascend_apply_vote(_ascend_votes, peer_id, false)
	_ascend_evaluate_or_publish()


## Server: a death shrinks the required set (living-only), so
## unanimity is re-evaluated — a vote can complete on a death.
## The dead peer's recorded vote stays on the books (it counts
## again if they are revived) but the resolver only ever reads
## the living set.
func ascend_on_player_died(_peer_id: int) -> void:
	if not multiplayer.is_server() or not _ascend_vote_open:
		return
	_ascend_evaluate_or_publish()


@rpc("any_peer", "call_local")
func client_ascend_vote_state(open: bool, votes: Array, living: Array, initiator: int) -> void:
	# Server-originated only (the #277 guard shape): sender 0 =
	# the server's own call_local execution.
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != server_peer_id:
		return
	ascend_vote_changed.emit(open, votes, living, initiator)


@rpc("any_peer", "call_local")
func client_ascend_refused(reason: String) -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != server_peer_id:
		return
	ascend_refusal_spoken.emit(reason)


## Every peer, server included: execute MY ascend on MY
## profile (validate -> increment -> wipe my run slot), then
## the fresh-run transition. Refusal speaks and changes
## nothing (the server validated the run before the vote, so
## a refusal here means divergent state — never a silent +1).
@rpc("any_peer", "call_local")
func client_ascend_execute() -> void:
	var sender := multiplayer.get_remote_sender_id()
	if sender != 0 and sender != server_peer_id:
		return
	if _ascend_execute_hook.is_valid():
		_ascend_execute_hook.call()
		return
	if _transfer_blocked("client_ascend_execute"):
		return
	var res: Dictionary = SaveManager.ascend_execute(
		active_run_mode, active_run_slot)
	if not bool(res.get("ok", false)):
		ascend_refusal_spoken.emit(str(res.get("reason",
			"ASCEND is not available here.")))
		return
	_claim_transfer("client_ascend_execute",
		"res://scenes/dungeon/dungeon.tscn")
	ascend_execution_done.emit()
	ascend_reset_statics()
	_queue_scene_transfer()
func play_daily() -> void:
	leave_lobby()
	is_host = true
	# Daily is a fresh run; class saves are untouched.
	Dungeon.saved_player_state = {}
	# Issue #201: a fresh run opens the Act 1 axis at step 0.
	Dungeon.act1_step = 0
	Dungeon.reset_reveal_state()
	Dungeon.reset_act2_state()
	Dungeon.vault_return_theme = ""
	Dungeon.next_theme_id = "village"
	Dungeon.next_seed = DailyRun.get_today_seed()
	Dungeon.next_level_number = 1
	get_tree().change_scene_to_file("res://scenes/dungeon/dungeon.tscn")


## Resume a saved run from the main menu. Branches on multiplayer saves.
## mode/slot address the run in SaveManager's slot API.
func continue_run(mode: String, slot: int) -> bool:
	var run := SaveManager.load_run(mode, slot)
	if run.is_empty():
		return false
	if int(run.get("save_version", 0)) != SaveManager.SAVE_VERSION:
		return false
	# Issue #111 minor 2: a pre-roster MP save would load but restore
	# nobody — refuse it with an explicit message instead of silently
	# starting everyone fresh. The save itself is left untouched;
	# there is no converter by design (Jesse's ruling).
	if SaveManager.is_legacy_mp_save(run):
		push_warning("[Save] Refused legacy MP save in slot %d: predates roster saves" % slot)
		connection_failed.emit(SaveManager.LEGACY_MP_SAVE_MESSAGE)
		return false
	# Jesse 2026-10-28: legacy Act 1 saves route to the top
	# floor (see Dungeon.routed_run). Applied here so the
	# multiplayer dispatch below inherits the routed run.
	run = Dungeon.routed_run(run)
	active_run_mode = mode
	active_run_slot = slot
	if bool(run.get("is_multiplayer", false)):
		return continue_multiplayer(run)
	leave_lobby()
	is_host = true
	selected_class_id = str(run.get("class_id", "warrior"))
	Dungeon.saved_player_state = run.get("player_state", {})
	Dungeon.next_theme_id = str(run.get("theme_id", "village"))
	Dungeon.next_seed = int(run.get("seed", randi()))
	Dungeon.next_level_number = int(run.get("level_number", 1))
	Dungeon.next_wave = int(run.get("wave", 0))
	# Issue #201: restore the run's Act 1 axis state (the stored
	# key, else the legacy derivation).
	Dungeon.act1_step = Dungeon.act1_step_for_run(run)
	Dungeon.vault_return_theme = str(run.get("vault_return_theme", ""))
	# Issue #203: restore the reveal state beside the axis.
	Dungeon.restore_reveal_state(run)
	Dungeon.restore_act2_state(run)
	# Issue #205 S3: a run continued inside a building
	# keeps its door stash (the home rooftop door reads it).
	if Dungeon.act2_context == "building":
		Dungeon.act2_local_class = selected_class_id
	# Jesse 2026-10-11: station saves resume AT the station, not in the dungeon.
	# Issue #281: the elevator cab is the only vehicle.
	# Issue #204: an Act 2 run resumes in the world scene, at
	# its last transition point — never mid-street.
	if Dungeon.act2_context == "world":
		get_tree().change_scene_to_file(Dungeon.WORLD_SCENE)
	elif bool(run.get("at_station", false)):
		Station.next_level_number = int(run.get("level_number", 1))
		get_tree().change_scene_to_file(
			"res://scenes/station/elevator_cab.tscn")
	else:
		get_tree().change_scene_to_file("res://scenes/dungeon/dungeon.tscn")
	return true


## Continue a multiplayer run: re-host a Steam lobby, then load the saved level.
## The host's saved state is applied; clients rejoin via the staging UI.
var _continued_run: Dictionary = {}

func continue_multiplayer(run: Dictionary) -> bool:
	if not SteamManager.initialized:
		connection_failed.emit("Steam isn't running. Can't re-host the run.")
		return false
	_continued_run = run
	# Restore host settings from the save.
	var lobby: Dictionary = run.get("lobby", {})
	host_difficulty = float(run.get("host_difficulty", 1.0))
	host_loot_mult = float(run.get("host_loot_mult", 1.0))
	# Jesse 2026-10-11: open-roster flag from the host menu.
	Dungeon.continued_open_lobby = lobby_open_roster
	# Re-host a new lobby with the same settings.
	_reset_peer()
	peer = SteamMultiplayerPeer.new()
	if peer.create_host() != OK:
		connection_failed.emit("Couldn't start a host peer.")
		return false
	multiplayer.multiplayer_peer = peer
	is_host = true
	server_id = SteamManager.steam_id
	# Issue #110 (M-5): re-host with the visibility stored in the save —
	# a run started public continues public. Legacy saves without the
	# field default to friends-only (the old hardcoded behavior).
	lobby_visibility = str(lobby.get("visibility", "friends"))
	var lobby_type := Steam.LOBBY_TYPE_PUBLIC
	match lobby_visibility:
		"friends":
			lobby_type = Steam.LOBBY_TYPE_FRIENDS_ONLY
		"private":
			lobby_type = Steam.LOBBY_TYPE_PRIVATE
	Steam.createLobby(lobby_type, int(lobby.get("max_players", MAX_PLAYERS)))
	return true


func _on_continue_lobby_created() -> void:
	# Called after the continued-run lobby is created.
	var run_id := "%s_%d" % [str(_continued_run.get("saved_at", "")), int(_continued_run.get("seed", 0))]
	Steam.setLobbyData(lobby_id, "game", GAME_TAG)
	Steam.setLobbyData(lobby_id, "name", str(_continued_run.get("lobby", {}).get("lobby_name", "Dungeon")))
	Steam.setLobbyData(lobby_id, "visibility", lobby_visibility)
	Steam.setLobbyData(lobby_id, "continued_run", "1")
	# Findings #3: publish the size this lobby was created
	# at (the continued save's recorded cap) so the browser
	# and the join gate read the same number the fresh-host
	# path publishes. (Continued lobbies stay passwordless
	# by design — no password data is published here.)
	Steam.setLobbyData(lobby_id, "player_cap",
		str(int(_continued_run.get("lobby", {}).get(
			"max_players", MAX_PLAYERS))))
	Steam.setLobbyData(lobby_id, "run_id", run_id)
	Steam.setLobbyData(lobby_id, "difficulty", str(host_difficulty))
	Steam.setLobbyData(lobby_id, "loot_mult", str(host_loot_mult))
	Steam.setLobbyJoinable(lobby_id, true)
	_refresh_members()
	# Continued-run reselect: the run is armed — record the host's
	# own saved-class notice (and any already-present member's).
	_push_saved_class_notices()
	# Show the staging UI; the host starts the run from there.
	continue_staging_ready.emit()


## Host starts the continued run from the staging UI.
## Open the Steam invite dialog for the current lobby.
func open_invite_dialog() -> void:
	if lobby_id != 0 and SteamManager.initialized:
		Steam.activateGameOverlayInviteDialog(lobby_id)


## Invite a specific friend to the lobby.
func invite_friend(steam_id: int) -> void:
	if lobby_id != 0 and SteamManager.initialized:
		Steam.inviteUserToGame(lobby_id, str(steam_id))


func start_continued_run() -> void:
	if not is_host or lobby_id == 0:
		return
	Steam.setLobbyJoinable(lobby_id, false)
	var run := _continued_run
	# Issue #209: a continue ends any attempt — attempt state
	# is never saved, and a restored party has no active
	# attempt until it exits and re-enters via the street.
	Dungeon.attempt_clear()
	# Issue #291: the boss clock ends with the attempt.
	Dungeon.boss_timer_clear()
	# Broadcast the level load to all clients (they pull state via
	# register_class, and the server matches them against the saved roster).
	# Without this the host loads alone and clients sit in staging forever.
	# Issue #204: an Act 2 run loads the WORLD for everyone;
	# clients restore their act2 state from the world root's
	# state pull, the #135 pattern.
	var a2: Dictionary = run.get("act2", {})
	if str(a2.get("context", "")) == "world":
		# Issue #242: restore BEFORE the broadcast. _continue_
		# load_level is the flow's only restore point (plan,
		# reveal + act2, roster stashes); broadcasting first
		# booted the world on script-default statics — origin
		# spawn, no home, a fresh warrior — and clients pulled
		# that emptiness as the run's snapshot.
		_continue_load_level()
		rpc("load_world")
		return
	# Issue #205: a run saved inside a building resumes the
	# whole party at that (building, floor) — the floor's
	# uncleared waves reset (a fresh floor scene).
	if str(a2.get("context", "")) == "building":
		# Issue #242: restore first here too — load_floor's
		# server leg stamps the act2 clock DURING the broadcast,
		# so unrestored statics wrote a hollow record over the
		# file's real one (and record_for missed the anchor).
		# Restored first, the stamp is value-preserving.
		var ckey := str(a2.get("floor_key", ""))
		var cfloor := int(a2.get("floor_index", 0))
		# Issue #313 P5: a run saved inside a SCATTERED
		# building (the restored record carries a ledger entry
		# for it) resumes through the pending-entry machine —
		# the same descriptor/cache/host-fallback handling as
		# a street entry (spec section 6.2, late join/continue).
		# The restore runs with the scene change deferred: the
		# machine's final entry drives load_floor, which owns
		# the transfer from here.
		var cledger: Dictionary = a2.get("scatter_ledger", {})
		if cledger.has(ckey):
			_continue_load_level(true)
			var centry: Dictionary = cledger[ckey]
			if str(centry.get("outcome", "")) == "tombstoned":
				_scatter_server_finalize_generated(ckey, cfloor,
					false, "tombstoned", "")
			else:
				_scatter_server_resolve(
					multiplayer.get_unique_id(), ckey, cfloor,
					false)
			return
		_continue_load_level()
		rpc("load_floor", ckey, cfloor, false)
		return
	# Jesse 2026-10-11: station saves resume AT the station.
	if bool(run.get("at_station", false)):
		# Issue #281: clients resume in the elevator cab too.
		rpc("load_station", int(run.get("level_number", 1)))
	else:
		var c_theme := str(run.get("theme_id", "village"))
		var c_seed := int(run.get("seed", randi()))
		var c_level := int(run.get("level_number", 1))
		rpc("load_dungeon", c_theme, c_seed, c_level,
			Dungeon.expected_baked_hash(c_theme, c_level, c_seed),
			Dungeon.act1_step_for_run(run))
	_continue_load_level()


## Continued-run reselect: the host's own load plan — the class to
## spawn as and the saved state to apply ({} = a fresh reselect
## spawn). The host's committed lobby pick stands when it differs
## from the saved class AND the host's saved-class notice stands
## recorded for THIS save's class (their warning fired in the lobby
## picker, the identical rule every guest is under). Otherwise the
## restore: saved class, saved state. Pure so tests can drive it.
static func host_continue_plan(run: Dictionary, chosen_class: String,
		notices: Dictionary, my_id: int) -> Dictionary:
	var host_state := {}
	var host_class := "warrior"
	for entry in run.get("roster", []):
		if entry is Dictionary and int(entry.get("steam_id", 0)) == my_id:
			host_state = entry.get("player_state", {})
			host_class = str(entry.get("class_id", "warrior"))
			break
	var notice: Dictionary = notices.get(my_id, {})
	if chosen_class != host_class and not notice.is_empty() \
			and str(notice.get("class_id", "")) == host_class:
		return {"class_id": chosen_class, "player_state": {}}
	return {"class_id": host_class, "player_state": host_state}


## Load the saved level for a continued multiplayer run.
## defer_scene_change (issue #313 P5): restore everything but
## leave the scene where it is — the scatter pending-entry
## machine's final entry drives the transfer instead.
func _continue_load_level(defer_scene_change: bool = false) -> void:
	var run := _continued_run
	_continued_run = {}
	# Find the host's roster entry for their saved state — behind a
	# recorded notice, an off-class lobby pick reseeds them fresh
	# (host_continue_plan carries the rule).
	var plan := host_continue_plan(run, selected_class_id,
		saved_class_notices, SteamManager.steam_id)
	selected_class_id = str(plan.get("class_id", "warrior"))
	Dungeon.saved_player_state = plan.get("player_state", {})
	Dungeon.next_theme_id = str(run.get("theme_id", "village"))
	Dungeon.next_seed = int(run.get("seed", randi()))
	Dungeon.next_level_number = int(run.get("level_number", 1))
	Dungeon.next_wave = int(run.get("wave", 0))
	# Issue #201: restore the run's Act 1 axis state (the stored
	# key, else the legacy derivation).
	Dungeon.act1_step = Dungeon.act1_step_for_run(run)
	Dungeon.vault_return_theme = str(run.get("vault_return_theme", ""))
	# Issue #203: restore the reveal state beside the axis.
	Dungeon.restore_reveal_state(run)
	Dungeon.restore_act2_state(run)
	# Issue #205 S3: a run continued inside a building
	# keeps its door stash (the home rooftop door reads it).
	if Dungeon.act2_context == "building":
		Dungeon.act2_local_class = selected_class_id
	# Stash the roster for the staging UI.
	Dungeon.continued_roster = run.get("roster", [])
	# Issue #140: the session store the dungeon captures its roster from.
	continued_session_roster = run.get("roster", []).duplicate()
	# Jesse 2026-10-11: station saves resume AT the station.
	# Issue #201: in the run's vehicle (axis restored just above).
	# Issue #204: an Act 2 run resumes in the world scene, at
	# its last transition point — never mid-street.
	if defer_scene_change:
		return
	if Dungeon.act2_context == "world":
		get_tree().change_scene_to_file(Dungeon.WORLD_SCENE)
	elif bool(run.get("at_station", false)):
		Station.next_level_number = int(run.get("level_number", 1))
		get_tree().change_scene_to_file(
			"res://scenes/station/elevator_cab.tscn")
	else:
		get_tree().change_scene_to_file("res://scenes/dungeon/dungeon.tscn")


func _reset_peer() -> void:
	if peer != null and is_instance_valid(peer):
		peer.close()
	peer = null
