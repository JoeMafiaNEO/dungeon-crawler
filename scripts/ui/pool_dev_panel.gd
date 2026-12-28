class_name PoolDevPanel
extends Control
## Issue #313 P4: the pool pipeline's dev readout — one
## fit-to-screen panel showing the published pool manifest
## (pool version, its hash, its entries + tombstones), the
## last harvest run's decision log, and the client's pinned
## state (pool_version + hash it will scatter from). This is
## an operations surface for the studio-run harvest (§7 /
## §9.7), not a player screen: it is reached by running its
## scene directly in a dev build, and present() is fed the
## harvest's report + the client by whatever drove them.
##
## Issue #313 P6: the panel is also the tombstone MARKING
## surface (§7's operator flow). The operator selects a
## pooled entry, picks one of the §7 reason classes, and
## marks it: PoolHarvest.record_mark queues the mark, and
## the next harvest run publishes it as a tombstone in the
## next pool version (append-only — the mark never edits an
## entry). The status line renders a failed run as a visible
## HARVEST FAILED state (§8 P6 failure alerting): the report
## it is fed on failure still names the PREVIOUS pool, and
## the panel says so, instead of dressing the old manifest
## up as a fresh result.

const PM := preload("res://scripts/dungeon/pool_manifest.gd")
const Harv := preload("res://scripts/systems/pool_harvest.gd")

var _status_label: Label
var _manifest_label: Label
var _entries_label: Label
var _log_label: Label
var _client_label: Label
var _mark_list: ItemList
var _reason_option: OptionButton
var _mark_button: Button
var _mark_result: Label
var _manifest: Dictionary = {}


func _ready() -> void:
	var bg := ColorRect.new()
	bg.color = Color(0.07, 0.07, 0.09)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)
	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 24)
	margin.add_theme_constant_override("margin_right", 24)
	margin.add_theme_constant_override("margin_top", 18)
	margin.add_theme_constant_override("margin_bottom", 18)
	add_child(margin)
	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 10)
	margin.add_child(vbox)
	var title := Label.new()
	title.text = "Designed-Level Pool — Manifest + Harvest (dev readout)"
	title.add_theme_font_size_override("font_size", 22)
	vbox.add_child(title)
	_status_label = _block(vbox, 16)
	_manifest_label = _block(vbox, 15)
	_entries_label = _block(vbox, 14)
	_log_label = _block(vbox, 13)
	_client_label = _block(vbox, 15)
	# The marking block (P6): entry picker + reason class +
	# the mark button + the mark's own outcome line.
	var mark_title := Label.new()
	mark_title.text = "Mark a pooled entry tombstoned (the tombstone publishes with the next harvest run):"
	mark_title.add_theme_font_size_override("font_size", 15)
	vbox.add_child(mark_title)
	var mark_row := HBoxContainer.new()
	mark_row.add_theme_constant_override("separation", 12)
	vbox.add_child(mark_row)
	_mark_list = ItemList.new()
	_mark_list.custom_minimum_size = Vector2(520, 96)
	mark_row.add_child(_mark_list)
	var mark_side := VBoxContainer.new()
	mark_side.add_theme_constant_override("separation", 8)
	mark_row.add_child(mark_side)
	_reason_option = OptionButton.new()
	for r in PM.TOMBSTONE_REASONS:
		_reason_option.add_item(str(r))
	mark_side.add_child(_reason_option)
	_mark_button = Button.new()
	_mark_button.text = "Mark tombstoned"
	_mark_button.pressed.connect(mark_selected)
	mark_side.add_child(_mark_button)
	_mark_result = Label.new()
	_mark_result.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_mark_result.custom_minimum_size = Vector2(380, 0)
	mark_side.add_child(_mark_result)
	present({}, null)


func _block(parent: Container, font_size: int) -> Label:
	var l := Label.new()
	l.add_theme_font_size_override("font_size", font_size)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	parent.add_child(l)
	return l


## The Mark button (and the suite / photo drivers) land
## here. "" = the mark is recorded; otherwise the refusal,
## which is also shown on the mark result line.
func mark_selected() -> String:
	if _mark_list == null:
		return "the panel is not ready"
	var sel := _mark_list.get_selected_items()
	if sel.is_empty():
		_mark_result.text = "Select a pooled entry first."
		return _mark_result.text
	var fid := int(_mark_list.get_item_metadata(sel[0]))
	var reason := str(PM.TOMBSTONE_REASONS[
		_reason_option.selected])
	var err := Harv.record_mark(_manifest, fid, reason)
	if err == "":
		_mark_result.text = "Marked #%d (%s) — the tombstone publishes with the next harvest run." % [fid, reason]
	else:
		_mark_result.text = err
	return err


## Fill the panel from a harvest report (PoolHarvest's
## last_report shape) and the pool client (may be null).
func present(report: Dictionary, client: Object) -> void:
	if _manifest_label == null:
		return
	var man: Dictionary = report.get("manifest", {})
	_manifest = man
	# The run's status (§8 P6): a failure is a state, not a
	# footnote — the report on failure still carries the
	# previous pool as its manifest, and the panel names
	# that instead of presenting it as a result.
	if report.is_empty():
		_status_label.text = "Harvest: no run yet."
		_status_label.remove_theme_color_override("font_color")
	elif report.has("ok") and not bool(report.get("ok", true)):
		_status_label.text = "HARVEST FAILED — %s · Nothing was published; pool v%d stands." \
			% [str(report.get("error", "unknown failure")),
				int(report.get("pool_version", 0))]
		_status_label.add_theme_color_override("font_color",
			Color(1.0, 0.45, 0.4))
	elif bool(report.get("changed", false)):
		_status_label.text = "Harvest published pool v%d." \
			% int(report.get("pool_version", 0))
		_status_label.remove_theme_color_override("font_color")
	else:
		_status_label.text = "Harvest complete — no change; pool v%d stands." \
			% int(report.get("pool_version", 0))
		_status_label.remove_theme_color_override("font_color")
	var marks := Harv.pending_marks()
	if not marks.is_empty():
		_status_label.text += " · %d tombstone mark(s) pending — they publish with the next harvest run." % marks.size()
	if man.is_empty():
		_manifest_label.text = "Pool manifest: none published yet."
		_entries_label.text = ""
	else:
		var sha := str(report.get("manifest_sha", ""))
		_manifest_label.text = "Pool manifest: v%d · generated %s · sha %s · Workshop item %d" \
			% [int(man.get("pool_version", 0)),
				str(man.get("generated_at", "")),
				sha.substr(0, 16),
				int(report.get("manifest_file_id", 0))]
		var lines: Array[String] = []
		for e in (man.get("entries", []) as Array):
			var ed := e as Dictionary
			lines.append("  #%d · %s · by %s · sha %s · format v%d"
				% [int(ed.get("file_id", 0)),
					str(ed.get("title", "")),
					str(ed.get("author_name", "")),
					str(ed.get("content_sha256", "")).substr(0, 12),
					int(ed.get("format_version", 0))])
		for t in (man.get("tombstones", []) as Array):
			var td := t as Dictionary
			lines.append("  #%d · TOMBSTONED (%s)"
				% [int(td.get("file_id", 0)),
					str(td.get("reason_class", ""))])
		_entries_label.text = "Entries (%d):\n%s" \
			% [lines.size(), "\n".join(lines)]
	var log_lines: Array = report.get("log", [])
	if log_lines.is_empty():
		_log_label.text = "Harvest log: no run yet."
	else:
		_log_label.text = "Harvest log:\n  " \
			+ "\n  ".join(PackedStringArray(log_lines))
	if client == null:
		_client_label.text = "Client: not run."
	else:
		_client_label.text = "Client: %s — pinned pool v%d · sha %s · %d entries cached" \
			% [str(client.get("state")),
				int(client.call("pinned_version")),
				str(client.call("pinned_hash")).substr(0, 16),
				(client.call("entries") as Array).size()]
	# The marking picker mirrors the displayed pool: one
	# row per pooled entry (tombstones are not pickable —
	# they are already dead).
	_mark_list.clear()
	for e in (man.get("entries", []) as Array):
		var ed := e as Dictionary
		var idx := _mark_list.add_item("#%d · %s"
			% [int(ed.get("file_id", 0)),
				str(ed.get("title", ""))])
		_mark_list.set_item_metadata(idx,
			int(ed.get("file_id", 0)))
	_mark_button.disabled = man.is_empty() \
		or (man.get("entries", []) as Array).is_empty()
