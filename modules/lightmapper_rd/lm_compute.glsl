#[versions]

primary = "#define MODE_DIRECT_LIGHT";
secondary = "#define MODE_BOUNCE_LIGHT";
dilate = "#define MODE_DILATE";
unocclude = "#define MODE_UNOCCLUDE";
light_probes = "#define MODE_LIGHT_PROBES";
denoise = "#define MODE_DENOISE";
pack_coeffs = "#define MODE_PACK_L1_COEFFS";
// <ELIM> Emitter-arc layers: compose and dilate.
pack_arcs = "#define MODE_PACK_EMITTER_ARCS";
decode_mask = "#define MODE_DECODE_MASK";
mark_stand_ins = "#define MODE_MARK_STAND_INS";
// </ELIM>

#[compute]

#version 450

#VERSION_DEFINES

#extension GL_EXT_samplerless_texture_functions : enable

// One 2D local group focusing in one layer at a time, though all
// in parallel (no barriers) makes more sense than a 3D local group
// as this can take more advantage of the cache for each group.

#ifdef MODE_LIGHT_PROBES

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

#else

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

#endif

#include "lm_common_inc.glsl"

#ifdef MODE_LIGHT_PROBES

layout(set = 1, binding = 0, std430) restrict buffer LightProbeData {
	vec4 data[];
}
light_probes;

layout(set = 1, binding = 1) uniform texture2DArray source_light;
layout(set = 1, binding = 2) uniform texture2D environment;
#endif

#ifdef MODE_UNOCCLUDE

layout(rgba32f, set = 1, binding = 0) uniform restrict image2DArray position;
layout(rgba32f, set = 1, binding = 1) uniform restrict image2DArray unocclude;

#endif

#if defined(MODE_DIRECT_LIGHT) || defined(MODE_BOUNCE_LIGHT)

// <ELIM> Not `writeonly`: the direct pass read-modify-writes this image across
// light batches (TDR guard).
// layout(rgba16f, set = 1, binding = 0) uniform restrict writeonly image2DArray dest_light;
layout(rgba16f, set = 1, binding = 0) uniform restrict image2DArray dest_light;
// </ELIM>
layout(set = 1, binding = 1) uniform texture2DArray source_light;
layout(set = 1, binding = 2) uniform texture2DArray source_position;
layout(set = 1, binding = 3) uniform texture2DArray source_normal;
layout(rgba16f, set = 1, binding = 4) uniform restrict image2DArray accum_light;

#endif

#if defined(MODE_DIRECT_LIGHT) && defined(USE_SHADOWMASK)
// <ELIM> Dropped `writeonly`: read-modify-write (max) to accumulate the
// directional shadowmask across light batches (TDR guard).
// layout(rgba8, set = 1, binding = 5) uniform restrict writeonly image2DArray shadowmask;
layout(rgba8, set = 1, binding = 5) uniform restrict image2DArray shadowmask;
// </ELIM>
#elif defined(MODE_BOUNCE_LIGHT)
layout(set = 1, binding = 5) uniform texture2D environment;
#endif

// <ELIM> Sky visibility: the cosine-weighted fraction of a texel's hemisphere that
// sees the sky (a Q3 sky face, or nothing at all). Encoded like the shadowmask.
#if defined(MODE_BOUNCE_LIGHT) && defined(USE_SKY_VISIBILITY)
layout(rgba8, set = 1, binding = 6) uniform restrict image2DArray sky_visibility;
#endif
// </ELIM>

// <ELIM> Emitter arcs, read-modify-written across light batches like the shadowmask:
// arc_a = (A.xy hemi-octahedral, half-width, 1 + log runner-up intensity, negative for a stand-in sample;
//          0 = texel not processed),
// arc_b = (B.xy hemi-octahedral, log intensity, log intensity = selection key).
#if defined(MODE_DIRECT_LIGHT) && defined(USE_EMITTER_ARCS)
layout(rgba16f, set = 1, binding = 6) uniform restrict image2DArray emitter_arc_a;
layout(rgba16f, set = 1, binding = 7) uniform restrict image2DArray emitter_arc_b;
#endif

// Packs the shipped layers: (A.xy, half-width, sun visibility) and
// (B.xy, runner-up ratio, log intensity), dilated into the chart gutters. The
// runner-up ratio is the second strongest fixture's specular intensity over the
// winner's: 0 where one light dominates, 1 where the choice of light is a tie.
#ifdef MODE_PACK_EMITTER_ARCS
layout(rgba8, set = 1, binding = 0) uniform restrict writeonly image2DArray dest_arc_a;
layout(rgba8, set = 1, binding = 1) uniform restrict writeonly image2DArray dest_arc_b;
layout(set = 1, binding = 2) uniform texture2DArray source_arc_a;
layout(set = 1, binding = 3) uniform texture2DArray source_arc_b;
layout(set = 1, binding = 4) uniform texture2DArray source_shadowmask;
#endif
// </ELIM>

// <ELIM> Light-surface brightness caps: each capped class's luminance per texel,
// read-modify-written across light batches like the shadowmask.
#if defined(MODE_DIRECT_LIGHT) && defined(USE_LIGHT_CAP)
layout(rgba16f, set = 1, binding = 8) uniform restrict image2DArray light_cap_luma;
#endif
// </ELIM>

// <ELIM> Light steps (Lightmapper::light_steps_path): each kind of light's share of the
// direct and bounced light, beside the light itself, which they leave alone. A group has
// LIGHT_GROUP_SLICES layers. LIGHT_GROUP_BOUNCE_FIRST is the first group of the light that
// bounces see: 0 when it is the light the lightmap shows. Values must match
// LightmapperRD::LightGroup.
#ifdef USE_LIGHT_GROUPS
#define LIGHT_GROUP_SUN 0
#define LIGHT_GROUP_POINTS 1
#define LIGHT_GROUP_AREAS 2
#define LIGHT_GROUP_DIRECT_COUNT 3
#define LIGHT_GROUP_SKY 3
#define LIGHT_GROUP_INDIRECT_COUNT 4

#ifdef MODE_DIRECT_LIGHT
layout(rgba16f, set = 1, binding = 9) uniform restrict image2DArray direct_groups;
#endif

#ifdef MODE_BOUNCE_LIGHT
#define TRACK_BOUNCED_GROUPS
layout(set = 1, binding = 7) uniform texture2DArray source_direct_groups;
layout(rgba16f, set = 1, binding = 8) uniform restrict image2DArray indirect_groups;

// What this texel's rays brought in, by the light it came from.
vec3 bounced_groups[LIGHT_GROUP_INDIRECT_COUNT];
#endif
#endif
// </ELIM>

// <ELIM> Emitter-arc log encoding, shared by the direct pass and the pack pass.
#if (defined(MODE_DIRECT_LIGHT) && defined(USE_EMITTER_ARCS)) || defined(MODE_PACK_EMITTER_ARCS)
const float ARC_LOG_MIN = -10.0;
const float ARC_LOG_RANGE = 20.0;

// log2 over [ARC_LOG_MIN, ARC_LOG_MIN + ARC_LOG_RANGE]; 0 means no light.
float arc_encode_log(float p_value) {
	if (p_value <= exp2(ARC_LOG_MIN)) {
		return 0.0;
	}
	return clamp((log2(p_value) - ARC_LOG_MIN) / ARC_LOG_RANGE, 1.0 / 255.0, 1.0);
}

float arc_decode_log(float p_enc) {
	if (p_enc <= 0.0) {
		return 0.0;
	}
	return exp2(p_enc * ARC_LOG_RANGE + ARC_LOG_MIN);
}
#endif
// </ELIM>

// <ELIM>
#ifdef MODE_DECODE_MASK
layout(rgba8, set = 1, binding = 0) uniform restrict image2DArray mask_image;
#endif

#ifdef MODE_MARK_STAND_INS
layout(rgba16f, set = 1, binding = 0) uniform restrict image2DArray light_image;
#ifdef USE_SHADOWMASK
layout(rgba8, set = 1, binding = 1) uniform restrict image2DArray shadowmask_image;
#endif
#ifdef USE_SKY_VISIBILITY
layout(rgba8, set = 1, binding = 2) uniform restrict image2DArray sky_visibility_image;
#endif
#ifdef USE_EMITTER_ARCS
layout(rgba16f, set = 1, binding = 3) uniform restrict image2DArray emitter_arc_a_image;
#endif
layout(set = 1, binding = 4) uniform texture2DArray source_position;
layout(set = 1, binding = 5) uniform texture2DArray source_normal;
#endif

// The RGBA8 masks accumulate over batches and passes, and an 8-bit value would lose
// up to half a step in each. Until MODE_DECODE_MASK, .g + .b hold the mask as 16-bit
// fixed point (high byte, low byte, in units of 1/255). Alpha says what the texel
// holds: 1 for proper samples, STAND_IN_MASK_ALPHA for stand-ins (see is_stand_in).
const float STAND_IN_MASK_ALPHA = 0.25;

float mask_decode(vec4 p_texel) {
	return (round(p_texel.g * 255.0) + p_texel.b) / 255.0;
}

vec4 mask_encode(float p_mask, float p_sample_count) {
	const float scaled = p_mask * 255.0;
	const float high = min(floor(scaled), 255.0);
	return vec4(0.0, high / 255.0, scaled - high, p_sample_count < 0.0 ? STAND_IN_MASK_ALPHA : 1.0);
}
// </ELIM>

#if defined(MODE_DILATE) || defined(MODE_DENOISE) || defined(MODE_PACK_L1_COEFFS)
layout(rgba16f, set = 1, binding = 0) uniform restrict writeonly image2DArray dest_light;
layout(set = 1, binding = 1) uniform texture2DArray source_light;
#endif

#ifdef MODE_DENOISE
layout(set = 1, binding = 2) uniform texture2DArray source_normal;
layout(set = 1, binding = 3) uniform texture2DArray unocclude_mask;
layout(set = 1, binding = 4) uniform DenoiseParams {
	float spatial_bandwidth;
	float light_bandwidth;
	float albedo_bandwidth;
	float normal_bandwidth;

	int half_search_window;
	float filter_strength;
	uint slice_count;
}
denoise_params;
#endif

layout(push_constant, std430) uniform Params {
	uint atlas_slice;
	uint ray_count;
	uint ray_from;
	uint ray_to;

	// <ELIM> The direct pass's light batch [light_from, light_to) (TDR guard); must
	// match PushConstant in lightmapper_rd.h.
	uint light_from;
	uint light_to;
	// </ELIM>

	ivec2 region_ofs;
	uint probe_count;
	uint denoiser_range;

	// <ELIM> Visibility rays per texel for analytic area-poly surface lights. The
	// block must stay 48 bytes, matching sizeof(PushConstant) in lightmapper_rd.h.
	uint surface_light_vis_rays;
	uint jitter_pass;
	// </ELIM>
}
params;

//check it, but also return distance and barycentric coords (for uv lookup)
bool ray_hits_triangle(vec3 from, vec3 dir, float max_dist, vec3 p0, vec3 p1, vec3 p2, out float r_distance, out vec3 r_barycentric) {
	const float EPSILON = 0.00001;
	const vec3 e0 = p1 - p0;
	const vec3 e1 = p0 - p2;
	vec3 triangle_normal = cross(e1, e0);

	float n_dot_dir = dot(triangle_normal, dir);

	if (abs(n_dot_dir) < EPSILON) {
		return false;
	}

	const vec3 e2 = (p0 - from) / n_dot_dir;
	const vec3 i = cross(dir, e2);

	r_barycentric.y = dot(i, e1);
	r_barycentric.z = dot(i, e0);
	r_barycentric.x = 1.0 - (r_barycentric.z + r_barycentric.y);
	r_distance = dot(triangle_normal, e2);

	return (r_distance > bake_params.bias) && (r_distance < max_dist) && all(greaterThanEqual(r_barycentric, vec3(0.0)));
}

const uint RAY_MISS = 0;
const uint RAY_FRONT = 1;
const uint RAY_BACK = 2;
const uint RAY_ANY = 3;

bool ray_box_test(vec3 p_from, vec3 p_inv_dir, vec3 p_box_min, vec3 p_box_max) {
	vec3 t0 = (p_box_min - p_from) * p_inv_dir;
	vec3 t1 = (p_box_max - p_from) * p_inv_dir;
	vec3 tmin = min(t0, t1), tmax = max(t0, t1);
	return max(tmin.x, max(tmin.y, tmin.z)) <= min(tmax.x, min(tmax.y, tmax.z));
}

#if CLUSTER_SIZE > 32
#define CLUSTER_TRIANGLE_ITERATION
#endif

// <ELIM> p_skip_sky: a directional-sun shadow ray treats a Q3 sky face as reached
// light (the sun seen through the aperture) rather than an occluder.
// uint trace_ray(vec3 p_from, vec3 p_to, bool p_any_hit, out float r_distance, out vec3 r_normal, out uint r_triangle, out vec3 r_barycentric) {
uint trace_ray(vec3 p_from, vec3 p_to, bool p_any_hit, bool p_skip_sky, out float r_distance, out vec3 r_normal, out uint r_triangle, out vec3 r_barycentric) {
// </ELIM>
	// World coordinates.
	vec3 rel = p_to - p_from;
	float rel_len = length(rel);
	vec3 dir = normalize(rel);
	vec3 inv_dir = 1.0 / dir;

	// Cell coordinates.
	vec3 from_cell = (p_from - bake_params.to_cell_offset) * bake_params.to_cell_size;
	vec3 to_cell = (p_to - bake_params.to_cell_offset) * bake_params.to_cell_size;

	// Prepare DDA.
	vec3 rel_cell = to_cell - from_cell;
	ivec3 icell = ivec3(from_cell);
	ivec3 iendcell = ivec3(to_cell);
	vec3 dir_cell = normalize(rel_cell);
	vec3 delta = min(abs(1.0 / dir_cell), bake_params.grid_size); // Use bake_params.grid_size as max to prevent infinity values.
	ivec3 step = ivec3(sign(rel_cell));
	const vec3 init_next_cell = vec3(icell) + max(vec3(0), sign(step));
	vec3 t_max = mix(vec3(0), (init_next_cell - from_cell) / dir_cell, notEqual(step, vec3(0))); // Distance to next boundary.

	uint iters = 0;
	while (all(greaterThanEqual(icell, ivec3(0))) && all(lessThan(icell, ivec3(bake_params.grid_size))) && (iters < 1000)) {
		uvec2 cell_data = texelFetch(grid, icell, 0).xy;
		uint triangle_count = cell_data.x;
		if (triangle_count > 0) {
			uint hit = RAY_MISS;
			float best_distance = 1e20;
			// <ELIM> Whether the current closest hit is a Q3 sky face. Lets a
			// directional-sun shadow query (p_skip_sky) treat "closest thing toward
			// the sun is a sky aperture" as reached-light instead of an occluder.
			bool best_is_sky = false;
			// </ELIM>
			uint cluster_start = cluster_indices.data[cell_data.y * 2];
			uint cell_triangle_start = cluster_indices.data[cell_data.y * 2 + 1];
			uint cluster_count = (triangle_count + CLUSTER_SIZE - 1) / CLUSTER_SIZE;
			uint cluster_base_index = 0;
			while (cluster_base_index < cluster_count) {
				// To minimize divergence, all Ray-AABB tests on the clusters contained in the cell are performed
				// before checking against the triangles. We do this 32 clusters at a time and store the intersected
				// clusters on each bit of the 32-bit integer.
				uint cluster_test_count = min(32, cluster_count - cluster_base_index);
				uint cluster_hits = 0;
				for (uint i = 0; i < cluster_test_count; i++) {
					uint cluster_index = cluster_start + cluster_base_index + i;
					ClusterAABB cluster_aabb = cluster_aabbs.data[cluster_index];
					if (ray_box_test(p_from, inv_dir, cluster_aabb.min_bounds, cluster_aabb.max_bounds)) {
						cluster_hits |= (1 << i);
					}
				}

				// Check the triangles in any of the clusters that were intersected by toggling off the bits in the
				// 32-bit integer counter until no bits are left.
				while (cluster_hits > 0) {
					uint cluster_index = findLSB(cluster_hits);
					cluster_hits &= ~(1 << cluster_index);
					cluster_index += cluster_base_index;

					// Do the same divergence execution trick with triangles as well.
					uint triangle_base_index = 0;
#ifdef CLUSTER_TRIANGLE_ITERATION
					while (triangle_base_index < triangle_count)
#endif
					{
						uint triangle_start_index = cell_triangle_start + cluster_index * CLUSTER_SIZE + triangle_base_index;
						uint triangle_test_count = min(CLUSTER_SIZE, triangle_count - triangle_base_index);
						uint triangle_hits = 0;
						for (uint i = 0; i < triangle_test_count; i++) {
							uint triangle_index = triangle_indices.data[triangle_start_index + i];
							if (ray_box_test(p_from, inv_dir, triangles.data[triangle_index].min_bounds, triangles.data[triangle_index].max_bounds)) {
								triangle_hits |= (1 << i);
							}
						}

						while (triangle_hits > 0) {
							uint cluster_triangle_index = findLSB(triangle_hits);
							triangle_hits &= ~(1 << cluster_triangle_index);
							cluster_triangle_index += triangle_start_index;

							uint triangle_index = triangle_indices.data[cluster_triangle_index];
							Triangle triangle = triangles.data[triangle_index];

							// <ELIM> For a sun shadow query (p_skip_sky) a sky face is reached
							// light, not an occluder, but a nearer solid face still shadows. So
							// it competes in the closest-hit search, is tagged (best_is_sky),
							// and "closest hit == sky" becomes a miss after the cell. Any-hit
							// queries still skip sky so it never counts as an occluder.
							bool tri_is_sky = p_skip_sky && (triangle.surface_flags & SURFACE_FLAG_SKY) != 0u;
							if (tri_is_sky && p_any_hit) {
								continue;
							}
							// </ELIM>

							// Gather the triangle vertex positions.
							vec3 vtx0 = vertices.data[triangle.indices.x].position;
							vec3 vtx1 = vertices.data[triangle.indices.y].position;
							vec3 vtx2 = vertices.data[triangle.indices.z].position;
							vec3 normal = -normalize(cross((vtx0 - vtx1), (vtx0 - vtx2)));
							bool backface = dot(normal, dir) >= 0.0;
							float distance;
							vec3 barycentric;
							if (ray_hits_triangle(p_from, dir, rel_len, vtx0, vtx1, vtx2, distance, barycentric)) {
								if (p_any_hit) {
									// Return early if any hit was requested.
									return RAY_ANY;
								}
								vec3 position = p_from + dir * distance;
								// <ELIM> Clamp the hit cell into the grid. Faces lying exactly on
								// the scene AABB's max planes (every map's outer shell) compute a
								// hit_cell of grid_size - outside the grid, never equal to any
								// traversal cell - so upstream silently ignores ALL hits on them
								// and rays escape through the map's roof/outer walls.
								ivec3 hit_cell = clamp(ivec3((position - bake_params.to_cell_offset) * bake_params.to_cell_size), ivec3(0), ivec3(bake_params.grid_size) - ivec3(1));
								if (icell != hit_cell) {
									// </ELIM>
									// It's possible for the ray to hit a triangle in a position outside the bounds of the cell
									// if it's large enough to cover multiple ones. The hit must be ignored if this is the case.
									continue;
								}

								if (!backface) {
									// The case of meshes having both a front and back face in the same plane is more common than
									// expected, so if this is a front-face, bias it closer to the ray origin, so it always wins
									// over the back-face.
									distance = max(bake_params.bias, distance - bake_params.bias);
								}

								if (distance < best_distance) {
									switch (triangle.cull_mode) {
										case CULL_DISABLED:
											backface = false;
											break;
										case CULL_FRONT:
											backface = !backface;
											break;
										case CULL_BACK: // Default behavior.
											break;
									}

									hit = backface ? RAY_BACK : RAY_FRONT;
									best_distance = distance;
									// <ELIM> Is this closest-so-far hit a sky aperture?
									// (registers regardless of the sky face's facing  -
									// ray_hits_triangle / the cull_mode switch never discard
									// the hit, so sky orientation does not matter.)
									best_is_sky = tri_is_sky;
									// </ELIM>
									r_distance = distance;
									r_normal = normal;
									r_triangle = triangle_index;
									r_barycentric = barycentric;
								}
							}
						}

#ifdef CLUSTER_TRIANGLE_ITERATION
						triangle_base_index += CLUSTER_SIZE;
#endif
					}
				}

				cluster_base_index += 32;
			}

			if (hit != RAY_MISS) {
				// <ELIM> Directional sun through a sky aperture: if the closest hit
				// toward the sun is a sky face, the texel sees the sun -> reached-light
				// (RAY_MISS = not occluded). best_is_sky is only ever set true under
				// p_skip_sky, so omni/spot/bounce/any-hit queries are unaffected.
				if (best_is_sky) {
					return RAY_MISS;
				}
				// </ELIM>
				return hit;
			}
		}

		if (icell == iendcell) {
			break;
		}

		// There should be only one axis updated at a time for DDA to work properly.
		if (t_max.x < t_max.y && t_max.x < t_max.z) {
			icell.x += step.x;
			t_max.x += delta.x;
		} else if (t_max.y < t_max.z) {
			icell.y += step.y;
			t_max.y += delta.y;
		} else {
			icell.z += step.z;
			t_max.z += delta.z;
		}
		iters++;
	}

	return RAY_MISS;
}

uint trace_ray_closest_hit_triangle(vec3 p_from, vec3 p_to, out uint r_triangle, out vec3 r_barycentric) {
	float distance;
	vec3 normal;
	// <ELIM> skip-sky arg (false: not a sun shadow ray).
	// return trace_ray(p_from, p_to, false, distance, normal, r_triangle, r_barycentric);
	return trace_ray(p_from, p_to, false, false, distance, normal, r_triangle, r_barycentric);
	// </ELIM>
}

// <ELIM> Added p_skip_sky (forwarded to trace_ray) for sky-aware sun shadows.
// uint trace_ray_closest_hit_triangle_albedo_alpha(vec3 p_from, vec3 p_to, out vec4 albedo_alpha, out vec3 hit_position) {
uint trace_ray_closest_hit_triangle_albedo_alpha(vec3 p_from, vec3 p_to, bool p_skip_sky, out vec4 albedo_alpha, out vec3 hit_position) {
// </ELIM>
	float distance;
	vec3 normal;
	uint tidx;
	vec3 barycentric;

	// <ELIM> forward p_skip_sky.
	// uint ret = trace_ray(p_from, p_to, false, distance, normal, tidx, barycentric);
	uint ret = trace_ray(p_from, p_to, false, p_skip_sky, distance, normal, tidx, barycentric);
	// </ELIM>
	if (ret != RAY_MISS) {
		Vertex vert0 = vertices.data[triangles.data[tidx].indices.x];
		Vertex vert1 = vertices.data[triangles.data[tidx].indices.y];
		Vertex vert2 = vertices.data[triangles.data[tidx].indices.z];

		// <ELIM> Trace-only faces own no atlas chart (their sentinel slice is out of
		// range for the albedo atlas), so they resolve here to opaque black. Sun
		// shadows already skip sky via p_skip_sky; omni/spot treat sky as opaque.
		{
			uint trace_only_flags = triangles.data[tidx].surface_flags;
			if ((trace_only_flags & SURFACE_FLAG_TRACE_ONLY) != 0u) {
				albedo_alpha = vec4(0.0, 0.0, 0.0, 1.0);
				hit_position = barycentric.x * vert0.position + barycentric.y * vert1.position + barycentric.z * vert2.position;
				return ret;
			}
		}
		// </ELIM>

		vec3 uvw = vec3(barycentric.x * vert0.uv + barycentric.y * vert1.uv + barycentric.z * vert2.uv, float(triangles.data[tidx].slice));

		albedo_alpha = textureLod(sampler2DArray(albedo_tex, linear_sampler), uvw, 0);
		// <ELIM> TURNT bakes no transparent surfaces, so every hit is opaque. A hit
		// near a chart edge would otherwise mix the gutter's alpha 0 into the sample,
		// and with meter-wide texels the sun shines through a band at every seam.
		albedo_alpha.a = 1.0;
		// </ELIM>
		hit_position = barycentric.x * vert0.position + barycentric.y * vert1.position + barycentric.z * vert2.position;
	}

	return ret;
}

uint trace_ray_closest_hit_distance(vec3 p_from, vec3 p_to, out float r_distance, out vec3 r_normal) {
	uint triangle;
	vec3 barycentric;
	// <ELIM> skip-sky arg (false).
	// return trace_ray(p_from, p_to, false, r_distance, r_normal, triangle, barycentric);
	return trace_ray(p_from, p_to, false, false, r_distance, r_normal, triangle, barycentric);
	// </ELIM>
}

uint trace_ray_any_hit(vec3 p_from, vec3 p_to) {
	float distance;
	vec3 normal;
	uint triangle;
	vec3 barycentric;
	// <ELIM> skip-sky arg (false).
	// return trace_ray(p_from, p_to, true, distance, normal, triangle, barycentric);
	return trace_ray(p_from, p_to, true, false, distance, normal, triangle, barycentric);
	// </ELIM>
}

// https://www.reedbeta.com/blog/hash-functions-for-gpu-rendering/
uint hash(uint value) {
	uint state = value * 747796405u + 2891336453u;
	uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
	return (word >> 22u) ^ word;
}

uint random_seed(ivec3 seed) {
	return hash(seed.x ^ hash(seed.y ^ hash(seed.z)));
}

// <ELIM> Gives each jittered pass its own noise. The first pass keeps the seed.
uint jitter_seed(uint p_seed) {
	return params.jitter_pass == 0u ? p_seed : hash(p_seed ^ (params.jitter_pass * 0x9E3779B9u));
}
// </ELIM>

// generates a random value in range [0.0, 1.0)
float randomize(inout uint value) {
	value = hash(value);
	return float(value / 4294967296.0);
}

// <ELIM> The light accumulators are RGBA16F and are read-modify-written once per
// batch. The store's float->half conversion truncates, so each batch lost part of
// an ulp and the bake darkened with the batch count, which follows GPU speed.
// Stochastic rounding picks one of the two halves around v with the probability
// that makes the expected stored value exactly v, at any batch count.

// The half next to bit pattern p_h toward larger (or smaller) values.
uint lm_half_step(uint p_h, bool p_larger) {
	const bool negative = (p_h & 0x8000u) != 0u;
	if (p_larger != negative) {
		return p_h + 1u;
	}
	if ((p_h & 0x7FFFu) == 0u) {
		return (p_h ^ 0x8000u) | 1u; // Across zero.
	}
	return p_h - 1u;
}

float lm_round_half(float p_v, float p_u) {
	const uint h = packHalf2x16(vec2(p_v, 0.0)) & 0xFFFFu;
	const float a = unpackHalf2x16(h).x;
	if (a == p_v || isinf(a) || isnan(a)) {
		return a;
	}
	const float b = unpackHalf2x16(lm_half_step(h, p_v > a)).x;
	return p_u < (p_v - a) / (b - a) ? b : a;
}

// p_v.rgb rounded for an RGBA16F store, alpha kept. p_seed must differ per texel
// and per store, so rounding errors do not correlate across batches.
vec4 lm_round_half_rgb(vec4 p_v, uint p_seed) {
	return vec4(lm_round_half(p_v.r, randomize(p_seed)), lm_round_half(p_v.g, randomize(p_seed)), lm_round_half(p_v.b, randomize(p_seed)), p_v.a);
}
// </ELIM>

const float PI = 3.14159265f;

// http://www.realtimerendering.com/raytracinggems/unofficial_RayTracingGems_v1.4.pdf (chapter 15)
vec3 generate_hemisphere_cosine_weighted_direction(inout uint noise) {
	float noise1 = randomize(noise);
	float noise2 = randomize(noise) * 2.0 * PI;

	return vec3(sqrt(noise1) * cos(noise2), sqrt(noise1) * sin(noise2), sqrt(1.0 - noise1));
}

// Distribution generation adapted from "Generating uniformly distributed numbers on a sphere"
// <http://corysimon.github.io/articles/uniformdistn-on-sphere/>
vec3 generate_sphere_uniform_direction(inout uint noise) {
	float theta = 2.0 * PI * randomize(noise);
	float phi = acos(1.0 - 2.0 * randomize(noise));
	return vec3(sin(phi) * cos(theta), sin(phi) * sin(theta), cos(phi));
}

// <ELIM> Evenly spread points: every texel takes one low-discrepancy sequence (R2), moved
// by an offset of its own, and goes on with it from pass to pass.
vec2 even_point(uvec2 p_offset, uint p_index) {
	const uvec2 R2_STEP = uvec2(3242174889u, 2447445414u); // 2^32 over the plastic number, and over its square.
	return min(vec2(p_offset + p_index * R2_STEP) / 4294967296.0, vec2(0.99999994));
}

uvec2 even_offset(uint p_seed) {
	const uint first = hash(p_seed);
	return uvec2(first, hash(first));
}

// Where the light trace_direct_light is asked for next starts in the sequence of even_point.
uvec2 area_light_offset = uvec2(0u);

// 0 to 1, spread evenly over the passes.
float pass_offset(uint p_seed) {
	return fract(float(p_seed >> 8u) / 16777216.0 + float(params.jitter_pass) * 0.6180339887);
}

vec3 cosine_ray_dir(vec3 p_normal, vec2 p_point) {
	const vec3 v0 = abs(p_normal.z) < 0.999 ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
	const vec3 tangent = normalize(cross(v0, p_normal));
	const vec3 bitangent = normalize(cross(tangent, p_normal));
	const float radius = sqrt(p_point.x);
	const float angle = p_point.y * 2.0 * PI;
	return mat3(tangent, bitangent, p_normal) * vec3(radius * cos(angle), radius * sin(angle), sqrt(1.0 - p_point.x));
}
// </ELIM>

vec3 generate_ray_dir_from_normal(vec3 normal, inout uint noise) {
	vec3 v0 = abs(normal.z) < 0.999 ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
	vec3 tangent = normalize(cross(v0, normal));
	vec3 bitangent = normalize(cross(tangent, normal));
	mat3 normal_mat = mat3(tangent, bitangent, normal);
	return normal_mat * generate_hemisphere_cosine_weighted_direction(noise);
}

#if defined(MODE_DIRECT_LIGHT) || defined(MODE_BOUNCE_LIGHT) || defined(MODE_LIGHT_PROBES)

float get_omni_attenuation(float distance, float inv_range, float decay) {
	float nd = distance * inv_range;
	nd *= nd;
	nd *= nd; // nd^4
	nd = max(1.0 - nd, 0.0);
	nd *= nd; // nd^2
	return nd * pow(max(distance, 0.0001), -decay);
}

// <ELIM> Injected by LightmapperRD (SHADOW_AA_SAMPLES), which also costs dispatches by it.
// const int AA_SAMPLES = 16;
const int AA_SAMPLES = LM_AA_SAMPLES;
// </ELIM>

const vec2 halton_map[AA_SAMPLES] = vec2[](
		vec2(0.5, 0.33333333),
		vec2(0.25, 0.66666667),
		vec2(0.75, 0.11111111),
		vec2(0.125, 0.44444444),
		vec2(0.625, 0.77777778),
		vec2(0.375, 0.22222222),
		vec2(0.875, 0.55555556),
		vec2(0.0625, 0.88888889),
		vec2(0.5625, 0.03703704),
		vec2(0.3125, 0.37037037),
		vec2(0.8125, 0.7037037),
		vec2(0.1875, 0.14814815),
		vec2(0.6875, 0.48148148),
		vec2(0.4375, 0.81481481),
		vec2(0.9375, 0.25925926),
		vec2(0.03125, 0.59259259));

vec2 get_vogel_disk(float p_i, float p_rotation, float p_sample_count_sqrt) {
	const float golden_angle = 2.4;

	float r = sqrt(p_i + 0.5) / p_sample_count_sqrt;
	float theta = p_i * golden_angle + p_rotation;

	return vec2(cos(theta), sin(theta)) * r;
}

// <ELIM> Scalar transmittance + transparent-surface tint along origin->target,
// replicating the punctual soft-shadow transparency-loop semantics (see the
// loops in trace_direct_light): 1.0 = fully visible, 0.0 = blocked; a
// transparent hit multiplies the scalar by (1 - alpha) and tints r_color, an
// opaque hit zeroes it. r_color starts at the light colour and carries tint
// ONLY - the scalar carries all transmittance, exactly like penumbra vs
// penumbra_color in the punctual paths.
float trace_shadow_transmittance(vec3 p_origin, vec3 p_target, bool p_skip_sky, vec3 p_light_color, out vec3 r_color) {
	const float EPSILON = 0.00001;
	float transmittance = 0.0;
	r_color = p_light_color;
	bool did_hit = false;
	vec3 dir = normalize(p_target - p_origin);
	vec3 origin = p_origin;
	for (uint iter = 0u; iter < bake_params.transparency_rays; iter++) {
		vec4 hit_albedo = vec4(1.0);
		vec3 hit_position;
		uint ret = trace_ray_closest_hit_triangle_albedo_alpha(origin + dir * bake_params.bias, p_target, p_skip_sky, hit_albedo, hit_position);
		if (ret == RAY_MISS) {
			if (!did_hit) {
				transmittance = 1.0;
			}
			break;
		} else if (ret == RAY_FRONT || ret == RAY_BACK) {
			bool contribute = (ret == RAY_FRONT || !did_hit);
			if (!did_hit) {
				transmittance = 1.0;
				did_hit = true;
			}
			if (contribute) {
				r_color = mix(r_color, r_color * hit_albedo.rgb, hit_albedo.a);
				transmittance *= 1.0 - hit_albedo.a;
			}
			origin = hit_position + dir * bake_params.bias;
			if (transmittance - EPSILON <= 0.0) {
				break;
			}
		}
	}
	return clamp(transmittance, 0.0, 1.0);
}
// </ELIM>

// <ELIM> Horizon-clips one polygon triangle against the receiver tangent plane and
// returns its corners as unit directions from p_position (count < 3: nothing
// above the horizon). Shared by the irradiance and emitter-arc paths.
int surface_light_tri_clip(uint p_base, uint p_tri, vec3 p_position, vec3 p_normal, out vec3 r_clipped[4]) {
	vec3 tv[3] = vec3[](
			poly_verts.data[p_base + p_tri * 3u + 0u].xyz - p_position,
			poly_verts.data[p_base + p_tri * 3u + 1u].xyz - p_position,
			poly_verts.data[p_base + p_tri * 3u + 2u].xyz - p_position);
	// A receiver texel coincident with a polygon vertex would normalize a ~zero
	// vector into NaN and poison the whole sum; dropping the one sliver triangle
	// at exact contact is invisible.
	if (dot(tv[0], tv[0]) < 1e-12 || dot(tv[1], tv[1]) < 1e-12 || dot(tv[2], tv[2]) < 1e-12) {
		return 0;
	}
	// Sutherland-Hodgman clip against the receiver tangent plane
	// dot(p_normal, x) >= 0 (a clipped triangle has at most 4 verts).
	int clipped_count = 0;
	for (int k = 0; k < 3; k++) {
		vec3 va = tv[k];
		vec3 vb = tv[(k + 1) % 3];
		float da = dot(p_normal, va);
		float db = dot(p_normal, vb);
		if (da >= 0.0) {
			r_clipped[clipped_count++] = va;
		}
		if ((da >= 0.0) != (db >= 0.0)) {
			r_clipped[clipped_count++] = mix(va, vb, da / (da - db));
		}
	}
	if (clipped_count < 3) {
		return 0;
	}
	for (int k = 0; k < clipped_count; k++) {
		r_clipped[k] = normalize(r_clipped[k]);
	}
	return clipped_count;
}

// Spherical edge sum over a clipped triangle: the irradiance vector (its dot with
// the receiver normal is the projected solid angle).
vec3 surface_light_edge_sum(vec3 p_clipped[4], int p_count) {
	// CPU packing contract: triangles are wound with their geometric normal ALONG
	// the island normal; for that winding the canonical += edge sum yields an
	// irradiance vector pointing away from the lit side, so accumulate NEGATED
	// (derivation: a downward-facing emitter above a +Z receiver needs its
	// vertices ordered CW-as-seen-from-the-receiver for a positive += sum, which
	// is the reverse winding).
	vec3 e = vec3(0.0);
	for (int k = 0; k < p_count; k++) {
		vec3 va = p_clipped[k];
		vec3 vb = p_clipped[(k + 1) % p_count];
		vec3 cr = cross(va, vb);
		float crl = length(cr);
		if (crl > 1e-7) {
			e -= (0.5 * acos(clamp(dot(va, vb), -1.0, 1.0)) / crl) * cr;
		}
	}
	return e;
}

// One triangle's contribution to the analytic irradiance vector. The visibility
// pass needs each triangle's share separately; it is recomputed, not stored, since
// an island can carry hundreds of triangles and there is no per-triangle scratch.
vec3 surface_light_tri_irradiance(uint p_base, uint p_tri, vec3 p_position, vec3 p_normal) {
	vec3 clipped[4];
	int clipped_count = surface_light_tri_clip(p_base, p_tri, p_position, p_normal, clipped);
	if (clipped_count < 3) {
		return vec3(0.0);
	}
	return surface_light_edge_sum(clipped, clipped_count);
}
// </ELIM>

// <ELIM> Emitter arcs: view-dependent specular from baked emitters.
//
// The direct pass keeps, per texel, the static non-directional light that delivers
// the most irradiance and stores what the runtime needs to shade it as a Karis
// tube light: the light's visible extent as a great-circle arc on the sphere of
// directions (endpoints A and B plus an angular half-width) and its intensity,
// radiance times visible solid angle, so the bake's own visibility applies.
// Directions are hemi-octahedral in a frame built from the texel normal alone:
// continuous inside the hemisphere (the light is always above the horizon) and
// free of mesh tangents. scene_forward_clustered.glsl decodes with the same frame
// and constants; keep both in sync.
#if defined(MODE_DIRECT_LIGHT) && defined(USE_EMITTER_ARCS)
// Fixed oblique reference: the frame is singular only for normals parallel to it,
// which axis-aligned and 45-degree brush faces never are.
const vec3 ARC_FRAME_REF = vec3(0.26726124, 0.53452248, 0.80178373); // normalize(1, 2, 3)
const float ARC_WIDTH_MAX = 1.5707963; // half pi

vec2 arc_encode_dir(vec3 p_dir, vec3 p_normal) {
	vec3 t = normalize(cross(ARC_FRAME_REF, p_normal));
	vec3 b = cross(p_normal, t);
	vec3 l = vec3(dot(p_dir, t), dot(p_dir, b), max(dot(p_dir, p_normal), 0.0));
	l /= max(abs(l.x) + abs(l.y) + l.z, 1e-6);
	return vec2(l.x + l.y, l.x - l.y) * 0.5 + 0.5;
}

// The specular weight of the light trace_direct_light last returned, as a factor
// on its irradiance: radiance * solid angle over radiance * projected solid angle,
// i.e. one over the cosine of its direction at the receiver. Continuous in the
// receiver position, so a fixture's summed intensity has no steps.
float arc_spec_scale = 1.0;

// Fixture of light p_i: area lights carry it (inv_spot_attenuation, bit-cast; the
// lights of one fixture are submitted contiguously), any other light is its own.
uint arc_fixture(uint p_i) {
	if (lights.data[p_i].type == LIGHT_TYPE_AREA_POLY) {
		return floatBitsToUint(lights.data[p_i].inv_spot_attenuation);
	}
	return 0x80000000u | p_i;
}

// Ends the current fixture's run: it becomes the winner or a runner-up candidate.
// Fixtures compete on specular intensity, the quantity the arc draws, so where the
// winner changes both candidates are equally bright and the switch has no step.
void arc_close_run(float p_run_sum, uint p_run_light, vec3 p_run_dir, inout float r_best, inout float r_second, inout uint r_best_light, inout vec3 r_best_dir) {
	if (p_run_sum > r_best) {
		r_second = max(r_second, r_best);
		r_best = p_run_sum;
		r_best_light = p_run_light;
		r_best_dir = p_run_dir;
	} else {
		r_second = max(r_second, p_run_sum);
	}
}

vec3 arc_direction(vec3 p_center, vec3 p_tangent, vec3 p_plane_normal, float p_phi, float p_elevation) {
	return normalize(cos(p_elevation) * (cos(p_phi) * p_center + sin(p_phi) * p_tangent) + sin(p_elevation) * p_plane_normal);
}

// The horizon-clipped polygon of area light p_light as seen from p_position,
// fitted with a great-circle arc: the circle through the light centroid's
// direction along the polygon's in-plane major axis (stored after its triangles
// by add_area_poly_light), spanning the angular extent of the clipped corners,
// widened by their angular spread off the circle. False when nothing is above
// the horizon.
bool area_light_arc(uint p_light, vec3 p_position, vec3 p_normal, out vec3 r_a, out vec3 r_b, out float r_width) {
	Light light_data = lights.data[p_light];
	uint base = light_data.pad;
	uint tri_count = floatBitsToUint(light_data.cos_spot_angle);
	vec3 axis = poly_verts.data[base + tri_count * 3u].xyz;

	vec3 center = normalize(light_data.position - p_position);
	vec3 plane_normal = cross(center, axis);
	if (dot(plane_normal, plane_normal) < 1e-8) {
		// Looking straight down the axis: any circle through the centroid will do.
		plane_normal = cross(center, abs(center.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0));
	}
	plane_normal = normalize(plane_normal);
	vec3 tangent = cross(plane_normal, center);

	float phi_min = 1e9;
	float phi_max = -1e9;
	float el_min = 1e9;
	float el_max = -1e9;
	for (uint t = 0u; t < tri_count; t++) {
		vec3 clipped[4];
		int clipped_count = surface_light_tri_clip(base, t, p_position, p_normal, clipped);
		if (clipped_count < 3) {
			continue;
		}
		for (int k = 0; k < clipped_count; k++) {
			vec3 u = clipped[k];
			float phi = atan(dot(u, tangent), dot(u, center));
			float el = asin(clamp(dot(u, plane_normal), -1.0, 1.0));
			phi_min = min(phi_min, phi);
			phi_max = max(phi_max, phi);
			el_min = min(el_min, el);
			el_max = max(el_max, el);
		}
	}
	if (phi_min > phi_max) {
		return false;
	}
	// The runtime takes the minor arc between A and B; keep the span under pi.
	float span_excess = max(phi_max - phi_min - 3.1, 0.0) * 0.5;
	phi_min += span_excess;
	phi_max -= span_excess;
	float el_center = 0.5 * (el_min + el_max);
	r_width = 0.5 * (el_max - el_min);
	r_a = arc_direction(center, tangent, plane_normal, phi_min, el_center);
	r_b = arc_direction(center, tangent, plane_normal, phi_max, el_center);
	return true;
}
#endif
// </ELIM>

// <ELIM> Brightness cap: identity below the knee, then an exponential shoulder
// that keeps the slope continuous at the knee and approaches p_max, so a capped
// hot spot keeps its gradient instead of flattening into a plateau.
#if defined(MODE_DIRECT_LIGHT) && defined(USE_LIGHT_CAP)
float light_cap_curve(float p_y, float p_max) {
	const float knee = p_max * bake_params.light_cap_knee;
	if (p_y <= knee) {
		return p_y;
	}
	const float span = p_max - knee;
	if (span <= 0.0) {
		return min(p_y, p_max);
	}
	return knee + span * (1.0 - exp(-(p_y - knee) / span));
}
#endif
// </ELIM>

void trace_direct_light(vec3 p_position, vec3 p_normal, uint p_light_index, bool p_soft_shadowing, out vec3 r_light, out vec3 r_light_dir, inout uint r_noise, float p_texel_size, out float r_shadow) {
	const float EPSILON = 0.00001;

	r_light = vec3(0.0f);
	r_shadow = 0.0f;

	vec3 light_pos;
	float dist;
	float attenuation;
	float soft_shadowing_disk_size;
	Light light_data = lights.data[p_light_index];
	// <ELIM> The directional sun treats a sky face as reached-light (sees the sun
	// through the aperture) so it lights sealed interiors through Q3-style sky
	// apertures with hard shadows from solid geometry (no effect when no face is sky).
	bool skip_sky = (light_data.type == LIGHT_TYPE_DIRECTIONAL);
	// </ELIM>
	if (light_data.type == LIGHT_TYPE_DIRECTIONAL) {
		vec3 light_vec = light_data.direction;
		light_pos = p_position - light_vec * length(bake_params.world_size);
		r_light_dir = normalize(light_pos - p_position);
		dist = length(bake_params.world_size);
		attenuation = 1.0;
		soft_shadowing_disk_size = light_data.size;
	// <ELIM> Analytic polygonal surface light: exact Lambert/Baum edge-sum
	// irradiance from the island polygon, scaled by a contribution-weighted
	// visibility estimate (PASS 2). Exact at any distance. The block returns on its
	// own: the shared cos_r multiply below must not run (the edge sum already holds
	// the receiver cosine), and the Vogel-disk penumbra is meaningless for a polygon.
	} else if (light_data.type == LIGHT_TYPE_AREA_POLY) {
		if (distance(p_position, light_data.position) > light_data.range) {
			// Energy-derived cutoff (range includes the island bounding radius).
			return;
		}
		if (dot(light_data.direction, p_position - light_data.position) < 0.0001) {
			// One-sided: receiver behind (or in) the emitting plane.
			return;
		}

		uint poly_base = light_data.pad;
		uint poly_tri_count = floatBitsToUint(light_data.cos_spot_angle);
		if (poly_tri_count == 0u) {
			return;
		}

		// PASS 1: exact unoccluded irradiance. irr_pos accumulates each triangle's own
		// clamped contribution, the measure PASS 2 hands its rays out over; it is kept
		// apart from poly_irr so a numerically negative triangle cannot shrink it.
		vec3 e_vec = vec3(0.0);
		float irr_pos = 0.0;
		for (uint t = 0u; t < poly_tri_count; t++) {
			vec3 e_t = surface_light_tri_irradiance(poly_base, t, p_position, p_normal);
			e_vec += e_t;
			irr_pos += max(dot(e_t, p_normal), 0.0);
		}
		float poly_irr = dot(e_vec, p_normal);
		if (poly_irr <= 0.0001 || irr_pos <= 0.0001) {
			return;
		}

		// PASS 2: visibility as a CONTRIBUTION-weighted ratio estimator. The
		// irradiance is dominated by the part of the island nearest the texel, so
		// area-uniform visibility sampling is biased (unboundedly, for a receiver
		// beside one corner of a large island). Rays are handed out in proportion
		// to each triangle's contribution and recombined the same way, estimating
		// sum(E_t * V_t) rather than sum(E_t) * V_uniform; with V == 1 the two agree.
		uint vis_rays = p_soft_shadowing ? max(params.surface_light_vis_rays, 1u) : 1u;
		// Texel-AA origin jitter, capped in world units for the same reason as the
		// punctual paths (meter-scale texels relocate origins through walls); the
		// 1-ray bounce/probe path keeps the exact origin.
		float poly_aa_jitter = min(p_texel_size, 0.05);
		vec3 poly_aux = p_normal.y < 0.777 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
		vec3 poly_tangent = normalize(cross(p_normal, poly_aux));
		vec3 poly_bitan = normalize(cross(p_normal, poly_tangent));

#if defined(MODE_DIRECT_LIGHT) && defined(USE_EVEN_RAYS)
		// Evenly spread: the rays split the contribution into equal shares, each ray goes to
		// the triangle its share falls in, and all weigh the same. The shares move from pass
		// to pass, so a triangle too small for a ray in one gets it in another.
		if (p_soft_shadowing) {
			// Further along the chain of hashes the offset is from: what moves with the points
			// on the light would favour some of them.
			const uint share_seed = hash(area_light_offset.y);
			const float share_ofs = pass_offset(share_seed);
			float trace_chance = 1.0;
			uint first_ray = 0u;
#ifdef AREA_LIGHT_RAY_IRRADIANCE
			// As many rays as the light can bring, and one now and then when that is less
			// than a ray's worth, which then stands for the times there is none.
			const float worth = dot(light_data.color.rgb, vec3(0.2126, 0.7152, 0.0722)) * light_data.energy * poly_irr / AREA_LIGHT_RAY_IRRADIANCE;
			uint least_rays = 1u;
#ifdef USE_EMITTER_ARCS
			// A texel's emitter arc is that of its strongest light in the first pass, which
			// takes a few rays for each to tell.
			const uint ARC_RAYS = 4u;
			if (params.jitter_pass == 0u) {
				least_rays = min(ARC_RAYS, vis_rays);
			} else {
				first_ray += ARC_RAYS;
			}
#endif
			vis_rays = uint(clamp(ceil(worth), float(least_rays), float(vis_rays)));
			trace_chance = least_rays > 1u ? 1.0 : min(worth, 1.0);
			if (pass_offset(hash(share_seed)) >= trace_chance) {
				return;
			}
#endif
			first_ray += params.jitter_pass * vis_rays;
			float share_sum = 0.0;
			uint ray = 0u;
			float vis_sum = 0.0;
			vec3 color_sum = vec3(0.0);
			for (uint t = 0u; t < poly_tri_count && ray < vis_rays; t++) {
				share_sum += max(dot(surface_light_tri_irradiance(poly_base, t, p_position, p_normal), p_normal), 0.0) / irr_pos * float(vis_rays);
				if (float(ray) + share_ofs >= share_sum) {
					continue;
				}
				const vec3 pa = poly_verts.data[poly_base + t * 3u + 0u].xyz;
				const vec3 pb = poly_verts.data[poly_base + t * 3u + 1u].xyz;
				const vec3 pc = poly_verts.data[poly_base + t * 3u + 2u].xyz;
				for (; ray < vis_rays && float(ray) + share_ofs < share_sum; ray++) {
					const vec2 disk_sample = (halton_map[(first_ray + ray) % uint(AA_SAMPLES)] - vec2(0.5)) * poly_aa_jitter;
					const vec3 origin = p_position - disk_sample.x * poly_tangent - disk_sample.y * poly_bitan;
					const vec2 point = even_point(area_light_offset, first_ray + ray);
					const float r1 = sqrt(point.x);
					const vec3 target = pa * (1.0 - r1) + pb * (r1 * (1.0 - point.y)) + pc * (r1 * point.y);
					vec3 sample_color;
					const float sample_vis = trace_shadow_transmittance(origin, target, skip_sky, light_data.color.rgb, sample_color);
					vis_sum += sample_vis;
					// Weighed by its ray: what stops a ray has tinted its colour too.
					color_sum += sample_vis * sample_color;
				}
			}
			if (ray == 0u) {
				return;
			}
			r_light_dir = normalize(e_vec);
			r_shadow = vis_sum / float(ray);
			r_light = light_data.energy * poly_irr * color_sum / (float(ray) * trace_chance);
#ifdef USE_EMITTER_ARCS
			arc_spec_scale = min(length(e_vec) / poly_irr, 64.0);
#endif
			return;
		}
#endif

		float e_cum = 0.0;
		uint rays_used = 0u;
		float vis_weighted = 0.0;
		vec3 color_weighted = vec3(0.0);
		float irr_sampled = 0.0;
		for (uint t = 0u; t < poly_tri_count && rays_used < vis_rays; t++) {
			float e_t = max(dot(surface_light_tri_irradiance(poly_base, t, p_position, p_normal), p_normal), 0.0);
			if (e_t <= 0.0) {
				continue; // Behind the receiver horizon: contributes nothing to weigh.
			}
			e_cum += e_t;
			// Rays that should have been spent by the end of this triangle, minus
			// what has been spent. Allocating from a running total (rather than
			// rounding each share independently) cannot drift or overspend.
			uint want = min(uint(floor(e_cum / irr_pos * float(vis_rays) + 0.5)), vis_rays);
			if (want <= rays_used) {
				continue; // Share too small to have earned a ray yet.
			}
			uint rays_t = want - rays_used;
			uint ray_base = rays_used;
			rays_used = want;

			vec3 pa = poly_verts.data[poly_base + t * 3u + 0u].xyz;
			vec3 pb = poly_verts.data[poly_base + t * 3u + 1u].xyz;
			vec3 pc = poly_verts.data[poly_base + t * 3u + 2u].xyz;
			float v_t = 0.0;
			vec3 c_t = vec3(0.0);
			for (uint i = 0u; i < rays_t; i++) {
				vec3 origin = p_position;
				if (p_soft_shadowing) {
					// Indexed by the GLOBAL ray number so the AA disk stays well
					// distributed across the texel instead of restarting per triangle.
					vec2 disk_sample = (halton_map[(ray_base + i) % uint(AA_SAMPLES)] - vec2(0.5)) * poly_aa_jitter;
					origin -= disk_sample.x * poly_tangent + disk_sample.y * poly_bitan;
				}
				// Uniform barycentric point on this triangle.
				float r1 = sqrt(randomize(r_noise));
				float r2 = randomize(r_noise);
				vec3 target = pa * (1.0 - r1) + pb * (r1 * (1.0 - r2)) + pc * (r1 * r2);

				vec3 sample_color;
				v_t += trace_shadow_transmittance(origin, target, skip_sky, light_data.color.rgb, sample_color);
				c_t += sample_color;
			}
			vis_weighted += e_t * (v_t / float(rays_t));
			color_weighted += e_t * (c_t / float(rays_t));
			irr_sampled += e_t;
		}
		if (irr_sampled <= 0.0) {
			return;
		}
		// Irradiance-weighted mean visibility. Triangles whose share was too small
		// to earn a ray are folded into this average rather than dropped, so their
		// part of the irradiance is still represented.
		float vis = vis_weighted / irr_sampled;
		vec3 vis_color = color_weighted / irr_sampled;

		// Net incoming direction = normalized vector irradiance (better for the
		// SH/directional accumulation than direction-to-centroid).
		r_light_dir = normalize(e_vec);
		r_light = light_data.energy * poly_irr * vis * vis_color;
		r_shadow = vis;
#if defined(MODE_DIRECT_LIGHT) && defined(USE_EMITTER_ARCS)
		arc_spec_scale = min(length(e_vec) / poly_irr, 64.0);
#endif
		return;
	// </ELIM>
	} else {
		light_pos = light_data.position;
		r_light_dir = normalize(light_pos - p_position);
		dist = distance(p_position, light_pos);
		if (dist > light_data.range) {
			return;
		}

		soft_shadowing_disk_size = light_data.size / dist;

		attenuation = get_omni_attenuation(dist, 1.0 / light_data.range, light_data.attenuation);

		if (light_data.type == LIGHT_TYPE_SPOT) {
			vec3 rel = normalize(p_position - light_pos);
			float cos_spot_angle = light_data.cos_spot_angle;
			float cos_angle = dot(rel, light_data.direction);

			if (cos_angle < cos_spot_angle) {
				return;
			}

			float scos = max(cos_angle, cos_spot_angle);
			float spot_rim = max(0.0001, (1.0 - scos) / (1.0 - cos_spot_angle));
			attenuation *= 1.0 - pow(spot_rim, light_data.inv_spot_attenuation);
		}
	}

	attenuation *= max(0.0, dot(p_normal, r_light_dir));
	if (attenuation <= 0.0001) {
		return;
	}
#if defined(MODE_DIRECT_LIGHT) && defined(USE_EMITTER_ARCS)
	arc_spec_scale = 1.0 / max(dot(p_normal, r_light_dir), 0.01);
#endif

	// <ELIM> The AA/penumbra sampling jitters ray origins across the texel footprint,
	// sized for cm-scale texels. TURNT texels are meters, so uncapped jitter moves
	// origins through walls and the sun lights sealed interiors. Capped in world
	// units; below the cap this matches upstream.
	const float MAX_AA_JITTER_WS = 0.05;
	float aa_texel_size = min(p_texel_size, MAX_AA_JITTER_WS);
	// </ELIM>

	float penumbra = 0.0;
	vec3 penumbra_color = vec3(0.0);
	if (p_soft_shadowing) {
		const bool use_soft_shadows = (light_data.size > 0.0);
		const uint ray_count = AA_SAMPLES;
		const uint total_ray_count = use_soft_shadows ? params.ray_count : ray_count;
		const uint shadowing_rays_check_penumbra_denom = 2;
		const uint shadowing_ray_count = max(1, params.ray_count / ray_count);
		const float shadowing_ray_count_sqrt = sqrt(float(total_ray_count));

		// Setup tangent pass to calculate AA samples over the current texel.
		vec3 aux = p_normal.y < 0.777 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
		vec3 tangent = normalize(cross(p_normal, aux));
		vec3 bitan = normalize(cross(p_normal, tangent));

		// Setup light tangent pass to calculate samples over disk aligned towards the light
		vec3 light_to_point = -r_light_dir;
		vec3 light_aux = light_to_point.y < 0.777 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
		vec3 light_to_point_tan = normalize(cross(light_to_point, light_aux));
		vec3 light_to_point_bitan = normalize(cross(light_to_point, light_to_point_tan));

		float aa_power = 0.0;
		for (uint i = 0; i < ray_count; i++) {
			// Create a random sample within the texel.
			// <ELIM> Capped aa_texel_size (see above).
			// vec2 disk_sample = (halton_map[i] - vec2(0.5)) * p_texel_size * light_data.shadow_blur;
			vec2 disk_sample = (halton_map[i] - vec2(0.5)) * aa_texel_size * light_data.shadow_blur;
			// </ELIM>
			// Align the sample to world space.
			vec3 disk_aligned = (disk_sample.x * tangent + disk_sample.y * bitan);
			vec3 origin = p_position - disk_aligned;
			vec3 light_dir = normalize(light_pos - origin);

			float power = 0.0;
			vec3 light_color = vec3(0.0);
			uint power_accm = 0;
			vec3 prev_pos = origin;
			if (use_soft_shadows) {
				uint soft_shadow_hits = 0;
				for (uint j = 0; j < shadowing_ray_count; j++) {
					origin = prev_pos;
					// Optimization:
					// Once already traced an important proportion of rays, if all are hits or misses,
					// assume we're not in the penumbra so we can infer the rest would have the same result.
					if (j == shadowing_ray_count / shadowing_rays_check_penumbra_denom) {
						if (soft_shadow_hits == j) {
							// Assume totally lit
							soft_shadow_hits = shadowing_ray_count;
							break;
						} else if (soft_shadow_hits == 0) {
							// Assume totally dark
							soft_shadow_hits = 0;
							break;
						}
					}

					float a = randomize(r_noise) * 2.0 * PI;
					float vogel_index = float(total_ray_count - 1 - (i * shadowing_ray_count + j)); // Start from (total_ray_count - 1) so we check the outer points first.
					vec2 light_disk_sample = get_vogel_disk(vogel_index, a, shadowing_ray_count_sqrt) * soft_shadowing_disk_size * light_data.shadow_blur;
					vec3 light_disk_to_point = normalize(light_to_point + light_disk_sample.x * light_to_point_tan + light_disk_sample.y * light_to_point_bitan);
					float sample_penumbra = 0.0;
					vec3 sample_penumbra_color = light_data.color.rgb;
					bool sample_did_hit = false;

					for (uint iter = 0; iter < bake_params.transparency_rays; iter++) {
						vec4 hit_albedo = vec4(1.0);
						vec3 hit_position;
						// Offset the ray origin for AA, offset the light position for soft shadows.
						// <ELIM> pass skip_sky.
						// uint ret = trace_ray_closest_hit_triangle_albedo_alpha(origin - light_disk_to_point * (bake_params.bias + length(disk_sample)), p_position - light_disk_to_point * dist, hit_albedo, hit_position);
						uint ret = trace_ray_closest_hit_triangle_albedo_alpha(origin - light_disk_to_point * (bake_params.bias + length(disk_sample)), p_position - light_disk_to_point * dist, skip_sky, hit_albedo, hit_position);
						// </ELIM>
						if (ret == RAY_MISS) {
							if (!sample_did_hit) {
								sample_penumbra = 1.0;
							}
							soft_shadow_hits += 1;
							break;
						} else if (ret == RAY_FRONT || ret == RAY_BACK) {
							bool contribute = ret == RAY_FRONT || !sample_did_hit;
							if (!sample_did_hit) {
								sample_penumbra = 1.0;
								sample_did_hit = true;
							}

							soft_shadow_hits += 1;

							if (contribute) {
								sample_penumbra_color = mix(sample_penumbra_color, sample_penumbra_color * hit_albedo.rgb, hit_albedo.a);
								sample_penumbra *= 1.0 - hit_albedo.a;
							}
							origin = hit_position + r_light_dir * bake_params.bias;

							if (sample_penumbra - EPSILON <= 0) {
								break;
							}
						}
					}

					power += sample_penumbra;
					light_color += sample_penumbra_color;
					power_accm++;
				}

			} else { // No soft shadows (size == 0).
				float sample_penumbra = 0.0;
				vec3 sample_penumbra_color = light_data.color.rgb;
				bool sample_did_hit = false;
				for (uint iter = 0; iter < bake_params.transparency_rays; iter++) {
					vec4 hit_albedo = vec4(1.0);
					vec3 hit_position;
					// Offset the ray origin for AA, offset the light position for soft shadows.
					// <ELIM> pass skip_sky.
					// uint ret = trace_ray_closest_hit_triangle_albedo_alpha(origin + light_dir * (bake_params.bias + length(disk_sample)), light_pos, hit_albedo, hit_position);
					uint ret = trace_ray_closest_hit_triangle_albedo_alpha(origin + light_dir * (bake_params.bias + length(disk_sample)), light_pos, skip_sky, hit_albedo, hit_position);
					// </ELIM>
					if (ret == RAY_MISS) {
						if (!sample_did_hit) {
							sample_penumbra = 1.0;
						}
						break;
					} else if (ret == RAY_FRONT || ret == RAY_BACK) {
						bool contribute = ret == RAY_FRONT || !sample_did_hit;
						if (!sample_did_hit) {
							sample_penumbra = 1.0;
							sample_did_hit = true;
						}

						if (contribute) {
							sample_penumbra_color = mix(sample_penumbra_color, sample_penumbra_color * hit_albedo.rgb, hit_albedo.a);
							sample_penumbra *= 1.0 - hit_albedo.a;
						}
						origin = hit_position + r_light_dir * bake_params.bias;

						if (sample_penumbra - EPSILON <= 0) {
							break;
						}
					}
				}
				power = sample_penumbra;
				light_color = sample_penumbra_color;
				power_accm = 1;
			}
			aa_power += power / float(power_accm);
			penumbra_color += light_color / float(power_accm);
		}
		penumbra = aa_power / ray_count;
		penumbra_color /= ray_count;
	} else { // No soft shadows and anti-aliasing (disabled via parameter).
		bool did_hit = false;
		penumbra = 0.0;
		penumbra_color = light_data.color.rgb;
		for (uint iter = 0; iter < bake_params.transparency_rays; iter++) {
			vec4 hit_albedo = vec4(1.0);
			vec3 hit_position;
			// <ELIM> pass skip_sky.
			// uint ret = trace_ray_closest_hit_triangle_albedo_alpha(p_position + r_light_dir * bake_params.bias, light_pos, hit_albedo, hit_position);
			uint ret = trace_ray_closest_hit_triangle_albedo_alpha(p_position + r_light_dir * bake_params.bias, light_pos, skip_sky, hit_albedo, hit_position);
			// </ELIM>
			if (ret == RAY_MISS) {
				if (!did_hit) {
					penumbra = 1.0;
				}
				break;
			} else if (ret == RAY_FRONT || ret == RAY_BACK) {
				bool contribute = (ret == RAY_FRONT || !did_hit);
				if (!did_hit) {
					penumbra = 1.0;
					did_hit = true;
				}

				if (contribute) {
					penumbra_color = mix(penumbra_color, penumbra_color * hit_albedo.rgb, hit_albedo.a);
					penumbra *= 1.0 - hit_albedo.a;
				}

				p_position = hit_position + r_light_dir * bake_params.bias;

				if (penumbra - EPSILON <= 0) {
					break;
				}
			}
		}

		penumbra = clamp(penumbra, 0.0, 1.0);
	}

	r_shadow = penumbra;
	r_light = light_data.energy * attenuation * penumbra * penumbra_color;
}

#endif

#if defined(MODE_BOUNCE_LIGHT) || defined(MODE_LIGHT_PROBES)

vec3 trace_environment_color(vec3 ray_dir) {
	vec3 sky_dir = normalize(mat3(bake_params.env_transform) * ray_dir);
	vec2 st = vec2(atan(sky_dir.x, sky_dir.z), acos(sky_dir.y));
	if (st.x < 0.0) {
		st.x += PI * 2.0;
	}

	return textureLod(sampler2D(environment, linear_sampler), st / vec2(PI * 2.0, PI), 0.0).rgb;
}

// <ELIM> How many of a probe's rays began inside geometry: their first hit was
// a back face. A probe under a liquid's surface or in a sealed brush sees
// little else, and what it gathers is not the light of the air beside it.
#ifdef MODE_LIGHT_PROBES
float probe_rays_begun_inside = 0.0;
#endif
// </ELIM>

// <ELIM> Bounce chroma boost of one kind of light, as trace_indirect_light does for all of it.
#ifdef TRACK_BOUNCED_GROUPS
vec3 saturate_bounce(vec3 p_indirect) {
	if (bake_params.bounce_saturation == 1.0) {
		return p_indirect;
	}
	float lum = dot(p_indirect, vec3(0.2126, 0.7152, 0.0722));
	return max(vec3(0.0), mix(vec3(lum), p_indirect, bake_params.bounce_saturation));
}
#endif
// </ELIM>

// <ELIM> r_sky_seen: the first segment reached the sky (a sky face, or a miss).
// vec3 trace_indirect_light(vec3 p_position, vec3 p_ray_dir, inout uint r_noise, float p_texel_size) {
vec3 trace_indirect_light(vec3 p_position, vec3 p_ray_dir, inout uint r_noise, float p_texel_size, out bool r_sky_seen) {
	r_sky_seen = false;
	// </ELIM>
	// The lower limit considers the case where the lightmapper might have bounces disabled but light probes are requested.
	vec3 position = p_position;
	vec3 ray_dir = p_ray_dir;
	uint max_depth = max(bake_params.bounces, 1);
	uint transparency_rays_left = bake_params.transparency_rays;
	vec3 throughput = vec3(1.0);
	vec3 light = vec3(0.0);
	for (uint depth = 0; depth < max_depth; depth++) {
		uint tidx;
		vec3 barycentric;
		uint trace_result = trace_ray_closest_hit_triangle(position + ray_dir * bake_params.bias, position + ray_dir * length(bake_params.world_size), tidx, barycentric);
		if (trace_result == RAY_FRONT) {
			// <ELIM> Cache the per-surface flags once (read twice below: sky +
			// trace-only), mirroring trace_ray_closest_hit_triangle_albedo_alpha.
			uint surface_flags = triangles.data[tidx].surface_flags;
			// </ELIM>
			// <ELIM> A bounce/probe ray that reaches a Q3-style sky face sees the
			// environment (skylight) and stops, exactly like escaping to infinity.
			// Sealed maps thus get sky ambient through sky apertures without CLEAR.
			if ((surface_flags & SURFACE_FLAG_SKY) != 0u) {
				light += throughput * trace_environment_color(ray_dir);
#ifdef TRACK_BOUNCED_GROUPS
				bounced_groups[LIGHT_GROUP_SKY] += throughput * trace_environment_color(ray_dir);
#endif
				r_sky_seen = (depth == 0u);
				break;
			}
			// </ELIM>
			// <ELIM> Non-sky trace-only faces are opaque black occluders with no
			// atlas chart. A bounce/probe ray that reaches one stops and adds nothing
			// (albedo 0 = zero bounce), which also avoids the garbage atlas reads
			// below. The sky check above runs first, so sky faces never reach here.
			if ((surface_flags & SURFACE_FLAG_TRACE_ONLY) != 0u) {
				break;
			}
			// </ELIM>
			Vertex vert0 = vertices.data[triangles.data[tidx].indices.x];
			Vertex vert1 = vertices.data[triangles.data[tidx].indices.y];
			Vertex vert2 = vertices.data[triangles.data[tidx].indices.z];
			vec3 uvw = vec3(barycentric.x * vert0.uv + barycentric.y * vert1.uv + barycentric.z * vert2.uv, float(triangles.data[tidx].slice));
			position = barycentric.x * vert0.position + barycentric.y * vert1.position + barycentric.z * vert2.position;

			vec3 prev_normal = ray_dir;

			vec3 norm0 = vec3(vert0.normal_xy, vert0.normal_z);
			vec3 norm1 = vec3(vert1.normal_xy, vert1.normal_z);
			vec3 norm2 = vec3(vert2.normal_xy, vert2.normal_z);
			vec3 normal = barycentric.x * norm0 + barycentric.y * norm1 + barycentric.z * norm2;

			vec3 direct_light = vec3(0.0f);
#ifdef USE_LIGHT_TEXTURE_FOR_BOUNCES
			direct_light += textureLod(sampler2DArray(source_light, linear_sampler), uvw, 0.0).rgb;
#else
			// Trace the lights directly. Significantly more expensive but more accurate in scenarios
			// where the lightmap texture isn't reliable.
			for (uint i = 0; i < bake_params.light_count; i++) {
				vec3 light;
				vec3 light_dir;
				float shadow;
				trace_direct_light(position, normal, i, false, light, light_dir, r_noise, p_texel_size, shadow);
				direct_light += light * lights.data[i].indirect_energy;
			}

			direct_light *= bake_params.exposure_normalization;
#endif

			vec4 albedo_alpha = textureLod(sampler2DArray(albedo_tex, linear_sampler), uvw, 0).rgba;
			// <ELIM> Opaque bake: no translucent chart-edge borders (see trace_ray_closest_hit_triangle_albedo_alpha).
			albedo_alpha.a = 1.0;
			// </ELIM>
			vec3 emissive = textureLod(sampler2DArray(emission_tex, linear_sampler), uvw, 0).rgb;
			emissive *= bake_params.exposure_normalization;

			// <ELIM> Surface-light faces are integrated analytically as AREA_POLY lights
			// (direct_light above), so their rasterized emission would double-count.
			// Albedo and throughput still apply, so light bounced off the emitter keeps
			// its tint.
			// A light probe has no direct pass: the emitter a probe ray lands on is
			// the only way the probe receives that emitter's own light.
			// light += throughput * emissive * albedo_alpha.a;
#ifdef MODE_LIGHT_PROBES
			if ((surface_flags & SURFACE_FLAG_SURFACE_LIGHT) == 0u || depth == 0u) {
#else
			if ((surface_flags & SURFACE_FLAG_SURFACE_LIGHT) == 0u) {
#endif
				light += throughput * emissive * albedo_alpha.a;
#ifdef TRACK_BOUNCED_GROUPS
				bounced_groups[LIGHT_GROUP_SKY] += throughput * emissive * albedo_alpha.a;
#endif
			}
			// </ELIM>
			throughput = mix(throughput, throughput * albedo_alpha.rgb, albedo_alpha.a);
			// <ELIM> Bounce chroma boost (q3map2 -bouncecolorratio analogue), applied to
			// the indirect contribution rather than albedo so the source light's colour is
			// boosted too. mix() toward its own luminance preserves luminance for any s;
			// s = 1.0 matches upstream. Clamped at 0: s > 1 drives weak channels negative,
			// and negative radiance would subtract light on the next bounce.
			// light += throughput * direct_light * bake_params.bounce_indirect_energy * albedo_alpha.a;
			vec3 indirect = throughput * direct_light;
			if (bake_params.bounce_saturation != 1.0) {
				float indirect_lum = dot(indirect, vec3(0.2126, 0.7152, 0.0722));
				indirect = max(vec3(0.0), mix(vec3(indirect_lum), indirect, bake_params.bounce_saturation));
			}
			light += indirect * bake_params.bounce_indirect_energy * albedo_alpha.a;
#ifdef TRACK_BOUNCED_GROUPS
			for (int group = 0; group < LIGHT_GROUP_DIRECT_COUNT; group++) {
				const float group_layer = uvw.z + float((LIGHT_GROUP_BOUNCE_FIRST + group) * LIGHT_GROUP_SLICES);
				const vec3 group_light = textureLod(sampler2DArray(source_direct_groups, linear_sampler), vec3(uvw.xy, group_layer), 0.0).rgb;
				bounced_groups[group] += saturate_bounce(throughput * group_light) * bake_params.bounce_indirect_energy * albedo_alpha.a;
			}
#endif
			// </ELIM>

			if (albedo_alpha.a < 1.0) {
				transparency_rays_left -= 1;
				depth -= 1;
				if (transparency_rays_left <= 0) {
					break;
				}

				// Either bounce off the transparent surface or keep going forward.
				float pa = albedo_alpha.a * albedo_alpha.a;
				if (randomize(r_noise) > pa) {
					normal = prev_normal;
				}

				position += normal * bake_params.bias;
			}

			// Use Russian Roulette to determine a probability to terminate the bounce earlier as an optimization.
			// <https://computergraphics.stackexchange.com/questions/2316/is-russian-roulette-really-the-answer>
			float p = max(max(throughput.x, throughput.y), throughput.z);
			if (randomize(r_noise) > p) {
				break;
			}

			// Boost the throughput from the probability of the ray being terminated early.
			throughput *= 1.0 / p;

			// Generate a new ray direction for the next bounce from this surface's normal.
			ray_dir = generate_ray_dir_from_normal(normal, r_noise);
		} else if (trace_result == RAY_MISS) {
			// Look for the environment color and stop bouncing.
			light += throughput * trace_environment_color(ray_dir);
			// <ELIM>
#ifdef TRACK_BOUNCED_GROUPS
			bounced_groups[LIGHT_GROUP_SKY] += throughput * trace_environment_color(ray_dir);
#endif
			r_sky_seen = (depth == 0u);
			// </ELIM>
			break;
		} else if (trace_result == RAY_BACK) {
			// <ELIM> Opaque bake: a backface hit means the ray entered solid geometry, so
			// it stops. Upstream's albedo-alpha test is gutter-contaminated near chart
			// edges and lets rays continue through walls; TURNT bakes no transparency.
#ifdef MODE_LIGHT_PROBES
			if (depth == 0u) {
				probe_rays_begun_inside += 1.0;
			}
#endif
			break;
			// </ELIM>
		}
	}

	return light;
}

#endif

// <ELIM>
// What the unocclude pass lowers a poor sample's position alpha to.
const float STAND_IN_POSITION_ALPHA = 0.75;

// Some samples of a jittered pass are poor. On a chart edge (the raster's wireframe
// draw, normal alpha 0) or right against a wall, half of the rays start behind the
// geometry; inside a solid they see nothing. Such a sample only stands in for its texel
// until a pass samples it properly.
bool is_stand_in(float p_normal_alpha, float p_position_alpha) {
#ifdef USE_JITTERED_PASSES
	return p_normal_alpha < 0.5 || p_position_alpha <= STAND_IN_POSITION_ALPHA;
#else
	return false;
#endif
}
// </ELIM>

void main() {
	// Check if invocation is out of bounds.
#ifdef MODE_LIGHT_PROBES
	int probe_index = int(gl_GlobalInvocationID.x);
	if (probe_index >= params.probe_count) {
		return;
	}

#else
	ivec2 atlas_pos = ivec2(gl_GlobalInvocationID.xy) + params.region_ofs;
	if (any(greaterThanEqual(atlas_pos, bake_params.atlas_size))) {
		return;
	}
#endif

#ifdef MODE_DIRECT_LIGHT
	// <ELIM>
	// vec3 normal = texelFetch(sampler2DArray(source_normal, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).xyz;
	const vec4 normal_texel = texelFetch(sampler2DArray(source_normal, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0);
	vec3 normal = normal_texel.xyz;
	// </ELIM>
	if (length(normal) < 0.5) {
		return; //empty texel, no process
	}
	// <ELIM> Texels killed by the unocclude pass (buried in overlapping brush
	// geometry) stay empty so the dilate pass fills them from visible neighbors.
	if (texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).w < 0.5) {
		return;
	}
	// </ELIM>
	vec3 position = texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).xyz;
	vec4 neighbor_position = texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos + ivec2(1, 0), params.atlas_slice), 0).xyzw;

	if (neighbor_position.w < 0.001) {
		// Empty texel, try again.
		neighbor_position.xyz = texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos + ivec2(-1, 0), params.atlas_slice), 0).xyz;
	}
	float texel_size_world_space = distance(position, neighbor_position.xyz) * bake_params.supersampling_factor;

	// <ELIM> Light-batch accumulation (TDR guard): the first batch stores, later ones
	// read-modify-write their partial sum. submit()+sync() between batches makes each
	// see the previous batch's stores.
	bool first_light_batch = (params.light_from == 0u);

	// Jittered passes: the accumulators hold the mean of one sample per pass, and the
	// lights' alpha counts the samples. Stand-ins count negative, and the first proper
	// sample replaces them.
	const bool stand_in = is_stand_in(normal_texel.w, texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).w);
	float sample_count = imageLoad(dest_light, ivec3(atlas_pos, params.atlas_slice)).a;
	if (stand_in && sample_count > 0.0) {
		return;
	}
	if (first_light_batch) {
		sample_count = stand_in ? sample_count - 1.0 : max(sample_count, 0.0) + 1.0;
	}
	// The mean takes this pass in as prev * prev_weight + batch * batch_weight.
	const float batch_weight = 1.0 / abs(sample_count);
	const float prev_weight = first_light_batch ? 1.0 - batch_weight : 1.0;
	const bool has_prev = !first_light_batch || abs(sample_count) > 1.0;
	// </ELIM>

	vec3 light_for_texture = vec3(0.0);
	vec3 light_for_bounces = vec3(0.0);
	// <ELIM> This batch's luminance per capped light-surface class.
#if defined(USE_LIGHT_CAP) && !defined(USE_SH_LIGHTMAPS)
	vec4 cap_luma = vec4(0.0);
#endif
#ifdef USE_LIGHT_GROUPS
	vec3 group_for_texture[LIGHT_GROUP_DIRECT_COUNT] = vec3[](vec3(0.0), vec3(0.0), vec3(0.0));
	vec3 group_for_bounces[LIGHT_GROUP_DIRECT_COUNT] = vec3[](vec3(0.0), vec3(0.0), vec3(0.0));
#endif
	// </ELIM>

#ifdef USE_SHADOWMASK
	float shadowmask_value = 0.0f;
#endif

	// <ELIM> This batch's dominant emitter fixture: its summed specular intensity
	// (radiance * solid angle * visibility) and its strongest light, whose arc stands
	// for it. The run is the fixture being summed.
#ifdef USE_EMITTER_ARCS
	float arc_best_luma = 0.0;
	float arc_second_luma = 0.0;
	uint arc_best_light = 0u;
	vec3 arc_best_dir = vec3(0.0);
	uint arc_run_fixture = 0xFFFFFFFFu;
	float arc_run_sum = 0.0;
	float arc_run_peak = 0.0;
	uint arc_run_light = 0u;
	vec3 arc_run_dir = vec3(0.0);
#endif
	// </ELIM>

#ifdef USE_SH_LIGHTMAPS
	vec4 sh_accum[4] = vec4[](
			vec4(0.0, 0.0, 0.0, 1.0),
			vec4(0.0, 0.0, 0.0, 1.0),
			vec4(0.0, 0.0, 0.0, 1.0),
			vec4(0.0, 0.0, 0.0, 1.0));
#endif

	// <ELIM> Seeded per light below, so the result does not depend on how the
	// lights are batched (batch sizes follow measured GPU time).
	// // Use atlas position and a prime number as the seed.
	// uint noise = random_seed(ivec3(atlas_pos, 43573547));
	// </ELIM>
	// <ELIM> Iterate this batch's light range [light_from, light_to) instead of
	// all lights (TDR guard).
	// for (uint i = 0; i < bake_params.light_count; i++) {
	for (uint i = params.light_from; i < params.light_to; i++) {
		uint noise = jitter_seed(random_seed(ivec3(atlas_pos, 43573547 + int(i))));
#ifdef USE_EVEN_RAYS
		area_light_offset = even_offset(random_seed(ivec3(atlas_pos, 43573547 + int(i))));
#endif
	// </ELIM>
		vec3 light;
		vec3 light_dir;
		float shadow;
		trace_direct_light(position, normal, i, true, light, light_dir, noise, texel_size_world_space, shadow);

		if (lights.data[i].static_bake) {
			light_for_texture += light;

#ifdef USE_SH_LIGHTMAPS
			// For L0, light needs to be attenuated by dot(normal, light_dir) else it is oversaturated when sampled later.
			// For L1, light can't be attenuated by dot(normal, light_dir) since when sampling later, the dot product is done.
			// The output of trace_direct_light() is already attenuated by dot(normal, light_dir).
			// So L0 and L1 has the following relationship: L1 = L0 / dot(normal, light_dir).

			// For L1 packing to work, there needs to be a defined ratio (4) between L0 and L1 values.
			// This ratio is achieved with two coefficients c_l0 and c_l1, and ensuring that
			// 4 = (c_l0 * LO) / (c_l1 * L1)

			// For direct lights to look right, its effective "energy" needs to be 1 since it is not being integrated
			// unlike indirect lighting.
			// This binds c_l0 and c_l1 to the following relationship: 1 = c_l0 + c_l1

			float attenuation = dot(normal, light_dir);

			if (attenuation <= 0.0001) {
				continue;
			}

			float c_l0 = 1 / (1 + 4 * attenuation);
			float c_l1 = 1 - c_l0;
			float c[4] = float[](
					c_l0, //l0
					c_l1 / attenuation * light_dir.y, //l1n1
					c_l1 / attenuation * light_dir.z, //l1n0
					c_l1 / attenuation * light_dir.x //l1p1
			);

			for (uint j = 0; j < 4; j++) {
				sh_accum[j].rgb += light * c[j] * bake_params.exposure_normalization;
			}
#endif
		}

		light_for_bounces += light * lights.data[i].indirect_energy;

		// <ELIM>
#ifdef USE_LIGHT_GROUPS
		{
			int group = LIGHT_GROUP_POINTS;
			if (lights.data[i].type == LIGHT_TYPE_DIRECTIONAL) {
				group = LIGHT_GROUP_SUN;
			} else if (lights.data[i].type == LIGHT_TYPE_AREA_POLY) {
				group = LIGHT_GROUP_AREAS;
			}
			if (lights.data[i].static_bake) {
				group_for_texture[group] += light;
			}
			group_for_bounces[group] += light * lights.data[i].indirect_energy;
		}
#endif
#if defined(USE_LIGHT_CAP) && !defined(USE_SH_LIGHTMAPS)
		if (lights.data[i].static_bake && lights.data[i].type == LIGHT_TYPE_AREA_POLY) {
			const uint cap_class = floatBitsToUint(lights.data[i].shadow_blur);
			if (cap_class < 4u) {
				cap_luma[cap_class] += dot(light, vec3(0.2126, 0.7152, 0.0722));
			}
		}
#endif
		// </ELIM>

#ifdef USE_SHADOWMASK
		if (lights.data[i].type == LIGHT_TYPE_DIRECTIONAL && i == bake_params.shadowmask_light_idx) {
			shadowmask_value = max(shadowmask_value, shadow);
		}
#endif

		// <ELIM> Dominant emitter: the static non-directional fixture with the most
		// specular intensity (visibility included). The sun has its own mask.
#ifdef USE_EMITTER_ARCS
		if (lights.data[i].static_bake && lights.data[i].type != LIGHT_TYPE_DIRECTIONAL) {
			float light_luma = dot(light, vec3(0.2126, 0.7152, 0.0722)) * arc_spec_scale;
			uint fixture = arc_fixture(i);
			if (fixture != arc_run_fixture) {
				arc_close_run(arc_run_sum, arc_run_light, arc_run_dir, arc_best_luma, arc_second_luma, arc_best_light, arc_best_dir);
				arc_run_fixture = fixture;
				arc_run_sum = 0.0;
				arc_run_peak = 0.0;
			}
			arc_run_sum += light_luma;
			if (light_luma > arc_run_peak) {
				arc_run_peak = light_luma;
				arc_run_light = i;
				arc_run_dir = light_dir;
			}
		}
#endif
		// </ELIM>
	}

	// <ELIM>
#ifdef USE_EMITTER_ARCS
	arc_close_run(arc_run_sum, arc_run_light, arc_run_dir, arc_best_luma, arc_second_luma, arc_best_light, arc_best_dir);
#endif
	// </ELIM>

	// <ELIM> Brightness caps, once a texel has every light: each capped class's
	// summed luminance goes through light_cap_curve, and what the curve removes
	// comes off the texture and the bounce source alike (a surface light's
	// indirect energy is 1), before the bounce pass reads it. One colour per class
	// turns the removed luminance back into RGB.
#if defined(USE_LIGHT_CAP) && !defined(USE_SH_LIGHTMAPS)
	{
		const ivec3 cap_pos = ivec3(atlas_pos, params.atlas_slice);
		if (!first_light_batch) {
			cap_luma += imageLoad(light_cap_luma, cap_pos);
		}
		if (params.light_to < bake_params.light_count) {
			imageStore(light_cap_luma, cap_pos, cap_luma);
		} else {
			vec3 excess = vec3(0.0);
			for (uint c = 0u; c < bake_params.light_cap_count; c++) {
				const vec4 cap = bake_params.light_cap[c];
				excess += (cap_luma[c] - light_cap_curve(cap_luma[c], cap.a)) * cap.rgb;
			}
			// Never below zero: a tint from a translucent occluder can make one
			// channel of the class light smaller than its colour predicts.
			const float to_stored = max(bake_params.exposure_normalization, 1e-6);
			vec3 prev_tex = vec3(0.0);
			vec3 prev_bounces = vec3(0.0);
			if (!first_light_batch) {
				prev_tex = imageLoad(accum_light, cap_pos).rgb;
				prev_bounces = imageLoad(dest_light, cap_pos).rgb;
			}
			light_for_texture = max(light_for_texture - excess, -prev_tex / (to_stored * batch_weight));
			light_for_bounces = max(light_for_bounces - excess, -prev_bounces / (to_stored * batch_weight));
#ifdef USE_LIGHT_GROUPS
			group_for_texture[LIGHT_GROUP_AREAS] -= excess;
			group_for_bounces[LIGHT_GROUP_AREAS] -= excess;
#endif
		}
	}
#endif
	// </ELIM>

	light_for_bounces *= bake_params.exposure_normalization;
	// <ELIM> Accumulate into dest_light (the bounce source, cleared before the first
	// pass), rounded so the sum does not depend on the batch count. Each store gets
	// its own rounding seed.
	// imageStore(dest_light, ivec3(atlas_pos, params.atlas_slice), vec4(light_for_bounces, 1.0));
	const uint round_seed = jitter_seed(random_seed(ivec3(atlas_pos, 0x10000000 + int(params.light_from) * 8)));
	{
		const ivec3 light_pos = ivec3(atlas_pos, params.atlas_slice);
		const vec3 prev_bounces = has_prev ? imageLoad(dest_light, light_pos).rgb * prev_weight : vec3(0.0);
		imageStore(dest_light, light_pos, lm_round_half_rgb(vec4(prev_bounces + light_for_bounces * batch_weight, sample_count), round_seed));
	}
	// </ELIM>

#ifdef USE_SH_LIGHTMAPS
	// <ELIM> Accumulate the SH coefficients like dest_light above.
	// Keep for adding at the end.
	// imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice * 4 + 0), sh_accum[0]);
	// imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice * 4 + 1), sh_accum[1]);
	// imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice * 4 + 2), sh_accum[2]);
	// imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice * 4 + 3), sh_accum[3]);
	for (int sh_i = 0; sh_i < 4; sh_i++) {
		const ivec3 sh_pos = ivec3(atlas_pos, params.atlas_slice * 4 + sh_i);
		const vec3 prev_sh = has_prev ? imageLoad(accum_light, sh_pos).rgb * prev_weight : vec3(0.0);
		imageStore(accum_light, sh_pos, lm_round_half_rgb(vec4(prev_sh + sh_accum[sh_i].rgb * batch_weight, sample_count), round_seed + 1u + uint(sh_i)));
	}
	// </ELIM>
#else
	light_for_texture *= bake_params.exposure_normalization;
	// <ELIM> Accumulate the final direct-light texture like dest_light above.
	// imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice), vec4(light_for_texture, 1.0));
	{
		const ivec3 light_pos = ivec3(atlas_pos, params.atlas_slice);
		const vec3 prev_tex = has_prev ? imageLoad(accum_light, light_pos).rgb * prev_weight : vec3(0.0);
		imageStore(accum_light, light_pos, lm_round_half_rgb(vec4(prev_tex + light_for_texture * batch_weight, sample_count), round_seed + 1u));
	}
	// </ELIM>
#endif

	// <ELIM> Each kind of light's share, accumulated like dest_light above.
#ifdef USE_LIGHT_GROUPS
	for (int group = 0; group < LIGHT_GROUP_DIRECT_COUNT; group++) {
		const ivec3 group_pos = ivec3(atlas_pos, params.atlas_slice + group * LIGHT_GROUP_SLICES);
		const vec3 prev_group = has_prev ? imageLoad(direct_groups, group_pos).rgb * prev_weight : vec3(0.0);
		const vec3 group_light = max(prev_group + group_for_texture[group] * bake_params.exposure_normalization * batch_weight, vec3(0.0));
		imageStore(direct_groups, group_pos, lm_round_half_rgb(vec4(group_light, sample_count), round_seed + 2u + uint(group)));
#if LIGHT_GROUP_BOUNCE_FIRST > 0
		const ivec3 bounce_pos = ivec3(atlas_pos, params.atlas_slice + (LIGHT_GROUP_BOUNCE_FIRST + group) * LIGHT_GROUP_SLICES);
		const vec3 prev_bounce = has_prev ? imageLoad(direct_groups, bounce_pos).rgb * prev_weight : vec3(0.0);
		const vec3 bounce_light = max(prev_bounce + group_for_bounces[group] * bake_params.exposure_normalization * batch_weight, vec3(0.0));
		imageStore(direct_groups, bounce_pos, lm_round_half_rgb(vec4(bounce_light, sample_count), round_seed + 5u + uint(group)));
#endif
	}
#endif
	// </ELIM>

#ifdef USE_SHADOWMASK
	// <ELIM> Accumulate the shadowmask: the directional light lands in exactly one
	// batch of each pass and the others contribute 0.
	// imageStore(shadowmask, ivec3(atlas_pos, params.atlas_slice), vec4(shadowmask_value, shadowmask_value, shadowmask_value, 1.0));
	{
		const ivec3 mask_pos = ivec3(atlas_pos, params.atlas_slice);
		const float prev_mask = mask_decode(imageLoad(shadowmask, mask_pos)) * prev_weight;
		imageStore(shadowmask, mask_pos, mask_encode(prev_mask + shadowmask_value * batch_weight, sample_count));
	}
	// </ELIM>
#endif

	// <ELIM> Fit this batch's dominant emitter with an arc and keep it if it beats
	// the previous batches' winner (log irradiance in arc_b.a is the key). Arcs of
	// different emitters have no mean, so a texel keeps those of its first
	// proper sample, or of its first stand-in, which arc_a.a marks with its sign.
#ifdef USE_EMITTER_ARCS
	if (abs(sample_count) == 1.0) {
		ivec3 arc_pos = ivec3(atlas_pos, params.atlas_slice);
		float prev_key = first_light_batch ? 0.0 : imageLoad(emitter_arc_b, arc_pos).a;
		vec4 prev_a = first_light_batch ? vec4(0.5, 0.5, 0.0, 1.0) : imageLoad(emitter_arc_a, arc_pos);
		float batch_best = arc_best_luma * bake_params.exposure_normalization;
		float second = max(arc_decode_log(abs(prev_a.a) - 1.0), arc_second_luma * bake_params.exposure_normalization);
		second = max(second, min(arc_decode_log(prev_key), batch_best));
		float second_enc = (1.0 + arc_encode_log(second)) * (stand_in ? -1.0 : 1.0);
		float key = arc_encode_log(batch_best);
		bool stored = false;
		if (key > prev_key) {
			vec3 arc_a;
			vec3 arc_b;
			float width;
			float intensity = arc_best_luma;
			bool fitted;
			if (lights.data[arc_best_light].type == LIGHT_TYPE_AREA_POLY) {
				fitted = area_light_arc(arc_best_light, position, normal, arc_a, arc_b, width);
			} else {
				// Punctual: a zero-length arc, widened by the light's radius.
				arc_a = arc_best_dir;
				arc_b = arc_best_dir;
				float light_dist = max(distance(lights.data[arc_best_light].position, position), 1e-4);
				width = atan(lights.data[arc_best_light].size, light_dist);
				fitted = true;
			}
			float intensity_enc = arc_encode_log(intensity * bake_params.exposure_normalization);
			if (fitted && intensity_enc > 0.0) {
				imageStore(emitter_arc_a, arc_pos, vec4(arc_encode_dir(arc_a, normal), clamp(width / ARC_WIDTH_MAX, 0.0, 1.0), second_enc));
				imageStore(emitter_arc_b, arc_pos, vec4(arc_encode_dir(arc_b, normal), intensity_enc, key));
				stored = true;
			}
		}
		if (!stored) {
			// Keep the previous winner (straight up, zero intensity on the first
			// batch), with this batch's lights in the runner-up.
			imageStore(emitter_arc_a, arc_pos, vec4(prev_a.rgb, second_enc));
			if (first_light_batch) {
				imageStore(emitter_arc_b, arc_pos, vec4(0.5, 0.5, 0.0, 0.0));
			}
		}
	}
#endif
	// </ELIM>

#endif

#ifdef MODE_BOUNCE_LIGHT

#ifdef USE_SH_LIGHTMAPS
	vec4 sh_accum[4] = vec4[](
			vec4(0.0, 0.0, 0.0, 1.0),
			vec4(0.0, 0.0, 0.0, 1.0),
			vec4(0.0, 0.0, 0.0, 1.0),
			vec4(0.0, 0.0, 0.0, 1.0));
#else
	vec3 light_accum = vec3(0.0);
#endif

	// <ELIM> Buried texels (killed by the unocclude pass) stay empty.
	if (texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).w < 0.5) {
		return;
	}
	// </ELIM>

	// Retrieve starting normal and position.
	// <ELIM>
	// vec3 normal = texelFetch(sampler2DArray(source_normal, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).xyz;
	const vec4 normal_texel = texelFetch(sampler2DArray(source_normal, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0);
	vec3 normal = normal_texel.xyz;
	// </ELIM>
	if (length(normal) < 0.5) {
		// The pixel is empty, skip processing it.
		return;
	}

	// <ELIM> The passes the direct light counted are the ones to trace: stand-ins only
	// where the texel has no proper sample.
#ifdef USE_SH_LIGHTMAPS
	const float sample_count = imageLoad(accum_light, ivec3(atlas_pos, params.atlas_slice * 4)).a;
#else
	const float sample_count = imageLoad(accum_light, ivec3(atlas_pos, params.atlas_slice)).a;
#endif
	if (sample_count > 0.0 && is_stand_in(normal_texel.w, texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).w)) {
		return;
	}
	const float ray_total = float(params.ray_count) * max(abs(sample_count), 1.0);
	// </ELIM>

	vec3 position = texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).xyz;
	int neighbor_offset = atlas_pos.x < bake_params.atlas_size.x - 1 ? 1 : -1;
	vec3 neighbor_position = texelFetch(sampler2DArray(source_position, linear_sampler), ivec3(atlas_pos + ivec2(neighbor_offset, 0), params.atlas_slice), 0).xyz;
	float texel_size_world_space = distance(position, neighbor_position);
	// <ELIM> Seeded per ray below, so the result does not depend on how the rays
	// are batched (batch sizes follow measured GPU time).
	// uint noise = random_seed(ivec3(params.ray_from, atlas_pos));
	// </ELIM>
	// <ELIM> Rays are cosine-distributed, so the hit fraction is cosine-weighted.
	uint sky_hits = 0u;
#ifdef TRACK_BOUNCED_GROUPS
	for (int group = 0; group < LIGHT_GROUP_INDIRECT_COUNT; group++) {
		bounced_groups[group] = vec3(0.0);
	}
#endif
	// </ELIM>
	for (uint i = params.ray_from; i < params.ray_to; i++) {
		// <ELIM>
		uint noise = random_seed(ivec3(i, atlas_pos));
		// </ELIM>
		vec3 ray_dir = generate_ray_dir_from_normal(normal, noise);
		// <ELIM>
#ifdef USE_EVEN_RAYS
		ray_dir = cosine_ray_dir(normal, even_point(even_offset(random_seed(ivec3(atlas_pos, 0x5EED))), i));
#endif
		// vec3 light = trace_indirect_light(position, ray_dir, noise, texel_size_world_space);
		bool sky_seen;
		vec3 light = trace_indirect_light(position, ray_dir, noise, texel_size_world_space, sky_seen);
		sky_hits += sky_seen ? 1u : 0u;
		// </ELIM>

#ifdef USE_SH_LIGHTMAPS
		// These coefficients include the factored out SH evaluation, diffuse convolution, and final application, as well as the BRDF 1/PI and the spherical monte carlo factor.
		// LO: 1/(2*sqrtPI) * 1/(2*sqrtPI) * PI * PI * 1/PI = 0.25
		// L1: sqrt(3/(4*pi)) * sqrt(3/(4*pi)) * (PI*2/3) * (2 * PI) * 1/PI = 1.0
		// Note: This only works because we aren't scaling, rotating, or combing harmonics, we are just directing applying them in the shader.

		float c[4] = float[](
				0.25, //l0
				ray_dir.y, //l1n1
				ray_dir.z, //l1n0
				ray_dir.x //l1p1
		);

		for (uint j = 0; j < 4; j++) {
			sh_accum[j].rgb += light * c[j];
		}
#else
		light_accum += light;
#endif
	}

	// Add the averaged result to the accumulated light texture.
#ifdef USE_SH_LIGHTMAPS
	// <ELIM> Rounded like the direct pass's stores (see lm_round_half).
	const uint round_seed = random_seed(ivec3(atlas_pos, 0x20000000 + int(params.ray_from) * 8));
	// </ELIM>
	for (int i = 0; i < 4; i++) {
		vec4 accum = imageLoad(accum_light, ivec3(atlas_pos, params.atlas_slice * 4 + i));
		// <ELIM>
		// accum.rgb += sh_accum[i].rgb / float(params.ray_count);
		accum.rgb += sh_accum[i].rgb / ray_total;
		// imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice * 4 + i), accum);
		imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice * 4 + i), lm_round_half_rgb(accum, round_seed + uint(i)));
		// </ELIM>
	}
#else
	// <ELIM>
	const uint round_seed = random_seed(ivec3(atlas_pos, 0x20000000 + int(params.ray_from) * 8));
	// </ELIM>
	vec4 accum = imageLoad(accum_light, ivec3(atlas_pos, params.atlas_slice));
	// <ELIM>
	// accum.rgb += light_accum / float(params.ray_count);
	accum.rgb += light_accum / ray_total;
	// imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice), accum);
	imageStore(accum_light, ivec3(atlas_pos, params.atlas_slice), lm_round_half_rgb(accum, round_seed));
#ifdef TRACK_BOUNCED_GROUPS
	for (int group = 0; group < LIGHT_GROUP_INDIRECT_COUNT; group++) {
		const ivec3 group_pos = ivec3(atlas_pos, params.atlas_slice + group * LIGHT_GROUP_SLICES);
		const vec3 group_light = imageLoad(indirect_groups, group_pos).rgb + bounced_groups[group] / ray_total;
		imageStore(indirect_groups, group_pos, lm_round_half_rgb(vec4(group_light, sample_count), round_seed + 1u + uint(group)));
	}
#endif
	// </ELIM>
#endif

	// <ELIM>
#ifdef USE_SKY_VISIBILITY
	{
		const ivec3 sky_pos = ivec3(atlas_pos, params.atlas_slice);
		imageStore(sky_visibility, sky_pos, mask_encode(mask_decode(imageLoad(sky_visibility, sky_pos)) + float(sky_hits) / ray_total, sample_count));
	}
#endif
	// </ELIM>

#endif

#ifdef MODE_UNOCCLUDE

	//texel_size = 0.5;
	//compute tangents

	vec4 position_alpha = imageLoad(position, ivec3(atlas_pos, params.atlas_slice));
	// <ELIM> The wireframe pass leaves fractional alpha (line coverage) on chart-edge
	// texels. Sub-0.5 ones are skipped by every light pass and filled by dilate,
	// but they keep a valid normal and the raster's face normal in this mask slot,
	// so the denoiser averaged their black into the edge. Flag them occluded like a
	// killed texel. (Lighting them in place instead samples exactly on the edge and
	// self-shadows at concave corners.)
	if (position_alpha.a < 0.5) {
		if (position_alpha.a > 0.0) {
			imageStore(unocclude, ivec3(atlas_pos, params.atlas_slice), vec4(1.0, 0.0, 0.0, 0.0));
		}
		return;
	}
	// </ELIM>

	vec3 vertex_pos = position_alpha.xyz;
	vec4 normal_tsize = imageLoad(unocclude, ivec3(atlas_pos, params.atlas_slice));

	vec3 face_normal = normal_tsize.xyz;
	float texel_size = normal_tsize.w;

	vec3 v0 = abs(face_normal.z) < 0.999 ? vec3(0.0, 0.0, 1.0) : vec3(0.0, 1.0, 0.0);
	vec3 tangent = normalize(cross(v0, face_normal));
	vec3 bitangent = normalize(cross(tangent, face_normal));
	vec3 base_pos = vertex_pos + face_normal * bake_params.bias; // Raise a bit.

	// <ELIM> Jittered passes rely on finding every sample in or against a solid, so they
	// look along the diagonals too: a wall may stand at any angle to the tangents.
#ifdef USE_JITTERED_PASSES
	const int direction_count = 8;
	const vec3 diagonal_a = (tangent + bitangent) * sqrt(0.5);
	const vec3 diagonal_b = (tangent - bitangent) * sqrt(0.5);
	vec3 rays[direction_count] = vec3[](tangent, bitangent, -tangent, -bitangent, diagonal_a, diagonal_b, -diagonal_a, -diagonal_b);
#else
	const int direction_count = 4;
	vec3 rays[direction_count] = vec3[](tangent, bitangent, -tangent, -bitangent);
#endif
	// </ELIM>
	float min_d = 1e20;
	float unocclude_mask = 0.0;

	// <ELIM> The denoiser averages denoiser_range texels around each one, and those inside
	// a solid have to be found to stay out. With jittered passes MODE_DILATE must know
	// them as well. It searches a texel of the lightmap around the texels at a solid's
	// face, some of which lie that far inside themselves.
#ifdef USE_JITTERED_PASSES
	const float reach = texel_size * (max(float(params.denoiser_range), 2.0 * bake_params.supersampling_factor) + 1.0);
#else
	const float reach = texel_size * params.denoiser_range;
#endif
	// </ELIM>

	for (int i = 0; i < direction_count; i++) {
		// <ELIM>
		// vec3 ray_to = base_pos + rays[i] * texel_size * params.denoiser_range;
		vec3 ray_to = base_pos + rays[i] * reach;
		// </ELIM>
		float d;
		vec3 norm;

		if (trace_ray_closest_hit_distance(base_pos, ray_to, d, norm) == RAY_BACK) {
			unocclude_mask = 1.0;
			if (d <= texel_size && d < min_d) {
				// <ELIM> Buried texel: its sample point sits inside overlapping brush
				// geometry (Quake maps never CSG-clip brushes). Upstream relocates it out
				// of the solid, which on thin outer shells often lands on the sunlit side
				// and bleeds across the seam. Kill it; dilate fills it from neighbours.
				position_alpha.a = 0.0;
				min_d = d;
				// </ELIM>
			}
		}
	}

	// <ELIM> Samples inside a solid but too deep to be killed above, and those against a
	// wall, on either side of it. Rays pass through what is less than a bias ahead, and
	// light rays start a bias away, so this search starts behind the sample and ends a
	// little past that. The ray away from a wall finds the samples just inside it.
#ifdef USE_JITTERED_PASSES
	bool poor = unocclude_mask > 0.0;
	for (int i = 0; i < direction_count && !poor; i++) {
		const vec3 behind = base_pos - rays[i] * bake_params.bias * 2.0;
		float d;
		vec3 norm;
		poor = trace_ray_closest_hit_distance(behind, base_pos + rays[i] * bake_params.bias * 3.0, d, norm) == RAY_FRONT;
	}
	if (poor) {
		position_alpha.a = min(position_alpha.a, STAND_IN_POSITION_ALPHA);
	}
#endif
	// </ELIM>

	position_alpha.xyz = vertex_pos;

	imageStore(position, ivec3(atlas_pos, params.atlas_slice), position_alpha);
	imageStore(unocclude, ivec3(atlas_pos, params.atlas_slice), vec4(unocclude_mask, 0, 0, 0));

#endif

#ifdef MODE_LIGHT_PROBES

	vec3 position = probe_positions.data[probe_index].xyz;

	vec4 probe_sh_accum[9] = vec4[](
			vec4(0.0),
			vec4(0.0),
			vec4(0.0),
			vec4(0.0),
			vec4(0.0),
			vec4(0.0),
			vec4(0.0),
			vec4(0.0),
			vec4(0.0));

	uint noise = random_seed(ivec3(params.ray_from, probe_index, 49502741 /* some prime */));
	for (uint i = params.ray_from; i < params.ray_to; i++) {
		vec3 ray_dir = generate_sphere_uniform_direction(noise);
		// <ELIM>
		// vec3 light = trace_indirect_light(position, ray_dir, noise, 0.0);
		bool sky_seen;
		vec3 light = trace_indirect_light(position, ray_dir, noise, 0.0, sky_seen);
		// </ELIM>

		float c[9] = float[](
				0.282095, //l0
				0.488603 * ray_dir.y, //l1n1
				0.488603 * ray_dir.z, //l1n0
				0.488603 * ray_dir.x, //l1p1
				1.092548 * ray_dir.x * ray_dir.y, //l2n2
				1.092548 * ray_dir.y * ray_dir.z, //l2n1
				0.315392 * (3.0 * ray_dir.z * ray_dir.z - 1.0), //l20
				1.092548 * ray_dir.x * ray_dir.z, //l2p1
				0.546274 * (ray_dir.x * ray_dir.x - ray_dir.y * ray_dir.y) //l2p2
		);

		for (uint j = 0; j < 9; j++) {
			probe_sh_accum[j].rgb += light * c[j];
		}
	}

	// <ELIM> The share of rays begun inside geometry rides in the alpha of the
	// second coefficient, scaled like the light: 4 times the share once every
	// pass has run. Nothing at runtime reads a coefficient's alpha.
	probe_sh_accum[1].a = probe_rays_begun_inside;
	// </ELIM>

	if (params.ray_from > 0) {
		for (uint j = 0; j < 9; j++) { //accum from existing
			probe_sh_accum[j] += light_probes.data[probe_index * 9 + j];
		}
	}

	if (params.ray_to == params.ray_count) {
		for (uint j = 0; j < 9; j++) { //accum from existing
			probe_sh_accum[j] *= 4.0 / float(params.ray_count);
		}
	}

	for (uint j = 0; j < 9; j++) { //accum from existing
		light_probes.data[probe_index * 9 + j] = probe_sh_accum[j];
	}

#endif

#ifdef MODE_DILATE

	const int max_radius = int(4.0 * bake_params.supersampling_factor);
	const ivec2 directions[8] = ivec2[8](ivec2(-1, 0), ivec2(0, 1), ivec2(1, 0), ivec2(0, -1), ivec2(-1, -1), ivec2(-1, 1), ivec2(1, -1), ivec2(1, 1));

	vec4 texel_color = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0);

	// <ELIM> The search below starts at the neighbours, so a lit texel takes its left
	// neighbour's light and the whole atlas moves by a texel. Jittered samples are
	// centred on their texel, so there a lit texel keeps its own light.
	// One with only stand-ins gives way to a properly sampled texel within one texel of
	// the lightmap. An empty one takes a stand-in when nothing better is as near: past
	// it may be another chart.
	int search_radius = max_radius;
#ifdef USE_JITTERED_PASSES
	if (texel_color.a > 0.5) {
		imageStore(dest_light, ivec3(atlas_pos, params.atlas_slice), vec4(texel_color.rgb, 1.0));
		return;
	}
	vec4 stand_in = texel_color;
	const bool is_empty = stand_in.a == 0.0;
	if (!is_empty) {
		search_radius = max(int(bake_params.supersampling_factor), 1);
	}
#endif
	// for (int radius = 1; radius <= max_radius; radius++) {
	for (int radius = 1; radius <= search_radius; radius++) {
		// </ELIM>
		for (uint i = 0; i < 8; i++) {
			const ivec2 sample_pos = atlas_pos + directions[i] * radius;
			// Texture bounds check for robustness.
			if (any(lessThan(sample_pos, ivec2(0))) ||
					any(greaterThanEqual(sample_pos, textureSize(source_light, 0).xy))) {
				continue;
			}

			vec4 neighbor_color = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(sample_pos, params.atlas_slice), 0);
			// <ELIM>
#ifdef USE_JITTERED_PASSES
			if (stand_in.a == 0.0) {
				stand_in = neighbor_color;
			}
#endif
			// </ELIM>
			if (neighbor_color.a > 0.5) {
				texel_color = neighbor_color;
				break;
			}
		}

		if (texel_color.a > 0.5) {
			break;
		}
		// <ELIM>
#ifdef USE_JITTERED_PASSES
		if (is_empty && stand_in.a != 0.0) {
			break;
		}
#endif
		// </ELIM>
	}

	// <ELIM>
#ifdef USE_JITTERED_PASSES
	if (texel_color.a <= 0.5) {
		texel_color = vec4(stand_in.rgb, stand_in.a != 0.0 ? 1.0 : 0.0);
	}
#endif
	// </ELIM>

	imageStore(dest_light, ivec3(atlas_pos, params.atlas_slice), texel_color);

#endif

#ifdef MODE_DENOISE
	// Joint Non-local means (JNLM) denoiser.
	//
	// Based on YoctoImageDenoiser's JNLM implementation with corrections from "Nonlinearly Weighted First-order Regression for Denoising Monte Carlo Renderings".
	//
	// <https://github.com/ManuelPrandini/YoctoImageDenoiser/blob/06e19489dd64e47792acffde536393802ba48607/libs/yocto_extension/yocto_extension.cpp#L207>
	// <https://benedikt-bitterli.me/nfor/nfor.pdf>
	//
	// MIT License
	//
	// Copyright (c) 2020 ManuelPrandini
	//
	// Permission is hereby granted, free of charge, to any person obtaining a copy
	// of this software and associated documentation files (the "Software"), to deal
	// in the Software without restriction, including without limitation the rights
	// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
	// copies of the Software, and to permit persons to whom the Software is
	// furnished to do so, subject to the following conditions:
	//
	// The above copyright notice and this permission notice shall be included in all
	// copies or substantial portions of the Software.
	//
	// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
	// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
	// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
	// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
	// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
	// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
	// SOFTWARE.
	//
	// Most of the constants below have been hand-picked to fit the common scenarios lightmaps
	// are generated with, but they can be altered freely to experiment and achieve better results.

	// Half the size of the patch window around each pixel that is weighted to compute the denoised pixel.
	// A value of 1 represents a 3x3 window, a value of 2 a 5x5 window, etc.
	const int HALF_PATCH_WINDOW = 3;

	// Half the size of the search window around each pixel that is denoised and weighted to compute the denoised pixel.
	const int HALF_SEARCH_WINDOW = denoise_params.half_search_window;

	// For all of the following sigma values, smaller values will give less weight to pixels that have a bigger distance
	// in the feature being evaluated. Therefore, smaller values are likely to cause more noise to appear, but will also
	// cause less features to be erased in the process.

	// Controls how much the spatial distance of the pixels influences the denoising weight.
	const float SIGMA_SPATIAL = denoise_params.spatial_bandwidth;

	// Controls how much the light color distance of the pixels influences the denoising weight.
	const float SIGMA_LIGHT = denoise_params.light_bandwidth;

	// Controls how much the albedo color distance of the pixels influences the denoising weight.
	const float SIGMA_ALBEDO = denoise_params.albedo_bandwidth;

	// Controls how much the normal vector distance of the pixels influences the denoising weight.
	const float SIGMA_NORMAL = denoise_params.normal_bandwidth;

	// Strength of the filter. The original paper recommends values around 10 to 15 times the Sigma parameter.
	const float FILTER_VALUE = denoise_params.filter_strength * SIGMA_LIGHT;

	// Formula constants.
	const int PATCH_WINDOW_DIMENSION = (HALF_PATCH_WINDOW * 2 + 1);
	const int PATCH_WINDOW_DIMENSION_SQUARE = (PATCH_WINDOW_DIMENSION * PATCH_WINDOW_DIMENSION);
	const float TWO_SIGMA_SPATIAL_SQUARE = 2.0f * SIGMA_SPATIAL * SIGMA_SPATIAL;
	const float TWO_SIGMA_LIGHT_SQUARE = 2.0f * SIGMA_LIGHT * SIGMA_LIGHT;
	const float TWO_SIGMA_ALBEDO_SQUARE = 2.0f * SIGMA_ALBEDO * SIGMA_ALBEDO;
	const float TWO_SIGMA_NORMAL_SQUARE = 2.0f * SIGMA_NORMAL * SIGMA_NORMAL;
	const float FILTER_SQUARE_TWO_SIGMA_LIGHT_SQUARE = FILTER_VALUE * FILTER_VALUE * TWO_SIGMA_LIGHT_SQUARE;
	const float EPSILON = 1e-6f;

	const uint slice_count = denoise_params.slice_count;
	const uint slice_base = params.atlas_slice * slice_count;
	const bool is_directional = (slice_count == 4);

	for (uint i = 0; i < slice_count; i++) {
		uint lightmap_slice = slice_base + i;
		vec3 denoised_rgb = vec3(0.0f);
		vec4 input_light = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(atlas_pos, lightmap_slice), 0);
		vec3 input_albedo = texelFetch(sampler2DArray(albedo_tex, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).rgb;
		vec3 input_normal = texelFetch(sampler2DArray(source_normal, linear_sampler), ivec3(atlas_pos, params.atlas_slice), 0).xyz;
		if (length(input_normal) > EPSILON) {
			// Compute the denoised pixel if the normal is valid.
			float sum_weights = 0.0f;
			vec3 input_rgb = input_light.rgb;
			for (int search_y = -HALF_SEARCH_WINDOW; search_y <= HALF_SEARCH_WINDOW; search_y++) {
				for (int search_x = -HALF_SEARCH_WINDOW; search_x <= HALF_SEARCH_WINDOW; search_x++) {
					ivec2 search_pos = atlas_pos + ivec2(search_x, search_y);
					vec3 search_rgb = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(search_pos, lightmap_slice), 0).rgb;
					vec3 search_albedo = texelFetch(sampler2DArray(albedo_tex, linear_sampler), ivec3(search_pos, params.atlas_slice), 0).rgb;
					vec3 search_normal = texelFetch(sampler2DArray(source_normal, linear_sampler), ivec3(search_pos, params.atlas_slice), 0).xyz;
					float search_occlusion = texelFetch(sampler2DArray(unocclude_mask, linear_sampler), ivec3(search_pos, params.atlas_slice), 0).r;
					// <ELIM> That mask is one pass's. The light's alpha says whether any
					// pass sampled the texel properly (see is_stand_in).
#ifdef USE_JITTERED_PASSES
					search_occlusion = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(search_pos, lightmap_slice), 0).a > 0.5 ? 0.0 : 1.0;
#endif
					// </ELIM>
					float patch_square_dist = 0.0f;
					for (int offset_y = -HALF_PATCH_WINDOW; offset_y <= HALF_PATCH_WINDOW; offset_y++) {
						for (int offset_x = -HALF_PATCH_WINDOW; offset_x <= HALF_PATCH_WINDOW; offset_x++) {
							ivec2 offset_input_pos = atlas_pos + ivec2(offset_x, offset_y);
							ivec2 offset_search_pos = search_pos + ivec2(offset_x, offset_y);
							vec3 offset_input_rgb = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(offset_input_pos, slice_base), 0).rgb;
							vec3 offset_search_rgb = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(offset_search_pos, slice_base), 0).rgb;
							vec3 offset_delta_rgb = offset_input_rgb - offset_search_rgb;

							if (is_directional) {
								// Since L0 data is 1/4 the value of a regular lightmap,
								// we have to multiply it by 4.
								offset_delta_rgb *= 4.0;
							}

							patch_square_dist += dot(offset_delta_rgb, offset_delta_rgb) - TWO_SIGMA_LIGHT_SQUARE;
						}
					}

					patch_square_dist = max(0.0f, patch_square_dist / (3.0f * PATCH_WINDOW_DIMENSION_SQUARE));

					float weight = 1.0f;

					// Ignore weight if search position is out of bounds.
					weight *= step(0, search_pos.x) * step(search_pos.x, bake_params.atlas_size.x - 1);
					weight *= step(0, search_pos.y) * step(search_pos.y, bake_params.atlas_size.y - 1);

					// Ignore weight if normal is zero length.
					weight *= step(EPSILON, length(search_normal));

					// Weight with pixel distance.
					vec2 pixel_delta = vec2(search_x, search_y);
					float pixel_square_dist = dot(pixel_delta, pixel_delta);
					weight *= exp(-pixel_square_dist / TWO_SIGMA_SPATIAL_SQUARE);

					// Weight with patch.
					weight *= exp(-patch_square_dist / FILTER_SQUARE_TWO_SIGMA_LIGHT_SQUARE);

					// Weight with albedo.
					vec3 albedo_delta = input_albedo - search_albedo;
					float albedo_square_dist = dot(albedo_delta, albedo_delta);
					weight *= exp(-albedo_square_dist / TWO_SIGMA_ALBEDO_SQUARE);

					// Weight with normal.
					vec3 normal_delta = input_normal - search_normal;
					float normal_square_dist = dot(normal_delta, normal_delta);
					weight *= exp(-normal_square_dist / TWO_SIGMA_NORMAL_SQUARE);

					// Weight with occlusion.
					weight *= 1.0 - search_occlusion;

					denoised_rgb += weight * search_rgb;
					sum_weights += weight;
				}
			}

			// Avoid division by zero if no weights were accumulated.
			denoised_rgb = sum_weights > EPSILON ? denoised_rgb / sum_weights : input_rgb;
		} else {
			// Ignore pixels where the normal is empty, just copy the light color.
			denoised_rgb = input_light.rgb;
		}

		imageStore(dest_light, ivec3(atlas_pos, lightmap_slice), vec4(denoised_rgb, input_light.a));
	}
#endif

#ifdef MODE_PACK_L1_COEFFS
	vec4 base_coeff = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(atlas_pos, params.atlas_slice * 4), 0);
	imageStore(dest_light, ivec3(atlas_pos, params.atlas_slice * 4), base_coeff);

	for (int i = 1; i < 4; i++) {
		vec4 c = texelFetch(sampler2DArray(source_light, linear_sampler), ivec3(atlas_pos, params.atlas_slice * 4 + i), 0);
		c.rgb /= (base_coeff.rgb * 8.0 + vec3(1e-6f));
		c.rgb = clamp(c.rgb + vec3(0.5), vec3(0.0), vec3(1.0));

		imageStore(dest_light, ivec3(atlas_pos, params.atlas_slice * 4 + i), c);
	}
#endif

	// <ELIM> A finished mask becomes plain grey for denoise and dilate.
#ifdef MODE_DECODE_MASK
	{
		const ivec3 mask_pos = ivec3(atlas_pos, params.atlas_slice);
		const vec4 encoded = imageLoad(mask_image, mask_pos);
		if (encoded.a > 0.0) {
			imageStore(mask_image, mask_pos, vec4(vec3(clamp(mask_decode(encoded), 0.0, 1.0)), encoded.a));
		}
	}
#endif
	// </ELIM>

	// <ELIM> Saved lighting was traced with the stand-ins its own denoiser range asked for
	// (see MODE_UNOCCLUDE). The first pass marks every texel anew, and each later one
	// marks what it samples properly.
#ifdef MODE_MARK_STAND_INS
	{
		const ivec3 mark_pos = ivec3(atlas_pos, params.atlas_slice);
		const vec4 sample_normal = texelFetch(sampler2DArray(source_normal, linear_sampler), mark_pos, 0);
		const float sample_alpha = texelFetch(sampler2DArray(source_position, linear_sampler), mark_pos, 0).w;
		const bool is_sampled = length(sample_normal.xyz) >= 0.5 && sample_alpha >= 0.5;
		const bool is_proper = is_sampled && !is_stand_in(sample_normal.w, sample_alpha);
		vec4 light = imageLoad(light_image, mark_pos);
		if (light.a == 0.0 || (!is_proper && params.jitter_pass > 0u)) {
			return;
		}

		const float mark = is_proper ? 1.0 : -1.0;
		imageStore(light_image, mark_pos, vec4(light.rgb, abs(light.a) * mark));
#ifdef USE_SHADOWMASK
		imageStore(shadowmask_image, mark_pos, vec4(imageLoad(shadowmask_image, mark_pos).rgb, is_proper ? 1.0 : STAND_IN_MASK_ALPHA));
#endif
#ifdef USE_SKY_VISIBILITY
		imageStore(sky_visibility_image, mark_pos, vec4(imageLoad(sky_visibility_image, mark_pos).rgb, is_proper ? 1.0 : STAND_IN_MASK_ALPHA));
#endif
#ifdef USE_EMITTER_ARCS
		const vec4 arc = imageLoad(emitter_arc_a_image, mark_pos);
		imageStore(emitter_arc_a_image, mark_pos, vec4(arc.rgb, abs(arc.a) * mark));
#endif
	}
#endif
	// </ELIM>

	// <ELIM> Emitter-arc layers. Gutter texels take their nearest processed
	// neighbour, the same search as MODE_DILATE; that pass cannot be reused because
	// it keys on alpha, which these layers spend on data. The sun mask is already
	// dilated.
#ifdef MODE_PACK_EMITTER_ARCS
	{
		ivec3 arc_pos = ivec3(atlas_pos, params.atlas_slice);
		vec4 arc_a = texelFetch(sampler2DArray(source_arc_a, linear_sampler), arc_pos, 0);
		vec4 arc_b = texelFetch(sampler2DArray(source_arc_b, linear_sampler), arc_pos, 0);
		if (arc_a.a < 0.5) {
			// A negative alpha is a stand-in sample's: see MODE_DILATE.
			const bool is_empty = arc_a.a == 0.0;
			vec4 stand_in_a = arc_a;
			vec4 stand_in_b = arc_b;
			const int max_radius = int((is_empty ? 4.0 : 1.0) * bake_params.supersampling_factor);
			const ivec2 directions[8] = ivec2[8](ivec2(-1, 0), ivec2(0, 1), ivec2(1, 0), ivec2(0, -1), ivec2(-1, -1), ivec2(-1, 1), ivec2(1, -1), ivec2(1, 1));
			for (int radius = 1; radius <= max_radius && arc_a.a < 0.5 && !(is_empty && stand_in_a.a != 0.0); radius++) {
				for (uint i = 0; i < 8; i++) {
					const ivec2 sample_pos = atlas_pos + directions[i] * radius;
					if (any(lessThan(sample_pos, ivec2(0))) || any(greaterThanEqual(sample_pos, textureSize(source_arc_a, 0).xy))) {
						continue;
					}
					vec4 neighbor_a = texelFetch(sampler2DArray(source_arc_a, linear_sampler), ivec3(sample_pos, params.atlas_slice), 0);
					if (neighbor_a.a > 0.5) {
						arc_a = neighbor_a;
						arc_b = texelFetch(sampler2DArray(source_arc_b, linear_sampler), ivec3(sample_pos, params.atlas_slice), 0);
						break;
					}
					if (stand_in_a.a == 0.0 && neighbor_a.a < 0.0) {
						stand_in_a = neighbor_a;
						stand_in_b = texelFetch(sampler2DArray(source_arc_b, linear_sampler), ivec3(sample_pos, params.atlas_slice), 0);
					}
				}
			}
			if (arc_a.a < 0.5 && stand_in_a.a < 0.0) {
				arc_a = vec4(stand_in_a.rgb, -stand_in_a.a);
				arc_b = stand_in_b;
			}
		}
		if (arc_a.a < 0.5) {
			// Beyond the search radius: no light, straight up.
			arc_a = vec4(0.5, 0.5, 0.0, 0.0);
			arc_b = vec4(0.5, 0.5, 0.0, 0.0);
		}
		float sun = 0.0;
		if (bake_params.shadowmask_light_idx >= 0) {
			sun = texelFetch(sampler2DArray(source_shadowmask, linear_sampler), arc_pos, 0).r;
		}
		float runner_up = 0.0;
		float winner = arc_decode_log(arc_b.a);
		if (winner > 0.0) {
			runner_up = clamp(arc_decode_log(arc_a.a - 1.0) / winner, 0.0, 1.0);
		}
		imageStore(dest_arc_a, arc_pos, vec4(arc_a.rgb, sun));
		imageStore(dest_arc_b, arc_pos, vec4(arc_b.rg, runner_up, arc_b.b));
	}
#endif
	// </ELIM>
}
