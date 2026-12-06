
layout(set = 0, binding = 0) uniform BakeParameters {
	vec3 world_size;
	float bias;

	vec3 to_cell_offset;
	int grid_size;

	vec3 to_cell_size;
	uint light_count;

	mat3x4 env_transform;

	ivec2 atlas_size;
	float exposure_normalization;
	uint bounces;

	float bounce_indirect_energy;
	int shadowmask_light_idx;
	uint transparency_rays;
	float supersampling_factor;

	// <ELIM> Bounce chroma boost. Scalar only: std140 pads the struct tail to the
	// 16-byte multiple the C++ side spells out explicitly. 1.0 = upstream-identical.
	float bounce_saturation;
	// </ELIM>
	// <ELIM> Light-surface brightness caps, one per capped emitter class: rgb = the
	// class colour over its luminance, a = the cap. Only read under USE_LIGHT_CAP.
	vec4 light_cap[4];
	float light_cap_knee; // The knee as a fraction of the cap.
	uint light_cap_count;
	// </ELIM>
}
bake_params;

struct Vertex {
	vec3 position;
	float normal_z;
	vec2 uv;
	vec2 normal_xy;
};

layout(set = 0, binding = 1, std430) restrict readonly buffer Vertices {
	Vertex data[];
}
vertices;

#define CULL_DISABLED 0
#define CULL_FRONT 1
#define CULL_BACK 2

// <ELIM> Per-surface bake flags in Triangle.surface_flags. A trace-only face owns
// no atlas chart, so it is never atlas-sampled: a non-sky one is opaque black
// (seals the bake, zero bounce). A face may carry both bits; sky checks run first.
#define SURFACE_FLAG_SKY 1u
#define SURFACE_FLAG_TRACE_ONLY 2u
// Emission integrated analytically as AREA_POLY lights; the bounce pass must not
// add it again.
#define SURFACE_FLAG_SURFACE_LIGHT 4u
// </ELIM>

struct Triangle {
	uvec3 indices;
	uint slice;
	vec3 min_bounds;
	uint cull_mode;
	vec3 max_bounds;
	// <ELIM> SURFACE_FLAG_* bits, in the old padding slot.
	// uint pad1;
	uint surface_flags;
	// </ELIM>
};

struct ClusterAABB {
	vec3 min_bounds;
	uint pad0;
	vec3 max_bounds;
	uint pad1;
};

layout(set = 0, binding = 2, std430) restrict readonly buffer Triangles {
	Triangle data[];
}
triangles;

layout(set = 0, binding = 3, std430) restrict readonly buffer TriangleIndices {
	uint data[];
}
triangle_indices;

#define LIGHT_TYPE_DIRECTIONAL 0
#define LIGHT_TYPE_OMNI 1
#define LIGHT_TYPE_SPOT 2
// <ELIM> Analytic polygonal surface light; must match
// Lightmapper::LIGHT_TYPE_AREA_POLY. For this type: direction = island normal,
// attenuation = island area, size = bounding radius, pad = first vec4 index into
// poly_verts, cos_spot_angle = bit-cast triangle count, inv_spot_attenuation =
// bit-cast fixture id, shadow_blur = bit-cast brightness-cap class (0xFFFFFFFF:
// uncapped).
#define LIGHT_TYPE_AREA_POLY 3
// </ELIM>

struct Light {
	vec3 position;
	uint type;

	vec3 direction;
	float energy;

	vec3 color;
	float size;

	float range;
	float attenuation;
	float cos_spot_angle;
	float inv_spot_attenuation;

	float indirect_energy;
	float shadow_blur;
	bool static_bake;
	uint pad;
};

layout(set = 0, binding = 4, std430) restrict readonly buffer Lights {
	Light data[];
}
lights;

struct Seam {
	uvec2 a;
	uvec2 b;
};

layout(set = 0, binding = 5, std430) restrict readonly buffer Seams {
	Seam data[];
}
seams;

layout(set = 0, binding = 6, std430) restrict readonly buffer Probes {
	vec4 data[];
}
probe_positions;

layout(set = 0, binding = 7) uniform utexture3D grid;

layout(set = 0, binding = 8) uniform texture2DArray albedo_tex;
layout(set = 0, binding = 9) uniform texture2DArray emission_tex;

layout(set = 0, binding = 10) uniform sampler linear_sampler;

layout(set = 0, binding = 11, std430) restrict readonly buffer ClusterIndices {
	uint data[];
}
cluster_indices;

layout(set = 0, binding = 12, std430) restrict readonly buffer ClusterAABBs {
	ClusterAABB data[];
}
cluster_aabbs;

// <ELIM> Surface-light island polygons: triples of vec4 forming triangles.
// xyz = world-space vertex, pre-offset by the bake bias along the island
// normal, winding normalized CPU-side so cross(v1-v0, v2-v0) points along the
// island normal. w is unused.
layout(set = 0, binding = 13, std430) restrict readonly buffer PolyVerts {
	vec4 data[];
}
poly_verts;
// </ELIM>

// Fragment action constants
const uint FA_NONE = 0;
const uint FA_SMOOTHEN_POSITION = 1;
