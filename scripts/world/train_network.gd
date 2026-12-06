extends RefCounted

## Issue #244 (Act 2 train, spec section 2): the network
## model as PURE derivation. Every function here takes the
## seed, the discovered set, and the home center as
## ARGUMENTS and reads no run state — the same inputs on
## any peer derive the identical graph, which is what lets
## the server own only the discovered set (progression)
## while the graph itself is never saved or shipped.
##
## Nodes (section 2.1): one per discovered city, keyed by
## its lattice cell "gx,gz", plus the home node, key
## "home". Edges (section 2.3): each node's 2 nearest
## neighbours by (distance, gx, gz) — the road_targets
## pattern over the discovered set — then connectivity
## completion by union-find, so the discovered graph is
## connected BY CONSTRUCTION: a single track to any
## destination is a theorem of this derivation, not a
## hope. Interchanges are the nodes themselves. Routing
## is Dijkstra over edge lengths, identical on any peer.
##
## NOTE (superseded by #261): the "2 nearest neighbours"
## edge rule above is the original #244 spec text. The
## shipped derivation is a descent-parent backbone plus
## 3-nearest lattice links (see _graph below); this header
## paragraph is kept as the design record, not the rule.

const WorldGen := preload("res://scripts/world/world_gen.gd")

## Ruled radii (Fork F2, Jesse 2026-11-01): the initial
## discovery ring around the home building, and the
## expansion ring around each first-arrived city.
const DISCOVERY_RADIUS_CHUNKS := 24
const EXPANSION_RADIUS_CHUNKS := 16

const HOME_KEY := "home"


static func city_key(gx: int, gz: int) -> String:
	return "%d,%d" % [gx, gz]


## "gx,gz" -> the cell, or null for a malformed key (the
## home key included — it is not a cell).
static func key_cell(key: String) -> Variant:
	var parts := key.split(",")
	if parts.size() != 2:
		return null
	if not (parts[0].is_valid_int() and parts[1].is_valid_int()):
		return null
	return Vector2i(int(parts[0]), int(parts[1]))


## A node's sort cell: a city's own lattice cell; the
## home node's is the cell containing its center. Node
## order and every tie-break run on (gx, gz, key), so
## the derivation's output order never depends on the
## discovered set's storage order.
static func _sort_cell(seed: int, key: String,
		home_center: Vector2) -> Vector2i:
	if key == HOME_KEY:
		var cell_m := float(WorldGen.CELL_CHUNKS) \
			* WorldGen.CHUNK_SIZE
		return Vector2i(int(floor(home_center.x / cell_m)),
			int(floor(home_center.y / cell_m)))
	var cell = key_cell(key)
	return cell if cell != null else Vector2i.ZERO


## A node's center: the city's settlement center from
## the lattice; the home node's is the home center the
## caller passes. Vector2.ZERO for a key that resolves
## to no city (a corrupt discovered entry — derivation
## skips those rather than placing them at the origin).
static func node_center(seed: int, key: String,
		home_center: Vector2) -> Vector2:
	if key == HOME_KEY:
		return home_center
	var cell = key_cell(key)
	if cell == null:
		return Vector2.ZERO
	var s := WorldGen.settlement_in_cell(seed,
		(cell as Vector2i).x, (cell as Vector2i).y)
	if str(s.get("kind", "")) != "city":
		return Vector2.ZERO
	return s["center"]


static func _node_order(seed: int, keys: Array,
		home_center: Vector2) -> Array:
	var cells := {}
	for key in keys:
		cells[key] = _sort_cell(seed, key, home_center)
	var out := keys.duplicate()
	out.sort_custom(func(a: String, b: String) -> bool:
		var ca: Vector2i = cells[a]
		var cb: Vector2i = cells[b]
		if ca.x != cb.x:
			return ca.x < cb.x
		if ca.y != cb.y:
			return ca.y < cb.y
		return a < b)
	return out


## Every city whose center lies within radius_chunks of
## center — a direct read of the lattice over the disc's
## bounding cells. Keys in (gx, gz) order.
static func cities_within(seed: int, center: Vector2,
		radius_chunks: int) -> Array:
	var radius_m := float(radius_chunks) * WorldGen.CHUNK_SIZE
	var cell_m := float(WorldGen.CELL_CHUNKS) * WorldGen.CHUNK_SIZE
	var gx0 := int(floor((center.x - radius_m) / cell_m))
	var gx1 := int(floor((center.x + radius_m) / cell_m))
	var gz0 := int(floor((center.y - radius_m) / cell_m))
	var gz1 := int(floor((center.y + radius_m) / cell_m))
	var out: Array = []
	for gx in range(gx0, gx1 + 1):
		for gz in range(gz0, gz1 + 1):
			var s := WorldGen.settlement_in_cell(seed, gx, gz)
			if str(s.get("kind", "")) != "city":
				continue
			if center.distance_to(s["center"]) <= radius_m:
				out.append(city_key(gx, gz))
	return out


## The initial ring (section 2.2): every city within
## DISCOVERY_RADIUS_CHUNKS of the home building's center.
static func initial_ring(seed: int, home_center: Vector2) -> Array:
	return cities_within(seed, home_center,
		DISCOVERY_RADIUS_CHUNKS)


## The expansion ring (section 2.2): every city within
## EXPANSION_RADIUS_CHUNKS of the arrived city's center.
## Includes the arrived city itself; the union/diff
## against the discovered set is the caller's beat.
static func expansion_ring(seed: int, arrived_key: String) -> Array:
	var cell = key_cell(arrived_key)
	if cell == null:
		return []
	var s := WorldGen.settlement_in_cell(seed,
		(cell as Vector2i).x, (cell as Vector2i).y)
	if str(s.get("kind", "")) != "city":
		return []
	return cities_within(seed, s["center"],
		EXPANSION_RADIUS_CHUNKS)


## --- Issue #261: the seed-fixed node universe and
## its canonical rankings. Every rule below ranks
## candidates by (distance, gx, gz, key) — the road
## network's sort — so every choice the construction
## makes is settled by the math, never by iteration
## order (Amendment 1: the addition rule is
## definitive). Rankings run on settlement CENTERS
## (home's is home_center): the structure layer then
## depends only on (seed, home_center), exactly as
## the pre-#261 graph did; station points enter at
## the geometry layer, which has always taken the
## doorstep.

## A universe node's station point (home's is the
## #259 derived point; a city's is its seed-pure
## station point).
static func _universe_point(seed: int, key: String,
		home_center: Vector2, home_station: Vector2) -> Vector2:
	if key == HOME_KEY:
		return home_station_point(home_center, home_station)
	var cell = key_cell(key)
	if cell == null:
		return Vector2.ZERO
	var s := WorldGen.settlement_in_cell(seed,
		(cell as Vector2i).x, (cell as Vector2i).y)
	return WorldGen.station_point_for(seed, s["center"])


## A universe node's center (home's is home_center;
## a city's is its settlement center).
static func _universe_center(seed: int, key: String,
		home_center: Vector2) -> Vector2:
	if key == HOME_KEY:
		return home_center
	var cell = key_cell(key)
	if cell == null:
		return Vector2.ZERO
	var s := WorldGen.settlement_in_cell(seed,
		(cell as Vector2i).x, (cell as Vector2i).y)
	return s["center"]


## The canonical candidate sort: (distance, gx, gz,
## key) — shared by every ranking below.
static func _rank_cands(cands: Array) -> void:
	cands.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		if float(a["d"]) != float(b["d"]):
			return float(a["d"]) < float(b["d"])
		if int(a["gx"]) != int(b["gx"]):
			return int(a["gx"]) < int(b["gx"])
		if int(a["gz"]) != int(b["gz"]):
			return int(a["gz"]) < int(b["gz"])
		return str(a["key"]) < str(b["key"]))


## The `want` nearest universe nodes to a center,
## ranked canonically. The scan radius grows until
## it provably covers the `want`-th candidate (any
## unscanned node is farther than the radius, and
## ranking is distance-first), so the result is
## exact, not sampled.
static func _universe_near(seed: int, pt: Vector2,
		home_center: Vector2, want: int,
		exclude: String) -> Array:
	var found: Array = []
	var radius_chunks := 8
	while radius_chunks <= 128:
		var cands := {}
		for k in cities_within(seed, pt, radius_chunks):
			if str(k) != exclude:
				cands[str(k)] = true
		if exclude != HOME_KEY:
			cands[HOME_KEY] = true
		found = []
		for k in cands:
			var kc := _universe_center(seed, str(k),
				home_center)
			var sc: Vector2i = _sort_cell(seed, str(k),
				home_center)
			found.append({"key": str(k),
				"d": pt.distance_to(kc),
				"gx": sc.x, "gz": sc.y})
		_rank_cands(found)
		if found.size() >= want and float(radius_chunks) \
				* WorldGen.CHUNK_SIZE \
				> float(found[want - 1]["d"]):
			break
		radius_chunks *= 2
	var out: Array = []
	for i in mini(want, found.size()):
		out.append(str(found[i]["key"]))
	return out


## A city's descent parent (issue #261, decision
## point 1): among the universe nodes STRICTLY closer
## to home than the city itself, the nearest to the
## city, ranked canonically. Walking parents strictly
## decreases the distance to home over a finite node
## set, so every chain terminates at home — the
## backbone that keeps every discovered set
## connected.
static func _parent_of(seed: int, key: String,
		home_center: Vector2, st: Dictionary = {}) -> String:
	if st.is_empty():
		st = _live_state()
	var ck := "%d|%s|%f,%f" % [seed, key,
		home_center.x, home_center.y]
	if (st["parents"] as Dictionary).has(ck):
		return str((st["parents"] as Dictionary)[ck])
	var ctr := _universe_center(seed, key, home_center)
	var dh := ctr.distance_to(home_center)
	# Every candidate's center lies within dh of the
	# home center; one cell of slack covers the scan.
	var scan := cities_within(seed, home_center,
		int(ceil((dh + 1024.0) / WorldGen.CHUNK_SIZE)))
	var hsc: Vector2i = _sort_cell(seed, HOME_KEY,
		home_center)
	var cands: Array = [{"key": HOME_KEY, "d": dh,
		"gx": hsc.x, "gz": hsc.y}]
	for k in scan:
		var kc := _universe_center(seed, str(k),
			home_center)
		if kc.distance_to(home_center) >= dh - 0.001:
			continue
		var sc: Vector2i = _sort_cell(seed, str(k),
			home_center)
		cands.append({"key": str(k),
			"d": ctr.distance_to(kc),
			"gx": sc.x, "gz": sc.y})
	_rank_cands(cands)
	var parent := str(cands[0]["key"])
	(st["parents"] as Dictionary)[ck] = parent
	return parent


## The chain from a city to home: [parent,
## grandparent, ..., home] (the city itself
## excluded).
static func _chain(seed: int, key: String,
		home_center: Vector2, st: Dictionary = {}) -> Array:
	if st.is_empty():
		st = _live_state()
	var out: Array = []
	var cur := key
	var guard := 0
	while cur != HOME_KEY and guard < 256:
		guard += 1
		cur = _parent_of(seed, cur, home_center, st)
		out.append(cur)
	return out


## A node's 3 nearest universe nodes (issue #261,
## decision point 2): the link candidates. An edge
## exists between two discovered nodes when either
## names the other in its 3 nearest — a pair-local
## predicate over the seed-fixed universe, so growth
## can only add these edges, never remove one. (3,
## not the old graph's in-set 2: measured on the
## real geography, 2 leaves the initial ring a tree
## — the two ring cities lose their direct edge —
## while 3 restores the ring's triangle and keeps
## every growth step monotone.)
static func _links_of(seed: int, key: String,
		home_center: Vector2, st: Dictionary = {}) -> Array:
	if st.is_empty():
		st = _live_state()
	var ck := "%d|%s|%f,%f" % [seed, key,
		home_center.x, home_center.y]
	if (st["links"] as Dictionary).has(ck):
		return ((st["links"] as Dictionary)[ck]
			as Array).duplicate()
	var ctr := _universe_center(seed, key, home_center)
	var out := _universe_near(seed, ctr, home_center,
		3, key)
	(st["links"] as Dictionary)[ck] = out.duplicate()
	return out


## The derived graph for a discovered set:
##   {nodes: {key: center}, order: [keys in node order],
##    edges: [[keyA, keyB, length], ...] canonical}
## Edges are undirected; each pair appears once, A before
## B in node order, the list sorted by node order.
static func derive_graph(seed: int, discovered: Array,
		home_center: Vector2) -> Dictionary:
	return _derive_graph_st(seed, discovered,
		home_center, _live_state())


static func _derive_graph_st(seed: int, discovered: Array,
		home_center: Vector2, st: Dictionary = {}) -> Dictionary:
	if st.is_empty():
		st = _live_state()
	# Issue #264: the counters observe MAIN-THREAD
	# derivation only — a threaded derivation is
	# observed via bundle_pending/bundle_progress, so
	# a demand path can pin that it derived nothing.
	if OS.get_thread_caller_id() \
			== OS.get_main_thread_id():
		derive_count += 1
	# The node set: home plus every discovered key that
	# resolves to a city, deduplicated.
	var centers := {HOME_KEY: home_center}
	for key in discovered:
		var k := str(key)
		if k == HOME_KEY or centers.has(k):
			continue
		var cell = key_cell(k)
		if cell == null:
			continue
		var s := WorldGen.settlement_in_cell(seed,
			(cell as Vector2i).x, (cell as Vector2i).y)
		if str(s.get("kind", "")) != "city":
			continue
		centers[k] = s["center"]
	var order := _node_order(seed, centers.keys(), home_center)
	var rank := {}
	for i in order.size():
		rank[order[i]] = i
	# Issue #261: the edge set is built ONLY from
	# pair-local rules over the seed-fixed universe —
	# no ranking inside the discovered set, so growth
	# can add edges but never remove or alter one.
	var edge_set := {}
	# Backbone edges (decision point 3): every city
	# carries exactly two — to its descent parent
	# (when discovered) and a home skip (always:
	# home is a node of every set). Both are
	# pair-local, so the backbone is monotone; the
	# home skip keeps every discovered set connected
	# by construction, and the parent hops give the
	# network its local grain as chains fill in.
	for key in order:
		if key == HOME_KEY:
			continue
		var par := _parent_of(seed, key, home_center, st)
		if centers.has(par):
			_add_edge(edge_set, rank, key, par,
				centers)
		_add_edge(edge_set, rank, key, HOME_KEY,
			centers)
	# Link edges (decision point 2): two discovered
	# nodes link when either names the other among
	# its 3 nearest universe nodes.
	for key in order:
		for other in _links_of(seed, key, home_center, st):
			if centers.has(other):
				_add_edge(edge_set, rank, key,
					str(other), centers)
	var edges: Array = []
	for e in edge_set.keys():
		var pair: Array = e
		edges.append([pair[0], pair[1],
			(centers[pair[0]] as Vector2).distance_to(
				centers[pair[1]])])
	edges.sort_custom(func(a: Array, b: Array) -> bool:
		if int(rank[a[0]]) != int(rank[b[0]]):
			return int(rank[a[0]]) < int(rank[b[0]])
		return int(rank[a[1]]) < int(rank[b[1]]))
	return {"nodes": centers, "order": order, "edges": edges}


static func _add_edge(edge_set: Dictionary, rank: Dictionary,
		a: String, b: String, centers: Dictionary) -> void:
	if a == b:
		return
	var pair := [a, b] if int(rank[a]) < int(rank[b]) else [b, a]
	edge_set[pair] = true


## Shortest path (section 2.3): Dijkstra over the
## derived graph's edge lengths. Returns the node keys
## from from_key to to_key inclusive, [] when either
## is not a node of the graph. Deterministic: nodes
## settle in node order and relaxation is strict, so
## equal-length alternatives resolve identically on
## every peer.
static func route(seed: int, discovered: Array,
		home_center: Vector2, from_key: String,
		to_key: String) -> Array:
	var g := _graph(seed, discovered, home_center)
	var nodes: Dictionary = g["nodes"]
	if not nodes.has(from_key) or not nodes.has(to_key):
		return []
	if from_key == to_key:
		return [from_key]
	var adj := {}
	for key in nodes.keys():
		adj[key] = []
	for e in g["edges"]:
		var a := str(e[0])
		var b := str(e[1])
		var len := float(e[2])
		adj[a].append([b, len])
		adj[b].append([a, len])
	var order: Array = g["order"]
	var rank := {}
	for i in order.size():
		rank[order[i]] = i
	for key in adj.keys():
		var lst: Array = adj[key]
		lst.sort_custom(func(x: Array, y: Array) -> bool:
			return int(rank[x[0]]) < int(rank[y[0]]))
		adj[key] = lst
	var dist := {from_key: 0.0}
	var prev := {}
	var settled := {}
	while true:
		var cur := ""
		var best := INF
		for key in order:
			if settled.has(key) or not dist.has(key):
				continue
			if float(dist[key]) < best:
				best = float(dist[key])
				cur = key
		if cur == "":
			break
		if cur == to_key:
			break
		settled[cur] = true
		for nb in adj[cur]:
			var nk := str(nb[0])
			if settled.has(nk):
				continue
			var nd := best + float(nb[1])
			if not dist.has(nk) or nd < float(dist[nk]):
				dist[nk] = nd
				prev[nk] = cur
	if not dist.has(to_key):
		return []
	var path: Array = [to_key]
	var at := to_key
	while at != from_key:
		at = str(prev[at])
		path.push_front(at)
	return path


# ------------------------------------------------------------------
# Physical layer (T2): station points, per-chunk segments,
# the smoothed grade, and the resting consist — the graph
# made geometry. Still pure: everything derives from
# (seed, discovered, home_center, home_station).
#
# Placement note: the spec names this family WorldGen's,
# but the graph it reads is T1's derivation, which lives
# here — world_gen.gd cannot host it without a preload
# cycle (this file preloads world_gen) or a second
# derivation. The road idiom is kept exactly: [Vector2,
# Vector2] world-space endpoint pairs, per-chunk questions.
# ------------------------------------------------------------------

## Chunk-inclusion margin for segment queries: a segment
## counts for a chunk when it comes within this distance of
## the chunk's rect — TRACK_HALF_WIDTH (4) plus two lots
## (16), so lot-candidacy distances (generate_chunk) and
## span claims reaching one lot past the border stay exact.
## Phase T3: TRAIN_SPEED (spec §4.2, fork F7 — 28 m/s
## placeholder). Ride duration is path length / TRAIN_SPEED.
const TRAIN_SPEED := 28.0

const SEGMENT_CHUNK_MARGIN := 20.0

## Grade (spec §3.3): terrain sampled every GRADE_SAMPLE_M
## along a segment, box-smoothed over +-GRADE_SMOOTH_RADIUS
## samples. One function, two consumers (bed, motion).
const GRADE_SAMPLE_M := 16.0
const GRADE_SMOOTH_RADIUS := 2

## Track cross-section (shared by the renderer's ribbons
## and the consist's stance, so the wheels sit on the
## rails by construction).
const BED_WIDTH := 4.4
const BED_LIFT := 0.18 ## bed top above grade
const RAIL_GAUGE_HALF := 0.75
const RAIL_WIDTH := 0.09
const RAIL_TOP := 0.30 ## rail top above grade


## Every node's station point (spec §3.2): the home node's
## is the caller-supplied doorstep point; a city's is its
## center snapped by WorldGen's lot search.
static func station_points(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) -> Dictionary:
	# Issue #258: served from the derived bundle.
	return (_bundle(seed, discovered, home_center,
		home_station)["points"] as Dictionary).duplicate()


## Issue #259: the home station point, derived from
## the caller-supplied doorstep. Jesse: the first
## station starts further from the main (Act 1)
## building — the station used to BE the doorstep, on
## the footprint's wall line. The doorstep stands on
## the footprint edge; the station moves out along
## that edge's outward normal by HOME_STATION_OFFSET.
## The anchor rect is square and centered on
## home_center, so the normal is the dominant axis of
## (doorstep - home_center) — exact for any wall, and
## for a corner either adjacent axis gives the same
## point-to-rect distance. A formula change, not a
## save change: every consumer keeps passing the
## doorstep and derives this point, so existing saves
## pick the move up automatically and nothing forks.
static func home_station_point(home_center: Vector2,
		doorstep: Vector2) -> Vector2:
	var rel := doorstep - home_center
	var n := Vector2(1, 0)
	if absf(rel.y) > absf(rel.x):
		n = Vector2(0, signf(rel.y) if rel.y != 0.0
			else 1.0)
	elif rel.x != 0.0:
		n = Vector2(signf(rel.x), 0)
	return doorstep + n * HOME_STATION_OFFSET


static func _points_for_graph(graph: Dictionary, seed: int,
		home_center: Vector2, home_station: Vector2) -> Dictionary:
	var nodes: Dictionary = graph["nodes"]
	var out := {}
	for key in graph["order"]:
		if key == HOME_KEY:
			out[key] = home_station_point(home_center,
				home_station)
		else:
			out[key] = WorldGen.station_point_for(
				seed, nodes[key])
	return out


## The graph's edges as physical segments: station point to
## station point (spec §2.4), in graph edge order.
static func edge_segments(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) -> Array:
	# Issue #258: served from the derived bundle.
	return (_bundle(seed, discovered, home_center,
		home_station)["straight"] as Array).duplicate()


## --- Issue #246: building-avoiding routing. Jesse's
## ruling (2026-11-02): the track BENDS around buildings
## — the graph, its edges, and the stations are
## unchanged; each edge's GEOMETRY becomes a polyline
## that keeps the consist's bed clear of every derived
## building footprint. Nothing is cleared or moved.
## The router is a pure function of (seed, discovered
## set, endpoints): the obstacle field is the SHIPPED
## derivation itself — building_at fed exactly the
## per-chunk straight-segment cache generate_chunk
## receives, plus the streamer's home-plot suppression
## (the anchor rect, 96 x 96 at the home center) — so
## the router avoids precisely the buildings the world
## builds, and every peer derives the identical bend.

## Footprints are inflated by this much for the search
## simplifications. Issue #259: the pull's visibility
## model now carries the track clearance itself, so a
## pulled path keeps the adopted clearance at corners,
## not just along straights.
const ROUTE_INFLATE := 6.0
## The verification floor: no final segment may come
## closer than this to a raw footprint. Issue #259
## (Jesse: the train runs too close to buildings):
## raised from the bed's half width (2.2) to the
## adopted track clearance — every routed segment
## keeps TRACK_CLEAR from every generated footprint,
## by bending where bending can, else by the deletion
## derivation below.
const ROUTE_BED_CLEAR := 6.0
## Issue #259: the adopted clearances (Jesse's
## feel-test values, proposed by the Co-founder).
## TRACK_CLEAR: routed centerline to footprint edge.
## STATION_CLEAR: platform slab edge to footprint
## edge. HOME_STATION_OFFSET: the home station
## center's distance out from the Act 1 building's
## footprint edge (the station used to sit ON the
## doorstep, at distance 0.0 from the wall line).
const TRACK_CLEAR := 6.0
const STATION_CLEAR := 5.0
const HOME_STATION_OFFSET := 40.0
## The search corridor's half width (perpendicular to
## the straight edge); failures widen it x2, twice.
const ROUTE_BAND := 64.0
## The obstacle field reaches this far past the corridor
## so verification sees every footprint a bent segment
## could approach.
const ROUTE_FIELD_PAD := 24.0

static var _route_memo := {}
## Edges that exhausted every band and fell back to the
## straight segment (with a push_error at compute time).
## The suite pins this empty over the real networks.
static var route_failures: Array = []


## --- Issue #258: the derived-network bundle. Jesse's
## ruling: the network is persistent and chunk-driven,
## so its derivation is computed ONCE per discovered-set
## version and then served as a record — in memory, and
## persisted alongside the WorldCache in its OWN payload
## (never inside the seed-pure chunk payloads). Before
## this, every consumer re-derived from seed + set on
## every use: the consist's per-frame position paid two
## graph derivations plus two station-point searches per
## node, the chart re-derived per redraw, and each
## discovery re-derived the whole network — a cost that
## grows with the discovered set, which is exactly the
## reported travel-linked lag.
##
## The bundle for a set: {graph, points, straight,
## routed (pair key -> polyline), segments, deleted}.
## Issue #261: the bundle ASSEMBLES from the record —
## the graph derives as set algebra, and every
## edge's polyline and every station's platform
## comes from the per-entry record, deriving only
## what the set is missing. The set's deletion list
## is the union over every present edge's entry and
## every station's tier-B record — monotone in the
## set by construction.
const DERIVATION_VERSION := 3
const BUNDLE_FILE := "user://world_cache/train_network.bin"
## Signatures kept, in memory and on disk. The values
## are pure, so eviction is invisible: a dropped entry
## simply derives (or loads) again.
const BUNDLE_KEEP := 4
## Observable derivation counters (the suite pins the
## consist path performs zero derivations at a fixed
## set version): derive_count increments on every
## derive_graph run, bundle_builds on every full
## bundle build. Loading a persisted bundle is
## neither — it is a record read.
static var derive_count := 0
static var bundle_builds := 0
static var _graph_cache := {}
static var _bundle_cache := {}
static var _persist_loaded := false
static var _persist: Dictionary = {}

## --- Issue #261: additive track generation. Jesse's
## ruling: placed tracks never move, discoveries only
## add — so the network is MONOTONIC in the discovered
## set, and every piece of geometry is a pure function
## of the smallest context that determines it:
##   * the GRAPH is built from pair-local rules over
##     the seed-fixed lattice (descent-parent chains +
##     3-nearest lattice links), never from rankings
##     inside the discovered set — a set ranking is
##     exactly what used to delete edges on growth
##     (the pre-#261 derivation lost 0,-2|0,2 and
##     0,2|6,1 when the scout cities arrived);
##   * an edge's routed polyline and its building
##     deletions derive from (seed, its two endpoints)
##     against the BASE world (the set-free field
##     generation itself builds), so they are computed
##     once, when the edge is created, and never move;
##   * a station's platform derives from (seed, the
##     station) the same way.
## The persisted file is now a RECORD of these
## per-edge / per-station entries (keyed canonically),
## accumulated monotonically across sets and sessions;
## a set's bundle ASSEMBLES from the record, deriving
## only the entries it is missing — a discovery's
## derivation cost is bounded by its additions.
## geometry_derivations counts entry derivations (the
## expensive, field-scanning kind); derive_graph
## remains set algebra over the lattice.
static var geometry_derivations := 0
static var _entries: Dictionary = {}
static var _platforms_rec: Dictionary = {}
static var _parent_cache: Dictionary = {}
static var _link_cache: Dictionary = {}
static var _record_dirty := false


## Issue #264: the derivation's working state, passed
## explicitly through the internal helpers. A state is
## {entries, platforms, parents, links, failures} —
## the record dictionaries and memo caches the pure
## derivation reads and extends. The synchronous path
## works on the LIVE state (the statics above, by
## reference); a WorkerThreadPool derivation works on
## a detached snapshot and publishes by merging its
## state back on the main thread. The math never
## branches on which state it holds, so the threaded
## record is the synchronous record, byte for byte.
static func _live_state() -> Dictionary:
	return {"entries": _entries,
		"platforms": _platforms_rec,
		"parents": _parent_cache,
		"links": _link_cache,
		"failures": route_failures}


## Every state-threaded helper takes `st` with a live
## default (an empty dictionary resolves to _live_state
## above): internal callers pass their state explicitly
## — the worker passes its detached snapshot — while
## outside callers (the suite's pins among them) keep
## the pre-#264 call shape and read the live record.


static func _sorted_keys(discovered: Array) -> Array:
	var out: Array = []
	for k in discovered:
		out.append(str(k))
	out.sort()
	return out


static func _graph_sig(seed: int, discovered: Array,
		home_center: Vector2) -> String:
	return "%d|%s|%f,%f" % [seed,
		",".join(_sorted_keys(discovered)),
		home_center.x, home_center.y]


static func _bundle_sig(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) \
		-> String:
	return "%s|%f,%f" % [_graph_sig(seed, discovered,
		home_center), home_station.x, home_station.y]


## The canonical endpoint-pair key of an edge's routed
## polyline: the lexicographically smaller endpoint
## first (routed_points' direction rule).
static func _pair_key(a: Vector2, b: Vector2) -> String:
	if b.x < a.x or (b.x == a.x and b.y < a.y):
		var tmp := a
		a = b
		b = tmp
	return "%f,%f|%f,%f" % [a.x, a.y, b.x, b.y]


## The derived graph for a set, from the cache when the
## signature is known. The one counted derivation.
static func _graph(seed: int, discovered: Array,
		home_center: Vector2) -> Dictionary:
	var sig := _graph_sig(seed, discovered, home_center)
	if _graph_cache.has(sig):
		return _graph_cache[sig]
	var g := derive_graph(seed, discovered, home_center)
	if _graph_cache.size() >= BUNDLE_KEEP:
		_graph_cache.clear()
	_graph_cache[sig] = g
	return g


## An edge list's straight segments over a point set.
static func _straight_segments(graph: Dictionary,
		pts: Dictionary) -> Array:
	var out: Array = []
	for e in graph["edges"]:
		out.append([pts[e[0]], pts[e[1]]])
	return out


## Routed sub-segments assembled from a bundle's
## per-edge polylines, in graph edge order (segment
## direction is irrelevant to the dressing).
static func _routed_segments(graph: Dictionary,
		pts: Dictionary, routed: Dictionary) -> Array:
	var out: Array = []
	# Issue #261: a home skip's polyline runs its
	# chain's hops, which other edges also serve —
	# the dressing list carries each distinct
	# sub-segment once, so no bed is ever built
	# twice in the same place.
	var seen := {}
	for e in graph["edges"]:
		var poly: Array = routed.get(
			_pair_key(pts[e[0]], pts[e[1]]), [])
		for i in poly.size() - 1:
			var p: Vector2 = poly[i]
			var q: Vector2 = poly[i + 1]
			var k := _pair_key(p, q)
			if seen.has(k):
				continue
			seen[k] = true
			out.append([p, q])
	return out


## The persisted record, loaded once (issue #261:
## per-entry, replacing #258's whole-set bundles).
## Validation is the WorldCache discipline: the file
## must parse and its derivation version must match;
## entries are keyed canonically and each is a pure
## function of its key, so an adopted entry needs no
## further validation — a stale or corrupt record is
## a miss (re-derive), never an error.
static func _persist_ensure() -> void:
	if _persist_loaded:
		return
	_persist_loaded = true
	if not FileAccess.file_exists(BUNDLE_FILE):
		return
	var f := FileAccess.open(BUNDLE_FILE, FileAccess.READ)
	if f == null:
		return
	var raw = bytes_to_var(f.get_buffer(f.get_length()))
	if not (raw is Dictionary):
		return
	if int((raw as Dictionary).get("v", -1)) \
			!= DERIVATION_VERSION:
		return
	var e = (raw as Dictionary).get("entries", {})
	if e is Dictionary:
		_entries = e
	var p = (raw as Dictionary).get("platforms", {})
	if p is Dictionary:
		_platforms_rec = p


## Persist the record after new derivations. The
## record only ever grows (monotonic accumulation);
## a rule change bumps DERIVATION_VERSION and the
## old file is rejected whole, rebuilding once.
static func _persist_save() -> void:
	if not _record_dirty:
		return
	_record_dirty = false
	_persist_write(_entries, _platforms_rec)


## The record file's write, over explicit dictionaries
## (issue #264: a threaded derivation writes the file
## from its own snapshot-merged record, on the worker;
## the synchronous path writes the live record). Every
## write carries a monotone superset of the record as
## its writer knew it, and publication merges before
## any later write, so last-writer-wins loses nothing.
static func _persist_write(entries: Dictionary,
		platforms: Dictionary) -> void:
	var d := DirAccess.open("user://")
	if d != null and not d.dir_exists("world_cache"):
		d.make_dir("world_cache")
	var f := FileAccess.open(BUNDLE_FILE, FileAccess.WRITE)
	if f == null:
		return
	f.store_buffer(var_to_bytes(
		{"v": DERIVATION_VERSION, "entries": entries,
		"platforms": platforms}))


## One edge geometry entry (issue #261, decision
## points 4-5): the routed polyline between two
## station points and the building deletions the
## edge's creation forces. Derived ONCE from (seed,
## endpoints) against the BASE world — the set-free
## field generate_chunk itself builds (empty
## track-segment context), home plot suppressed as
## always. The probe routes at TRACK_CLEAR; only
## when no compliant route exists does the edge
## delete (the footprints within TRACK_CLEAR of its
## straight segment), and the final route runs
## against the field minus exactly those. In the
## generated world a SUPERSET of buildings is
## deleted (every entry's deletions apply), so the
## served clearance can only be better than the
## derived one — the invariant holds in the world
## as generated, and the entry never moves.
static func _entry(seed: int, pa: Vector2, pb: Vector2,
		home_center: Vector2, st: Dictionary = {}) -> Dictionary:
	if st.is_empty():
		st = _live_state()
	var key := _pair_key(pa, pb)
	if (st["entries"] as Dictionary).has(key):
		return (st["entries"] as Dictionary)[key]
	var ca := pa
	var cb := pb
	if pb.x < pa.x or (pb.x == pa.x and pb.y < pa.y):
		ca = pb
		cb = pa
	if OS.get_thread_caller_id() \
			== OS.get_main_thread_id():
		geometry_derivations += 1
	var probe := _route_compute(seed, [], home_center,
		ca, cb, {}, true, st)
	var deleted: Array = []
	var pts: Array
	if bool(probe["ok"]):
		pts = probe["pts"]
	else:
		var rects := _route_field(seed, [], home_center,
			ca, cb, 88.0)
		var del_map := {}
		for r in rects:
			if _seg_rect_dist(ca, cb, [r]) < TRACK_CLEAR:
				del_map[_rect_anchor(r)] = true
		deleted = del_map.keys()
		deleted.sort_custom(func(x: Vector2i, y: Vector2i) -> bool:
			if x.x != y.x:
				return x.x < y.x
			return x.y < y.y)
		pts = (_route_compute(seed, [], home_center,
			ca, cb, del_map, false, st) as Dictionary)["pts"]
	var entry := {"pts": pts, "deleted": deleted}
	(st["entries"] as Dictionary)[key] = entry
	_record_dirty = true
	return entry


## A graph edge's served polyline (issue #261):
## a parent hop or a link serves its OWN geometry
## entry, derived once from (seed, its endpoints)
## and never re-derived. A home skip serves the
## concatenation of its chain's hop entries — the
## train physically runs the chain home, so the
## skip clears no corridor of its own (a direct
## 6-10 km line would flatten a boulevard of
## buildings through every city in between; the
## chain's hops are local and mostly bend). The
## skip exists as a graph edge so routes read as
## one leg; its geometry is the hops'.
static func _edge_polyline(seed: int, graph: Dictionary,
		pts: Dictionary, a: String, b: String,
		home_center: Vector2, st: Dictionary = {}) -> Array:
	if st.is_empty():
		st = _live_state()
	var deep := ""
	if b == HOME_KEY and a != HOME_KEY \
			and _parent_of(seed, a, home_center, st) != HOME_KEY:
		deep = a
	elif a == HOME_KEY and b != HOME_KEY \
			and _parent_of(seed, b, home_center, st) != HOME_KEY:
		deep = b
	if deep == "":
		return (_entry(seed, pts[a], pts[b],
			home_center, st)["pts"] as Array).duplicate()
	var chain_pts: Array = [pts[deep]]
	var cur := deep
	while cur != HOME_KEY:
		cur = _parent_of(seed, cur, home_center, st)
		if cur == HOME_KEY:
			chain_pts.append(pts[HOME_KEY])
		else:
			chain_pts.append(WorldGen.station_point_for(
				seed, _universe_center(seed, cur,
					home_center)))
	var out: Array = []
	for i in chain_pts.size() - 1:
		var hop: Array = (_entry(seed, chain_pts[i],
			chain_pts[i + 1],
			home_center, st)["pts"] as Array).duplicate()
		if chain_pts[i + 1].x < chain_pts[i].x \
				or (chain_pts[i + 1].x == chain_pts[i].x \
				and chain_pts[i + 1].y < chain_pts[i].y):
			hop.reverse()
		if out.is_empty():
			out = hop
		else:
			hop.remove_at(0)
			out.append_array(hop)
	return out


## A station's platform record (issue #261, decision
## point 6): {center, deleted} as a pure function of
## (seed, the station). The frame's direction is the
## descent direction — toward the parent's station
## point (home: toward its first link's station
## point) — so the frame no longer depends on the
## discovered set's graph. The search runs against
## the base world; only when no candidate validates
## does the station delete (tier B: the footprints
## within STATION_CLEAR of its plain slab) and
## search again against the field minus exactly
## those.
static func _frame_pure(seed: int, key: String,
		home_center: Vector2, home_station: Vector2,
		st: Dictionary = {}) -> Dictionary:
	if st.is_empty():
		st = _live_state()
	var pt := _universe_point(seed, key, home_center,
		home_station)
	var toward: Vector2
	if key == HOME_KEY:
		var links := _links_of(seed, key, home_center, st)
		toward = _universe_point(seed, str(links[0]),
			home_center, home_station) if not links.is_empty() else pt + Vector2(0, 1)
	else:
		toward = _universe_point(seed,
			_parent_of(seed, key, home_center, st),
			home_center, home_station)
	var dir := Vector2(0, 1)
	if toward != pt:
		dir = (toward - pt).normalized()
	var perp := Vector2(-dir.y, dir.x)
	var center2 := _universe_center(seed, key,
		home_center)
	var side := 1.0
	if (center2 - pt).dot(perp) < 0.0:
		side = -1.0
	return {"pt": pt, "dir": dir, "perp": perp,
		"side": side}


static func _station_platform(seed: int, key: String,
		home_center: Vector2, home_station: Vector2,
		st: Dictionary = {}) -> Dictionary:
	if st.is_empty():
		st = _live_state()
	var hpt := home_station_point(home_center, home_station)
	var ck := "%d|%s|%f,%f" % [seed, key, hpt.x, hpt.y]
	if (st["platforms"] as Dictionary).has(ck):
		return (st["platforms"] as Dictionary)[ck]
	if OS.get_thread_caller_id() \
			== OS.get_main_thread_id():
		geometry_derivations += 1
	var f := _frame_pure(seed, key, home_center,
		home_station, st)
	var res := _platform_search(seed, [], home_center,
		f, {})
	var deleted: Array = []
	if not bool(res["found"]):
		var pt: Vector2 = f["pt"]
		var dir: Vector2 = f["dir"]
		var perp: Vector2 = f["perp"]
		var plain: Vector2 = res["center"]
		var rects := _route_field(seed, [], home_center,
			pt - dir * 72.0, pt + dir * 72.0, 40.0)
		var del_map := {}
		for r in rects:
			if _obb_aabb_dist(plain, dir, perp, 8.0,
					1.8, r) < STATION_CLEAR:
				del_map[_rect_anchor(r)] = true
		deleted = del_map.keys()
		deleted.sort_custom(func(x: Vector2i, y: Vector2i) -> bool:
			if x.x != y.x:
				return x.x < y.x
			return x.y < y.y)
		res = _platform_search(seed, [], home_center,
			f, del_map)
	var rec := {"center": res["center"],
		"deleted": deleted}
	(st["platforms"] as Dictionary)[ck] = rec
	_record_dirty = true
	return rec


static func _bundle(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) \
		-> Dictionary:
	var sig := _bundle_sig(seed, discovered, home_center,
		home_station)
	if _bundle_cache.has(sig):
		return _bundle_cache[sig]
	_persist_ensure()
	var g := _graph(seed, discovered, home_center)
	var built := _bundle_compute(seed, discovered,
		home_center, home_station, _live_state(),
		[0, 0], g)
	if _bundle_cache.size() >= BUNDLE_KEEP:
		_bundle_cache.clear()
	_bundle_cache[sig] = built
	_persist_save()
	return built


## Issue #264: the bundle computation itself, over an
## explicit derivation state (see _live_state). The
## synchronous path above calls it with the live state
## and its memoized graph; a WorkerThreadPool
## derivation calls it with a detached snapshot state
## and derives its own graph. Same inputs, same state
## contents, same record — the threading changes WHEN
## it computes, never WHAT. `progress` is a [done,
## total] box the loops advance (edges + stations);
## the live path passes a throwaway.
static func _bundle_compute(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		st: Dictionary, progress: Array,
		graph: Dictionary = {}) -> Dictionary:
	var g := graph
	if g.is_empty():
		g = _derive_graph_st(seed, discovered,
			home_center, st)
	progress[1] = (g["edges"] as Array).size() \
		+ (g["order"] as Array).size()
	var pts := _points_for_graph(g, seed, home_center,
		home_station)
	var straight := _straight_segments(g, pts)
	var deleted := {}
	var routed := {}
	for e2 in g["edges"]:
		var a := str(e2[0])
		var b := str(e2[1])
		var poly := _edge_polyline(seed, g, pts, a, b,
			home_center, st)
		progress[0] += 1
		# Stored in the canonical direction the pair
		# key names (routed_points' rule), so lookups
		# reverse exactly when the caller asks the
		# other way.
		if pts[b].x < pts[a].x or (pts[b].x == pts[a].x
				and pts[b].y < pts[a].y):
			poly.reverse()
		routed[_pair_key(pts[a], pts[b])] = poly
	# Deletion union, part 1: every hop entry on
	# every discovered city's chain to home (the home
	# skips run those hops, so their corridors clear
	# whether or not the hop's far city is itself
	# discovered), plus every link edge's own entry.
	# Parent hops are chain hops and are counted by
	# the walk. Monotone in the set because chains
	# and links are.
	for key in g["order"]:
		if key == HOME_KEY:
			continue
		var cur := str(key)
		var guard := 0
		while cur != HOME_KEY and guard < 256:
			guard += 1
			var par := _parent_of(seed, cur, home_center, st)
			var pe := _entry(seed,
				_universe_point(seed, cur, home_center,
					home_station),
				_universe_point(seed, par, home_center,
					home_station), home_center, st)
			for v in pe["deleted"]:
				deleted[v] = true
			cur = par
	for e2 in g["edges"]:
		var a2 := str(e2[0])
		var b2 := str(e2[1])
		if a2 == HOME_KEY or b2 == HOME_KEY:
			continue  # Skips: their hops are part 1.
		if a2 != HOME_KEY and _parent_of(seed, a2,
				home_center, st) == b2:
			continue  # A chain hop: part 1.
		if b2 != HOME_KEY and _parent_of(seed, b2,
				home_center, st) == a2:
			continue
		var le := _entry(seed, pts[a2], pts[b2],
			home_center, st)
		for v in le["deleted"]:
			deleted[v] = true
	# Part 2: every station's tier-B record.
	for key in g["order"]:
		var pr := _station_platform(seed, str(key),
			home_center, home_station, st)
		progress[0] += 1
		for v in pr["deleted"]:
			deleted[v] = true
	var del_list: Array = deleted.keys()
	del_list.sort_custom(func(x: Vector2i, y: Vector2i) -> bool:
		if x.x != y.x:
			return x.x < y.x
		return x.y < y.y)
	if OS.get_thread_caller_id() \
			== OS.get_main_thread_id():
		bundle_builds += 1
	return {"graph": g, "points": pts,
		"straight": straight, "routed": routed,
		"segments": _routed_segments(g, pts, routed),
		"deleted": del_list}


## --- Issue #264: the threaded derivation layer.
## Jesse's ruling: the heavy operations (the train
## network derivation is his named example) run as
## threaded tasks behind a loading UI; terrain chunk
## streaming is explicitly out of scope. The layer is
## demand-driven: a consumer calls request_bundle for
## its set; the derivation runs on the WorkerThreadPool
## over a detached snapshot of the record state; a
## per-frame pump (WorldRoot / TrainChart /
## NetworkManager _process) reaps the finished task
## and PUBLISHES — merges the snapshot state into the
## live record and caches the bundle — on the main
## thread. No demand path ever waits for the task or
## derives inline: while a signature is unpublished,
## bundle_ready is false and each consumer follows its
## documented pending behavior (see the build report's
## per-consumer table). One derivation in flight at a
## time; a newer demand is remembered and kicked when
## the current one publishes (derivations are monotone
## in the set, so an older in-flight result is never
## wasted — its entries serve the newer set too).
const Deriver := preload(
	"res://scripts/world/train_deriver.gd")
## The loading UI's stall discipline (the #256 boot
## screen's pattern): past this, consumers proceed
## without the record rather than trapping the player;
## publication still lands whenever the task finishes.
const ASYNC_STALL_MSEC := 30000

static var _async_task := -1
static var _async_sig := ""
static var _async_args: Dictionary = {}
static var _async_deriver: RefCounted = null
static var _async_started_msec := 0
static var _async_wanted: Dictionary = {}


static func bundle_ready(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) -> bool:
	return _bundle_cache.has(_bundle_sig(seed,
		discovered, home_center, home_station))


static func bundle_pending() -> bool:
	return _async_task != -1


static func bundle_stalled() -> bool:
	return _async_task != -1 \
		and Time.get_ticks_msec() - _async_started_msec \
			> ASYNC_STALL_MSEC


## [done, total] of the in-flight derivation, or
## [0, 0] when none runs.
static func bundle_progress() -> Array:
	if _async_deriver == null:
		return [0, 0]
	return (_async_deriver.get("progress") as Array) \
		.duplicate()


static func request_bundle(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) -> void:
	if bundle_ready(seed, discovered, home_center,
			home_station):
		return
	_async_wanted = {"seed": seed,
		"discovered": discovered.duplicate(),
		"hc": home_center, "hs": home_station}
	if _async_task != -1:
		return
	_persist_ensure()
	var st := {"entries": _entries.duplicate(),
		"platforms": _platforms_rec.duplicate(),
		"parents": _parent_cache.duplicate(),
		"links": _link_cache.duplicate(),
		"failures": []}
	var d: RefCounted = Deriver.new()
	d.set("seed", seed)
	d.set("discovered", discovered.duplicate())
	d.set("home_center", home_center)
	d.set("home_station", home_station)
	d.set("st", st)
	_async_deriver = d
	_async_sig = _bundle_sig(seed, discovered,
		home_center, home_station)
	_async_args = {"seed": seed,
		"discovered": discovered.duplicate(),
		"hc": home_center, "hs": home_station}
	_async_started_msec = Time.get_ticks_msec()
	_async_task = WorkerThreadPool.add_task(
		Callable(d, "work"), false,
		"train network derivation")
	# Issue #274: name the heavy derivation phase in the
	# breadcrumb log (a crash mid-derivation leaves this
	# as its last line).
	CrashLog.breadcrumb("bundle derivation kicked",
		"sig=%s" % _async_sig.substr(0, 8))


## Reap and publish a finished derivation (main thread
## only). The reap follows the #253 discipline: query
## is_task_completed FIRST and wait in the same breath;
## the task ID is never touched again afterwards.
static func pump_bundle() -> void:
	if _async_task == -1:
		_kick_wanted()
		return
	if not WorkerThreadPool.is_task_completed(_async_task):
		return
	WorkerThreadPool.wait_for_task_completion(_async_task)
	_async_task = -1
	var res: Dictionary = _async_deriver.get("result")
	_async_deriver = null
	if not res.is_empty():
		var st: Dictionary = res["st"]
		for k in (st["entries"] as Dictionary).keys():
			_entries[k] = (st["entries"] as Dictionary)[k]
		for k in (st["platforms"] as Dictionary).keys():
			_platforms_rec[k] = \
				(st["platforms"] as Dictionary)[k]
		for k in (st["parents"] as Dictionary).keys():
			_parent_cache[k] = \
				(st["parents"] as Dictionary)[k]
		for k in (st["links"] as Dictionary).keys():
			_link_cache[k] = (st["links"] as Dictionary)[k]
		for f in (st["failures"] as Array):
			route_failures.append(f)
		var bundle: Dictionary = res["bundle"]
		if _bundle_cache.size() >= BUNDLE_KEEP:
			_bundle_cache.clear()
		_bundle_cache[_async_sig] = bundle
		CrashLog.breadcrumb("bundle published",
			"sig=%s" % _async_sig.substr(0, 8))
		# Seed the graph memo for the published set.
		if _graph_cache.size() >= BUNDLE_KEEP:
			_graph_cache.clear()
		_graph_cache[_graph_sig(int(_async_args["seed"]),
			_async_args["discovered"],
			_async_args["hc"])] = bundle["graph"]
		_async_sig = ""
		_async_args = {}
		# A synchronous derivation may have dirtied the
		# live record while the task ran; its corrective
		# save carries the merged record.
		_persist_save()
	_kick_wanted()


## Issue #282: release every in-memory derived structure —
## the bundle/graph/route caches and the frozen-geometry
## record — so train data does not linger while the player
## is inside a building. The on-disk record
## (train_network.bin) is the persistence layer and is NOT
## touched: a dirty record is flushed first, and the next
## use reloads it via _persist_ensure (measured ~0.6 s for
## a warm re-derive in the VM; the cold path is unchanged).
## An in-flight derivation is left running — its publish
## merges into the cleared caches (at most one bundle),
## which is the correct state for the next world entry.
static func release_in_memory() -> void:
	_persist_save()
	_bundle_cache.clear()
	_graph_cache.clear()
	_route_memo.clear()
	_entries.clear()
	_platforms_rec.clear()
	_parent_cache.clear()
	_link_cache.clear()
	_persist.clear()
	route_failures.clear()
	_persist_loaded = false
	_async_wanted = {}
	CrashLog.breadcrumb("train bundle released (world exit)")


static func _kick_wanted() -> void:
	if _async_wanted.is_empty() or _async_task != -1:
		return
	if bundle_ready(int(_async_wanted["seed"]),
			_async_wanted["discovered"],
			_async_wanted["hc"],
			_async_wanted["hs"]):
		_async_wanted = {}
		return
	var w := _async_wanted
	_async_wanted = {}
	request_bundle(int(w["seed"]), w["discovered"],
		w["hc"], w["hs"])


## Issue #259: the set's deleted buildings, as the
## sorted anchor-lot list (Vector2i world lots). Part
## of the bundle: generation applies exactly this
## list (WorldGen.building_at reads it from the
## caller's stash), so the derived world and the
## generated world are the same world.
static func deleted_buildings(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) -> Array:
	return (_bundle(seed, discovered, home_center,
		home_station)["deleted"] as Array).duplicate()


static func _deleted_map(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) -> Dictionary:
	var out := {}
	for v in _bundle(seed, discovered, home_center,
			home_station)["deleted"]:
		out[v] = true
	return out


## A footprint rect's anchor lot (rects in the field
## are lot-aligned by construction).
static func _rect_anchor(r: Rect2) -> Vector2i:
	return Vector2i(int(floor(r.position.x
		/ WorldGen.LOT_SIZE)), int(floor(r.position.y
		/ WorldGen.LOT_SIZE)))


## The routed polyline for one graph edge, station
## point to station point (both included). Memoized;
## the value is pure in (seed, discovered, a, b).
static func routed_points(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		a: Vector2, b: Vector2) -> Array:
	# Issue #258: a graph edge's polyline is served
	# from the derived bundle; anything else (a pair
	# that is not a graph edge) falls through to the
	# canonical computation below.
	var bundle := _bundle(seed, discovered, home_center,
		home_station)
	var routed: Dictionary = bundle["routed"]
	var key := _pair_key(a, b)
	if routed.has(key):
		var poly: Array = (routed[key] as Array).duplicate()
		if b.x < a.x or (b.x == a.x and b.y < a.y):
			poly.reverse()
		return poly
	# Direction-canonical (issue #246, caught by the
	# T2(E) pin): the search is not symmetric, so every
	# edge is routed in ONE canonical direction —
	# lexicographically smaller endpoint first — and
	# reversed for the caller when asked the other way.
	# Dressing (graph direction), motion (course
	# direction), and the chart therefore share the
	# identical bend on every peer.
	var flipped := false
	if b.x < a.x or (b.x == a.x and b.y < a.y):
		var tmp := a
		a = b
		b = tmp
		flipped = true
	var out := _routed_points_canonical(seed, discovered,
		home_center, home_station, a, b)
	if flipped:
		out.reverse()
	return out


static func _routed_points_canonical(seed: int,
		discovered: Array, home_center: Vector2,
		home_station: Vector2, a: Vector2,
		b: Vector2) -> Array:
	# Issue #261: a non-edge pair's route IS its
	# geometry entry — a pure function of (seed, the
	# pair) against the base world, identical in
	# every set and session. (a, b) arrive in
	# canonical direction from routed_points; the
	# entry stores exactly that direction.
	return (_entry(seed, a, b,
		home_center, _live_state())["pts"]
		as Array).duplicate()


## Every graph edge as routed sub-segments — the track
## dressing's form of routed_points (the derivation
## keeps using the straight edge_segments: the field is
## defined against them, never against routed output).
static func routed_edge_segments(seed: int,
		discovered: Array, home_center: Vector2,
		home_station: Vector2) -> Array:
	# Issue #258: served from the derived bundle.
	return (_bundle(seed, discovered, home_center,
		home_station)["segments"] as Array).duplicate()


## One edge's routing, as {pts, ok}: ok is false when
## no candidate kept ROUTE_BED_CLEAR from the field —
## the caller (the deletion derivation) treats that as
## "no compliant route exists". `deleted` is the
## active deletion set ({Vector2i anchor lot: true});
## the field is built under it, so a deleted building
## neither blocks nor is measured. `quiet` probes (the
## derivation's routing-first pass) do not record
## failures; the final routing does.
static func _route_compute(seed: int, straight: Array,
		home_center: Vector2, a: Vector2, b: Vector2,
		deleted: Dictionary = {},
		quiet: bool = false,
		st: Dictionary = {}) -> Dictionary:
	if a.distance_to(b) < 1.0:
		return {"pts": [a, b], "ok": true}
	var band := ROUTE_BAND
	for attempt in 3:
		var rects := _route_field(seed, straight,
			home_center, a, b, band + ROUTE_FIELD_PAD,
			deleted)
		if _seg_rect_dist(a, b, rects) >= ROUTE_BED_CLEAR:
			return {"pts": [a, b], "ok": true}
		var raw := _route_astar(a, b, band,
			_route_blocked(rects))
		if raw.is_empty():
			band *= 2.0
			continue
		var inflated: Array = []
		for r in rects:
			inflated.append((r as Rect2).grow(ROUTE_INFLATE))
		var pulled := _route_pull(raw, inflated)
		var smoothed := _route_smooth(pulled, rects)
		var decimated := _route_decimate(smoothed, rects)
		if _route_verify(decimated, rects):
			return {"pts": decimated, "ok": true}
		if _route_verify(smoothed, rects):
			return {"pts": smoothed, "ok": true}
		if _route_verify(pulled, rects):
			return {"pts": pulled, "ok": true}
		band *= 2.0
	if not quiet:
		# Issue #264: failures land in the computing
		# state's list — the live list on the synchronous
		# path (st IS _live_state() there), the worker's
		# own list on the threaded path, merged back at
		# publication.
		var fl: Array = st.get("failures",
			route_failures)
		fl.append([a, b])
		push_error("[TrainNetwork] no routed path for edge ",
			a, " -> ", b, "; straight segment kept")
	return {"pts": [a, b], "ok": false}


## The obstacle field near one edge: derived building
## footprints (anchor rects) whose lots' centers lie
## within pad of the straight segment, minus the
## home-plot suppression. Mirrors generate_chunk's own
## inputs per chunk (its seg cache + stash), so the
## field IS the built world.
static func _route_field(seed: int, straight: Array,
		home_center: Vector2, a: Vector2, b: Vector2,
		pad: float, deleted: Dictionary = {}) -> Array:
	var suppress := Rect2(home_center - Vector2(48, 48),
		Vector2(96, 96))
	var out: Array = []
	var caches := {}
	var mn := a.min(b) - Vector2(pad + 16.0, pad + 16.0)
	var mx := a.max(b) + Vector2(pad + 16.0, pad + 16.0)
	for lz in range(int(floor(mn.y / WorldGen.LOT_SIZE)),
			int(floor(mx.y / WorldGen.LOT_SIZE)) + 1):
		for lx in range(int(floor(mn.x / WorldGen.LOT_SIZE)),
				int(floor(mx.x / WorldGen.LOT_SIZE)) + 1):
			var ctr := Vector2((float(lx) + 0.5)
				* WorldGen.LOT_SIZE, (float(lz) + 0.5)
				* WorldGen.LOT_SIZE)
			if WorldGen._dist_to_segment(ctr, a, b) > pad + 12.0:
				continue
			var ccx := lx >> 4
			var ccz := lz >> 4
			var ckey := "%d,%d" % [ccx, ccz]
			if not caches.has(ckey):
				var cache := {"__track_segs":
					filter_segments_for_chunk(straight,
						ccx, ccz)}
				if not deleted.is_empty():
					# Issue #259: the field IS the
					# generated world, deletions
					# included — generation reads
					# the same stash.
					cache["__deleted"] = deleted
				caches[ckey] = cache
			var bb: Dictionary = WorldGen.building_at(seed,
				lx, lz, {}, caches[ckey])
			if bb.is_empty():
				continue
			var r := Rect2(Vector2(lx, lz) * WorldGen.LOT_SIZE,
				Vector2(int(bb["span_x"]), int(bb["span_z"]))
					* WorldGen.LOT_SIZE)
			if suppress.intersects(r):
				continue
			out.append(r)
	return out


## Footprint lots, stamped blocked for the search.
static func _route_blocked(rects: Array) -> Dictionary:
	var blocked := {}
	for r in rects:
		var x0 := int(floor((r as Rect2).position.x
			/ WorldGen.LOT_SIZE))
		var y0 := int(floor((r as Rect2).position.y
			/ WorldGen.LOT_SIZE))
		var x1 := int(floor(((r as Rect2).end.x - 0.01)
			/ WorldGen.LOT_SIZE))
		var y1 := int(floor(((r as Rect2).end.y - 0.01)
			/ WorldGen.LOT_SIZE))
		for ly in range(y0, y1 + 1):
			for lx in range(x0, x1 + 1):
				blocked[Vector2i(lx, ly)] = true
	return blocked


## Lot-grid A* in the edge's corridor frame. Endpoints'
## lots are always enterable (the train ends there by
## definition); diagonal steps never cut a blocked
## orthogonal neighbor (no corner squeezing). The
## heuristic is weighted (x1.25) — determinism does not
## ride on optimality: the shipped path is defined by
## the verified geometry downstream.
static func _route_astar(a: Vector2, b: Vector2,
		band_v: float, blocked: Dictionary) -> Array:
	var start_lot := Vector2i(int(floor(a.x
		/ WorldGen.LOT_SIZE)), int(floor(a.y
		/ WorldGen.LOT_SIZE)))
	var goal_lot := Vector2i(int(floor(b.x
		/ WorldGen.LOT_SIZE)), int(floor(b.y
		/ WorldGen.LOT_SIZE)))
	if start_lot == goal_lot:
		return [a, b]
	var dir := (b - a).normalized()
	var perp := Vector2(-dir.y, dir.x)
	var length := a.distance_to(b)
	var gscore := {start_lot: 0.0}
	var came := {}
	var closed := {}
	var heap: Array = []  # [f, lot] with (f, x, y) order
	_route_heap_push(heap, 0.0, start_lot)
	var found := false
	var expansions := 0
	while not heap.is_empty() and expansions < 40000:
		expansions += 1
		var cur: Vector2i = _route_heap_pop(heap)
		if closed.has(cur):
			continue
		if cur == goal_lot:
			found = true
			break
		closed[cur] = true
		for d in [Vector2i(-1, -1), Vector2i(0, -1),
				Vector2i(1, -1), Vector2i(-1, 0),
				Vector2i(1, 0), Vector2i(-1, 1),
				Vector2i(0, 1), Vector2i(1, 1)]:
			var nl: Vector2i = cur + d
			if closed.has(nl):
				continue
			if blocked.has(nl) and nl != goal_lot \
					and nl != start_lot:
				continue
			if d.x != 0 and d.y != 0:
				var ox := Vector2i(cur.x + d.x, cur.y)
				var oy := Vector2i(cur.x, cur.y + d.y)
				if (blocked.has(ox) and ox != goal_lot
						and ox != start_lot) \
						or (blocked.has(oy)
						and oy != goal_lot
						and oy != start_lot):
					continue  # no corner squeezing
			var nc := Vector2((float(nl.x) + 0.5)
				* WorldGen.LOT_SIZE, (float(nl.y) + 0.5)
				* WorldGen.LOT_SIZE)
			var rel := nc - a
			if rel.dot(dir) < -24.0 \
					or rel.dot(dir) > length + 24.0 \
					or absf(rel.dot(perp)) > band_v:
				continue
			var step := 8.0 if (d.x == 0 or d.y == 0) \
				else 11.3137
			var ng := float(gscore[cur]) + step
			if ng < float(gscore.get(nl, INF)):
				gscore[nl] = ng
				came[nl] = cur
				_route_heap_push(heap,
					ng + nc.distance_to(b) * 1.25, nl)
	if not found:
		return []
	var centers: Array = [a]
	var chain: Array = []
	var cur2 := goal_lot
	while cur2 != start_lot:
		chain.push_front(cur2)
		cur2 = came[cur2]
	for l in chain:
		centers.append(Vector2((float(l.x) + 0.5)
			* WorldGen.LOT_SIZE, (float(l.y) + 0.5)
			* WorldGen.LOT_SIZE))
	centers.append(b)
	var out: Array = []
	for p in centers:
		if out.is_empty() or (out[out.size() - 1] as Vector2).distance_to(p) > 0.01:
			out.append(p)
	return out


## Binary heap over (f, lot.x, lot.y) — a total order,
## so extraction order is insertion-independent and the
## search is identical on every peer.
static func _route_heap_push(heap: Array, f: float,
		lot: Vector2i) -> void:
	heap.append([f, lot])
	var i := heap.size() - 1
	while i > 0:
		var parent := (i - 1) >> 1
		if not _route_heap_less(heap[i], heap[parent]):
			break
		var tmp = heap[i]
		heap[i] = heap[parent]
		heap[parent] = tmp
		i = parent


static func _route_heap_pop(heap: Array) -> Vector2i:
	var top: Vector2i = heap[0][1]
	var last = heap[heap.size() - 1]
	heap.resize(heap.size() - 1)
	if not heap.is_empty():
		heap[0] = last
		var i := 0
		while true:
			var l := i * 2 + 1
			var r := i * 2 + 2
			var smallest := i
			if l < heap.size() and _route_heap_less(
					heap[l], heap[smallest]):
				smallest = l
			if r < heap.size() and _route_heap_less(
					heap[r], heap[smallest]):
				smallest = r
			if smallest == i:
				break
			var tmp = heap[i]
			heap[i] = heap[smallest]
			heap[smallest] = tmp
			i = smallest
	return top


static func _route_heap_less(x: Array, y: Array) -> bool:
	if float(x[0]) != float(y[0]):
		return float(x[0]) < float(y[0])
	var xl: Vector2i = x[1]
	var yl: Vector2i = y[1]
	if xl.x != yl.x:
		return xl.x < yl.x
	return xl.y < yl.y


## Greedy farthest-visible simplification against the
## inflated field. Visibility is a preference, never a
## trap: when even the next raw point is not visible
## (an exempt endpoint lot's approach), the raw step is
## kept and the raw-rect verification decides.
static func _route_pull(pts: Array, inflated: Array) -> Array:
	var out: Array = [pts[0]]
	var i := 0
	while i < pts.size() - 1:
		var hi := mini(i + 64, pts.size() - 1)
		var j := hi
		while j > i + 1 and _seg_hits_any(pts[i], pts[j],
				inflated):
			j -= 1
		out.append(pts[j])
		i = j
	return out


## Corner rounding: each interior vertex is replaced by
## a quadratic Bezier arc (the vertex as control point,
## samples at .25/.5/.75) whose radius starts at
## min(14 m, 40% of the shorter leg) and halves while
## any arc segment would breach the bed clearance — a
## corner the geometry cannot round keeps its vertex.
## Two rounds compose arcs on shared legs. The
## candidate as a whole is still accepted only through
## _route_verify; Chaikin-style uniform cuts were tried
## first and measurably stalled at city corners (the
## 25% cut dips a hair past the floor and is rejected
## whole, leaving the grid's 90-degree turns standing).
static func _route_smooth(pts: Array, rects: Array) -> Array:
	var cur := pts.duplicate()
	for round_i in 2:
		var out: Array = [cur[0]]
		for i in range(1, cur.size() - 1):
			var v: Vector2 = cur[i]
			var pin := v - (cur[i - 1] as Vector2)
			var pout := (cur[i + 1] as Vector2) - v
			var lin := pin.length()
			var lout := pout.length()
			if lin < 0.01 or lout < 0.01:
				out.append(v)
				continue
			var din := pin / lin
			var dout := pout / lout
			var d := minf(14.0, 0.4 * minf(lin, lout))
			var placed := false
			while d >= 1.5:
				var a1 := v - din * d
				var a2 := v + dout * d
				var samples := [a1,
					_route_bez(a1, v, a2, 0.25),
					_route_bez(a1, v, a2, 0.5),
					_route_bez(a1, v, a2, 0.75), a2]
				var ok := true
				for j in samples.size() - 1:
					if _seg_rect_dist(samples[j],
							samples[j + 1], rects) \
							< ROUTE_BED_CLEAR:
						ok = false
						break
				if ok:
					for s in samples:
						out.append(s)
					placed = true
					break
				d *= 0.5
			if not placed:
				out.append(v)
		out.append(cur[cur.size() - 1])
		cur = out
	return cur


static func _route_bez(a: Vector2, c: Vector2,
		b: Vector2, t: float) -> Vector2:
	var u := 1.0 - t
	return a * (u * u) + c * (2.0 * u * t) + b * (t * t)


## The sharpest direction change along a point list,
## in degrees.
static func _route_max_turn(pts: Array) -> float:
	var worst := 0.0
	for i in range(1, pts.size() - 1):
		var d1 := ((pts[i] as Vector2)
			- (pts[i - 1] as Vector2)).normalized()
		var d2 := ((pts[i + 1] as Vector2)
			- (pts[i] as Vector2)).normalized()
		if d1 == Vector2.ZERO or d2 == Vector2.ZERO:
			continue
		worst = maxf(worst, rad_to_deg(acos(
			clampf(d1.dot(d2), -1.0, 1.0))))
	return worst


## Point-count cleanup that respects the smoothing: a
## point is dropped only when it is close to the last
## kept point, the merged segment keeps the bed
## clearance, AND the point deviates from the merged
## chord by at most 35 degrees on both sides — merging
## across a rounded corner's samples would re-sharpen
## the very turn the arc spent itself softening.
static func _route_decimate(pts: Array, rects: Array) -> Array:
	if pts.size() < 3:
		return pts.duplicate()
	var out: Array = [pts[0]]
	for i in range(1, pts.size() - 1):
		var p: Vector2 = pts[i]
		var last: Vector2 = out[out.size() - 1]
		var nxt: Vector2 = pts[i + 1]
		if last.distance_to(p) >= 4.0 \
				or _seg_rect_dist(last, nxt, rects) \
					< ROUTE_BED_CLEAR:
			out.append(p)
			continue
		# The merge is allowed only if the turns it
		# CREATES stay plausible: at `last` (its incoming
		# segment against the merged chord) and at `nxt`
		# (the merged chord against its outgoing one).
		var turn_ok := true
		if out.size() >= 2:
			turn_ok = _route_angle(out[out.size() - 2],
				last, last, nxt) <= 40.0
		if turn_ok and i + 2 < pts.size():
			turn_ok = _route_angle(last, nxt, nxt,
				pts[i + 2]) <= 40.0
		if not turn_ok:
			out.append(p)
	out.append(pts[pts.size() - 1])
	return out


## The angle between two segments, in degrees.
static func _route_angle(a1: Vector2, a2: Vector2,
		b1: Vector2, b2: Vector2) -> float:
	var d1 := (a2 - a1).normalized()
	var d2 := (b2 - b1).normalized()
	if d1 == Vector2.ZERO or d2 == Vector2.ZERO:
		return 0.0
	return rad_to_deg(acos(clampf(d1.dot(d2), -1.0, 1.0)))


## The verification pass (pinned behavior, issue #246):
## every segment of the candidate path keeps at least
## ROUTE_BED_CLEAR from every raw footprint.
static func _route_verify(pts: Array, rects: Array) -> bool:
	for i in pts.size() - 1:
		if _seg_rect_dist(pts[i], pts[i + 1], rects) \
				< ROUTE_BED_CLEAR - 0.001:
			return false
	return true


## Minimum distance from a segment to a set of rects
## (bbox-pruned per rect).
static func _seg_rect_dist(a: Vector2, b: Vector2,
		rects: Array) -> float:
	var best := 1.0e9
	var bb := Rect2(a.min(b), (b - a).abs()).grow(64.0)
	for r in rects:
		if not bb.intersects(r):
			continue
		best = minf(best, _seg_one_rect_dist(a, b, r))
	return best


static func _seg_one_rect_dist(a: Vector2, b: Vector2,
		r: Rect2) -> float:
	if _seg_hits_rect(a, b, r):
		return 0.0
	var best := 1.0e9
	var corners := [r.position,
		r.position + Vector2(r.size.x, 0), r.end,
		r.position + Vector2(0, r.size.y)]
	for c in corners:
		best = minf(best, WorldGen._dist_to_segment(c, a, b))
	for p in [a, b]:
		var cl := Vector2(clampf(p.x, r.position.x, r.end.x),
			clampf(p.y, r.position.y, r.end.y))
		best = minf(best, p.distance_to(cl))
	return best


static func _seg_hits_any(a: Vector2, b: Vector2,
		rects: Array) -> bool:
	var bb := Rect2(a.min(b), (b - a).abs())
	for r in rects:
		if bb.intersects(r) and _seg_hits_rect(a, b, r):
			return true
	return false


static func _seg_hits_rect(a: Vector2, b: Vector2,
		r: Rect2) -> bool:
	if r.has_point(a) or r.has_point(b):
		return true
	var corners := [r.position,
		r.position + Vector2(r.size.x, 0), r.end,
		r.position + Vector2(0, r.size.y)]
	for i in 4:
		var c: Vector2 = corners[i]
		var d: Vector2 = corners[(i + 1) % 4]
		if Geometry2D.segment_intersects_segment(
				a, b, c, d) != null:
			return true
	return false


## The road function's per-chunk question, track-shaped:
## the segments that can cross (or come within margin of)
## chunk (cx, cz).
static func track_segments_near_chunk(seed: int, cx: int,
		cz: int, discovered: Array, home_center: Vector2,
		home_station: Vector2) -> Array:
	return filter_segments_for_chunk(edge_segments(seed,
		discovered, home_center, home_station), cx, cz)


## The geometric half of the per-chunk question, over a
## precomputed segment list (the streamer's cached form).
static func filter_segments_for_chunk(segments: Array,
		cx: int, cz: int) -> Array:
	var rect := Rect2(float(cx) * WorldGen.CHUNK_SIZE,
		float(cz) * WorldGen.CHUNK_SIZE,
		WorldGen.CHUNK_SIZE, WorldGen.CHUNK_SIZE)
	rect = rect.grow(SEGMENT_CHUNK_MARGIN)
	var out: Array = []
	for seg in segments:
		var t := _clip_t(seg[0], seg[1], rect)
		if t.x <= t.y:
			out.append(seg)
	return out


## A segment's parameter range inside a rect, as
## Vector2(t0, t1); empty (t0 > t1) when it misses. The
## streamer clips geometry with the same math, so the
## query and the built bed always agree.
static func _clip_t(a: Vector2, b: Vector2,
		rect: Rect2) -> Vector2:
	var t0 := 0.0
	var t1 := 1.0
	var d := b - a
	if absf(d.x) < 0.000001:
		if a.x < rect.position.x or a.x > rect.end.x:
			return Vector2(1.0, 0.0)
	else:
		var ta := (rect.position.x - a.x) / d.x
		var tb := (rect.end.x - a.x) / d.x
		t0 = maxf(t0, minf(ta, tb))
		t1 = minf(t1, maxf(ta, tb))
	if absf(d.y) < 0.000001:
		if a.y < rect.position.y or a.y > rect.end.y:
			return Vector2(1.0, 0.0)
	else:
		var ta := (rect.position.y - a.y) / d.y
		var tb := (rect.end.y - a.y) / d.y
		t0 = maxf(t0, minf(ta, tb))
		t1 = minf(t1, maxf(ta, tb))
	return Vector2(t0, t1)


## The segment clipped to a chunk's own rect (no margin),
## as [Vector2, Vector2] world points, or [] when the
## segment does not cross the chunk.
static func clip_segment_to_chunk(a: Vector2, b: Vector2,
		cx: int, cz: int) -> Array:
	var rect := Rect2(float(cx) * WorldGen.CHUNK_SIZE,
		float(cz) * WorldGen.CHUNK_SIZE,
		WorldGen.CHUNK_SIZE, WorldGen.CHUNK_SIZE)
	var t := _clip_t(a, b, rect)
	if t.x > t.y:
		return []
	return [a + (b - a) * t.x, a + (b - a) * t.y]


static func _grade_raw(seed: int, a: Vector2, dir: Vector2,
		d: float) -> float:
	var p := a + dir * d
	return WorldGen.height_at(seed, p.x, p.y)


static func _grade_smoothed(seed: int, a: Vector2,
		dir: Vector2, length: float, n: int, k: int) -> float:
	var sum := 0.0
	var count := 0
	for j in range(maxi(0, k - GRADE_SMOOTH_RADIUS),
			mini(n, k + GRADE_SMOOTH_RADIUS) + 1):
		sum += _grade_raw(seed, a, dir,
			minf(float(j) * GRADE_SAMPLE_M, length))
		count += 1
	return sum / float(count)


## THE grade function (spec §3.3): the smoothed height of
## the track bed's centerline at `dist_along` meters from
## a toward b. The rendered bed and (T3) the train's
## motion profile both read this, so they agree exactly.
static func grade_height(seed: int, a: Vector2, b: Vector2,
		dist_along: float) -> float:
	var length := a.distance_to(b)
	if length <= 0.001:
		return WorldGen.height_at(seed, a.x, a.y)
	var dir := (b - a) / length
	var n := maxi(1, int(ceil(length / GRADE_SAMPLE_M)))
	var d := clampf(dist_along, 0.0, length)
	var i := mini(int(floor(d / GRADE_SAMPLE_M)), n - 1)
	var d0 := float(i) * GRADE_SAMPLE_M
	var d1 := minf(float(i + 1) * GRADE_SAMPLE_M, length)
	var f := 0.0
	if d1 > d0:
		f = (d - d0) / (d1 - d0)
	return lerpf(_grade_smoothed(seed, a, dir, length, n, i),
		_grade_smoothed(seed, a, dir, length, n, i + 1), f)


## The resting consist (T2): locomotive + car as pure box
## facts on the home node's first edge (graph order), at
## the home station — {kind, at (XZ center), grade, size,
## y_off (center height above rail top), yaw, color} per
## box, frames/roofs/chimney included. The streamer builds
## the boxes whose center lies in its chunk; T3 takes the
## train over from here.
## Issue #247 C1: the consist's rearmost point, in metres
## behind the train's reference point (the station point /
## path point train_position reports) — the caboose
## platform deck's rear face (-16.2 centre, 1.2 long).
## The walk-out landing derives from this one constant,
## so the box geometry and the exit math cannot drift.
const CABOOSE_REAR_OFFSET := 16.8


## The mid-ride walk-out landing (issue #247 C1, spec
## §4.5): the caboose's rear, then ~3 m perpendicular
## from the track centerline, beside the track — from the
## train's CURRENT parametric position + direction at exit
## time. Pure (seed, discovered, state, elapsed); the
## caller validates it through clear_spawn_point and
## re-samples Y — never carried from the rail grade.
static func walkout_point(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		state: Dictionary, elapsed_msec: int) -> Vector2:
	var tp := train_position(seed, discovered, home_center,
		home_station, state, elapsed_msec)
	var pos2 := Vector2((tp["pos"] as Vector3).x,
		(tp["pos"] as Vector3).z)
	var yaw := float(tp["yaw"])
	var fwd := Vector2(sin(yaw), cos(yaw))
	var perp := Vector2(-fwd.y, fwd.x)
	var rear := pos2 - fwd * CABOOSE_REAR_OFFSET
	return rear + perp * 3.0


static func consist_boxes(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2) -> Array:
	var graph := _graph(seed, discovered, home_center)
	var pts: Dictionary = _bundle(seed, discovered,
		home_center, home_station)["points"]
	var other := ""
	for e in graph["edges"]:
		if e[0] == HOME_KEY:
			other = e[1]
			break
		if e[1] == HOME_KEY:
			other = e[0]
			break
	if other == "":
		return []
	var target: Vector2 = pts[other]
	var dir := (target - home_station).normalized()
	var yaw := atan2(dir.x, dir.y)
	var out: Array = []
	# kind, dist along dir, size, center height above rail
	# top, color — the consist centered on the station:
	# locomotive ahead (+), car behind (-).
	var parts := [
		["loco_frame", 4.6, Vector3(2.6, 0.5, 7.0), 0.25,
			Color(0.07, 0.07, 0.08)],
		["loco", 4.6, Vector3(2.9, 2.6, 7.6), 1.8,
			Color(0.13, 0.24, 0.16)],
		["loco_roof", 4.6, Vector3(2.5, 0.35, 7.0), 3.28,
			Color(0.08, 0.08, 0.09)],
		["loco_chimney", 7.2, Vector3(0.55, 0.8, 0.55), 3.85,
			Color(0.05, 0.05, 0.05)],
		["car_frame", -5.0, Vector3(2.6, 0.5, 8.6), 0.25,
			Color(0.07, 0.07, 0.08)],
		["car", -5.0, Vector3(2.9, 2.4, 9.2), 1.7,
			Color(0.42, 0.20, 0.13)],
		["car_roof", -5.0, Vector3(2.6, 0.3, 8.6), 3.05,
			Color(0.25, 0.13, 0.09)],
		# Issue #247 C1 (Amendment 1, open caboose): a rear
		# car behind the passenger car — same cross-section,
		# shorter, with an open rear platform deck (no rear
		# wall) so riders can walk out the back mid-ride.
		# Centers: caboose body -12.6 (spans -15.6..-9.6,
		# flush against the car's rear face at -9.6);
		# platform deck -16.2 (spans -16.8..-15.6).
		["caboose_frame", -12.6, Vector3(2.6, 0.5, 6.0), 0.25,
			Color(0.07, 0.07, 0.08)],
		["caboose", -12.6, Vector3(2.9, 2.4, 6.0), 1.7,
			Color(0.30, 0.16, 0.10)],
		["caboose_roof", -12.6, Vector3(2.6, 0.3, 6.0), 3.05,
			Color(0.20, 0.11, 0.08)],
		["caboose_platform", -16.2, Vector3(2.6, 0.3, 1.2),
			0.15, Color(0.20, 0.14, 0.10)],
	]
	for p in parts:
		var at: Vector2 = home_station + dir * float(p[1])
		out.append({"kind": p[0], "at": at,
			"grade": grade_height(seed, home_station,
				target, float(p[1])),
			"size": p[2], "y_off": float(p[3]),
			"yaw": yaw, "color": p[4]})
	return out


## --- Phase T3: the ride ------------------------------------
## The train's state is a plain Dictionary owned by the
## server (Dungeon.train_state; NetworkManager carries its
## rpcs): {status: "idle"|"moving", at, course, path,
## duration_msec, riders, empty_run}. Peers never share a
## clock: every state send carries the server's elapsed
## msec and each receiver stamps its own local departure
## tick, so position is a pure function of (state, elapsed)
## computed identically everywhere — client-compute applied
## to motion (spec §4.3), no per-frame position RPCs.

## The state of a fresh run: idle at home, nobody aboard.
static func initial_state() -> Dictionary:
	return {"status": "idle", "at": "home", "course": [],
		"path": [], "duration_msec": 0, "riders": {},
		"empty_run": false, "legs": []}


## Route a plotted course (spec §2.3 applied per leg):
## consecutive nodes routed over the graph, joints
## deduplicated. Returns {nodes, length} with length the
## summed station-point distance; an unroutable course
## yields length -1.
static func route_path(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		course: Array) -> Dictionary:
	var nodes: Array = []
	var length := 0.0
	if course.size() < 2:
		return {"nodes": nodes, "length": -1.0}
	var pts := station_points(seed, discovered, home_center,
		home_station)
	for i in course.size() - 1:
		var leg := route(seed, discovered, home_center,
			str(course[i]), str(course[i + 1]))
		if leg.size() < 2:
			return {"nodes": [], "length": -1.0}
		for k in leg:
			if nodes.is_empty() or str(nodes[nodes.size() - 1]) != str(k):
				nodes.append(str(k))
	if nodes.size() < 2:
		return {"nodes": [], "length": -1.0}
	# Length in station-point meters (route() measures
	# center-to-center; the physical path runs point to
	# point — recompute on the points so duration and
	# position share one metric).
	var ppts := _path_points(seed, discovered,
		home_center, home_station, pts, nodes)
	length = 0.0
	for i in ppts.size() - 1:
		length += (ppts[i] as Vector2).distance_to(ppts[i + 1])
	return {"nodes": nodes, "length": length}


## The physical point list of a node path: station
## points with each edge's routed bend in between
## (issue #246 — position, grade, duration, and the
## chart's ridden polyline all share this one metric).
static func _path_points(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		pts: Dictionary, nodes: Array) -> Array:
	var out: Array = []
	var prev := Vector2.ZERO
	for k in nodes:
		var p: Vector2 = pts[str(k)]
		if not out.is_empty():
			var rp := routed_points(seed, discovered,
				home_center, home_station, prev, p)
			for j in range(1, rp.size() - 1):
				out.append(rp[j])
		out.append(p)
		prev = p
	return out


## Ride duration for a path length at TRAIN_SPEED (spec
## §4.2: duration is real).
static func duration_msec_for(length_m: float) -> int:
	return int(round(length_m / TRAIN_SPEED * 1000.0))


## A node's station frame: {pt, dir, perp, side} — dir
## along its first incident edge, side toward its
## settlement center (the platform side). Shared by the
## streamer's station builder, the disembark point and
## WorldRoot's placement so all three agree by construction.
static func station_frame(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		key: String) -> Dictionary:
	# Issue #261: the frame is the station's own pure
	# frame (descent direction) — it no longer reads
	# the discovered set's graph, so a platform can
	# never move when the set grows. The discovered
	# argument is kept for signature compatibility.
	return _frame_pure(seed, key, home_center,
		home_station, _live_state())


static func _frame_for(g: Dictionary, pts: Dictionary,
		key: String, fallback: Vector2) -> Dictionary:
	var pt: Vector2 = pts.get(key, fallback)
	var dir := Vector2(0, 1)
	for e in g["edges"]:
		var a := str(e[0])
		var b := str(e[1])
		if a == key or b == key:
			var other: Vector2 = pts[b] if a == key else pts[a]
			dir = (other - pt).normalized()
			break
	var perp := Vector2(-dir.y, dir.x)
	var center2: Vector2 = (g["nodes"] as Dictionary).get(
		key, pt)
	var side := 1.0
	if (center2 - pt).dot(perp) < 0.0:
		side = -1.0
	return {"pt": pt, "dir": dir, "perp": perp, "side": side}


## The platform slab's center for a node (the streamer's
## builder and the disembark placement read the same point).
## Issue #246 fix 2: the plain offset — frame side, fixed
## 4.1 m — can land inside the building beside the station
## (the characterization's station "0,2" platform sat at
## distance 0.0 from a 23-floor footprint; "0,-2" at
## 0.03 m). The center is VALIDATED against the derived
## footprints: the frame side first, then the flipped
## side, then deterministic shifts along the track; the
## first candidate whose slab rect (3.6 x 16, the built
## size) keeps STATION_CLEAR from every footprint
## wins. When no candidate clears, the plain offset
## stands and the WorldRoot disembark backstop is the
## last line — and since issue #259 the deletion
## derivation (tier B) removes the plain slab's
## blockers for exactly the stations whose search
## fails, so a served platform validates by
## construction.
static func platform_center(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		key: String) -> Vector2:
	# Issue #261: served from the station's own
	# record — a pure function of (seed, the station),
	# frozen at first derivation. The discovered
	# argument is kept for signature compatibility.
	_persist_ensure()
	return _station_platform(seed, key, home_center,
		home_station, _live_state())["center"]


## The platform search (issue #246 fix 2's candidate
## walk, issue #259's clearance): the frame side
## first, then the flipped side, then deterministic
## shifts along the track; the first candidate whose
## slab keeps STATION_CLEAR from every footprint in
## the (deletion-aware) field wins. Returns
## {center, found} — found is false when no candidate
## clears, in which case center is the plain offset
## and the deletion derivation (tier B) treats this
## station as blocked. An empty field validates the
## plain offset at once.
static func _platform_search(seed: int, straight: Array,
		home_center: Vector2, f: Dictionary,
		deleted: Dictionary) -> Dictionary:
	var pt: Vector2 = f["pt"]
	var dir: Vector2 = f["dir"]
	var perp: Vector2 = f["perp"]
	var side := float(f["side"])
	var plain := pt + perp * (side * (BED_WIDTH * 0.5 + 1.9))
	var rects := _route_field(seed, straight, home_center,
		pt - dir * 72.0, pt + dir * 72.0, 40.0, deleted)
	if rects.is_empty():
		return {"center": plain, "found": true}
	for shift in [0.0, 8.0, -8.0, 16.0, -16.0, 24.0, -24.0,
			28.0, -28.0, 32.0, -32.0, 40.0, -40.0, 48.0,
			-48.0, 56.0, -56.0, 64.0, -64.0]:
		for s in [side, -side]:
			var c: Vector2 = pt + perp * (s * (BED_WIDTH * 0.5 + 1.9)) \
				+ dir * shift
			if _plat_clear(c, dir, perp, rects):
				return {"center": c, "found": true}
	return {"center": plain, "found": false}


## A platform candidate's clearance: the slab rect
## (half extents 8.0 along dir, 1.8 along perp — the
## built 16.0 x 3.6) keeps >= STATION_CLEAR m from
## every footprint (issue #259; #246's floor was 0.6).
static func _plat_clear(c: Vector2, dir: Vector2,
		perp: Vector2, rects: Array) -> bool:
	for r in rects:
		if _obb_aabb_dist(c, dir, perp, 8.0, 1.8, r) < STATION_CLEAR:
			return false
	return true


## Exact distance between an oriented rect (center,
## axes, half extents) and an axis-aligned rect: zero on
## overlap (SAT over both rects' axes), else the least
## vertex-to-rect distance over both directions.
static func _obb_aabb_dist(c: Vector2, dir: Vector2,
		perp: Vector2, hd: float, hp: float, r: Rect2) -> float:
	var oc: Array = []
	for su in [-1.0, 1.0]:
		for sv in [-1.0, 1.0]:
			oc.append(c + dir * (su * hd) + perp * (sv * hp))
	var rc := [r.position, r.position + Vector2(r.size.x, 0),
		r.end, r.position + Vector2(0, r.size.y)]
	for axis in [dir, perp, Vector2(1, 0), Vector2(0, 1)]:
		var mn_o := 1.0e9
		var mx_o := -1.0e9
		var mn_r := 1.0e9
		var mx_r := -1.0e9
		for p in oc:
			var d := (p as Vector2).dot(axis)
			mn_o = minf(mn_o, d)
			mx_o = maxf(mx_o, d)
		for p in rc:
			var d := (p as Vector2).dot(axis)
			mn_r = minf(mn_r, d)
			mx_r = maxf(mx_r, d)
		if mx_o < mn_r or mx_r < mn_o:
			break  # separated on this axis: not overlapping
		if axis == Vector2(0, 1):
			return 0.0  # overlapped on every axis
	var best := 1.0e9
	for p in oc:
		best = minf(best, _point_rect_dist(p, r))
	for p in rc:
		var rel := (p as Vector2) - c
		var u := rel.dot(dir)
		var v := rel.dot(perp)
		var du := maxf(absf(u) - hd, 0.0)
		var dv := maxf(absf(v) - hp, 0.0)
		if du == 0.0 and dv == 0.0:
			return 0.0
		best = minf(best, Vector2(du, dv).length())
	return best


static func _point_rect_dist(p: Vector2, r: Rect2) -> float:
	var cl := Vector2(clampf(p.x, r.position.x, r.end.x),
		clampf(p.y, r.position.y, r.end.y))
	return p.distance_to(cl)


## The disembark backstop's question (issue #246 fix 2,
## WorldRoot's half): p itself when it keeps 0.7 m from
## every footprint near it, else the first clear point
## on a deterministic ring scan (2 m steps to 12 m, 8
## directions), else p unchanged — placement next to a
## station should never need the far rings; the scan is
## a guarantee of effort, not an expectation.
static func clear_spawn_point(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		p: Vector2) -> Vector2:
	# Issue #261: the field is the generated world —
	# the base field minus the set's deletion union.
	var rects := _route_field(seed, [], home_center,
		p, p + Vector2(0.01, 0.0), 20.0,
		_deleted_map(seed, discovered, home_center,
			home_station))
	if _point_clear(p, rects):
		return p
	for ring in [2.0, 4.0, 6.0, 8.0, 10.0, 12.0]:
		for k in 8:
			var ang := float(k) * PI * 0.25
			var c: Vector2 = p + Vector2(cos(ang), sin(ang)) * ring
			if _point_clear(c, rects):
				return c
	return p


static func _point_clear(p: Vector2, rects: Array) -> bool:
	for r in rects:
		if _point_rect_dist(p, r) < 0.7:
			return false
	return true


## Where a rider steps out: on the destination platform,
## standing on the slab (grade + platform height).
static func platform_point(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		key: String) -> Vector3:
	var c := platform_center(seed, discovered, home_center,
		home_station, key)
	return Vector3(c.x, WorldGen.height_at(seed, c.x, c.y)
		+ 0.55, c.y)


## The train's world position for a state at an elapsed
## time: {mode, pos (Vector3, on the rails), yaw, pitch,
## at (when idle), leg}. Idle reads the station point;
## moving walks the routed path's station points at
## TRAIN_SPEED along T2's grade profile.
static func train_position(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		state: Dictionary, elapsed_msec: int) -> Dictionary:
	var pts := station_points(seed, discovered, home_center,
		home_station)
	if str(state.get("status", "idle")) != "moving":
		var at := str(state.get("at", "home"))
		var f := station_frame(seed, discovered, home_center,
			home_station, at)
		var pt: Vector2 = pts.get(at, home_station)
		return {"mode": "idle", "at": at,
			"pos": Vector3(pt.x, WorldGen.height_at(seed,
				pt.x, pt.y) + RAIL_TOP, pt.y),
			"yaw": atan2((f["dir"] as Vector2).x,
				(f["dir"] as Vector2).y),
			"pitch": 0.0, "leg": 0}
	var path: Array = state.get("path", [])
	var ppts := _path_points(seed, discovered,
		home_center, home_station, pts, path)
	if ppts.size() < 2:
		return {"mode": "idle", "at": "home",
			"pos": Vector3(home_station.x, WorldGen.height_at(
				seed, home_station.x, home_station.y)
				+ RAIL_TOP, home_station.y),
			"yaw": 0.0, "pitch": 0.0, "leg": 0}
	var total := 0.0
	for i in ppts.size() - 1:
		total += (ppts[i] as Vector2).distance_to(ppts[i + 1])
	var traveled := clampf(elapsed_msec / 1000.0
		* TRAIN_SPEED, 0.0, total)
	return _position_at(seed, ppts, traveled)


## Position + grade + heading at a traveled distance along
## a point path (the pitch samples the same function 9 m
## either side, so the consist's tilt is the grade's own).
static func _position_at(seed: int, ppts: Array,
		traveled: float) -> Dictionary:
	var acc := 0.0
	var seg := 0
	var local := 0.0
	for i in ppts.size() - 1:
		var seglen := (ppts[i] as Vector2).distance_to(
			ppts[i + 1])
		if traveled <= acc + seglen or i == ppts.size() - 2:
			seg = i
			local = clampf(traveled - acc, 0.0, seglen)
			break
		acc += seglen
	var a: Vector2 = ppts[seg]
	var b: Vector2 = ppts[seg + 1]
	var seglen2 := a.distance_to(b)
	var pos2 := a.lerp(b, local / maxf(seglen2, 0.001))
	var grade := grade_height(seed, a, b, local)
	var dir := (b - a).normalized()
	var total := 0.0
	for i in ppts.size() - 1:
		total += (ppts[i] as Vector2).distance_to(ppts[i + 1])
	var back := clampf(traveled - 9.0, 0.0, total)
	var ahead := clampf(traveled + 9.0, 0.0, total)
	var pitch := 0.0
	if ahead > back:
		pitch = atan2(_grade_along(seed, ppts, ahead)
			- _grade_along(seed, ppts, back), ahead - back)
	return {"mode": "moving", "at": "",
		"pos": Vector3(pos2.x, grade + RAIL_TOP, pos2.y),
		"yaw": atan2(dir.x, dir.y), "pitch": pitch, "leg": seg}


## The grade at a traveled distance along a point path.
static func _grade_along(seed: int, ppts: Array,
		traveled: float) -> float:
	var acc := 0.0
	for i in ppts.size() - 1:
		var seglen := (ppts[i] as Vector2).distance_to(
			ppts[i + 1])
		if traveled <= acc + seglen or i == ppts.size() - 2:
			return grade_height(seed, ppts[i], ppts[i + 1],
				clampf(traveled - acc, 0.0, seglen))
		acc += seglen
	return 0.0


## --- Issue #244 T4: the chart model (§5). The chart is
## a consumer: nodes at their city CENTERS (schematic,
## not station points), edges from the derived graph, and
## the train's marker — at a node, or on its current leg
## interpolated over the path's station-point lengths.
## Undiscovered cities are absent by construction: the
## model is built from the discovered set alone.
static func chart_model(seed: int, discovered: Array,
		home_center: Vector2, home_station: Vector2,
		train_state: Dictionary, elapsed_msec: int) \
		-> Dictionary:
	var g := _graph(seed, discovered, home_center)
	var train: Dictionary = {"mode": "at",
		"at": String(train_state.get("at", HOME_KEY)),
		"a": "", "b": "", "t": 0.0}
	if String(train_state.get("status", "idle")) \
			== "moving":
		var path: Array = train_state.get("path", [])
		if path.size() >= 2:
			var pts := station_points(seed, discovered,
				home_center, home_station)
			var traveled := clampf(
				float(elapsed_msec) / 1000.0 * TRAIN_SPEED,
				0.0, 1.0e12)
			var acc := 0.0
			for i in path.size() - 1:
				var pa: Vector2 = pts.get(path[i],
					Vector2.ZERO)
				var pb: Vector2 = pts.get(path[i + 1],
					Vector2.ZERO)
				# The leg's length is its ROUTED length
				# (issue #246), so the marker's fraction
				# tracks the train's real progress even
				# though the chart draws it schematically.
				var seglen := 0.0
				var rp := routed_points(seed, discovered,
					home_center, home_station, pa, pb)
				for j in rp.size() - 1:
					seglen += (rp[j] as Vector2).distance_to(rp[j + 1])
				if traveled <= acc + seglen \
						or i == path.size() - 2:
					train = {"mode": "leg",
						"a": String(path[i]),
						"b": String(path[i + 1]),
						"t": clampf((traveled - acc)
							/ maxf(seglen, 0.001),
							0.0, 1.0)}
					break
				acc += seglen
	return {"nodes": g["nodes"], "order": g["order"],
		"edges": g["edges"], "train": train}
