class_name ZonesTerrain
extends HeightmapTerrain
## Issue #103 ELEVATED-ZONES variant of HeightmapTerrain (Jesse's design
## proposal): instead of rolling noise hills everywhere, the terrain
## stays relatively FLAT and the height lives in discrete plateau zones
## (tiers). Steepness is concentrated at plateau edges (short terrace
## walls physics bodies cannot climb) and carved ramps (the only way
## up, grade-capped). TEST SCENE ONLY — not wired into production.
##
## Height model (zone-only height, before the ±noise base is added):
##   zone_h(p) = max over zones of tier_height * smoothstep across the
##   zone's edge band, where the zone boundary radius wobbles with
##   angle (irregular blob, not a circle). Ramps then blend the zone
##   height toward a smooth ramp profile inside an oriented channel:
##   crossing an edge inside a ramp channel follows the ramp's capped
##   grade instead of the steep band.
##
## Surface roughness (Jesse's follow-up: the first pass read too
## smooth/machined on the flats): a second, higher-frequency noise
## adds ±rough_amplitude of ground texture at ~3m wavelength — bumps
## and dips the slope tinting picks up as dirt patches. It is DAMPED
## inside ramp channels (ramps stay walkable) and inside the plateau
## edge bands (no climbable notch in the terrace wall), and it is
## zero-mean, so tier means stay at their tier heights.

## Half-width of a plateau edge band: the full rise happens over
## 2 * edge_falloff metres (~2.5m total). A 3m tier over 2.5m peaks
## near 180% grade — over the 119% physics floor limit, so edges
## block walkers like walls.
var edge_falloff: float = 1.25
## Zones: {center: Vector2 (xz), radius: float, height: float,
## phase1/phase2: float — angular wobble phases for the blob outline,
## radius_z: float (optional) — z half-extent, making the zone an
## axis-aligned ellipse (bands / terraces / strips; warlords maps)}.
var zones: Array[Dictionary] = []
## Ramps: {base: Vector2 (xz, lower-tier end), dir: Vector2 (unit,
## uphill), length: float, width: float, h0/h1: tier heights}.
var ramps: Array[Dictionary] = []
## Flats roughness: ±metres at full strength, and its noise frequency
## (~0.3 → ~3m features: texture, not rolling hills).
var rough_amplitude: float = 0.45
var rough_frequency: float = 0.30

var _rough_noise := FastNoiseLite.new()


## Signed band coordinate of a world position for one zone, in
## metres: positive inside the flat, zero at the nominal edge, negative
## outside. Circular zones keep the original r - dist form exactly.
## A zone may add "radius_z" to become an axis-aligned ellipse
## (radius = x half-extent, radius_z = z half-extent): the band
## coordinate is then (1 - q) * min(rx, rz) with q the normalised
## elliptical distance, so the edge band stays ~2 * edge_falloff wide
## along the zone's short axis. The outline wobble scales both radii.
func _zone_band(zn: Dictionary, wx: float, wz: float) -> float:
	var c: Vector2 = zn["center"]
	var dx := wx - c.x
	var dz := wz - c.y
	var ang := atan2(dz, dx)
	var w := 1.0 \
		+ 0.16 * sin(3.0 * ang + float(zn["phase1"])) \
		+ 0.10 * sin(5.0 * ang + float(zn["phase2"]))
	if zn.has("radius_z"):
		var rx := float(zn["radius"]) * w
		var rz := float(zn["radius_z"]) * w
		var q := sqrt((dx / rx) * (dx / rx) + (dz / rz) * (dz / rz))
		return (1.0 - q) * minf(float(zn["radius"]), float(zn["radius_z"]))
	var r := float(zn["radius"]) * w
	return r - sqrt(dx * dx + dz * dz)


## True when the zone's edge band can reach (wx, wz) — the culling
## pre-check for the per-vertex loops (#267). The outline wobble
## w ∈ [0.74, 1.26], so beyond 1.26 * r_max * (1 + edge_falloff / r_min)
## the band is guaranteed ≤ −edge_falloff: the zone's smoothstep is
## exactly 0 and its roughness band factor is exactly 0. Skipping
## those zones is bit-identical; the check is a squared distance
## against a squared bound (no sqrt, no trig).
func _zone_reaches(zn: Dictionary, wx: float, wz: float) -> bool:
	var c: Vector2 = zn["center"]
	var dx := wx - c.x
	var dz := wz - c.y
	var r := float(zn["radius"])
	var rz := float(zn.get("radius_z", r))
	var bound := 1.26 * maxf(r, rz) * (1.0 + edge_falloff / minf(r, rz))
	return dx * dx + dz * dz <= bound * bound


## Zone-only height at a world position (no base noise). Used by the
## generate pass and by the test driver for flatness proofs.
func zone_height_at(wx: float, wz: float) -> float:
	var best := 0.0
	for zn in zones:
		if not _zone_reaches(zn, wx, wz):
			continue
		var t := smoothstep(-edge_falloff, edge_falloff,
			_zone_band(zn, wx, wz))
		best = maxf(best, float(zn["height"]) * t)
	for rp in ramps:
		var b: Vector2 = rp["base"]
		var dir: Vector2 = rp["dir"]
		var rx := wx - b.x
		var rz := wz - b.y
		var s := rx * dir.x + rz * dir.y
		var lat := rx * -dir.y + rz * dir.x
		var len := float(rp["length"])
		if s < -1.5 or s > len + 1.5:
			continue
		var half_w := float(rp["width"]) * 0.5
		var m_lat := 1.0 - smoothstep(half_w - 1.0, half_w + 1.0, absf(lat))
		if m_lat <= 0.0:
			continue
		var m_end := smoothstep(-1.5, 1.5, s) \
			* (1.0 - smoothstep(len - 1.5, len + 1.5, s))
		var u := clampf(s / len, 0.0, 1.0)
		var rh := lerpf(float(rp["h0"]), float(rp["h1"]),
			u * u * (3.0 - 2.0 * u))
		best = lerpf(best, rh, m_lat * m_end)
	return best


## Roughness strength at a world position: full (1.0) on the flats,
## damped inside plateau edge bands (down to 0.2 mid-band, so the
## texture can't carve a climbable notch into the terrace wall) and
## inside ramp channels (down to 0.1, so ramp centrelines stay near
## their capped profile).
func _rough_scale(wx: float, wz: float) -> float:
	var scale := 1.0
	for zn in zones:
		if not _zone_reaches(zn, wx, wz):
			continue
		var t := clampf((_zone_band(zn, wx, wz) + edge_falloff)
			/ (2.0 * edge_falloff), 0.0, 1.0)
		var band := 4.0 * t * (1.0 - t)
		scale = minf(scale, 1.0 - 0.8 * band)
	for rp in ramps:
		var b: Vector2 = rp["base"]
		var dir: Vector2 = rp["dir"]
		var rx := wx - b.x
		var rz := wz - b.y
		var s := rx * dir.x + rz * dir.y
		var lat := rx * -dir.y + rz * dir.x
		var len := float(rp["length"])
		if s < -1.5 or s > len + 1.5:
			continue
		var half_w := float(rp["width"]) * 0.5
		var m_lat := 1.0 - smoothstep(half_w - 1.0, half_w + 1.0, absf(lat))
		if m_lat <= 0.0:
			continue
		var m_end := smoothstep(-1.5, 1.5, s) \
			* (1.0 - smoothstep(len - 1.5, len + 1.5, s))
		scale = minf(scale, 1.0 - 0.9 * m_lat * m_end)
	return scale


## Roughness height at a world position (zero-mean texture noise,
## modulated by _rough_scale).
func _rough_at(wx: float, wz: float) -> float:
	return _rough_noise.get_noise_2d(wx, wz) * rough_amplitude \
		* _rough_scale(wx, wz)


func generate() -> void:
	compute_heightfield()
	build_visuals()


## The data half of generate(): heights only, no scene nodes — safe
## to run on a worker thread (#267: the editor rebuilds off the main
## thread and commits visuals on swap). Mirrors
## HeightmapTerrain.generate() (the parent has no mid-generation
## hook): gentle base noise first, relaxed while the field is still
## zone-free so plateau edges stay crisp, then the zone heights +
## flat roughness are added on top, then ponds are carved.
func compute_heightfield() -> void:
	_noise.seed = terrain_seed
	_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	_noise.frequency = noise_frequency
	_noise.fractal_octaves = 3
	_rough_noise.seed = terrain_seed + 1013
	_rough_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	_rough_noise.frequency = rough_frequency
	_rough_noise.fractal_octaves = 2
	_heights.resize(map_points * map_points)
	for z in map_points:
		for x in map_points:
			var wx := (float(x) - float(map_points - 1) * 0.5) * cell_size
			var wz := (float(z) - float(map_points - 1) * 0.5) * cell_size
			var n := _noise.get_noise_2d(wx, wz) * 0.5 + 0.5
			_heights[z * map_points + x] = n * amplitude - amplitude * 0.5
	for i in smooth_passes:
		_relax()
	_zone_rough_pass()
	_carve_ponds()
	_min_height = _heights[0]
	for h in _heights:
		_min_height = minf(_min_height, h)


## The zone + roughness height pass (#267 fast path): the same math
## as zone_height_at() + _rough_at(), in the same order, but with the
## per-zone/ramp data precomputed into flat arrays once and the band
## computation inlined behind a squared-distance cull. The reference
## functions above stay the readable spec (the test driver calls
## zone_height_at directly); this pass must stay bit-identical to
## them — the #267 heights-hash probe covers Standard, the editor
## test map, and ellipse/ramp terrains.
func _zone_rough_pass() -> void:
	var zcx: Array = []
	var zcz: Array = []
	var zr: Array = []
	var zrz: Array = []
	var zmin_r: Array = []
	var zh: Array = []
	var zp1: Array = []
	var zp2: Array = []
	var zbound_sq: Array = []
	var zhas_rz: Array = []
	for zn in zones:
		var c: Vector2 = zn["center"]
		var r := float(zn["radius"])
		var rz := float(zn.get("radius_z", r))
		zcx.append(c.x)
		zcz.append(c.y)
		zr.append(r)
		zrz.append(rz)
		zmin_r.append(minf(r, rz))
		zh.append(float(zn["height"]))
		zp1.append(float(zn["phase1"]))
		zp2.append(float(zn["phase2"]))
		var bound := 1.26 * maxf(r, rz) * (1.0 + edge_falloff / minf(r, rz))
		zbound_sq.append(bound * bound)
		zhas_rz.append(zn.has("radius_z"))
	var rbx: Array = []
	var rbz: Array = []
	var rdx: Array = []
	var rdz: Array = []
	var rlen: Array = []
	var rhalf_w: Array = []
	var rh0: Array = []
	var rh1: Array = []
	for rp in ramps:
		var b: Vector2 = rp["base"]
		var d: Vector2 = rp["dir"]
		rbx.append(b.x)
		rbz.append(b.y)
		rdx.append(d.x)
		rdz.append(d.y)
		rlen.append(float(rp["length"]))
		rhalf_w.append(float(rp["width"]) * 0.5)
		rh0.append(float(rp["h0"]))
		rh1.append(float(rp["h1"]))
	var ef := edge_falloff
	var nz := zcx.size()
	var nr := rbx.size()
	for z in map_points:
		for x in map_points:
			var wx := (float(x) - float(map_points - 1) * 0.5) * cell_size
			var wz := (float(z) - float(map_points - 1) * 0.5) * cell_size
			var best := 0.0
			var scale := 1.0
			for zi in nz:
				var dx := wx - float(zcx[zi])
				var dz := wz - float(zcz[zi])
				if dx * dx + dz * dz > float(zbound_sq[zi]):
					continue
				var ang := atan2(dz, dx)
				var w := 1.0 \
					+ 0.16 * sin(3.0 * ang + float(zp1[zi])) \
					+ 0.10 * sin(5.0 * ang + float(zp2[zi]))
				var band: float
				if bool(zhas_rz[zi]):
					var rx := float(zr[zi]) * w
					var rz := float(zrz[zi]) * w
					var q := sqrt((dx / rx) * (dx / rx) \
						+ (dz / rz) * (dz / rz))
					band = (1.0 - q) * float(zmin_r[zi])
				else:
					band = float(zr[zi]) * w - sqrt(dx * dx + dz * dz)
				best = maxf(best, float(zh[zi]) \
					* smoothstep(-ef, ef, band))
				var t := clampf((band + ef) / (2.0 * ef), 0.0, 1.0)
				scale = minf(scale, 1.0 - 0.8 * (4.0 * t * (1.0 - t)))
			for ri in nr:
				var rx2 := wx - float(rbx[ri])
				var rz2 := wz - float(rbz[ri])
				var s := rx2 * float(rdx[ri]) + rz2 * float(rdz[ri])
				var lat := rx2 * -float(rdz[ri]) + rz2 * float(rdx[ri])
				var len := float(rlen[ri])
				if s < -1.5 or s > len + 1.5:
					continue
				var m_lat := 1.0 - smoothstep(float(rhalf_w[ri]) - 1.0,
					float(rhalf_w[ri]) + 1.0, absf(lat))
				if m_lat <= 0.0:
					continue
				var m_end := smoothstep(-1.5, 1.5, s) \
					* (1.0 - smoothstep(len - 1.5, len + 1.5, s))
				var u := clampf(s / len, 0.0, 1.0)
				var rh := lerpf(float(rh0[ri]), float(rh1[ri]),
					u * u * (3.0 - 2.0 * u))
				best = lerpf(best, rh, m_lat * m_end)
				scale = minf(scale, 1.0 - 0.9 * m_lat * m_end)
			_heights[z * map_points + x] += best \
				+ _rough_noise.get_noise_2d(wx, wz) * rough_amplitude * scale


## The scene half of generate(): mesh, collision, water. Main thread
## only (creates nodes). The editor's threaded rebuild calls
## _compute_mesh_arrays() on the worker and commits via
## _commit_mesh_arrays() here on swap (#267).
func build_visuals() -> void:
	_build_mesh()
	_build_collision()
	_build_water()


## Tier palette: grass on the flats (slightly drier with altitude),
## dirt shoulders on moderate slopes, rock on the steep edge bands.
func _vertex_color(h: float, slope: float) -> Color:
	if h < water_level:
		return tint_bed
	if slope > 0.85:
		return tint_high
	var t := clampf(h / 7.0, 0.0, 1.0)
	var c := tint_low.lerp(tint_mid, t * 0.5)
	if slope > 0.4:
		c = c.lerp(tint_high, clampf((slope - 0.4) / 0.45, 0.0, 1.0) * 0.55)
	return c
