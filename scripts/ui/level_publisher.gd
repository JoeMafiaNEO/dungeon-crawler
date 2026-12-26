class_name LevelPublisher
extends Node
## Issue #313 P3: Workshop publish for designed levels
## (spec §5.5), replacing the editor's P2 stub. The flow runs
## on the workshop_echo A-tier skeleton with the precedent's
## gaps fixed: the file_id is stored per local level
## (re-publish = startItemUpdate on the stored id, never a
## duplicate item), the preview is a REAL top-down grid render
## of the level (not the content binary, not a placeholder),
## the TOS flags (create-time accept_tos, update-time
## need_tos) surface the Workshop agreement path with a retry
## instead of the echo flow's silent ignore, and failures
## surface the Steam result + its reason, never a bare boolean.
##
## The Steam seam: every Steam call goes through a "UGC
## surface" object (the method set documented on
## SteamUGCSurface below). Production uses SteamUGCSurface,
## a thin adapter over the GodotSteam singleton guarded by
## SteamManager.initialized; the suite injects a fake surface
## and drives this flow's own state machine through it — the
## suite has no Steam client, so the live legs (a true-app
## publish, the live Workshop page) stay held for the scoped
## PC session, exactly as P0 ran. Binding P0 findings honored:
## getQueryUGCResult's ID key is "file_id" (the publish flow
## itself takes ids from the item_created callback, and any
## future query code must read "file_id" — "published_file_id"
## does not exist in the shipped binary's output), and
## subscribing does not deliver bytes (downloadItem is the
## delivery mechanism — the fetch side, P5's concern).
##
## Publishing does NOT put a level in the scatter pool — the
## harvest does (§7). The published status line says so, so
## authors don't expect instant scatter (§5.5).

signal publish_state_changed(state: String, message: String)

const DL := preload("res://scripts/dungeon/designed_level.gd")

## The spec's tag family (§5.5/§7): every published item
## carries this family tag. Amendment 3 (Jesse, 2026-12-23)
## adds the verified-claim tags beside it — see tags_for.
const TAGS: Array[String] = ["hintergald-level"]
## The pool epoch this publisher claims (Amendment 3).
## The pool design has no epoch counter yet — the P4 delta
## named the gap and the P4 live leg applied hg-epoch:1 —
## so the current epoch is 1, claimed through the scheme's
## own builder. When an epoch mechanism exists, it lands
## here and in the harvest's expectations together.
const POOL_EPOCH := 1
## k_ERemoteStoragePublishedFileVisibilityPublic (P0-proven).
const VISIBILITY_PUBLIC := 0
const CONTENT_FILENAME := "level.json"
const PREVIEW_FILENAME := "preview.png"
const STAGING_ROOT := "user://workshop_staging/levels"
## Preview raster: the grid rasterized onto an exact
## 512 x 512 canvas — each cell maps to its proportional
## pixel bounds, so every bounded grid size lands at 512.
const PREVIEW_SIZE := 512

## The stored-id registry: local level filename -> Workshop
## file_id. A plain JSON object beside the levels (NOT inside
## the level file — the format's canonical bytes are the
## content identity and carry no publish state). The suite
## redirects this path to a scratch file.
static var registry_path := "user://designed_levels/published.json"

# States: idle, creating, submitting, agreement, failed,
# published.
var state: String = "idle"
var status_message: String = ""
var active_file_id: int = 0

var _surface: Object = null
var _level_key: String = ""
var _data: Dictionary = {}
var _submit_note: String = ""


# --- The surface seam ---

## Inject the UGC surface (the suite's fake; production
## leaves this unset and gets the Steam adapter).
func set_surface(s: Object) -> void:
	if _surface != null:
		if _surface.has_signal("item_created") \
				and _surface.item_created.is_connected(
					_on_surface_item_created):
			_surface.item_created.disconnect(_on_surface_item_created)
		if _surface.has_signal("item_updated") \
				and _surface.item_updated.is_connected(
					_on_surface_item_updated):
			_surface.item_updated.disconnect(_on_surface_item_updated)
	_surface = s
	if _surface != null:
		if _surface.has_signal("item_created"):
			_surface.item_created.connect(_on_surface_item_created)
		if _surface.has_signal("item_updated"):
			_surface.item_updated.connect(_on_surface_item_updated)


func _get_surface() -> Object:
	if _surface == null:
		var adapter := SteamUGCSurface.new()
		add_child(adapter)
		set_surface(adapter)
	return _surface


# --- The stored file_id (§5.5) ---

static func stored_file_id(level_key: String) -> int:
	var reg := _read_registry()
	return int(reg.get(level_key, 0))


static func record_file_id(level_key: String, file_id: int) -> void:
	if level_key == "" or file_id <= 0:
		return
	var reg := _read_registry()
	reg[level_key] = file_id
	var dir := registry_path.get_base_dir()
	if not DirAccess.dir_exists_absolute(dir):
		DirAccess.make_dir_recursive_absolute(dir)
	var f := FileAccess.open(registry_path, FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify(reg))
		f.close()


static func _read_registry() -> Dictionary:
	if not FileAccess.file_exists(registry_path):
		return {}
	var parsed: Variant = JSON.parse_string(
		FileAccess.get_file_as_string(registry_path))
	if parsed is Dictionary:
		return parsed
	return {}


# --- Result reasons ---

## Steam EResult names for the codes a publish can plausibly
## meet. The surfaced message always carries the numeric code
## too, so an unlisted code still names its reason numerically.
const RESULT_NAMES := {
	0: "Invalid", 1: "OK", 2: "Fail", 3: "NoConnection",
	8: "InvalidParam", 9: "FileNotFound", 10: "Busy",
	11: "InvalidState", 15: "AccessDenied", 16: "Timeout",
	20: "ServiceUnavailable", 21: "NotLoggedOn",
	25: "LimitExceeded", 29: "DuplicateRequest",
}


static func result_name(code: int) -> String:
	return str(RESULT_NAMES.get(code, "Unknown"))


static func _reason(what: String, code: int) -> String:
	return "%s — Steam result %d (%s)" % [what, code,
		result_name(code)]


# --- Item text ---

## The Workshop description, built from the level's own data.
static func description_for(data: Dictionary) -> String:
	var lines: Array[String] = []
	lines.append(str(data.get("title", "Untitled Level")))
	var author := str(data.get("author_name", "")).strip_edges()
	if author != "":
		lines.append("Designed by %s." % author)
	lines.append("A designed dungeon floor for HinterGald: %s theme, %s floor, %d x %d grid." \
		% [str(data.get("theme_family", "")), str(data.get("floor_role", "")),
			int(data.get("grid_size", 0)), int(data.get("grid_size", 0))])
	lines.append("The author paints where mobs and the boss may appear; encounter composition stays with the game's Director, exactly as on generated floors.")
	lines.append("DesignedLevel format v%d." % DL.FORMAT_VERSION)
	return "\n".join(lines)


## The full tag set submitted for a level: the family tag
## plus the Amendment 3 claim tags, built by the harvest's
## own scheme (PoolHarvest.claim_tags) from the level's
## validated data — its format version, its theme family,
## and the content hash over the canonical bytes
## stage_content writes (the same hash the harvest
## computes on download and verifies the claim against).
## One builder for both sides of the claim, so the two
## sides cannot drift. Referenced through the global
## class, not a preload: PoolHarvest preloads this file
## for the shared UGC surface, and a preload back-edge
## would close a cycle.
static func tags_for(data: Dictionary) -> Array:
	# A fresh array: Array(TAGS) can alias the const's
	# read-only backing, and appending to it errors out.
	var out: Array = []
	out.append_array(TAGS)
	out.append_array(PoolHarvest.claim_tags(POOL_EPOCH,
		int(data.get("format_version", 0)),
		str(data.get("theme_family", "")),
		DL.content_hash(data)))
	return out


# --- The preview render (§5.5: a real top-down grid render) ---

## Rasterizes the level data with the editor canvas's own
## palette (level_editor_canvas.gd _draw): floor / solid /
## obstacle / mob-zone / boss-area fills, the spawn-zone
## outline, exit + key marker outlines, prop dots. Deterministic
## in the data — the same bytes render the same PNG.
static func render_preview(data: Dictionary) -> Image:
	var n := int(data.get("grid_size", 0))
	if n <= 0:
		return null
	var img := Image.create(PREVIEW_SIZE, PREVIEW_SIZE, false,
		Image.FORMAT_RGBA8)
	var col_floor := Color(0.23, 0.25, 0.20)
	var col_solid := Color(0.42, 0.38, 0.33)
	var col_obstacle := Color(0.36, 0.30, 0.22)
	var col_mob := Color(0.45, 0.22, 0.16)
	var col_boss := Color(0.38, 0.18, 0.42)
	for cz in n:
		for cx in n:
			var ch := DL.cell_char(data, cx, cz)
			var col := col_floor
			match ch:
				"#":
					col = col_solid
				"P", "R", "C":
					col = col_obstacle
				"m":
					col = col_mob
				"b":
					col = col_boss
			img.fill_rect(Rect2i(_bound(cx, n), _bound(cz, n),
				_bound(cx + 1, n) - _bound(cx, n),
				_bound(cz + 1, n) - _bound(cz, n)), col)
	# Spawn-zone outline (the canvas draws it in yellow).
	var zone: Variant = data.get("spawn_zone", {})
	if zone is Dictionary and not (zone as Dictionary).is_empty():
		var z := zone as Dictionary
		var zx := _bound(int(z.get("x", 0)), n)
		var zz := _bound(int(z.get("z", 0)), n)
		var zx1 := _bound(int(z.get("x", 0)) + int(z.get("w", 0)), n)
		var zz1 := _bound(int(z.get("z", 0)) + int(z.get("h", 0)), n)
		var yellow := Color(1, 0.9, 0.2)
		img.fill_rect(Rect2i(zx, zz, zx1 - zx, 2), yellow)
		img.fill_rect(Rect2i(zx, zz1 - 2, zx1 - zx, 2), yellow)
		img.fill_rect(Rect2i(zx, zz, 2, zz1 - zz), yellow)
		img.fill_rect(Rect2i(zx1 - 2, zz, 2, zz1 - zz), yellow)
	# Marker outlines: exit green, keys gold (canvas colors).
	var ec := DL.exit_cell(data)
	if ec.x >= 0:
		_marker_outline(img, ec, n, Color(0.3, 1.0, 0.4))
	for kc in DL.key_cells(data):
		_marker_outline(img, kc, n, Color(1.0, 0.85, 0.2))
	# Props: a light center dot (the canvas draws a text tag;
	# at preview scale the dot carries the position).
	for pp in DL.prop_placements(data):
		var pc: Vector2i = pp["cell"]
		var x0 := _bound(pc.x, n)
		var x1 := _bound(pc.x + 1, n)
		var z0 := _bound(pc.y, n)
		var z1 := _bound(pc.y + 1, n)
		var d := maxi(2, (x1 - x0) / 2)
		img.fill_rect(Rect2i((x0 + x1 - d) / 2,
			(z0 + z1 - d) / 2, d, d), Color(0.75, 0.75, 0.8))
	return img


## Pixel bound of grid line c on the preview canvas.
static func _bound(c: int, n: int) -> int:
	return c * PREVIEW_SIZE / n


static func _marker_outline(img: Image, cell: Vector2i, n: int,
		col: Color) -> void:
	var x0 := _bound(cell.x, n)
	var x1 := _bound(cell.x + 1, n)
	var y0 := _bound(cell.y, n)
	var y1 := _bound(cell.y + 1, n)
	img.fill_rect(Rect2i(x0 + 1, y0 + 1, x1 - x0 - 2, 2), col)
	img.fill_rect(Rect2i(x0 + 1, y1 - 3, x1 - x0 - 2, 2), col)
	img.fill_rect(Rect2i(x0 + 1, y0 + 1, 2, y1 - y0 - 2), col)
	img.fill_rect(Rect2i(x1 - 3, y0 + 1, 2, y1 - y0 - 2), col)


# --- Staging (§5.5: stage the content folder) ---

## Writes the level's canonical bytes + the preview PNG into
## the per-level staging folder and returns the absolute OS
## paths Steam needs. {"ok", "folder", "preview", "error"}.
static func stage_content(data: Dictionary,
		level_key: String) -> Dictionary:
	var base := level_key.get_basename()
	if base == "":
		base = "level"
	var dir := STAGING_ROOT + "/" + base
	if not DirAccess.dir_exists_absolute(dir):
		DirAccess.make_dir_recursive_absolute(dir)
	var f := FileAccess.open(dir + "/" + CONTENT_FILENAME,
		FileAccess.WRITE)
	if f == null:
		return {"ok": false, "error": "could not stage " + dir}
	f.store_string(DL.canonical_json(data))
	f.close()
	var img := render_preview(data)
	if img == null:
		return {"ok": false, "error": "the preview render failed"}
	if img.save_png(dir + "/" + PREVIEW_FILENAME) != OK:
		return {"ok": false, "error": "could not save the preview render"}
	var abs_dir := OS.get_user_data_dir() + "/" \
		+ dir.trim_prefix("user://")
	return {"ok": true, "folder": abs_dir,
		"preview": abs_dir + "/" + PREVIEW_FILENAME, "error": ""}


# --- The flow ---

## Publish (or update) a designed level. "" = the flow
## started; otherwise the refusal: the shared validator's
## named rule (the §5.3 publish gate — the same gate as save
## and test-play), the offline reason, or the busy reason.
## Progress arrives via publish_state_changed; the outcome
## lands in state / status_message.
func publish(data: Dictionary, level_key: String) -> String:
	var err := DL.validate(data)
	if err != "":
		return err
	if state == "creating" or state == "submitting":
		return "a publish is already in progress"
	var surface := _get_surface()
	if not bool(surface.call("available")):
		return "Steam Workshop is offline — Steam is not running, so publishing is unavailable."
	var staged := stage_content(data, level_key)
	if not bool(staged.get("ok", false)):
		return str(staged.get("error", "staging failed"))
	_data = data.duplicate(true)
	_level_key = level_key
	active_file_id = stored_file_id(level_key)
	if active_file_id > 0:
		_submit_note = "Level update"
		_begin_update(staged)
	else:
		_set_state("creating",
			"Creating the Workshop item...")
		surface.call("create_item", int(surface.call("app_id")))
	return ""


## Retry after the agreement is accepted (or a submit failed):
## resubmits the update against the stored file_id — never a
## fresh create.
func retry_publish() -> String:
	if active_file_id <= 0:
		return "nothing to retry — no Workshop item exists yet"
	if state != "agreement" and state != "failed":
		return "nothing to retry in the current state"
	var surface := _get_surface()
	if not bool(surface.call("available")):
		return "Steam Workshop is offline — Steam is not running, so publishing is unavailable."
	var staged := stage_content(_data, _level_key)
	if not bool(staged.get("ok", false)):
		return str(staged.get("error", "staging failed"))
	_submit_note = "Level update"
	_begin_update(staged)
	return ""


## The agreement path: ask the surface to show the Workshop
## legal agreement (the EULA surface where the binary carries
## it, else the item's own page, where the author accepts).
func open_agreement() -> void:
	_get_surface().call("show_agreement", active_file_id)


## Open the item's Workshop page (post-publish / agreement).
func open_item_page() -> void:
	if active_file_id > 0:
		_get_surface().call("open_item_page", active_file_id)


func _begin_update(staged: Dictionary) -> void:
	var surface := _get_surface()
	_set_state("submitting",
		"Submitting the Workshop update...")
	var handle: int = surface.call("start_item_update",
		int(surface.call("app_id")), active_file_id)
	if not bool(surface.call("set_item_title", handle,
			str(_data.get("title", "")))):
		_fail("Steam rejected the item title while preparing the update")
		return
	if not bool(surface.call("set_item_description", handle,
			description_for(_data))):
		_fail("Steam rejected the item description while preparing the update")
		return
	if not bool(surface.call("set_item_tags", handle,
			tags_for(_data))):
		_fail("Steam rejected the item tags while preparing the update")
		return
	if not bool(surface.call("set_item_content", handle,
			str(staged["folder"]))):
		_fail("Steam rejected the staged content folder")
		return
	if not bool(surface.call("set_item_preview", handle,
			str(staged["preview"]))):
		_fail("Steam rejected the preview image")
		return
	if not bool(surface.call("set_item_visibility", handle,
			VISIBILITY_PUBLIC)):
		_fail("Steam rejected the item visibility while preparing the update")
		return
	surface.call("submit_item_update", handle, _submit_note)


func _on_surface_item_created(result: int, file_id: int,
		accept_tos: bool) -> void:
	if state != "creating":
		return
	if result != 1:  # k_EResultOK
		_fail(_reason("Workshop item creation failed", result))
		return
	active_file_id = file_id
	# Record NOW: the item exists, so any retry or re-publish
	# must update it — never create a duplicate (§5.5).
	record_file_id(_level_key, file_id)
	if accept_tos:
		_enter_agreement("Steam created the item, but the Workshop legal agreement must be accepted before it becomes visible.")
		return
	_submit_note = "Initial publish"
	var staged := stage_content(_data, _level_key)
	if not bool(staged.get("ok", false)):
		_fail(str(staged.get("error", "staging failed")))
		return
	_begin_update(staged)


func _on_surface_item_updated(result: int, need_tos: bool,
		_file_id: int) -> void:
	if state != "submitting":
		return
	if need_tos:
		_enter_agreement("Steam requires the Workshop legal agreement before this item becomes visible.")
		return
	if result != 1:  # k_EResultOK
		_fail(_reason("Workshop update failed", result))
		return
	_set_state("published",
		"Published to the Workshop as item %d. Publishing does not add this level to the scatter pool — the pool harvest does that." % active_file_id)


func _enter_agreement(msg: String) -> void:
	_set_state("agreement", msg \
		+ " Open the agreement, accept it, then press Retry.")


func _fail(msg: String) -> void:
	_set_state("failed", msg)


func _set_state(s: String, msg: String) -> void:
	state = s
	status_message = msg
	publish_state_changed.emit(state, status_message)


## The production UGC surface: a thin adapter over the
## GodotSteam singleton, guarded by SteamManager.initialized
## (the workshop_echo discipline — silent no-op offline).
## The seam's method set:
##   available() -> bool, app_id() -> int,
##   create_item(app_id) — result via item_created,
##   start_item_update(app_id, file_id) -> int (handle),
##   set_item_title / set_item_description / set_item_tags /
##   set_item_content / set_item_preview / set_item_visibility
##     (handle, value) -> bool,
##   submit_item_update(handle, note) — result via item_updated,
##   show_agreement(file_id), open_item_page(file_id).
## The pool subset (#313 P4 — PoolHarvest / PoolClient drive
## the same adapter; there is one production surface for the
## whole UGC seam, not one per feature):
##   create_query(tag, page) -> int (handle),
##   send_query(handle) — result via query_completed,
##   query_result(handle, index) -> Dictionary (the raw
##     result dict; consumers read its "file_id" key — the
##     binding P0 finding),
##   query_tags(handle, index) -> Array (the item's tags,
##     read per-tag via GetQueryUGCNumTags/GetQueryUGCTag —
##     both verified present in the shipped binary; the
##     Amendment 3 claim pre-filter reads these, defensively:
##     an absent/empty read means "no claims"),
##   release_query(handle),
##   download_item(file_id) — result via item_downloaded
##     (explicit downloadItem: subscribing does not deliver
##     bytes),
##   install_folder(file_id) -> String ("" when unknown).
class SteamUGCSurface:
	extends Node

	signal item_created(result: int, file_id: int, accept_tos: bool)
	signal item_updated(result: int, need_tos: bool, file_id: int)
	signal query_completed(handle: int, result: int, returned: int, total: int)
	signal item_downloaded(result: int, file_id: int)

	func _ready() -> void:
		if SteamManager.initialized:
			Steam.item_created.connect(
				func(r: int, f: int, t: bool) -> void:
					item_created.emit(r, f, t))
			Steam.item_updated.connect(
				func(r: int, t: bool, f: int) -> void:
					item_updated.emit(r, t, f))
			Steam.ugc_query_completed.connect(
				func(h: int, r: int, n: int, tot: int,
						_cached: bool, _cursor: String) -> void:
					query_completed.emit(h, r, n, tot))
			Steam.item_downloaded.connect(
				func(r: int, f: int, _app: int) -> void:
					item_downloaded.emit(r, f))

	func available() -> bool:
		return SteamManager.initialized

	func app_id() -> int:
		if SteamManager.initialized:
			return Steam.getAppID()
		return 3441590

	func create_item(app: int) -> void:
		Steam.createItem(app, Steam.WORKSHOP_FILE_TYPE_COMMUNITY)

	func start_item_update(app: int, file_id: int) -> int:
		return Steam.startItemUpdate(app, file_id)

	func set_item_title(handle: int, title: String) -> bool:
		return Steam.setItemTitle(handle, title)

	func set_item_description(handle: int, desc: String) -> bool:
		return Steam.setItemDescription(handle, desc)

	func set_item_tags(handle: int, tags: Array) -> bool:
		return Steam.setItemTags(handle, tags, false)

	func set_item_content(handle: int, folder: String) -> bool:
		return Steam.setItemContent(handle, folder)

	func set_item_preview(handle: int, path: String) -> bool:
		return Steam.setItemPreview(handle, path)

	func set_item_visibility(handle: int, vis: int) -> bool:
		return Steam.setItemVisibility(handle, vis)

	func submit_item_update(handle: int, note: String) -> void:
		Steam.submitItemUpdate(handle, note)

	func show_agreement(file_id: int) -> void:
		# showWorkshopEULA exists in the shipped binary
		# (P0 strings) — prefer it; the item's own page is
		# the fallback agreement path (the checklist's
		# documented route: the author accepts there).
		if SteamManager.initialized \
				and Steam.has_method("showWorkshopEULA"):
			Steam.showWorkshopEULA()
		elif file_id > 0:
			open_item_page(file_id)

	func open_item_page(file_id: int) -> void:
		OS.shell_open("steam://url/CommunityFilePage/%d" % file_id)

	# --- The pool subset (#313 P4): query + download ---

	## A ranked-by-vote query over all Workshop items
	## carrying the tag (the workshop_echo A-tier pattern).
	func create_query(tag: String, page: int) -> int:
		if not SteamManager.initialized:
			return 0
		var handle: int = Steam.createQueryAllUGCRequestPage(
			Steam.UGC_QUERY_RANKED_BY_VOTE,
			Steam.UGC_MATCHING_UGC_TYPE_ITEMS,
			0, app_id(), page)
		Steam.addRequiredTag(handle, tag)
		return handle

	func send_query(handle: int) -> void:
		if SteamManager.initialized and handle != 0:
			Steam.sendQueryUGCRequest(handle)

	## The raw result dict for one query row. Its ID key is
	## "file_id" (the binding P0 finding).
	func query_result(handle: int, index: int) -> Dictionary:
		if not SteamManager.initialized:
			return {}
		return Steam.getQueryUGCResult(handle, index)

	## The item's tags, read per-tag (Amendment 3: the
	## harvest's claim pre-filter consumes these). Both
	## underlying calls are verified present in the shipped
	## binary's registered surface.
	func query_tags(handle: int, index: int) -> Array:
		if not SteamManager.initialized or handle == 0:
			return []
		var out: Array = []
		var n: int = Steam.getQueryUGCNumTags(handle, index)
		for t in range(n):
			out.append(str(Steam.getQueryUGCTag(handle, index,
				t)))
		return out

	func release_query(handle: int) -> void:
		if SteamManager.initialized and handle != 0:
			Steam.releaseQueryUGCRequest(handle)

	## Explicit download — the delivery mechanism (the
	## binding P0 finding: subscribing alone leaves the item
	## NEEDS_UPDATE with no bytes on disk).
	func download_item(file_id: int) -> void:
		if SteamManager.initialized:
			Steam.downloadItem(file_id, true)

	## The item's install folder once downloaded ("" until
	## then) — getItemInstallInfo's proven "folder" key.
	func install_folder(file_id: int) -> String:
		if not SteamManager.initialized:
			return ""
		var info: Dictionary = Steam.getItemInstallInfo(file_id)
		return str(info.get("folder", ""))
