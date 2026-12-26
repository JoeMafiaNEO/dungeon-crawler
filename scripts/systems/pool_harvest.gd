class_name PoolHarvest
extends Node
## Issue #313 P4: the pool harvest tool (spec §7) — the
## dev-side half of the scatter pipeline. One run:
##
##   1. query the Workshop by the level tag family
##      (LevelPublisher.TAGS), ranked by vote, PAGINATED —
##      every query handle is released (the workshop_echo
##      flow's page-1-only handle leak is not inherited);
##   2. for each candidate, in query order: skip what the
##      pool already holds (append-only — the pinned entry
##      stands), skip tombstoned items, skip the manifest
##      item itself, refuse below-threshold candidates, then
##      DOWNLOAD the item (explicit downloadItem — subscribing
##      does not deliver bytes, the binding P0 finding) and
##      validate the exact downloaded bytes with the shared
##      DesignedLevel.validate — the same ruleset the editor
##      gates on (amendment 2: editor and harvest can never
##      drift);
##   3. publish the survivors as the next pool version on the
##      dev-owned manifest item, updated in place through the
##      P3 machinery (PoolManifest carries the format).
##
## Every decision is logged with its reason: ACCEPT / REJECT
## (the validator's named refusal, the Steam result, or the
## threshold) / SKIP. Nothing is silently dropped. The run's
## report (harvest_completed / last_report) carries the
## accepted entries, the rejected {file_id, reason} list,
## the skipped list, the full log, and the published
## manifest + its hash.
##
## Thresholds (§7): rating/subscriber thresholds ride the
## query result's vote fields when the item carries them
## (min_votes_up, and min_score = votes_up / (votes_up +
## votes_down) when any votes exist). An item whose result
## carries no vote fields reads as zero votes — with the
## default thresholds (0) it passes on validation alone,
## which is the cold-start posture (§9.8's seeding concern
## is a policy call on the thresholds, not this tool).
##
## The Steam seam is P3's UGC surface, extended with the
## query/download subset (see LevelPublisher.SteamUGCSurface):
## production is that adapter over the GodotSteam singleton;
## the suite injects a fake and drives this state machine
## through it. The query result's ID key is "file_id" — the
## binding P0 finding ("published_file_id" does not exist in
## the shipped binary's output).
##
## Operations shape (§9.7, Jesse's fork): this tool runs
## under the dev account, operator-supervised — a run that
## hangs on Steam is the operator's to interrupt, so the
## tool carries no timeout of its own. A no-change run
## (nothing newly accepted) publishes nothing: pool versions
## advance on content, not on the calendar.
##
## Amendment 3 (Jesse, 2026-12-23) — tags as verified
## claims (rules 5–6): an item's tags may STATE claims
## (pool epoch, format version, theme family, stated
## content hash — the CLAIM_* scheme below). Claims are
## author-controlled and are NEVER trusted: they only
## pre-filter (a claim naming an unsupported format skips
## the download, logged as a CLAIM-SKIP — neither an
## acceptance nor a verified rejection) and sort
## (supported-format claims are processed first). Every
## downloaded item is still hashed + validated on its
## exact bytes, and the manifest — the sole trust anchor —
## records verified facts only. After download, verifiable
## claims are checked against the verified facts: a stated
## hash that does not match the bytes REJECTS the item; a
## format/theme claim that is false is logged and the item
## is judged on its true values (reclassified). The epoch
## claim has no file-side counterpart — it is a sort/record
## hint only, never verified, never believed.

signal harvest_completed(report: Dictionary)

const DL := preload("res://scripts/dungeon/designed_level.gd")
const PM := preload("res://scripts/dungeon/pool_manifest.gd")
const Pub := preload("res://scripts/ui/level_publisher.gd")

## The dev-owned manifest item's file_id. Recorded here when
## a run creates the item; the operator's later runs reuse
## it (and a run may be handed it via opts). The suite
## resets it between scenarios.
static var manifest_file_id := 0
## Where the manifest content stages before submit. The
## suite reads the staged bytes back and cleans up.
static var staging_dir := "user://workshop_staging/pool"

# --- Amendment 3: the claim-tag scheme (rules 5–6) ---
## Namespaced tag encodings for the four claims. Steam's
## documented tag constraints (Steamworks ISteamUGC,
## SetItemTags): each tag ≤ 255 characters, printable
## characters only, excluding ','; the query result's tag
## list is capped at k_cchTagListMax (1024+1 bytes). Every
## encoding here is lowercase [a-z0-9:-], comma-free, and
## ≤ 23 characters (theme names are the level format's own
## family list, longest "wilderness"): hg-epoch:<n> (≤ 12),
## hg-fmt:<v> (≤ 10), hg-theme:<family> (≤ 19),
## hg-sha:<16 hex> (23). The stated hash is SHORT-FORM —
## the first CLAIM_SHA_LEN hex chars of the content
## SHA-256: a full 64-char hash would fit the per-tag
## limit on paper, but the short form stays honest under
## rule 6 (tags are pre-filter hints; the manifest +
## downloaded bytes are the verification) and leaves the
## tag list far inside the 1024-byte query cap.
const CLAIM_EPOCH_PREFIX := "hg-epoch:"
const CLAIM_FMT_PREFIX := "hg-fmt:"
const CLAIM_THEME_PREFIX := "hg-theme:"
const CLAIM_SHA_PREFIX := "hg-sha:"
const CLAIM_SHA_LEN := 16


## Parse an item's tags into its claims. Absent or
## malformed claims read as no claim (-1 / ""), exactly
## like the vote fields: an item with no claim tags is
## judged on its content alone, as before Amendment 3.
static func parse_claims(tags: Array) -> Dictionary:
	var claims := {"epoch": -1, "format_version": -1,
		"theme_family": "", "content_sha": ""}
	for tv in tags:
		var tag := str(tv)
		if tag.begins_with(CLAIM_EPOCH_PREFIX):
			var v := tag.trim_prefix(CLAIM_EPOCH_PREFIX)
			if v.is_valid_int() and int(v) >= 0:
				claims["epoch"] = int(v)
		elif tag.begins_with(CLAIM_FMT_PREFIX):
			var v := tag.trim_prefix(CLAIM_FMT_PREFIX)
			if v.is_valid_int():
				claims["format_version"] = int(v)
		elif tag.begins_with(CLAIM_THEME_PREFIX):
			var v := tag.trim_prefix(CLAIM_THEME_PREFIX)
			if v != "":
				claims["theme_family"] = v
		elif tag.begins_with(CLAIM_SHA_PREFIX):
			var v := tag.trim_prefix(
				CLAIM_SHA_PREFIX).to_lower()
			var hex_ok := v.length() >= 8 \
				and v.length() <= 64
			if hex_ok:
				for ch in v:
					if not ("0123456789abcdef".contains(ch)):
						hex_ok = false
						break
			if hex_ok:
				claims["content_sha"] = v
	return claims


## Build the claim tags for a level whose facts are known
## (the publisher-side follow-up twin submits these; the
## harvest only ever reads them). Claims with no value
## (epoch < 0, format <= 0, empty theme/hash) are omitted.
static func claim_tags(epoch: int, format_version: int,
		theme_family: String, content_sha256: String) -> Array:
	var out: Array = []
	if epoch >= 0:
		out.append(CLAIM_EPOCH_PREFIX + str(epoch))
	if format_version > 0:
		out.append(CLAIM_FMT_PREFIX + str(format_version))
	if theme_family != "":
		out.append(CLAIM_THEME_PREFIX + theme_family)
	if content_sha256 != "":
		out.append(CLAIM_SHA_PREFIX
			+ content_sha256.substr(0, CLAIM_SHA_LEN))
	return out

# States: idle, querying, downloading, creating, publishing,
# done, failed.
var state: String = "idle"
var last_report: Dictionary = {}

var _surface: Object = null
var _prev: Dictionary = {}
var _manifest_id: int = 0
var _min_votes_up: int = 0
var _min_score: float = 0.0
var _page: int = 1
var _query_handle: int = 0
var _seen_count: int = 0
var _candidates: Array = []
var _idx: int = 0
var _dl_candidate: Dictionary = {}
var _seen_ids: Dictionary = {}
var _prev_entry_ids: Dictionary = {}
var _prev_tombstones: Dictionary = {}
var _accepted: Array = []
var _rejected: Array = []
var _skipped: Array = []
var _claim_skipped: Array = []
var _log: Array = []
var _next_manifest: Dictionary = {}
var _staged_abs: String = ""


# --- The surface seam (P3's pattern) ---

func set_surface(s: Object) -> void:
	if _surface != null:
		for sig in ["item_created", "item_updated",
				"query_completed", "item_downloaded"]:
			if _surface.has_signal(sig) \
					and _surface.is_connected(sig,
						Callable(self, "_on_surface_" + sig)):
				_surface.disconnect(sig,
					Callable(self, "_on_surface_" + sig))
	_surface = s
	if _surface != null:
		if _surface.has_signal("item_created"):
			_surface.item_created.connect(_on_surface_item_created)
		if _surface.has_signal("item_updated"):
			_surface.item_updated.connect(_on_surface_item_updated)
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


# --- The run ---

## Start a harvest. "" = the run started (the outcome lands
## in last_report / harvest_completed); otherwise the
## refusal: an invalid previous manifest, the busy reason,
## or the offline reason. opts: min_votes_up (int),
## min_score (float 0..1), manifest_file_id (int).
func run_harvest(prev_manifest: Dictionary,
		opts: Dictionary = {}) -> String:
	if state in ["querying", "downloading", "creating",
			"publishing"]:
		return "a harvest is already in progress"
	if not prev_manifest.is_empty():
		var perr := PM.validate_manifest(prev_manifest)
		if perr != "":
			return "the previous pool manifest is invalid: " + perr
	var surface := _get_surface()
	if not bool(surface.call("available")):
		return "Steam Workshop is offline — Steam is not running, so the harvest cannot run."
	_prev = prev_manifest.duplicate(true)
	_manifest_id = int(opts.get("manifest_file_id",
		manifest_file_id))
	_min_votes_up = int(opts.get("min_votes_up", 0))
	_min_score = float(opts.get("min_score", 0.0))
	_prev_entry_ids = {}
	for e in (_prev.get("entries", []) as Array):
		_prev_entry_ids[int((e as Dictionary).get("file_id", 0))] \
			= true
	_prev_tombstones = {}
	for t in (_prev.get("tombstones", []) as Array):
		_prev_tombstones[int((t as Dictionary).get("file_id", 0))] \
			= str((t as Dictionary).get("reason_class", ""))
	_candidates = []
	_accepted = []
	_rejected = []
	_skipped = []
	_claim_skipped = []
	_log = []
	_seen_ids = {}
	_seen_count = 0
	_page = 1
	state = "querying"
	_begin_query_page()
	return ""


func _begin_query_page() -> void:
	var surface := _get_surface()
	_query_handle = int(surface.call("create_query",
		Pub.TAGS[0], _page))
	surface.call("send_query", _query_handle)


func _on_surface_query_completed(handle: int, result: int,
		returned: int, total: int) -> void:
	if state != "querying" or handle != _query_handle:
		return
	var surface := _get_surface()
	if result != 1:  # k_EResultOK
		surface.call("release_query", handle)
		_fail(Pub._reason("Workshop query failed", result))
		return
	# Read the page BEFORE releasing the handle. The ID key
	# is "file_id" (the binding P0 finding). Tags ride the
	# seam's query_tags read, defensively: a surface with
	# no tag read (or an item with no tags) means no claims
	# (Amendment 3).
	for i in returned:
		var raw: Variant = surface.call("query_result",
			handle, i)
		var d: Dictionary = raw if raw is Dictionary else {}
		var raw_tags: Array = []
		if surface.has_method("query_tags"):
			var tv: Variant = surface.call("query_tags",
				handle, i)
			if tv is Array:
				raw_tags = tv
		_candidates.append({
			"file_id": int(d.get("file_id", 0)),
			"title": str(d.get("title", "")),
			"votes_up": int(d.get("votes_up", 0)),
			"votes_down": int(d.get("votes_down", 0)),
			"steam_id_owner": int(d.get("steam_id_owner", 0)),
			"claims": parse_claims(raw_tags),
		})
	surface.call("release_query", handle)
	_seen_count += returned
	if returned > 0 and _seen_count < total:
		_page += 1
		_begin_query_page()
		return
	_sort_candidates_by_claims()
	_idx = 0
	_next_candidate()


## Amendment 3 claim sort: supported-format claims are
## processed first, then unclaimed items, then items
## whose format claim names an unsupported version (the
## pre-filter's claim-skip fodder). Query order is
## preserved within a class (stable, via the index
## tiebreak). Sorting never admits anything — it only
## orders the work.
func _sort_candidates_by_claims() -> void:
	var decorated: Array = []
	for i in _candidates.size():
		decorated.append([_claim_rank(_candidates[i]), i,
			_candidates[i]])
	decorated.sort_custom(_cmp_claim_candidate)
	_candidates = []
	for row in decorated:
		_candidates.append(row[2])


func _claim_rank(c: Dictionary) -> int:
	var fmt := int((c.get("claims", {}) as Dictionary).get(
		"format_version", -1))
	if fmt == DL.FORMAT_VERSION:
		return 0
	if fmt < 0:
		return 1
	return 2


func _cmp_claim_candidate(a: Array, b: Array) -> bool:
	if int(a[0]) != int(b[0]):
		return int(a[0]) < int(b[0])
	return int(a[1]) < int(b[1])


## Advance through the candidate list. Decisions that need
## no download resolve inline; a download parks the loop
## until item_downloaded lands (the suite's fake resolves
## synchronously, the live surface asynchronously — the
## state machine is the same either way).
func _next_candidate() -> void:
	while _idx < _candidates.size():
		var c: Dictionary = _candidates[_idx]
		_idx += 1
		if not _precheck(c):
			continue
		_dl_candidate = c
		state = "downloading"
		_get_surface().call("download_item",
			int(c["file_id"]))
		return
	_finish()


## Skip / threshold decisions. Returns true when the
## candidate should be downloaded + validated.
func _precheck(c: Dictionary) -> bool:
	var fid := int(c.get("file_id", 0))
	if fid <= 0:
		_reject(c, "the query result carried no file_id")
		return false
	if _seen_ids.has(fid):
		_skip(c, "duplicate query result in this run")
		return false
	_seen_ids[fid] = true
	if _manifest_id > 0 and fid == _manifest_id:
		_skip(c, "the pool manifest item itself")
		return false
	if _prev_entry_ids.has(fid):
		_skip(c, "already in pool v%d — append-only: "
			% int(_prev.get("pool_version", 0))
			+ "the pinned entry stands")
		return false
	if _prev_tombstones.has(fid):
		_skip(c, "tombstoned in pool v%d (%s)"
			% [int(_prev.get("pool_version", 0)),
				str(_prev_tombstones[fid])])
		return false
	# Amendment 3 pre-filter: a format claim naming an
	# unsupported version skips the download. This is a
	# CLAIM-SKIP, not a rejection — claims are hints, never
	# verdicts, so the item is neither accepted nor
	# rejected on a claim's say-so (rule 6).
	var cfmt := int((c.get("claims", {}) as Dictionary).get(
		"format_version", -1))
	if cfmt >= 0 and cfmt != DL.FORMAT_VERSION:
		_claim_skip(c, "format claim '%s%d' names unsupported "
			% [CLAIM_FMT_PREFIX, cfmt]
			+ "format_version %d — not downloaded; a claim "
			% cfmt + "is a hint, never a verdict, so the "
			+ "item is neither accepted nor rejected")
		return false
	var up := int(c.get("votes_up", 0))
	var down := int(c.get("votes_down", 0))
	if up < _min_votes_up:
		_reject(c, "below the harvest threshold: %d votes up, "
			% up + "under the minimum of %d" % _min_votes_up)
		return false
	if _min_score > 0.0 and up + down > 0 \
			and float(up) / float(up + down) < _min_score:
		_reject(c, "below the harvest threshold: score %.2f, "
			% (float(up) / float(up + down))
			+ "under the minimum of %.2f" % _min_score)
		return false
	return true


func _on_surface_item_downloaded(result: int,
		file_id: int) -> void:
	if state != "downloading" \
			or file_id != int(_dl_candidate.get("file_id", -1)):
		return
	var c := _dl_candidate
	if result != 1:  # k_EResultOK
		_reject(c, Pub._reason("download failed", result))
		_next_candidate()
		return
	var folder := str(_get_surface().call("install_folder",
		file_id))
	var path := ""
	if folder != "":
		path = folder + "/" + Pub.CONTENT_FILENAME
	if path == "" or not FileAccess.file_exists(path):
		_reject(c, "the downloaded item carries no "
			+ Pub.CONTENT_FILENAME + " — not a level "
			+ "published through the game's publish path")
		_next_candidate()
		return
	var f := FileAccess.open(path, FileAccess.READ)
	var text := f.get_buffer(f.get_length()) \
		.get_string_from_utf8()
	f.close()
	# The shared ruleset on the exact downloaded bytes (§4,
	# amendment 2): the validator's named refusal IS the
	# logged rejection reason.
	var err := DL.validate(text)
	if err != "":
		_reject(c, err)
		_next_candidate()
		return
	var parsed := DL.parse_level(text)
	var data: Dictionary = parsed["data"]
	# Amendment 3 verification (rule 6): the downloaded
	# bytes are hashed + validated above; now the claims
	# are checked against the VERIFIED facts. The entry
	# below records verified facts only — never a claim.
	var claims: Dictionary = c.get("claims", {})
	var true_fmt := int(data.get("format_version", 0))
	var true_theme := str(data.get("theme_family", ""))
	var true_sha := DL.content_hash(data)
	var claimed_sha := str(claims.get("content_sha", ""))
	if claimed_sha != "" \
			and not true_sha.begins_with(claimed_sha):
		_reject(c, "the stated content hash claim '%s%s' "
			% [CLAIM_SHA_PREFIX, claimed_sha]
			+ "does not match the downloaded bytes (sha256 "
			+ true_sha.substr(0, 12) + "…) — claims are "
			+ "verified, never trusted")
		_next_candidate()
		return
	var claim_notes: Array[String] = []
	var claimed_fmt := int(claims.get("format_version", -1))
	if claimed_fmt >= 0 and claimed_fmt != true_fmt:
		claim_notes.append("format claim '%s%d' is false — "
			% [CLAIM_FMT_PREFIX, claimed_fmt]
			+ "the file is format_version %d" % true_fmt)
	var claimed_theme := str(claims.get("theme_family", ""))
	if claimed_theme != "" and claimed_theme != true_theme:
		claim_notes.append("theme claim '%s%s' is false — "
			% [CLAIM_THEME_PREFIX, claimed_theme]
			+ "the file's theme_family is '%s'" % true_theme)
	if not claim_notes.is_empty():
		_log_line("CLAIM %d: %s; judged on its true values "
			% [file_id, "; ".join(claim_notes)]
			+ "(reclassified)")
	elif claimed_fmt >= 0 or claimed_theme != "" \
			or claimed_sha != "":
		_log_line("CLAIM %d: claims verified against the "
			% file_id + "downloaded bytes (format %d · theme "
			% true_fmt + "'%s' · sha %s…)"
			% [true_theme, true_sha.substr(0, 12)])
	var entry := PM.make_entry(file_id, data,
		int(c.get("steam_id_owner", 0)))
	_accepted.append(entry)
	_log_line("ACCEPT %d '%s' — sha %s"
		% [file_id, str(entry["title"]),
			str(entry["content_sha256"]).substr(0, 12)])
	_next_candidate()


func _reject(c: Dictionary, reason: String) -> void:
	_rejected.append({"file_id": int(c.get("file_id", 0)),
		"reason": reason})
	_log_line("REJECT %d: %s" % [int(c.get("file_id", 0)),
		reason])


func _skip(c: Dictionary, reason: String) -> void:
	_skipped.append({"file_id": int(c.get("file_id", 0)),
		"reason": reason})
	_log_line("SKIP %d: %s" % [int(c.get("file_id", 0)),
		reason])


## Amendment 3: a claim-based skip is its own bucket —
## the item was not downloaded, so it is neither accepted
## nor (verified-)rejected.
func _claim_skip(c: Dictionary, reason: String) -> void:
	_claim_skipped.append({"file_id":
		int(c.get("file_id", 0)), "reason": reason})
	_log_line("CLAIM-SKIP %d: %s" % [int(c.get("file_id", 0)),
		reason])


func _log_line(line: String) -> void:
	_log.append(line)


# --- Publish the next pool version (§7) ---

func _finish() -> void:
	if _accepted.is_empty():
		# No content change: pool versions advance on
		# content, not on the calendar.
		last_report = {
			"ok": true, "changed": false,
			"pool_version": int(_prev.get("pool_version", 0)),
			"manifest": _prev,
			"manifest_sha": PM.content_hash(_prev)
				if not _prev.is_empty() else "",
			"manifest_file_id": _manifest_id,
			"accepted": _accepted, "rejected": _rejected,
			"skipped": _skipped, "claim_skipped": _claim_skipped,
			"log": _log,
		}
		state = "done"
		harvest_completed.emit(last_report)
		return
	_next_manifest = PM.build_next(_prev, _accepted, [],
		Time.get_datetime_string_from_system(true))
	if not DirAccess.dir_exists_absolute(staging_dir):
		DirAccess.make_dir_recursive_absolute(staging_dir)
	var f := FileAccess.open(
		staging_dir + "/" + PM.MANIFEST_FILENAME,
		FileAccess.WRITE)
	if f == null:
		_fail("could not stage the pool manifest")
		return
	f.store_string(PM.canonical_json(_next_manifest))
	f.close()
	_staged_abs = OS.get_user_data_dir() + "/" \
		+ staging_dir.trim_prefix("user://")
	if _manifest_id > 0:
		_begin_manifest_update()
	else:
		state = "creating"
		_get_surface().call("create_item",
			int(_get_surface().call("app_id")))


func _begin_manifest_update() -> void:
	state = "publishing"
	var surface := _get_surface()
	var handle: int = surface.call("start_item_update",
		int(surface.call("app_id")), _manifest_id)
	var ver := int(_next_manifest.get("pool_version", 0))
	if not bool(surface.call("set_item_title", handle,
			PM.title_for_version(ver))):
		_fail("Steam rejected the manifest title while preparing the update")
		return
	var desc := "The HinterGald designed-level pool manifest: pool v%d, %d entries, %d tombstones. Clients pin this manifest by pool version + content hash; scatter assignment runs over its entries." \
		% [ver, (_next_manifest.get("entries", []) as Array).size(),
			(_next_manifest.get("tombstones", []) as Array).size()]
	if not bool(surface.call("set_item_description", handle,
			desc)):
		_fail("Steam rejected the manifest description while preparing the update")
		return
	if not bool(surface.call("set_item_tags", handle,
			[PM.MANIFEST_TAG])):
		_fail("Steam rejected the manifest tags while preparing the update")
		return
	if not bool(surface.call("set_item_content", handle,
			_staged_abs)):
		_fail("Steam rejected the staged manifest folder")
		return
	if not bool(surface.call("set_item_visibility", handle,
			Pub.VISIBILITY_PUBLIC)):
		_fail("Steam rejected the manifest visibility while preparing the update")
		return
	surface.call("submit_item_update", handle,
		"Pool v%d" % ver)


func _on_surface_item_created(result: int, file_id: int,
		accept_tos: bool) -> void:
	if state != "creating":
		return
	if result != 1:  # k_EResultOK
		_fail(Pub._reason("manifest item creation failed",
			result))
		return
	# Record NOW: the item exists, so a re-run updates it —
	# never a duplicate manifest item.
	_manifest_id = file_id
	manifest_file_id = file_id
	if accept_tos:
		_fail("Steam created the manifest item %d, but the Workshop legal agreement must be accepted before it becomes visible. Accept it, then re-run the harvest — the item id is recorded, so the re-run updates it." % file_id)
		return
	_begin_manifest_update()


func _on_surface_item_updated(result: int, need_tos: bool,
		_file_id: int) -> void:
	if state != "publishing":
		return
	if need_tos:
		_fail("Steam requires the Workshop legal agreement before the manifest item becomes visible. Accept it, then re-run the harvest.")
		return
	if result != 1:  # k_EResultOK
		_fail(Pub._reason("manifest update failed", result))
		return
	last_report = {
		"ok": true, "changed": true,
		"pool_version": int(_next_manifest.get("pool_version", 0)),
		"manifest": _next_manifest,
		"manifest_sha": PM.content_hash(_next_manifest),
		"manifest_file_id": _manifest_id,
		"accepted": _accepted, "rejected": _rejected,
		"skipped": _skipped, "claim_skipped": _claim_skipped,
		"log": _log,
	}
	state = "done"
	harvest_completed.emit(last_report)


func _fail(msg: String) -> void:
	last_report = {
		"ok": false, "error": msg,
		"pool_version": int(_prev.get("pool_version", 0)),
		"manifest": _prev, "manifest_sha": "",
		"manifest_file_id": _manifest_id,
		"accepted": _accepted, "rejected": _rejected,
		"skipped": _skipped, "claim_skipped": _claim_skipped,
		"log": _log,
	}
	state = "failed"
	harvest_completed.emit(last_report)
