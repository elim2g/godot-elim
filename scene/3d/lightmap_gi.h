/**************************************************************************/
/*  lightmap_gi.h                                                         */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#pragma once

#include "core/templates/local_vector.h"
// <ELIM>
#include "core/os/mutex.h"
// </ELIM>
#include "scene/3d/light_3d.h"
#include "scene/3d/lightmapper.h"
#include "scene/3d/visual_instance_3d.h"

class Sky;
class CameraAttributes;

class LightmapGIData : public Resource {
	GDCLASS(LightmapGIData, Resource);
	RES_BASE_EXTENSION("lmbake")

public:
	enum ShadowmaskMode {
		SHADOWMASK_MODE_NONE,
		SHADOWMASK_MODE_REPLACE,
		SHADOWMASK_MODE_OVERLAY,
		SHADOWMASK_MODE_ONLY,
	};

private:
	// The 'merged' texture atlases actually used by the renderer.
	Ref<TextureLayered> combined_light_texture;
	Ref<TextureLayered> combined_shadowmask_texture;

	// The temporary texture atlas arrays which are used for storage.
	// If a single atlas is too large, it's split and recombined during loading.
	TypedArray<TextureLayered> storage_light_textures;
	TypedArray<TextureLayered> storage_shadowmask_textures;

	bool uses_spherical_harmonics = false;
	bool interior = false;

	bool _uses_packed_directional = false;

	// <ELIM> The shadowmask textures hold emitter-arc layer pairs (Lightmapper::
	// get_emitter_arcs); stored. emitter_specular is the runtime switch for shading
	// them; not stored.
	bool emitter_arcs = false;
	bool emitter_specular = true;
	void _update_emitter_arcs();

	// Sky visibility (Lightmapper::get_sky_visibility_texture): one uncompressed R8
	// layer per atlas slice; stored. Drives the sky reflection's occlusion.
	Ref<TextureLayered> sky_visibility_texture;

	// The probes sit on a lattice (RenderingServer::lightmap_set_probe_lattice);
	// stored. A spacing of 0 is the tetrahedra.
	Vector3 probe_lattice_origin;
	float probe_lattice_spacing = 0.0;
	// </ELIM>

	RID lightmap;
	AABB bounds;
	float baked_exposure = 1.0;
	uint32_t lightprobe_hash = 0;

	struct User {
		NodePath path;
		int32_t sub_instance = 0;
		Rect2 uv_scale;
		int slice_index = 0;
	};

	Vector<User> users;

	void _set_user_data(const Array &p_data);
	Array _get_user_data() const;
	void _set_probe_data(const Dictionary &p_data);
	Dictionary _get_probe_data() const;

	void _reset_lightmap_textures();
	void _reset_shadowmask_textures();

protected:
	static void _bind_methods();

public:
	void add_user(const NodePath &p_path, const Rect2 &p_uv_scale, int p_slice_index, int32_t p_sub_instance = -1);
	int get_user_count() const;
	NodePath get_user_path(int p_user) const;
	int32_t get_user_sub_instance(int p_user) const;
	Rect2 get_user_lightmap_uv_scale(int p_user) const;
	int get_user_lightmap_slice_index(int p_user) const;
	void clear_users();

#ifndef DISABLE_DEPRECATED
	void set_light_texture(const Ref<TextureLayered> &p_light_texture);
	Ref<TextureLayered> get_light_texture() const;

	void _set_light_textures_data(const Array &p_data);
	Array _get_light_textures_data() const;
#endif

	void set_uses_spherical_harmonics(bool p_enable);
	bool is_using_spherical_harmonics() const;

	void _set_uses_packed_directional(bool p_enable);
	bool _is_using_packed_directional() const;

	void update_shadowmask_mode(ShadowmaskMode p_mode);
	ShadowmaskMode get_shadowmask_mode() const;

	bool is_interior() const;
	float get_baked_exposure() const;

	void set_capture_data(const AABB &p_bounds, bool p_interior, const PackedVector3Array &p_points, const PackedColorArray &p_point_sh, const PackedInt32Array &p_tetrahedra, const PackedInt32Array &p_bsp_tree, float p_baked_exposure, uint32_t p_lightprobe_hash);
	PackedVector3Array get_capture_points() const;
	PackedColorArray get_capture_sh() const;
	PackedInt32Array get_capture_tetrahedra() const;
	PackedInt32Array get_capture_bsp_tree() const;
	uint32_t get_lightprobe_hash() const;

	AABB get_capture_bounds() const;

	// <ELIM>
	void set_emitter_arcs(bool p_enable);
	bool has_emitter_arcs() const;
	void set_emitter_specular(bool p_enable);
	bool is_emitter_specular_enabled() const;
	void set_sky_visibility_texture(const Ref<TextureLayered> &p_texture);
	Ref<TextureLayered> get_sky_visibility_texture() const;
	void set_probe_lattice(const Vector3 &p_origin, float p_spacing);
	void set_probe_lattice_origin(const Vector3 &p_origin);
	Vector3 get_probe_lattice_origin() const;
	void set_probe_lattice_spacing(float p_spacing);
	float get_probe_lattice_spacing() const;
	// </ELIM>

	void clear();

	void set_lightmap_textures(const TypedArray<TextureLayered> &p_data);
	TypedArray<TextureLayered> get_lightmap_textures() const;

	void set_shadowmask_textures(const TypedArray<TextureLayered> &p_data);
	TypedArray<TextureLayered> get_shadowmask_textures() const;
	void clear_shadowmask_textures();
	bool has_shadowmask_textures();

	virtual RID get_rid() const override;
	LightmapGIData();
	~LightmapGIData();
};

class LightmapGI : public VisualInstance3D {
	GDCLASS(LightmapGI, VisualInstance3D);

public:
	enum BakeQuality {
		BAKE_QUALITY_LOW,
		BAKE_QUALITY_MEDIUM,
		BAKE_QUALITY_HIGH,
		BAKE_QUALITY_ULTRA,
	};

	// <ELIM> Values match Lightmapper::BakeStart.
	enum BakeStart {
		BAKE_START_DIRECT,
		BAKE_START_BOUNCES,
		BAKE_START_DENOISER,
	};
	// </ELIM>

	enum GenerateProbes {
		GENERATE_PROBES_DISABLED,
		GENERATE_PROBES_SUBDIV_4,
		GENERATE_PROBES_SUBDIV_8,
		GENERATE_PROBES_SUBDIV_16,
		GENERATE_PROBES_SUBDIV_32,
	};

	enum BakeError {
		BAKE_ERROR_OK,
		BAKE_ERROR_NO_SCENE_ROOT,
		BAKE_ERROR_FOREIGN_DATA,
		BAKE_ERROR_NO_LIGHTMAPPER,
		BAKE_ERROR_NO_SAVE_PATH,
		BAKE_ERROR_NO_MESHES,
		BAKE_ERROR_MESHES_INVALID,
		BAKE_ERROR_CANT_CREATE_IMAGE,
		BAKE_ERROR_USER_ABORTED,
		BAKE_ERROR_TEXTURE_SIZE_TOO_SMALL,
		BAKE_ERROR_LIGHTMAP_TOO_SMALL,
		BAKE_ERROR_ATLAS_TOO_SMALL,
		// <ELIM>
		BAKE_ERROR_OUT_OF_GPU_MEMORY,
		// </ELIM>
	};

	enum EnvironmentMode {
		ENVIRONMENT_MODE_DISABLED,
		ENVIRONMENT_MODE_SCENE,
		ENVIRONMENT_MODE_CUSTOM_SKY,
		ENVIRONMENT_MODE_CUSTOM_COLOR,
	};

private:
	BakeQuality bake_quality = BAKE_QUALITY_MEDIUM;
	bool use_denoiser = true;
	float denoiser_strength = 0.1f;
	int denoiser_range = 10;
	int bounces = 3;
	float bounce_indirect_energy = 1.0;
	// <ELIM> Bounce chroma boost. 1.0 = upstream-identical.
	float bounce_saturation = 1.0;
	// Accumulated passes over sub-texel sample positions. 1 = upstream-identical.
	int jitter_passes = 1;
	// See set_light_steps_path.
	String light_steps_path;
	BakeStart bake_start = BAKE_START_DIRECT;
	BakeStart last_bake_start = BAKE_START_DIRECT;
	// See set_sampling.
	Lightmapper::Sampling sampling;
	Dictionary bake_phases;
	// </ELIM>
	float bias = 0.0005;
	float texel_scale = 1.0;
	int max_texture_size = 16384;
	bool supersampling_enabled = false;
	float supersampling_factor = 2.0;
	bool interior = false;
	EnvironmentMode environment_mode = ENVIRONMENT_MODE_SCENE;
	Ref<Sky> environment_custom_sky;
	Color environment_custom_color = Color(1, 1, 1);
	float environment_custom_energy = 1.0;
	bool directional = false;
	bool use_texture_for_bounces = true;
	LightmapGIData::ShadowmaskMode shadowmask_mode = LightmapGIData::SHADOWMASK_MODE_NONE;
	GenerateProbes gen_probes = GENERATE_PROBES_SUBDIV_8;
	// <ELIM> See set_probe_lattice.
	Vector3 probe_lattice_origin;
	float probe_lattice_spacing = 0.0;
	// </ELIM>
	Ref<CameraAttributes> camera_attributes;

	Ref<LightmapGIData> light_data;
	Node *last_owner = nullptr;

	// <ELIM> Threaded bake: prepare (main) / gpu (worker) / finalize (main), so the
	// main loop keeps rendering a progress bar while the GPU bakes. The state passed
	// between phases lives on the node: one bake per node at a time.
	struct BakeState {
		Ref<Lightmapper> lightmapper;
		String image_data_path;
		AABB bounds;
		Ref<Image> environment_image;
		Basis environment_transform;
		float exposure_normalization = 1.0;
		Lightmapper::BakeError gpu_err = Lightmapper::BAKE_OK;

		// Node properties the gpu and finalize phases read, copied by prepare so a
		// property set while bake_gpu runs on a worker cannot race it.
		BakeQuality quality = BAKE_QUALITY_MEDIUM;
		bool use_denoiser = true;
		float denoiser_strength = 0.1f;
		int denoiser_range = 10;
		int bounces = 3;
		float bounce_indirect_energy = 1.0;
		float bounce_saturation = 1.0;
		int jitter_passes = 1;
		String light_steps_path;
		BakeStart bake_start = BAKE_START_DIRECT;
		Lightmapper::Sampling sampling;
		float bias = 0.0005;
		int max_texture_size = 16384;
		float supersampling_factor = 1.0;
		bool directional = false;
		bool interior = false;
		bool use_texture_for_bounces = true;
		LightmapGIData::ShadowmaskMode shadowmask_mode = LightmapGIData::SHADOWMASK_MODE_NONE;
		GenerateProbes gen_probes = GENERATE_PROBES_SUBDIV_8;

		// Ownership handoff between bake_gpu's worker and the main thread. While
		// gpu_running, an abort only sets abandoned and detaches the state; the
		// worker then cancels at its next progress step and frees it.
		Mutex mutex;
		bool gpu_running = false;
		bool abandoned = false;
	};
	BakeState *pending_bake = nullptr;
	Mutex pending_bake_mutex;

	struct GpuStepUD {
		BakeState *state = nullptr;
		Lightmapper::BakeStepFunc func = nullptr;
		void *ud = nullptr;
	};
	static bool _bake_gpu_step(float p_completion, const String &p_text, void *p_ud, bool p_refresh);
	static BakeError _map_lightmapper_error(Lightmapper::BakeError p_error);
	void _snapshot_bake_params(BakeState &r_state) const;
	void _release_pending_bake();
	// </ELIM>

	struct LightsFound {
		Transform3D xform;
		Light3D *light = nullptr;
	};

	struct MeshesFound {
		Transform3D xform;
		NodePath node_path;
		int32_t subindex = 0;
		Ref<Mesh> mesh;
		float lightmap_scale = 0.0;
		Vector<Ref<Material>> overrides;
		// <ELIM> Trace-only mesh (tnt_lightmap_trace_only): traced and rendered but
		// owns no atlas, so it is collected without the UV2/GI_STATIC requirements.
		bool trace_only = false;
		// Light-only mesh: a GI_DISABLED one with a surface light. Its light is baked,
		// but it is neither traced nor charted, so it blocks nothing.
		bool light_only = false;
		// </ELIM>
	};

	void _find_meshes_and_lights(Node *p_at_node, Vector<MeshesFound> &meshes, Vector<LightsFound> &lights, Vector<Vector3> &probes);

	void _assign_lightmaps();
	void _clear_lightmaps();

	struct BSPSimplex {
		int vertices[4] = {};
		int planes[4] = {};
	};

	struct BSPNode {
		static const int32_t EMPTY_LEAF = INT32_MIN;
		Plane plane;
		int32_t over = EMPTY_LEAF;
		int32_t under = EMPTY_LEAF;
	};

	int _bsp_get_simplex_side(const LocalVector<Vector3> &p_points, const LocalVector<BSPSimplex> &p_simplices, const Plane &p_plane, uint32_t p_simplex) const;
	int32_t _compute_bsp_tree(const LocalVector<Vector3> &p_points, const LocalVector<Plane> &p_planes, LocalVector<int32_t> &planes_tested, const LocalVector<BSPSimplex> &p_simplices, const LocalVector<int32_t> &p_simplex_indices, LocalVector<BSPNode> &bsp_nodes);

	struct BakeStepUD {
		Lightmapper::BakeStepFunc func;
		void *ud = nullptr;
		float from_percent = 0.0;
		float to_percent = 0.0;
	};

	static bool _lightmap_bake_step_function(float p_completion, const String &p_text, void *ud, bool p_refresh);

	struct GenProbesOctree {
		Vector3i offset;
		uint32_t size = 0;
		GenProbesOctree *children[8] = { nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr };
		~GenProbesOctree() {
			for (int i = 0; i < 8; i++) {
				if (children[i] != nullptr) {
					memdelete(children[i]);
				}
			}
		}
	};

	void _plot_triangle_into_octree(GenProbesOctree *p_cell, float p_cell_size, const Vector3 *p_triangle);
	void _gen_new_positions_from_octree(const GenProbesOctree *p_cell, float p_cell_size, const Vector<Vector3> &probe_positions, LocalVector<Vector3> &new_probe_positions, HashMap<Vector3i, bool> &positions_used, const AABB &p_bounds);

	BakeError _save_and_reimport_atlas_textures(const Ref<Lightmapper> p_lightmapper, const String &p_base_name, TypedArray<TextureLayered> &r_textures, bool p_is_shadowmask = false) const;
	// <ELIM>
	Ref<TextureLayered> _pack_sky_visibility(const Ref<Lightmapper> &p_lightmapper) const;
	Ref<Image> _downsample_slice(const Ref<Image> &p_slice) const;
	// </ELIM>

	// <ELIM> The three phases bake() is split into (see BakeState above).
	BakeError _bake_prepare_internal(Node *p_from_node, String p_image_data_path, Lightmapper::BakeStepFunc p_bake_step, void *p_bake_userdata, BakeState &r_state);
	// Static: once running, the worker must not touch the node.
	static void _bake_gpu_internal(BakeState &p_state, Lightmapper::BakeStepFunc p_bake_step, void *p_bake_userdata);
	BakeError _bake_finalize_internal(BakeState &p_state, Lightmapper::BakeStepFunc p_bake_step, void *p_bake_userdata);
	// </ELIM>

protected:
	void _validate_property(PropertyInfo &p_property) const;
	static void _bind_methods();
	void _notification(int p_what);

public:
	void set_light_data(const Ref<LightmapGIData> &p_data);
	Ref<LightmapGIData> get_light_data() const;

	void set_bake_quality(BakeQuality p_quality);
	BakeQuality get_bake_quality() const;

	void set_use_denoiser(bool p_enable);
	bool is_using_denoiser() const;

	void set_denoiser_strength(float p_denoiser_strength);
	float get_denoiser_strength() const;

	void set_denoiser_range(int p_denoiser_range);
	int get_denoiser_range() const;

	void set_directional(bool p_enable);
	bool is_directional() const;

	void set_shadowmask_mode(LightmapGIData::ShadowmaskMode p_mode);
	LightmapGIData::ShadowmaskMode get_shadowmask_mode() const;

	void set_use_texture_for_bounces(bool p_enable);
	bool is_using_texture_for_bounces() const;

	void set_interior(bool p_interior);
	bool is_interior() const;

	void set_environment_mode(EnvironmentMode p_mode);
	EnvironmentMode get_environment_mode() const;

	void set_environment_custom_sky(const Ref<Sky> &p_sky);
	Ref<Sky> get_environment_custom_sky() const;

	void set_environment_custom_color(const Color &p_color);
	Color get_environment_custom_color() const;

	void set_environment_custom_energy(float p_energy);
	float get_environment_custom_energy() const;

	void set_bounces(int p_bounces);
	int get_bounces() const;

	void set_bounce_indirect_energy(float p_indirect_energy);
	float get_bounce_indirect_energy() const;
	// <ELIM> Bounce chroma boost.
	void set_bounce_saturation(float p_saturation);
	float get_bounce_saturation() const;
	// Supersampling over time instead of memory: the lighting is baked once per pass at
	// a different position inside each texel, and the passes are averaged.
	void set_jitter_passes(int p_passes);
	int get_jitter_passes() const;
	// For looking into a bake: an existing folder that gets the light after each step of
	// the next bakes, and the share of each kind of light, as one Image file per step and
	// atlas slice ("<order>-<step>.<slice>.res"). It does not change the bake. Empty = off.
	void set_light_steps_path(const String &p_path);
	String get_light_steps_path() const;
	// The first step the next bakes do. They take the light before it from that folder, as
	// the last bake of the same meshes left it, and do not notice that its lights changed.
	// A bake that finds nothing fitting there starts from the direct light.
	void set_bake_start(BakeStart p_start);
	BakeStart get_bake_start() const;
	BakeStart get_last_bake_start() const; // Where the last finished bake did start.
	// How the next bakes sample their light; see Lightmapper::Sampling. The defaults, false
	// and zeros, are the plain bake.
	void set_sampling(bool p_even_rays, int p_bounce_rays, int p_area_light_rays, float p_area_light_ray_irradiance);
	// Phase name -> seconds the last finished bake spent in it on the GPU thread, in order.
	Dictionary get_bake_phases() const;
	// </ELIM>
	// <ELIM> The probes handed to the next bake sit on a lattice: the bake
	// builds no tetrahedra or BSP over them and stores the lattice in the
	// LightmapGIData. A spacing of 0 (the default) is upstream.
	void set_probe_lattice(const Vector3 &p_origin, float p_spacing);
	Vector3 get_probe_lattice_origin() const;
	float get_probe_lattice_spacing() const;
	// </ELIM>

	void set_bias(float p_bias);
	float get_bias() const;

	void set_texel_scale(float p_multiplier);
	float get_texel_scale() const;

	void set_max_texture_size(int p_size);
	int get_max_texture_size() const;

	void set_supersampling_enabled(bool p_enable);
	bool is_supersampling_enabled() const;

	void set_supersampling_factor(float p_factor);
	float get_supersampling_factor() const;

	void set_generate_probes(GenerateProbes p_generate_probes);
	GenerateProbes get_generate_probes() const;

	void set_camera_attributes(const Ref<CameraAttributes> &p_camera_attributes);
	Ref<CameraAttributes> get_camera_attributes() const;

	AABB get_aabb() const override;

	BakeError bake(Node *p_from_node, String p_image_data_path = "", Lightmapper::BakeStepFunc p_bake_step = nullptr, void *p_bake_userdata = nullptr);

	// <ELIM> Script-facing bake with Callable progress; upstream leaves bake()
	// unbound.
	BakeError bake_scripted(Node *p_from_node = nullptr, const String &p_image_data_path = "", const Callable &p_progress = Callable()); // </ELIM>

	// <ELIM> Threaded bake phases (script-facing): bake_prepare on the main thread,
	// bake_gpu on a Thread, bake_finalize on the main thread. The progress Callable
	// gets (completion: float, step: String) and returns true to cancel; during
	// bake_gpu it runs on the worker, so it may only touch thread-safe state.
	BakeError bake_prepare(Node *p_from_node = nullptr, const String &p_image_data_path = "", const Callable &p_progress = Callable());
	BakeError bake_gpu(const Callable &p_progress = Callable());
	BakeError bake_finalize();
	void bake_abort();
	// </ELIM>

	// <ELIM> Debug hook: runs the surface-light collector on the live tree (no bake)
	// and returns the island footprint triangles in world space. Each entry:
	// { verts: PackedVector3Array (3), normal: Vector3, area: float (m^2),
	// component: int (island index), occluded: bool }. The emitter materials
	// (tnt_surface_light) must already be applied, as for a bake.
	TypedArray<Dictionary> debug_get_surface_light_patches(Node *p_from_node = nullptr);
	// </ELIM>

	virtual PackedStringArray get_configuration_warnings() const override;

	LightmapGI();
	// <ELIM> frees any in-flight threaded-bake state
	~LightmapGI();
	// </ELIM>
};

VARIANT_ENUM_CAST(LightmapGIData::ShadowmaskMode);
VARIANT_ENUM_CAST(LightmapGI::BakeQuality);
VARIANT_ENUM_CAST(LightmapGI::GenerateProbes);
VARIANT_ENUM_CAST(LightmapGI::BakeError);
// <ELIM>
VARIANT_ENUM_CAST(LightmapGI::BakeStart);
// </ELIM>
VARIANT_ENUM_CAST(LightmapGI::EnvironmentMode);
