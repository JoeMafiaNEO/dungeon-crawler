class_name PoolClient
extends Node
## Issue #313 P4: the client side of the pool pipeline
## (spec §6.1 + §7) — manifest-only upfront. The client
## fetches ONLY the dev-owned manifest item, caches the
## manifest locally, and pins it by pool_version + its own
## content hash. The pool itself is never bulk-fetched
## (amendment 1: level bytes move per designated floor, P5).
##
## Freshness, on proven surface only: the manifest item's
## title carries its pool version (PoolManifest's title
## convention), and getQueryUGCResult's "title" key is
## A-tier proven — so refresh() first QUERIES the manifest
## item by its tag. If the title's version is not newer than
## the pinned pool_version, the cache is current and the
## item is NOT downloaded again ("a current cache does not
## refetch"). A newer version — or an unparseable title,
## which reads as unknown and falls back to verifying by
## bytes — downloads the item (explicit downloadItem;
## subscribing does not deliver bytes), validates the
## manifest, hash-checks it, and only then replaces the
## cache + pin. A fetched manifest whose hash equals the
## pin leaves the cache untouched.
##
## Failure posture: a failed fetch never destroys a good
## cache — the client keeps the pinned manifest and says so
## (state "kept"); with no cache it reports "failed".
## Offline is spoken the same way (state "offline", cache
## kept). The cache is self-verifying: has_cache() rehashes
## the cached bytes against the pin, so a corrupted cache
## reads as no cache and the next refresh repairs it.
##
## States: none, querying, downloading, fetched (first
## pin), refreshed (pin advanced), current (checked, no
## change), kept (fetch failed, cache kept), offline,
## failed. The scatter runtime (P5) reads entries() /
## tombstones() / assign_for_key() off the pinned manifest.

signal manifest_state_changed(state: String, message: String)

const PM := preload("res://scripts/dungeon/pool_manifest.gd")
const Pub := preload("res://scripts/ui/level_publisher.gd")

## The local cache + pin record (the echo precedent: copy
## out of the Steam folder into user:// for stable
## addressing). The suite redirects both to scratch files.
static var cache_path := "user://designed_levels/pool_manifest_cache.json"
static var pin_path := "user://designed_levels/pool_manifest_pin.json"

var state: String = "none"
var status_message: String = ""
## The manifest item's file_id, when the deployment knows
## it: refresh() then accepts only that item from the
## discovery query. 0 = discover by the manifest tag.
var manifest_file_id: int = 0

var _surface: Object = null
var _query_handle: int = 0
var _remote_id: int = 0


# --- The surface seam (P3's pattern) ---

func set_surface(s: Object) -> void:
	if _surface != null:
		if _surface.has_signal("query_completed") \
				and _surface.query_completed.is_connected(
					_on_surface_query_completed):
			_surface.query_completed.disconnect(
				_on_surface_query_completed)
		if _surface.has_signal("item_downloaded") \
				and _surface.item_downloaded.is_connected(
					_on_surface_item_downloaded):
			_surface.item_downloaded.disconnect(
				_on_surface_item_downloaded)
	_surface = s
	if _surface != null:
		if _surface.has_signal("query_completed"):
			_surface.query_completed.connect(
				_on_surface_query_completed)
		if _surface.has_signal("item_downloaded"):
			_surface.item_downloaded.connect(
				_on_surface_item_downloaded)


func _get_surface() -> Object:
	if _surface == null:
		var adapter = Pub.SteamUGCSurface.new()
		add_child(adapter)
		set_surface(adapter)
	return _surface


# --- The pin + cache ---

func _read_pin() -> Dictionary:
	if not FileAccess.file_exists(pin_path):
		return {}
	var parsed: Variant = JSON.parse_string(
		FileAccess.get_file_as_string(pin_path))
	if parsed is Dictionary:
		return parsed
	return {}


## A cache counts only when it verifies against its pin.
func has_cache() -> bool:
	var pin := _read_pin()
	if pin.is_empty():
		return false
	if not FileAccess.file_exists(cache_path):
		return false
	var parsed := PM.parse_manifest(
		FileAccess.get_file_as_string(cache_path))
	if not bool(parsed.get("ok", false)):
		return false
	return PM.content_hash(parsed["data"]) \
		== str(pin.get("sha256", ""))


func pinned_version() -> int:
	return int(_read_pin().get("pool_version", 0))


func pinned_hash() -> String:
	return str(_read_pin().get("sha256", ""))


## The pinned manifest ({} when no verified cache).
func pinned_manifest() -> Dictionary:
	if not has_cache():
		return {}
	var parsed := PM.parse_manifest(
		FileAccess.get_file_as_string(cache_path))
	if not bool(parsed.get("ok", false)):
		return {}
	return parsed["data"]


func entries() -> Array:
	var m := pinned_manifest()
	var e: Variant = m.get("entries", [])
	return e if e is Array else []


func tombstones() -> Array:
	var m := pinned_manifest()
	var t: Variant = m.get("tombstones", [])
	return t if t is Array else []


## The rendezvous assignment over the pinned pool (§3.2) —
## P5's scatter runtime consumes this at designation time.
func assign_for_key(building_key: String) -> int:
	return PM.assign(entries(),
		PM.building_key_hash(building_key))


func assign_for_hash(key_hash: int) -> int:
	return PM.assign(entries(), key_hash)


# --- The refresh flow (§6.1: manifest-only, if stale) ---

## Start a refresh. "" = the flow started (the outcome lands
## in state / status_message); otherwise the refusal (busy,
## or offline — in which case the state also records whether
## a cache survives).
func refresh() -> String:
	if state == "querying" or state == "downloading":
		return "a manifest refresh is already in progress"
	var surface := _get_surface()
	if not bool(surface.call("available")):
		if has_cache():
			_set_state("offline",
				"Steam Workshop is offline — keeping the cached pool manifest (pool v%d)." % pinned_version())
		else:
			_set_state("offline",
				"Steam Workshop is offline — no cached pool manifest.")
		return "Steam Workshop is offline — Steam is not running, so the manifest cannot be refreshed."
	_set_state("querying", "Checking the pool manifest...")
	_query_handle = int(surface.call("create_query",
		PM.MANIFEST_TAG, 1))
	surface.call("send_query", _query_handle)
	return ""


func _on_surface_query_completed(handle: int, result: int,
		returned: int, _total: int) -> void:
	if state != "querying" or handle != _query_handle:
		return
	var surface := _get_surface()
	var best_id := 0
	var best_ver := -1
	if result == 1:  # k_EResultOK
		for i in returned:
			var raw: Variant = surface.call("query_result",
				handle, i)
			var d: Dictionary = raw if raw is Dictionary \
				else {}
			# The ID key is "file_id" (the binding P0
			# finding).
			var fid := int(d.get("file_id", 0))
			if fid <= 0:
				continue
			var ver := PM.version_from_title(
				str(d.get("title", "")))
			if manifest_file_id > 0:
				if fid == manifest_file_id:
					best_id = fid
					best_ver = ver
					break
			elif ver > best_ver:
				best_ver = ver
				best_id = fid
	surface.call("release_query", handle)
	if result != 1:
		_keep_or_fail(Pub._reason("the manifest query failed",
			result))
		return
	if best_id <= 0:
		_keep_or_fail("no pool manifest item found on the Workshop")
		return
	_remote_id = best_id
	# The staleness check (§6.1): the title's version against
	# the pin. Not newer = current, and the item is NOT
	# downloaded again.
	if has_cache() and best_ver >= 0 \
			and best_ver <= pinned_version():
		_set_state("current",
			"The cached pool manifest is current (pool v%d)." % pinned_version())
		return
	_set_state("downloading", "Fetching the pool manifest...")
	surface.call("download_item", best_id)


func _on_surface_item_downloaded(result: int,
		file_id: int) -> void:
	if state != "downloading" or file_id != _remote_id:
		return
	if result != 1:  # k_EResultOK
		_keep_or_fail(Pub._reason("the manifest download failed",
			result))
		return
	var folder := str(_get_surface().call("install_folder",
		file_id))
	var path := ""
	if folder != "":
		path = folder + "/" + PM.MANIFEST_FILENAME
	if path == "" or not FileAccess.file_exists(path):
		_keep_or_fail("the manifest item carries no "
			+ PM.MANIFEST_FILENAME)
		return
	var text := FileAccess.get_file_as_string(path)
	var parsed := PM.parse_manifest(text)
	if not bool(parsed.get("ok", false)):
		_keep_or_fail(str(parsed.get("error",
			"the fetched manifest did not parse")))
		return
	var data: Dictionary = parsed["data"]
	var err := PM.validate_manifest(data)
	if err != "":
		_keep_or_fail("the fetched manifest is invalid: " + err)
		return
	var sha := PM.content_hash(data)
	var had := has_cache()
	if had and sha == pinned_hash():
		_set_state("current",
			"The cached pool manifest is current (pool v%d)." % pinned_version())
		return
	var dir := cache_path.get_base_dir()
	if not DirAccess.dir_exists_absolute(dir):
		DirAccess.make_dir_recursive_absolute(dir)
	var f := FileAccess.open(cache_path, FileAccess.WRITE)
	if f == null:
		_keep_or_fail("could not write the manifest cache")
		return
	f.store_string(text)
	f.close()
	var pin := {"pool_version": int(data.get("pool_version", 0)),
		"sha256": sha, "file_id": file_id}
	var pf := FileAccess.open(pin_path, FileAccess.WRITE)
	if pf == null:
		_keep_or_fail("could not write the manifest pin")
		return
	pf.store_string(JSON.stringify(pin))
	pf.close()
	manifest_file_id = file_id
	_set_state("fetched" if not had else "refreshed",
		"Pool manifest pinned at v%d (sha %s)."
			% [int(data.get("pool_version", 0)),
				sha.substr(0, 12)])


func _keep_or_fail(msg: String) -> void:
	if has_cache():
		_set_state("kept", msg
			+ " — keeping the cached pool manifest (pool v%d)." % pinned_version())
	else:
		_set_state("failed", msg)


func _set_state(s: String, msg: String) -> void:
	state = s
	status_message = msg
	manifest_state_changed.emit(state, status_message)
