// <ELIM> TURNT self-installing update: whole file.

#include "turnt_update_applier.h"

#include "core/io/dir_access.h"
#include "core/io/file_access.h"
#include "core/io/json.h"
#include "core/os/os.h"

#ifndef TOOLS_ENABLED

#ifdef WINDOWS_ENABLED
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <signal.h>
#include <cerrno>
#endif

namespace {

const char *JOURNAL_FILE = "turnt_update_journal.json";
const char *PLAN_FILE = "update_plan.json";
const char *LOG_FILE = "turnt_update.log";

const char *STATE_PREPARING = "preparing";
const char *STATE_SWAPPING = "swapping";
const char *STATE_SWAPPED = "swapped";
const char *STATE_CONFIRMED = "confirmed";
const char *STATE_ROLLED_BACK = "rolled_back";
const char *STATE_ABORTED = "aborted";

const char *SUFFIX_NEW = ".new";
const char *SUFFIX_OLD = ".old";
const char *SUFFIX_FAILED = ".failed";

const uint64_t OLD_GAME_EXIT_TIMEOUT_MS = 60000;
const uint64_t WATCHDOG_TIMEOUT_MS = 120000;
const uint32_t POLL_INTERVAL_USEC = 200000;
const uint32_t FILE_RETRY_INTERVAL_USEC = 100000;
const int FILE_RETRY_ATTEMPTS = 50;
// A swapped build that started this many boots without confirming is rolled back.
const int MAX_UNCONFIRMED_BOOTS = 2;
// What an installed file is given: rwxr-xr-x when the release marks it
// executable, rw-r--r-- when it does not.
const int64_t MODE_EXECUTABLE = 0755;
const int64_t MODE_PLAIN = 0644;

struct UpdateFile {
	String path;
	String sha256;
	bool executable = false;
	bool had_old = false;
};

struct Journal {
	String state;
	String exe;
	String staging;
	String reason;
	int version_code = 0;
	int boot_attempts = 0;
	Vector<UpdateFile> files;
};

struct Applier {
	String target;
	Ref<DirAccess> da;
	Journal journal;

	void log(const String &p_text) const;
	bool write_journal() const;
	void set_state(const char *p_state, const String &p_reason = String());

	bool prepare();
	bool swap();
	void roll_back();
	void remove_new_files();
	void launch_and_watch();
	void launch_installed_game(OS::ProcessID *r_pid = nullptr) const;

	bool retry_rename(const String &p_from, const String &p_to) const;
	void remove_if_present(const String &p_path) const;
};

bool is_safe_relative_path(const String &p_path) {
	if (p_path.is_empty() || p_path.is_absolute_path() || p_path.begins_with("/")) {
		return false;
	}
	if (p_path.contains_char(':') || p_path.contains_char('\\')) {
		return false;
	}
	for (const String &part : p_path.split("/")) {
		if (part.is_empty() || part == "." || part == "..") {
			return false;
		}
	}
	return true;
}

bool read_files(const Array &p_array, Vector<UpdateFile> &r_files) {
	for (int i = 0; i < p_array.size(); i++) {
		if (p_array[i].get_type() != Variant::DICTIONARY) {
			return false;
		}
		const Dictionary entry = p_array[i];
		UpdateFile file;
		file.path = entry.get("path", "");
		file.sha256 = String(entry.get("sha256", "")).to_lower();
		file.executable = entry.get("executable", false);
		file.had_old = entry.get("hadOld", false);
		if (!is_safe_relative_path(file.path) || file.sha256.length() != 64) {
			return false;
		}
		r_files.push_back(file);
	}
	return !r_files.is_empty();
}

// Reads a plan or a journal: the two share their fields.
bool read_journal(const String &p_path, Journal &r_journal) {
	Error err = OK;
	const String text = FileAccess::get_file_as_string(p_path, &err);
	if (err != OK) {
		return false;
	}

	Ref<JSON> json;
	json.instantiate();
	if (json->parse(text) != OK || json->get_data().get_type() != Variant::DICTIONARY) {
		return false;
	}

	const Dictionary data = json->get_data();
	r_journal.state = data.get("state", "");
	r_journal.exe = data.get("exe", "");
	r_journal.staging = data.get("staging", "");
	r_journal.reason = data.get("reason", "");
	r_journal.version_code = data.get("versionCode", 0);
	r_journal.boot_attempts = data.get("bootAttempts", 0);
	r_journal.files.clear();
	if (!is_safe_relative_path(r_journal.exe) || r_journal.version_code <= 0) {
		return false;
	}
	return read_files(data.get("files", Array()), r_journal.files);
}

#ifdef WINDOWS_ENABLED
bool wait_for_exit(int64_t p_pid, uint64_t p_timeout_ms) {
	HANDLE process = OpenProcess(SYNCHRONIZE, FALSE, (DWORD)p_pid);
	if (process == nullptr) {
		return true;
	}
	const DWORD result = WaitForSingleObject(process, (DWORD)p_timeout_ms);
	CloseHandle(process);
	return result == WAIT_OBJECT_0;
}
#else
bool is_alive(int64_t p_pid) {
	if (kill((pid_t)p_pid, 0) != 0 && errno != EPERM) {
		return false;
	}

	// An exited process nobody has reaped still answers kill().
	Error err = OK;
	const String stat = FileAccess::get_file_as_string(vformat("/proc/%d/stat", (int)p_pid), &err);
	const int name_end = stat.rfind_char(')');
	if (name_end >= 0 && name_end + 2 < stat.length() && stat[name_end + 2] == 'Z') {
		return false;
	}
	return true;
}

bool wait_for_exit(int64_t p_pid, uint64_t p_timeout_ms) {
	const uint64_t deadline = OS::get_singleton()->get_ticks_msec() + p_timeout_ms;
	while (is_alive(p_pid)) {
		if (OS::get_singleton()->get_ticks_msec() >= deadline) {
			return false;
		}
		OS::get_singleton()->delay_usec(FILE_RETRY_INTERVAL_USEC);
	}
	return true;
}
#endif // WINDOWS_ENABLED

void Applier::log(const String &p_text) const {
	const String path = target.path_join(LOG_FILE);
	Ref<FileAccess> f = FileAccess::open(path, da->file_exists(path) ? FileAccess::READ_WRITE : FileAccess::WRITE);
	if (f.is_null()) {
		return;
	}
	f->seek_end();
	f->store_line(vformat("[%d] %s", (int64_t)OS::get_singleton()->get_unix_time(), p_text));
}

bool Applier::write_journal() const {
	Array files;
	for (const UpdateFile &file : journal.files) {
		Dictionary entry;
		entry["path"] = file.path;
		entry["sha256"] = file.sha256;
		entry["executable"] = file.executable;
		entry["hadOld"] = file.had_old;
		files.push_back(entry);
	}

	Dictionary data;
	data["state"] = journal.state;
	data["exe"] = journal.exe;
	data["staging"] = journal.staging;
	data["reason"] = journal.reason;
	data["versionCode"] = journal.version_code;
	data["bootAttempts"] = journal.boot_attempts;
	data["files"] = files;

	const String path = target.path_join(JOURNAL_FILE);
	const String temp_path = path + ".tmp";
	{
		Ref<FileAccess> f = FileAccess::open(temp_path, FileAccess::WRITE);
		if (f.is_null()) {
			return false;
		}
		f->store_string(JSON::stringify(data, "\t"));
	}
	return retry_rename(temp_path, path);
}

void Applier::set_state(const char *p_state, const String &p_reason) {
	journal.state = p_state;
	journal.reason = p_reason;
	log(vformat("state %s %s", journal.state, p_reason));
	write_journal();
}

// A file the old game or a virus scanner still holds frees up within moments.
bool Applier::retry_rename(const String &p_from, const String &p_to) const {
	for (int attempt = 0; attempt < FILE_RETRY_ATTEMPTS; attempt++) {
		if (da->rename(p_from, p_to) == OK) {
			return true;
		}
		OS::get_singleton()->delay_usec(FILE_RETRY_INTERVAL_USEC);
	}
	log(vformat("could not rename %s to %s", p_from, p_to));
	return false;
}

void Applier::remove_if_present(const String &p_path) const {
	if (da->file_exists(p_path)) {
		da->remove(p_path);
	}
}

void Applier::remove_new_files() {
	for (const UpdateFile &file : journal.files) {
		remove_if_present(target.path_join(file.path) + SUFFIX_NEW);
	}
}

// Copies every staged file beside its destination and checks it, so the swap
// itself is nothing but renames inside the install folder.
bool Applier::prepare() {
	for (UpdateFile &file : journal.files) {
		file.had_old = da->file_exists(target.path_join(file.path));
	}
	set_state(STATE_PREPARING);

	for (const UpdateFile &file : journal.files) {
		const String staged = journal.staging.path_join(file.path);
		const String installed = target.path_join(file.path);
		const String incoming = installed + SUFFIX_NEW;

		da->make_dir_recursive(installed.get_base_dir());
		remove_if_present(incoming);
		remove_if_present(installed + SUFFIX_OLD);
		remove_if_present(installed + SUFFIX_FAILED);

		if (da->copy(staged, incoming) != OK) {
			log(vformat("could not copy %s", file.path));
			return false;
		}
		if (FileAccess::get_sha256(incoming) != file.sha256) {
			log(vformat("%s does not match its hash", file.path));
			return false;
		}

#ifdef UNIX_ENABLED
		// The mode is the release's to say, not the replaced file's: a file can
		// gain or lose its execute bit between two builds. A disk that keeps no
		// modes (exFAT, NTFS) refuses, and its files run or not by how it is
		// mounted, so that is not a reason to stop.
		const int64_t mode = file.executable ? MODE_EXECUTABLE : MODE_PLAIN;
		if (FileAccess::set_unix_permissions(incoming, BitField<FileAccess::UnixPermissionFlags>(mode)) != OK) {
			log(vformat("could not set the mode of %s", file.path));
		}
#endif
	}
	return true;
}

// Safe to run again after an interruption: a file whose .new is gone is done.
bool Applier::swap() {
	for (const UpdateFile &file : journal.files) {
		const String installed = target.path_join(file.path);
		const String incoming = installed + SUFFIX_NEW;
		if (!da->file_exists(incoming)) {
			continue;
		}

		if (da->file_exists(installed) && !retry_rename(installed, installed + SUFFIX_OLD)) {
			return false;
		}
		if (!retry_rename(incoming, installed)) {
			return false;
		}
	}
	return true;
}

// Puts every swapped file back. A file of the new build is renamed away rather
// than deleted, because it may be this very executable.
void Applier::roll_back() {
	for (const UpdateFile &file : journal.files) {
		const String installed = target.path_join(file.path);
		const String incoming = installed + SUFFIX_NEW;
		const String previous = installed + SUFFIX_OLD;
		const String failed = installed + SUFFIX_FAILED;

		if (da->file_exists(previous)) {
			if (da->file_exists(installed)) {
				retry_rename(installed, failed);
			}
			retry_rename(previous, installed);
		} else if (!file.had_old && da->file_exists(installed) && !da->file_exists(incoming)) {
			retry_rename(installed, failed);
		}

		remove_if_present(incoming);
		remove_if_present(failed);
	}
}

void Applier::launch_installed_game(OS::ProcessID *r_pid) const {
	const String exe = target.path_join(journal.exe);
	const Error err = OS::get_singleton()->create_process(exe, List<String>(), r_pid);
	if (err != OK) {
		log(vformat("could not start %s (error %d)", exe, (int)err));
		if (r_pid) {
			*r_pid = 0;
		}
	}
}

void Applier::launch_and_watch() {
	set_state(STATE_SWAPPED);

	OS::ProcessID child = 0;
	launch_installed_game(&child);
	if (child == 0) {
		roll_back();
		set_state(STATE_ROLLED_BACK, "The new version could not be started.");
		launch_installed_game();
		return;
	}

	const String journal_path = target.path_join(JOURNAL_FILE);
	const uint64_t deadline = OS::get_singleton()->get_ticks_msec() + WATCHDOG_TIMEOUT_MS;
	while (OS::get_singleton()->get_ticks_msec() < deadline) {
		OS::get_singleton()->delay_usec(POLL_INTERVAL_USEC);

		Journal current;
		if (read_journal(journal_path, current) && current.state == STATE_CONFIRMED) {
			log("confirmed by the new version");
			da->remove(journal_path);
			return;
		}

		if (OS::get_singleton()->is_process_running(child)) {
			continue;
		}

		const int exit_code = OS::get_singleton()->get_process_exit_code(child);
		if (exit_code == 0) {
			log("the new version was closed before it confirmed");
			return;
		}

		roll_back();
		set_state(STATE_ROLLED_BACK, vformat("The new version stopped (code %d) before reaching the main menu.", exit_code));
		launch_installed_game();
		return;
	}

	log("the new version neither confirmed nor exited in time");
}

bool apply_update(const String &p_target, int64_t p_wait_pid) {
	Applier applier;
	applier.target = p_target.replace_char('\\', '/');
	applier.da = DirAccess::create(DirAccess::ACCESS_FILESYSTEM);

	const String staged_exe = OS::get_singleton()->get_executable_path();
	const String staging = staged_exe.get_base_dir();
	if (applier.da.is_null() || !applier.da->dir_exists(applier.target)) {
		return true;
	}
	if (!read_journal(staging.path_join(PLAN_FILE), applier.journal)) {
		applier.log("the update plan is missing or unreadable; nothing was changed");
		applier.journal.exe = staged_exe.get_file();
		applier.launch_installed_game();
		return true;
	}
	applier.journal.staging = staging;
	applier.journal.boot_attempts = 0;
	applier.log(vformat("applying build %d from %s", applier.journal.version_code, staging));

	if (p_wait_pid > 0 && !wait_for_exit(p_wait_pid, OLD_GAME_EXIT_TIMEOUT_MS)) {
		applier.set_state(STATE_ABORTED, "The game did not close, so nothing was changed.");
		return true;
	}

	if (!applier.prepare()) {
		applier.remove_new_files();
		applier.set_state(STATE_ABORTED, "The downloaded files could not be copied into the install folder.");
		applier.launch_installed_game();
		return true;
	}

	applier.set_state(STATE_SWAPPING);
	if (!applier.swap()) {
		applier.roll_back();
		applier.set_state(STATE_ABORTED, "A game file was in use, so the update was undone.");
		applier.launch_installed_game();
		return true;
	}

	applier.launch_and_watch();
	return true;
}

bool resume_update() {
	Applier applier;
	applier.target = OS::get_singleton()->get_executable_path().get_base_dir();
	const String journal_path = applier.target.path_join(JOURNAL_FILE);
	if (!FileAccess::exists(journal_path)) {
		return false;
	}

	applier.da = DirAccess::create(DirAccess::ACCESS_FILESYSTEM);
	if (applier.da.is_null()) {
		return false;
	}
	if (!read_journal(journal_path, applier.journal)) {
		applier.da->remove(journal_path);
		return false;
	}

	if (applier.journal.state == STATE_PREPARING) {
		applier.log("an update stopped while copying; nothing was changed");
		applier.remove_new_files();
		applier.da->remove(journal_path);
		return false;
	}

	if (applier.journal.state == STATE_SWAPPING) {
		applier.log("finishing an interrupted update");
		if (!applier.swap()) {
			applier.roll_back();
			applier.set_state(STATE_ROLLED_BACK, "The interrupted update could not be finished.");
			applier.launch_installed_game();
			return true;
		}
		applier.launch_and_watch();
		return true;
	}

	if (applier.journal.state == STATE_SWAPPED) {
		applier.journal.boot_attempts++;
		if (applier.journal.boot_attempts > MAX_UNCONFIRMED_BOOTS) {
			applier.roll_back();
			applier.set_state(STATE_ROLLED_BACK, "The new version never reached the main menu.");
			applier.launch_installed_game();
			return true;
		}
		applier.write_journal();
	}

	return false;
}

} // namespace

#endif // TOOLS_ENABLED

bool turnt_update_run(int p_argc, char *p_argv[]) {
#ifdef TOOLS_ENABLED
	return false;
#else
	bool apply = false;
	String target;
	int64_t wait_pid = 0;
	for (int i = 0; i < p_argc; i++) {
		const String arg = String::utf8(p_argv[i]);
		if (arg == "--apply-update") {
			apply = true;
		} else if (arg == "--target" && i + 1 < p_argc) {
			target = String::utf8(p_argv[++i]);
		} else if (arg == "--wait-pid" && i + 1 < p_argc) {
			wait_pid = String::utf8(p_argv[++i]).to_int();
		}
	}

	if (apply) {
		if (target.is_empty()) {
			return true;
		}
		return apply_update(target, wait_pid);
	}
	return resume_update();
#endif // TOOLS_ENABLED
}

// </ELIM>
