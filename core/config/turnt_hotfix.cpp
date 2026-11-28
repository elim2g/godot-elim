// <ELIM> TURNT hotfix pack: whole file.

#include "turnt_hotfix.h"

#include "core/config/project_settings.h"
#include "core/io/dir_access.h"
#include "core/io/file_access.h"
#include "core/io/file_access_pack.h"
#include "core/io/json.h"
#include "core/os/os.h"

namespace {

const char *SETTING_VERSION_CODE = "turnt/release/version_code";
const char *SETTING_HOTFIX_LEVEL = "turnt/runtime/hotfix_level";
const char *SETTING_HOTFIX_STATE = "turnt/runtime/hotfix_state";
const char *SETTING_HOTFIX_SKIPPED_LEVEL = "turnt/runtime/hotfix_skipped_level";

const char *STATE_NONE = "none";

int running_version_code = 0;
int mounted_level = 0;
int skipped_level = 0;
const char *state = STATE_NONE;

#ifndef TOOLS_ENABLED
const char *STATE_MOUNTED = "mounted";
const char *STATE_SKIPPED_BOOT_FAILURES = "skipped_boot_failures";
const char *STATE_SKIPPED_BAD_HASH = "skipped_bad_hash";
const char *STATE_SKIPPED_UNREADABLE = "skipped_unreadable";

// A hotfix that started this many boots without one reaching the main menu is skipped.
const int MAX_FAILED_BOOTS = 2;

void remove_file(const Ref<DirAccess> &p_da, const String &p_path) {
	if (p_da->file_exists(p_path)) {
		p_da->remove(p_path);
	}
}

void remove_hotfix(const Ref<DirAccess> &p_da, const String &p_dir) {
	remove_file(p_da, p_dir.path_join("hotfix.json"));
	remove_file(p_da, p_dir.path_join("hotfix.pck"));
	remove_file(p_da, p_dir.path_join("boot_pending"));
}

void promote_pending(const Ref<DirAccess> &p_da, const String &p_dir) {
	const String pending = p_dir.path_join("pending");
	const String pending_json = pending.path_join("hotfix.json");
	const String pending_pck = pending.path_join("hotfix.pck");
	if (!p_da->file_exists(pending_json) || !p_da->file_exists(pending_pck)) {
		return;
	}

	// The game only stages a hotfix newer than one that was rejected.
	remove_hotfix(p_da, p_dir);
	remove_file(p_da, p_dir.path_join("rejected"));
	if (p_da->rename(pending_pck, p_dir.path_join("hotfix.pck")) != OK) {
		return;
	}
	p_da->rename(pending_json, p_dir.path_join("hotfix.json"));
}

int read_failed_boots(const String &p_path) {
	if (!FileAccess::exists(p_path)) {
		return 0;
	}
	return FileAccess::get_file_as_string(p_path).strip_edges().to_int();
}

void write_text(const String &p_path, const String &p_text) {
	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::WRITE);
	if (f.is_valid()) {
		f->store_string(p_text);
	}
}

// Removes a hotfix that cannot be used and remembers its level, so later boots
// do not mount it and the game does not fetch it again.
void reject_hotfix(const Ref<DirAccess> &p_da, const String &p_dir, int p_version_code, int p_level) {
	remove_hotfix(p_da, p_dir);
	write_text(p_dir.path_join("rejected"), vformat("%d %d", p_version_code, p_level));
}

// The level of the hotfix rejected for this build, 0 for none.
int read_rejected_level(const Ref<DirAccess> &p_da, const String &p_dir, int p_version_code) {
	const String path = p_dir.path_join("rejected");
	if (!p_da->file_exists(path)) {
		return 0;
	}

	const Vector<String> parts = FileAccess::get_file_as_string(path).strip_edges().split(" ");
	if (parts.size() != 2 || parts[0].to_int() != p_version_code) {
		p_da->remove(path);
		return 0;
	}
	return parts[1].to_int();
}

#endif // TOOLS_ENABLED

} // namespace

bool turnt_hotfix_mount() {
#ifdef TOOLS_ENABLED
	return false;
#else
	ProjectSettings *settings = ProjectSettings::get_singleton();
	if (!settings->has_setting(SETTING_VERSION_CODE)) {
		return false;
	}
	// With override: a build that takes no updates sets the code to 0 for its feature tag.
	running_version_code = settings->get_setting_with_override(SETTING_VERSION_CODE);
	if (running_version_code <= 0) {
		return false;
	}

	const String dir = OS::get_singleton()->get_user_data_dir().path_join("hotfix");
	Ref<DirAccess> da = DirAccess::create(DirAccess::ACCESS_FILESYSTEM);
	if (da.is_null() || !da->dir_exists(dir)) {
		return false;
	}

	promote_pending(da, dir);
	skipped_level = read_rejected_level(da, dir, running_version_code);

	const String json_path = dir.path_join("hotfix.json");
	const String pck_path = dir.path_join("hotfix.pck");
	if (!da->file_exists(json_path) || !da->file_exists(pck_path)) {
		return false;
	}

	Ref<JSON> json;
	json.instantiate();
	if (json->parse(FileAccess::get_file_as_string(json_path)) != OK || json->get_data().get_type() != Variant::DICTIONARY) {
		print_line("[Hotfix] Unreadable record, removing the hotfix.");
		remove_hotfix(da, dir);
		return false;
	}

	const Dictionary record = json->get_data();
	const int record_version_code = record.get("versionCode", 0);
	const int record_level = record.get("hotfixLevel", 0);
	const Array files = record.get("files", Array());
	if (String(record.get("kind", "")) != "hotfix" || record_level <= 0 || files.size() != 1 || files[0].get_type() != Variant::DICTIONARY) {
		print_line("[Hotfix] Record is not a hotfix, removing it.");
		remove_hotfix(da, dir);
		return false;
	}

	if (record_version_code != running_version_code) {
		print_line(vformat("[Hotfix] Hotfix is for build %d, this is build %d. Removing it.", record_version_code, running_version_code));
		remove_hotfix(da, dir);
		return false;
	}

	const String boot_pending_path = dir.path_join("boot_pending");
	const int failed_boots = read_failed_boots(boot_pending_path);
	if (failed_boots >= MAX_FAILED_BOOTS) {
		print_line(vformat("[Hotfix] Hotfix %d failed to boot %d times, removing it.", record_level, failed_boots));
		reject_hotfix(da, dir, running_version_code, record_level);
		state = STATE_SKIPPED_BOOT_FAILURES;
		skipped_level = record_level;
		return false;
	}

	const String expected_sha256 = String(Dictionary(files[0]).get("sha256", "")).to_lower();
	if (expected_sha256.is_empty() || FileAccess::get_sha256(pck_path) != expected_sha256) {
		print_line("[Hotfix] Pack does not match its record, removing the hotfix.");
		remove_hotfix(da, dir);
		state = STATE_SKIPPED_BAD_HASH;
		return false;
	}

	write_text(boot_pending_path, itos(failed_boots + 1));

	if (PackedData::get_singleton()->add_pack(pck_path, true, 0) != OK) {
		print_line("[Hotfix] Pack could not be mounted, removing it.");
		reject_hotfix(da, dir, running_version_code, record_level);
		state = STATE_SKIPPED_UNREADABLE;
		skipped_level = record_level;
		return false;
	}

	print_line(vformat("[Hotfix] Mounted hotfix %d for build %d.", record_level, running_version_code));
	state = STATE_MOUNTED;
	mounted_level = record_level;
	return true;
#endif // TOOLS_ENABLED
}

void turnt_hotfix_publish_state() {
	ProjectSettings *settings = ProjectSettings::get_singleton();
	if (running_version_code > 0) {
		// A hotfix never changes which build this is.
		settings->set_setting(SETTING_VERSION_CODE, running_version_code);
	}
	settings->set_setting(SETTING_HOTFIX_LEVEL, mounted_level);
	settings->set_setting(SETTING_HOTFIX_STATE, state);
	settings->set_setting(SETTING_HOTFIX_SKIPPED_LEVEL, skipped_level);
}

// </ELIM>
