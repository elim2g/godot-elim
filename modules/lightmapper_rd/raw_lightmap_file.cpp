/**************************************************************************/
/*  raw_lightmap_file.cpp                                                 */
/**************************************************************************/
/* TURNT ADDITION -- not upstream Godot.                                  */
/**************************************************************************/

#include "raw_lightmap_file.h"

#include "core/io/dir_access.h"

static constexpr uint32_t RAW_LIGHTMAP_MAGIC = 0x4D4C5752; // "RWLM"
static constexpr uint32_t RAW_LIGHTMAP_VERSION = 1;

// A map is baked at more than one place in the world, which moves its rounding errors.
static constexpr float POSITION_TOLERANCE = 0.01f;

namespace {

struct Writer {
	FileAccess *file = nullptr;

	template <typename T>
	bool value(T &p_value) {
		return file->store_buffer((const uint8_t *)&p_value, sizeof(T));
	}

	template <typename T>
	bool array(Vector<T> &p_array) {
		uint64_t count = p_array.size();
		return value(count) && (count == 0 || file->store_buffer((const uint8_t *)p_array.ptr(), count * sizeof(T)));
	}

	bool meshes(LocalVector<RawLightmapFile::Mesh> &p_meshes) {
		uint32_t count = p_meshes.size();
		return value(count);
	}
};

struct Reader {
	FileAccess *file = nullptr;

	template <typename T>
	bool value(T &r_value) {
		return file->get_buffer((uint8_t *)&r_value, sizeof(T)) == sizeof(T);
	}

	template <typename T>
	bool array(Vector<T> &r_array) {
		uint64_t count = 0;
		if (!value(count) || count > (file->get_length() - file->get_position()) / sizeof(T)) {
			return false;
		}
		r_array.resize(count);
		return count == 0 || file->get_buffer((uint8_t *)r_array.ptrw(), count * sizeof(T)) == count * sizeof(T);
	}

	bool meshes(LocalVector<RawLightmapFile::Mesh> &r_meshes) {
		uint32_t count = 0;
		if (!value(count) || count > file->get_length() / sizeof(Vector3i)) {
			return false;
		}
		r_meshes.resize(count);
		return true;
	}
};

// The order of the fields in the file, for both directions.
template <typename S>
bool layout_fields(S &p_stream, RawLightmapFile::Layout &p_layout) {
	bool ok = p_stream.value(p_layout.atlas_size) &&
			p_stream.value(p_layout.atlas_slices) &&
			p_stream.value(p_layout.supersampling_factor) &&
			p_stream.value(p_layout.jitter_passes) &&
			p_stream.value(p_layout.denoiser_range) &&
			p_stream.value(p_layout.textures) &&
			p_stream.array(p_layout.probes) &&
			p_stream.meshes(p_layout.meshes);

	for (uint32_t i = 0; ok && i < p_layout.meshes.size(); i++) {
		RawLightmapFile::Mesh &mesh = p_layout.meshes[i];
		ok = p_stream.value(mesh.size) &&
				p_stream.value(mesh.atlas_offset) &&
				p_stream.array(mesh.points) &&
				p_stream.array(mesh.uv2);
	}

	return ok;
}

bool same_positions(const Vector<Vector3> &p_a, const Vector<Vector3> &p_b) {
	if (p_a.size() != p_b.size()) {
		return false;
	}

	const Vector3 *a = p_a.ptr();
	const Vector3 *b = p_b.ptr();
	for (int64_t i = 0; i < p_a.size(); i++) {
		const Vector3 delta = (a[i] - b[i]).abs();
		if (delta.x > POSITION_TOLERANCE || delta.y > POSITION_TOLERANCE || delta.z > POSITION_TOLERANCE) {
			return false;
		}
	}

	return true;
}

} // namespace

bool RawLightmapFile::open_read(const String &p_path) {
	close();
	file = FileAccess::open(p_path, FileAccess::READ);
	if (file.is_null()) {
		return false;
	}

	Reader reader{ file.ptr() };
	uint32_t magic = 0;
	uint32_t version = 0;
	if (!reader.value(magic) || !reader.value(version) || magic != RAW_LIGHTMAP_MAGIC || version != RAW_LIGHTMAP_VERSION || !layout_fields(reader, layout)) {
		close();
		return false;
	}

	return true;
}

Vector<uint8_t> RawLightmapFile::read_block() {
	Vector<uint8_t> data;
	Reader reader{ file.ptr() };
	if (!reader.array(data)) {
		data.clear();
	}

	return data;
}

bool RawLightmapFile::open_write(const String &p_path) {
	close();
	path = p_path;
	file = FileAccess::open(p_path + ".tmp", FileAccess::WRITE);
	if (file.is_null()) {
		return false;
	}

	Writer writer{ file.ptr() };
	uint32_t magic = RAW_LIGHTMAP_MAGIC;
	uint32_t version = RAW_LIGHTMAP_VERSION;
	all_written = writer.value(magic) && writer.value(version) && layout_fields(writer, layout);
	return all_written;
}

void RawLightmapFile::write_block(const Vector<uint8_t> &p_data) {
	Vector<uint8_t> data = p_data;
	Writer writer{ file.ptr() };
	all_written = writer.array(data) && all_written;
}

bool RawLightmapFile::commit() {
	if (file.is_null()) {
		return false;
	}

	file->flush();
	close();

	const String written_path = path + ".tmp";
	if (all_written && DirAccess::rename_absolute(written_path, path) == OK) {
		return true;
	}

	DirAccess::remove_absolute(written_path);
	return false;
}

void RawLightmapFile::close() {
	file.unref();
}

String RawLightmapFile::find_mismatch(const Layout &p_saved, const Layout &p_wanted) {
	if (p_saved.supersampling_factor != p_wanted.supersampling_factor) {
		return "other supersampling";
	}
	if (p_saved.jitter_passes != p_wanted.jitter_passes) {
		return "another number of jittered passes";
	}
	if (p_saved.meshes.size() != p_wanted.meshes.size()) {
		return "another number of meshes";
	}
	if (!same_positions(p_saved.probes, p_wanted.probes)) {
		return "other light probes";
	}

	for (uint32_t i = 0; i < p_saved.meshes.size(); i++) {
		const Mesh &saved = p_saved.meshes[i];
		const Mesh &wanted = p_wanted.meshes[i];
		if (saved.size != wanted.size) {
			return vformat("mesh %d has another lightmap size", i);
		}
		if (!same_positions(saved.points, wanted.points)) {
			return vformat("mesh %d has other geometry", i);
		}
		if (saved.uv2 != wanted.uv2) {
			return vformat("mesh %d has another lightmap unwrap", i);
		}
	}

	return String();
}
