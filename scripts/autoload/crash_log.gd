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

## Test hook: standalone instances point this at a scratch
## file before entering the tree.
var _test_path := ""

var _file: FileAccess = null
var _open_begins: Dictionary = {}
var _periodic_accum := 0.0
var _clean_written := false


func log_path() -> String:
	return _test_path if _test_path != "" else LOG_PATH


func _ready() -> void:
	_open_log()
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
