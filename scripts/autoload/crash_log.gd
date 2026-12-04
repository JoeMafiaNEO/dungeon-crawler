extends Node
## Crash-catch logging (issue #274): a flushed, append-only
## breadcrumb log plus memory telemetry, so a native crash
## leaves evidence instead of a truncated tail.
##
## Every breadcrumb is written to user://breadcrumbs.log
## and flushed immediately — a hard crash (segfault, kill)
## loses at most the line being written, never the phase
## that died. Begin/end pairs bracket heavy operations;
## the last line of a crashed session names the interrupted
## phase. A clean shutdown writes an explicit marker, so
## "ended mid-transition" is distinguishable from a clean
## exit (issue #275's launch prompt reads exactly that).
##
## Cheap by construction: transitions and one periodic
## memory line a minute — never per-frame. Main thread
## only (every call site is main-thread). Logging must
## never take the game down: every write is guarded, and
## a failed open turns breadcrumbs into no-ops.

const LOG_PATH := "user://breadcrumbs.log"
const OLD_LOG_PATH := "user://breadcrumbs.old.log"
const MAX_BYTES := 512 * 1024
const PERIODIC_SEC := 60.0

## Issue #275: crash-report endpoint configuration (Jesse's
## Web3Forms account — his inbox). Ships in the build; the
## report is only ever sent on the player's explicit yes.
const REPORT_ENDPOINT := "https://api.web3forms.com/submit"
const REPORT_ACCESS_KEY := "a3a9da8b-284f-456a-8f50-6493ee6d2423"
const REPORT_CRUMB_LINES := 100
const REPORT_LOG_LINES := 150

## Test hook: standalone instances point this at a scratch
## file before entering the tree.
var _test_path := ""
## Test hook: when true, _send_report records the request
## body instead of touching the network.
var _test_dry_run := false
var _test_last_body := ""

var _file: FileAccess = null
var _open_begins: Dictionary = {}
var _periodic_accum := 0.0
var _clean_written := false
## Issue #275: the composed report for a crashed previous
## session, awaiting the player's answer at the menu.
var _pending_report := ""
var _prompt: CanvasLayer = null


func log_path() -> String:
	return _test_path if _test_path != "" else LOG_PATH


func _ready() -> void:
	_open_log()
	_detect_crashed_session()
	breadcrumb("session start",
		"godot=%s os=%s" % [Engine.get_version_info().get(
			"string", "?"), OS.get_name()])


func _process(delta: float) -> void:
	_periodic_accum += delta
	if _periodic_accum >= PERIODIC_SEC:
		_periodic_accum = 0.0
		breadcrumb("periodic")


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		_write_clean_exit()


func _exit_tree() -> void:
	_write_clean_exit()
	if _file != null:
		_file.close()
		_file = null


## The memory reading that rides every breadcrumb: static
## + peak (the overflow-hypothesis test), video/texture/
## buffer, and object counts.
func memory_line() -> String:
	return "static=%s peak=%s video=%s tex=%s buf=%s nodes=%d res=%d orphans=%d" % [
		_mb(OS.get_static_memory_usage()),
		_mb(OS.get_static_memory_peak_usage()),
		_mb(int(Performance.get_monitor(
			Performance.RENDER_VIDEO_MEM_USED))),
		_mb(int(Performance.get_monitor(
			Performance.RENDER_TEXTURE_MEM_USED))),
		_mb(int(Performance.get_monitor(
			Performance.RENDER_BUFFER_MEM_USED))),
		int(Performance.get_monitor(
			Performance.OBJECT_NODE_COUNT)),
		int(Performance.get_monitor(
			Performance.OBJECT_RESOURCE_COUNT)),
		int(Performance.get_monitor(
			Performance.OBJECT_ORPHAN_NODE_COUNT)),
	]


## One flushed line: timestamp, event, optional detail,
## and the memory reading. Also echoed to the session log.
func breadcrumb(event: String, detail: String = "") -> void:
	var line := "[%s +%dms] %s%s | mem %s" % [
		Time.get_datetime_string_from_system(),
		Time.get_ticks_msec(),
		event,
		(" " + detail) if detail != "" else "",
		memory_line(),
	]
	print("[CrashLog] " + line)
	if _file == null:
		return
	_file.store_line(line)
	_file.flush()


## Begin/end pair around a heavy operation. The end line
## carries the elapsed wall time.
func begin_op(op: String, detail: String = "") -> void:
	_open_begins[op] = Time.get_ticks_msec()
	breadcrumb("BEGIN " + op, detail)


func end_op(op: String, detail: String = "") -> void:
	var elapsed := -1
	if _open_begins.has(op):
		elapsed = Time.get_ticks_msec() \
			- int(_open_begins[op])
		_open_begins.erase(op)
	var d := detail
	if elapsed >= 0:
		d = ("elapsed=%dms " % elapsed) + d
	breadcrumb("END " + op, d.strip_edges())


func _write_clean_exit() -> void:
	if _clean_written:
		return
	_clean_written = true
	breadcrumb("=== clean exit ===")


func _open_log() -> void:
	var path := log_path()
	if FileAccess.file_exists(path):
		var probe := FileAccess.open(path, FileAccess.READ)
		if probe != null:
			var size := probe.get_length()
			probe.close()
			if size > MAX_BYTES:
				var old := OLD_LOG_PATH \
					if _test_path == "" else path + ".old"
				if FileAccess.file_exists(old):
					DirAccess.remove_absolute(old)
				DirAccess.rename_absolute(path, old)
	var mode := FileAccess.READ_WRITE \
		if FileAccess.file_exists(path) else FileAccess.WRITE
	_file = FileAccess.open(path, mode)
	if _file != null:
		_file.seek_end()
	else:
		push_warning("[CrashLog] could not open %s" % path)


static func _mb(bytes: int) -> String:
	return "%.1fMB" % (float(bytes) / 1048576.0)


# ------------------------------------------------------------------
# Issue #275: opt-in crash-report sending. On launch, if
# the previous session's breadcrumbs lack the clean-exit
# marker, compose a report (crashed session's breadcrumbs
# + memory lines + godot.log tail) and offer it at the
# menu. Always opt-in, never silent; a failed send is
# silent-and-forgotten (no retry queue v1).
# ------------------------------------------------------------------

## The crashed previous session's breadcrumb segment, or
## "" when the previous session exited cleanly (or there
## is none). Pure over file content: sessions split at
## "session start" lines; the previous session is the
## last segment in the content read at detection time
## (before this session's start line is written).
static func crashed_segment(content: String) -> String:
	var segments: Array = []
	var current: Array = []
	for line in content.split("\n"):
		if line.contains("session start"):
			if not current.is_empty():
				segments.append(current)
			current = [line]
		elif not current.is_empty():
			current.append(line)
	if not current.is_empty():
		segments.append(current)
	if segments.is_empty():
		return ""
	var last: Array = segments[segments.size() - 1]
	for line in last:
		if str(line).contains("=== clean exit ==="):
			return ""
	return "\n".join(PackedStringArray(last))


## Read the previous sessions' breadcrumbs (rotated file
## first) and compose the pending report when the last
## session crashed.
func _detect_crashed_session() -> void:
	var old_path := OLD_LOG_PATH \
		if _test_path == "" else _test_path + ".old"
	var content := ""
	if FileAccess.file_exists(old_path):
		content += FileAccess.get_file_as_string(old_path)
	if FileAccess.file_exists(log_path()):
		content += FileAccess.get_file_as_string(log_path())
	var segment := crashed_segment(content)
	if segment != "":
		_pending_report = compose_report(segment,
			_read_log_tail())


## The report body: header + the crashed session's
## breadcrumbs (capped) + the godot.log tail (capped).
static func compose_report(segment: String,
		log_tail: String) -> String:
	var crumbs := segment.split("\n")
	if crumbs.size() > REPORT_CRUMB_LINES:
		crumbs = crumbs.slice(
			crumbs.size() - REPORT_CRUMB_LINES)
	var tail := log_tail.split("\n")
	if tail.size() > REPORT_LOG_LINES:
		tail = tail.slice(tail.size() - REPORT_LOG_LINES)
	return "HinterGald crash report\n" \
		+ "--- breadcrumbs (crashed session) ---\n" \
		+ "\n".join(crumbs) \
		+ "\n--- godot.log tail ---\n" \
		+ "\n".join(tail)


## The crashed session's engine log: godot1.log is the
## most recent previous session (godot.log is this one).
func _read_log_tail() -> String:
	for p in ["user://logs/godot1.log",
			"user://logs/godot.log"]:
		if FileAccess.file_exists(p):
			return FileAccess.get_file_as_string(p)
	return "(no godot.log found)"


## The Web3Forms request body (JSON).
func build_request_body(report: String) -> String:
	return JSON.stringify({
		"access_key": REPORT_ACCESS_KEY,
		"subject": "HinterGald crash report %s" \
			% Time.get_datetime_string_from_system(),
		"from_name": "HinterGald crash reporter",
		"message": report,
	})


## Called by the main menu: show the opt-in prompt when a
## crashed previous session is waiting on an answer.
func show_crash_prompt_if_pending() -> void:
	if _pending_report == "" or _prompt != null:
		return
	_prompt = CanvasLayer.new()
	_prompt.name = "CrashReportPrompt"
	_prompt.layer = 60
	add_child(_prompt)
	var panel := PanelContainer.new()
	panel.set_anchors_preset(Control.PRESET_CENTER_TOP)
	panel.position = Vector2(-280, 24)
	panel.size = Vector2(560, 0)
	_prompt.add_child(panel)
	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 8)
	panel.add_child(vbox)
	var title := Label.new()
	title.text = "The game crashed last time"
	title.add_theme_font_size_override("font_size", 20)
	vbox.add_child(title)
	var body := Label.new()
	body.text = "Send a crash report to the developer? " \
		+ "It includes the game's logs from the crashed " \
		+ "session, which may contain your Steam name."
	body.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(body)
	var preview := Label.new()
	preview.text = _report_preview()
	preview.add_theme_font_size_override("font_size", 12)
	preview.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	vbox.add_child(preview)
	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.add_theme_constant_override("separation", 12)
	vbox.add_child(row)
	var send_btn := Button.new()
	send_btn.text = "Send report"
	send_btn.pressed.connect(_on_send_pressed)
	row.add_child(send_btn)
	var no_btn := Button.new()
	no_btn.text = "No thanks"
	no_btn.pressed.connect(_on_decline_pressed)
	row.add_child(no_btn)


## A fit-to-screen preview: what is included, and the
## crashed session's last breadcrumbs (no scrolling).
func _report_preview() -> String:
	var lines := _pending_report.split("\n")
	var last_crumbs: Array = []
	var in_crumbs := false
	for line in lines:
		if line.begins_with("--- breadcrumbs"):
			in_crumbs = true
			continue
		if line.begins_with("--- godot.log"):
			break
		if in_crumbs and line.strip_edges() != "":
			last_crumbs.append(line)
	var shown: Array = last_crumbs.slice(
		maxi(0, last_crumbs.size() - 4))
	return "Includes: %d breadcrumb lines with memory " \
		% last_crumbs.size() \
		+ "readings + the game log tail.\nLast moments:\n" \
		+ "\n".join(PackedStringArray(shown))


func _on_decline_pressed() -> void:
	breadcrumb("crash report declined")
	_pending_report = ""
	_close_prompt()


func _on_send_pressed() -> void:
	var report := _pending_report
	_pending_report = ""
	_close_prompt()
	_send_report(report)


func _close_prompt() -> void:
	if _prompt != null:
		_prompt.queue_free()
		_prompt = null


func _send_report(report: String) -> void:
	var body := build_request_body(report)
	if _test_dry_run:
		_test_last_body = body
		return
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(
		func(result: int, code: int,
				_headers: PackedStringArray,
				resp: PackedByteArray) -> void:
			if result == HTTPRequest.RESULT_SUCCESS \
					and code >= 200 and code < 300:
				breadcrumb("crash report sent",
					"code=%d" % code)
			else:
				breadcrumb("crash report send failed",
					"result=%d code=%d" % [result, code])
			http.queue_free())
	var err := http.request(REPORT_ENDPOINT,
		PackedStringArray(["Content-Type: application/json"]),
		HTTPClient.METHOD_POST, body)
	if err != OK:
		breadcrumb("crash report send failed",
			"request error=%d" % err)
		http.queue_free()
