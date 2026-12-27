extends CanvasLayer
## Issue #313 P5: the scatter download screen (spec section
## 6.3). Shown by NetworkManager's pending-entry machine when
## a peer must fetch a designated level: "Designed level" +
## the level's title + "Designed by X" from the broadcast
## descriptor — the credit lands BEFORE entry (section 6.5).
##
## Fit-to-screen CanvasLayer in the door-panel / reveal-loading
## discipline: dim + centered panel, no scrolling. Progress is
## indeterminate (a Workshop download reports no reliable
## fraction) with an elapsed clock; in co-op the per-peer
## status lines ride underneath. Cancel's semantics are stated
## on the screen itself, honestly: cancelling abandons the
## fetch and takes the PARTY-WIDE generated floor instead —
## while the Steam download may still finish in the background
## and populate the cache for next time. The machine behind
## this screen always resolves (ready / fallback / timeout) —
## the screen never hangs: a resolution either closes it into
## the entry or swaps it to the spoken outcome line with a
## Close button.

signal cancel_pressed

const ScatterLock := preload(
	"res://scripts/dungeon/scatter_lock.gd")

# The composed strings, kept as state beside the labels (the
# suite reads them; the labels render them).
var title_text := ""
var credit_text := ""
var status_text := ""
var cancel_text := ""
var note_text := ""
var cancel_visible := false

var _fetching := false
var _shown_msec := 0
var _name_label: Label
var _credit_label: Label
var _status_label: Label
var _elapsed_label: Label
var _peers_label: Label
var _note_label: Label
var _bar: ProgressBar
var _cancel_button: Button
var _close_button: Button


func _ready() -> void:
	layer = 30
	visible = false
	var dim := ColorRect.new()
	dim.color = Color(0.02, 0.02, 0.04, 0.62)
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(dim)
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(center)
	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(520, 0)
	center.add_child(panel)
	var margin := MarginContainer.new()
	margin.add_theme_constant_override("margin_left", 22)
	margin.add_theme_constant_override("margin_right", 22)
	margin.add_theme_constant_override("margin_top", 18)
	margin.add_theme_constant_override("margin_bottom", 18)
	panel.add_child(margin)
	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 8)
	margin.add_child(vbox)
	var head := Label.new()
	head.text = "Designed level"
	head.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	head.add_theme_font_size_override("font_size", 26)
	vbox.add_child(head)
	_name_label = Label.new()
	_name_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_name_label.add_theme_font_size_override("font_size", 20)
	_name_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(_name_label)
	_credit_label = Label.new()
	_credit_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_credit_label.add_theme_font_size_override("font_size", 15)
	vbox.add_child(_credit_label)
	_status_label = Label.new()
	_status_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(_status_label)
	_bar = ProgressBar.new()
	_bar.min_value = 0.0
	_bar.max_value = 100.0
	_bar.show_percentage = false
	_bar.custom_minimum_size = Vector2(0, 14)
	vbox.add_child(_bar)
	_elapsed_label = Label.new()
	_elapsed_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vbox.add_child(_elapsed_label)
	_peers_label = Label.new()
	_peers_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_peers_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(_peers_label)
	_note_label = Label.new()
	_note_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_note_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_note_label.add_theme_font_size_override("font_size", 12)
	vbox.add_child(_note_label)
	_cancel_button = Button.new()
	_cancel_button.pressed.connect(
		func() -> void: cancel_pressed.emit())
	vbox.add_child(_cancel_button)
	_close_button = Button.new()
	_close_button.text = "Close"
	_close_button.pressed.connect(close_screen)
	vbox.add_child(_close_button)


func _process(_delta: float) -> void:
	if not visible or not _fetching:
		return
	var elapsed_s := float(Time.get_ticks_msec() - _shown_msec) \
		/ 1000.0
	_elapsed_label.text = "Elapsed: %d s" % int(elapsed_s)
	# Indeterminate by default (section 6.3): a steady sweep,
	# never a fraction the download cannot back up.
	_bar.value = fmod(elapsed_s * 22.0, 100.0)


## Open the screen in fetch mode for a pending entry's
## descriptor. The credit shows from the descriptor alone —
## before a single byte has arrived.
func show_fetch(descriptor: Dictionary, status: String) -> void:
	var credit := ScatterLock.credit_for({
		"title": str(descriptor.get("title", "")),
		"author": str(descriptor.get("author", ""))}, {})
	title_text = str(credit["title"])
	credit_text = "Designed by %s" % str(credit["author"]) \
		if str(credit["author"]) != "" else ""
	status_text = status if status != "" \
		else "Fetching this level from the Workshop…"
	cancel_text = "Cancel — take the generated floor instead"
	note_text = "Cancelling gives the whole party the generated " \
		+ "floor instead. The Workshop download may still finish " \
		+ "in the background — if it does, the level is kept " \
		+ "for next time."
	cancel_visible = true
	_name_label.text = title_text
	_credit_label.text = credit_text
	_status_label.text = status_text
	_note_label.text = note_text
	_cancel_button.text = cancel_text
	_cancel_button.visible = true
	_close_button.visible = false
	_bar.visible = true
	_elapsed_label.text = "Elapsed: 0 s"
	_peers_label.text = ""
	_fetching = true
	_shown_msec = Time.get_ticks_msec()
	visible = true


func set_status(t: String) -> void:
	status_text = t
	if _status_label != null:
		_status_label.text = t


func set_peers(t: String) -> void:
	if _peers_label != null:
		_peers_label.text = t


## Resolution mode: the flow ended without an entry (the
## initiator's own cancel before anyone committed). The
## outcome line is spoken here, Cancel is gone, Close remains.
func show_message(line: String) -> void:
	status_text = line
	cancel_visible = false
	_fetching = false
	_status_label.text = line
	_cancel_button.visible = false
	_close_button.visible = true
	_bar.visible = false
	visible = true


func close_screen() -> void:
	_fetching = false
	visible = false
