class_name WarlordPause
extends CanvasLayer
## Issue #271: the standalone Warlord pause menu. Multiplayer gets
## a "Take a Break" button that starts a human-majority vote; on a
## pass the match freezes for everyone (the controller sets
## get_tree().paused) and only the vote-caller ends the break.
## Singleplayer (one human) pauses/unpauses freely. This layer is
## PROCESS_MODE_ALWAYS so it stays interactive while the match
## tree is frozen; the match controller owns the vote state and
## the RPCs — this layer only renders and forwards presses.

var _controller: Node = null
var _menu: Control = null
var _title: Label = null
var _status: Label = null
var _resume_btn: Button = null
var _break_btn: Button = null
var _end_break_btn: Button = null
var _vote_banner: Control = null
var _vote_label: Label = null
var _vote_no_btn: Button = null
var _singleplayer := false
var _frozen := false
var _is_caller := false
var _menu_open := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	layer = 40
	_build()


func setup(controller: Node) -> void:
	_controller = controller
	_singleplayer = bool(controller.call("is_singleplayer_match"))
	_refresh()


func _build() -> void:
	var dim := ColorRect.new()
	dim.color = Color(0, 0, 0, 0.55)
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	_menu = Control.new()
	_menu.set_anchors_preset(Control.PRESET_FULL_RECT)
	_menu.visible = false
	add_child(_menu)
	_menu.add_child(dim)
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	_menu.add_child(center)
	var panel := PanelContainer.new()
	center.add_child(panel)
	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 24)
	margin.add_theme_constant_override("margin_right", 24)
	margin.add_theme_constant_override("margin_top", 18)
	margin.add_theme_constant_override("margin_bottom", 18)
	panel.add_child(margin)
	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 10)
	margin.add_child(vbox)
	_title = Label.new()
	_title.text = "Paused"
	_title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_title.add_theme_font_size_override("font_size", 28)
	vbox.add_child(_title)
	_status = Label.new()
	_status.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_status.add_theme_font_size_override("font_size", 14)
	vbox.add_child(_status)
	_resume_btn = Button.new()
	_resume_btn.text = "Resume"
	_resume_btn.custom_minimum_size = Vector2(220, 44)
	_resume_btn.pressed.connect(hide_menu)
	vbox.add_child(_resume_btn)
	_break_btn = Button.new()
	_break_btn.text = "Take a Break"
	_break_btn.custom_minimum_size = Vector2(220, 44)
	_break_btn.pressed.connect(_on_break_pressed)
	vbox.add_child(_break_btn)
	_end_break_btn = Button.new()
	_end_break_btn.text = "End Break"
	_end_break_btn.custom_minimum_size = Vector2(220, 44)
	_end_break_btn.pressed.connect(_on_end_break_pressed)
	vbox.add_child(_end_break_btn)
	var to_lobby := Button.new()
	to_lobby.text = "Quit to Lobby"
	to_lobby.custom_minimum_size = Vector2(220, 44)
	to_lobby.pressed.connect(_on_quit_to_lobby)
	vbox.add_child(to_lobby)
	var to_menu := Button.new()
	to_menu.text = "Quit to Menu"
	to_menu.custom_minimum_size = Vector2(220, 44)
	to_menu.pressed.connect(_on_quit_to_menu)
	vbox.add_child(to_menu)
	# Vote banner (top centre, independent of the menu).
	_vote_banner = PanelContainer.new()
	_vote_banner.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_vote_banner.position = Vector2(-190, 16)
	_vote_banner.visible = false
	add_child(_vote_banner)
	var vm := MarginContainer.new()
	vm.add_theme_constant_override("margin_left", 16)
	vm.add_theme_constant_override("margin_right", 16)
	vm.add_theme_constant_override("margin_top", 10)
	vm.add_theme_constant_override("margin_bottom", 10)
	_vote_banner.add_child(vm)
	var vv := VBoxContainer.new()
	vv.add_theme_constant_override("separation", 8)
	vm.add_child(vv)
	_vote_label = Label.new()
	_vote_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vv.add_child(_vote_label)
	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.add_theme_constant_override("separation", 12)
	vv.add_child(row)
	var yes_btn := Button.new()
	yes_btn.text = "Yes"
	yes_btn.custom_minimum_size = Vector2(90, 36)
	yes_btn.pressed.connect(_on_vote_yes)
	row.add_child(yes_btn)
	_vote_no_btn = Button.new()
	_vote_no_btn.text = "No"
	_vote_no_btn.custom_minimum_size = Vector2(90, 36)
	_vote_no_btn.pressed.connect(_on_vote_no)
	row.add_child(_vote_no_btn)


func _unhandled_input(event: InputEvent) -> void:
	# Fix-all-12 item #1: route through the `pause` action (Esc key +
	# joypad Start) instead of a raw Esc keycode read, so pad users can
	# open/close this menu exactly as keyboard users do. The action's
	# bound events are pinned from the InputMap in the suite (#196
	# doctrine); is_action_pressed ignores echo presses by default.
	# Fix-all-12 item #3: ui_cancel (pad B) closes the open menu —
	# the HUD's _pad_back convention. Under Steam Input the menu
	# action set serves ui_cancel while this layer is open (the
	# gameplay set's `pause`/Start does not report then), so B is
	# the close verb that always reaches this surface; natively
	# Esc matches both actions and the pause branch below closes
	# as before. The vote banner is NOT dismissed this way — a
	# vote must be cast, not backed out of.
	if _menu_open and event.is_action_pressed("ui_cancel"):
		hide_menu()
		get_viewport().set_input_as_handled()
		return
	if event.is_action_pressed("pause"):
		if _controller == null or not bool(_controller.call("is_match_live")):
			return
		if _menu_open:
			hide_menu()
		else:
			show_menu()
		get_viewport().set_input_as_handled()


## The shared "ui_menu_open" lifetime (the #260 pattern the train
## chart and door panels already follow): this layer is a group
## member exactly while the menu or the vote banner is up, so
## shared censuses — the player's re-capture guard and the Steam
## adapter's menu-set context (item #3) — see one record.
func _sync_menu_group() -> void:
	var want := _menu_open or _vote_banner.visible
	if want and not is_in_group("ui_menu_open"):
		add_to_group("ui_menu_open")
	elif not want and is_in_group("ui_menu_open"):
		remove_from_group("ui_menu_open")


func show_menu() -> void:
	_menu_open = true
	_menu.visible = true
	_sync_menu_group()
	_refresh()
	# Pad focus story (item #1): chain the menu's buttons and seed
	# focus to Resume, the non-destructive primary — the FocusChain
	# pattern every other overlay uses. Seeding happens after
	# _refresh() so the chain collects the post-refresh visible set.
	FocusChain.apply(_menu, _resume_btn)


func hide_menu() -> void:
	_menu_open = false
	_menu.visible = false
	_sync_menu_group()


func set_frozen(active: bool, is_caller: bool) -> void:
	_frozen = active
	_is_caller = is_caller
	if active:
		show_menu()
	_refresh()


func show_vote(caller: int, yes: int, needed: int, humans: int) -> void:
	_vote_banner.visible = true
	_sync_menu_group()
	update_vote(yes, 0, needed, humans)
	# Pad focus story (item #1): chain the banner's buttons and seed
	# focus to No — the non-destructive choice, mirroring how other
	# overlays seed Cancel.
	FocusChain.apply(_vote_banner, _vote_no_btn)


func update_vote(yes: int, no: int, needed: int, humans: int) -> void:
	_vote_label.text = "Take a break?  Yes %d · No %d  (need %d of %d)" \
		% [yes, no, needed, humans]


func hide_vote() -> void:
	_vote_banner.visible = false
	_sync_menu_group()
	# Focus was seeded into the banner; if the menu is open beneath
	# it, hand focus back to the menu's chain rather than leaving it
	# resting on a hidden banner button.
	if _menu_open:
		FocusChain.rescue(_menu, _resume_btn)


func _refresh() -> void:
	if _singleplayer:
		_title.text = "Paused" if _frozen else "Match Menu"
		_status.text = "The match is paused." if _frozen else ""
		_break_btn.text = "Pause Game"
		_break_btn.visible = not _frozen
		_end_break_btn.text = "Resume Game"
		_end_break_btn.visible = _frozen
	else:
		_title.text = "On a Break" if _frozen else "Match Menu"
		if _frozen:
			_status.text = "You called this break — resume when ready." \
				if _is_caller else \
				"The match is frozen — the player who called the break resumes it."
		else:
			_status.text = ""
		_break_btn.text = "Take a Break"
		_break_btn.visible = not _frozen
		_end_break_btn.text = "End Break"
		_end_break_btn.visible = _frozen and _is_caller
	# A refresh can hide the focused button (break/end-break swap);
	# rescue re-seeds in that case and never steals a live focus
	# (the #156 rule). No-op while the menu is hidden.
	FocusChain.rescue(_menu, _resume_btn)


func _on_break_pressed() -> void:
	if _controller != null:
		_controller.call("request_break")


func _on_end_break_pressed() -> void:
	if _controller != null:
		_controller.call("request_end_break")


func _on_vote_yes() -> void:
	if _controller != null:
		_controller.call("cast_break_vote", true)


func _on_vote_no() -> void:
	if _controller != null:
		_controller.call("cast_break_vote", false)


func _on_quit_to_lobby() -> void:
	if _controller != null:
		_controller.call("return_to_lobby")


func _on_quit_to_menu() -> void:
	if _controller != null:
		_controller.call("quit_to_menu")
