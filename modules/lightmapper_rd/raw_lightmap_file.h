/**************************************************************************/
/*  raw_lightmap_file.h                                                   */
/**************************************************************************/
/* TURNT ADDITION -- not upstream Godot.                                  */
/*                                                                        */
/* A bake's lighting as it was traced, before denoising. A later bake of  */
/* the same meshes starts from the file instead of tracing, so denoiser   */
/* settings can be compared on the same lighting.                         */
/**************************************************************************/

#pragma once

#include "core/io/file_access.h"
#include "core/math/vector2i.h"
#include "core/math/vector3.h"
#include "core/math/vector3i.h"
#include "core/templates/local_vector.h"

class RawLightmapFile {
public:
	struct Mesh {
		Size2i size; // Empty for a mesh without a lightmap.
		Vector3i atlas_offset; // z is the slice.
		Vector<Vector3> points;
		Vector<Vector2> uv2;
	};

	struct Layout {
		Size2i atlas_size;
		int32_t atlas_slices = 0;
		float supersampling_factor = 1.0f;
		int32_t jitter_passes = 1;
		int32_t denoiser_range = 1;
		uint32_t textures = 0; // One bit per texture the file holds.
		LocalVector<Mesh> meshes;
		Vector<Vector3> probes;
	};

	Layout layout;

	// Reads the layout and leaves the file open at its first block.
	bool open_read(const String &p_path);
	Vector<uint8_t> read_block();

	// Writes `layout` to a temporary file, which commit() moves to p_path.
	bool open_write(const String &p_path);
	void write_block(const Vector<uint8_t> &p_data);
	bool commit(); // False when any write failed; the previous file is then kept.

	void close();

	// Why lighting saved with p_saved cannot stand in for a bake of p_wanted, or "".
	// Where the meshes lie in the atlas may differ: the saved places are the ones to use.
	static String find_mismatch(const Layout &p_saved, const Layout &p_wanted);

private:
	Ref<FileAccess> file;
	String path;
	bool all_written = false;
};
