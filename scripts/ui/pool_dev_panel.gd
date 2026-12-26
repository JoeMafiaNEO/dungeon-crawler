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

var _manifest_label: Label
var _entries_label: Label
var _log_label: Label
var _client_label: Label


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
	_manifest_label = _block(vbox, 15)
	_entries_label = _block(vbox, 14)
	_log_label = _block(vbox, 13)
	_client_label = _block(vbox, 15)
	present({}, null)


func _block(parent: Container, font_size: int) -> Label:
	var l := Label.new()
	l.add_theme_font_size_override("font_size", font_size)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	parent.add_child(l)
	return l


## Fill the panel from a harvest report (PoolHarvest's
## last_report shape) and the pool client (may be null).
func present(report: Dictionary, client: Object) -> void:
	if _manifest_label == null:
		return
	var man: Dictionary = report.get("manifest", {})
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
