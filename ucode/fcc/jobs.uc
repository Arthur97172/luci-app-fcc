// luci-app-fcc — background job state.
//
// Install and update take minutes, so the controller starts them detached and
// observes them from outside: the lock the job holds and the log it writes.
// Both belong to the shell — fcc_lock_acquire() and fcc_log() in common.sh —
// and the rules for reading them live here, beside the same constants from
// runtime.conf, so the API and the shell always agree.

import * as fs from 'fs';
import * as paths from 'fcc.paths';
import * as validate from 'fcc.validate';
import * as exec from 'fcc.exec';
import * as api from 'fcc.api';

function num_conf(key, fallback) {
	let v = paths.runtime_conf(key, "" + fallback);
	if (type(v) == "int" || type(v) == "double")
		return v;
	if (type(v) == "string" && match(v, /^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)$/))
		return +v;
	return fallback;
};

function as_text(v) {
	if (v == null)
		return "";
	return type(v) == "string" ? v : ("" + v);
};

export const FCC_LOCK_STALE_SECS = num_conf("FCC_LOCK_STALE_SECS", 3600);
export const LOCK_DIR = paths.runtime_conf("FCC_LOCK_DIR", "/var/lock");
export const LOCK_FALLBACK_DIR = paths.runtime_conf("FCC_LOCK_FALLBACK_DIR", "/tmp");
export const JOB_LOG_FALLBACK_DIR = paths.runtime_conf("FCC_JOB_LOG_FALLBACK_DIR", "/tmp/fcc-logs");
export const JOB_MARKER = paths.runtime_conf("FCC_JOB_MARKER", "===== fcc job start ");
export const JOB_NOTE_PREFIX = paths.runtime_conf("FCC_JOB_NOTE_PREFIX", "--- fcc: ");

export function file_exists(path) {
	return paths.file_exists(path);
};

export function read_file(path) {
	return paths.read_file(path);
};

export function mtime(path) {
	return paths.mtime(path);
};

export function path_age(path) {
	let t = mtime(path);
	if (t == null)
		return null;
	return time() - t;
};

export function writable(path) {
	return paths.writable(path);
};

export function lock_dir() {
	if (file_exists(LOCK_DIR) && writable(LOCK_DIR))
		return LOCK_DIR;
	return LOCK_FALLBACK_DIR;
};

export function lock_path(name) {
	return lock_dir() + "/fcc-" + as_text(name) + ".lock";
};

export function lock_pid(path) {
	let said = read_file(path + "/pid");
	if (said == null)
		return null;
	let m = match(said, /^\s*([0-9]+)\s*$/);
	if (!m)
		return null;
	return +m[1];
};

export function pid_alive(pid) {
	return file_exists("/proc/" + as_text(pid));
};

export function job_running(name) {
	let path = lock_path(name);
	if (!file_exists(path))
		return false;
	let pid = lock_pid(path);
	if (pid != null && !pid_alive(pid))
		return false;
	let age = path_age(path);
	if (age == null)
		return true;
	return age <= FCC_LOCK_STALE_SECS;
};

function iso_utc() {
	let g = gmtime();
	return sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ",
		g.year, g.mon, g.mday, g.hour, g.min, g.sec);
};

export function job_marker_line(label) {
	return JOB_MARKER + iso_utc() + ": " + as_text(label) + " =====";
};

export function job_note_line(text) {
	return JOB_NOTE_PREFIX + iso_utc() + ": " + as_text(text);
};

export function current_run(lines) {
	let start = -1;
	for (let i = length(lines) - 1; i >= 0; i--) {
		if (substr(as_text(lines[i]), 0, length(JOB_MARKER)) == JOB_MARKER) {
			start = i;
			break;
		}
	}
	if (start == -1)
		return lines;
	let out = [];
	for (let i = start + 1; i < length(lines); i++)
		push(out, lines[i]);
	return out;
};

function split_lines(text) {
	if (text == null)
		text = "";
	let out = [];
	let cur = "";
	for (let i = 0; i < length(text); i++) {
		let ch = substr(text, i, 1);
		if (ch == "\n") {
			push(out, cur);
			cur = "";
		}
		else {
			cur += ch;
		}
	}
	push(out, cur);
	return out;
};

export function job_log_dir() {
	let mkdir = exec.which("mkdir");
	let dir = paths.logs_dir();
	if (mkdir != null && exec.run_argv(mkdir, [ "-p", dir ]).code == 0)
		return dir;
	dir = JOB_LOG_FALLBACK_DIR;
	if (mkdir != null)
		exec.run_argv(mkdir, [ "-p", dir ]);
	return dir;
};

export function append_job_line(logpath, text) {
	try {
		let fh = fs.open(logpath, "a");
		if (fh == null)
			return false;
		fh.write(as_text(text) + "\n");
		fh.close();
		return true;
	}
	catch (e) {
		return false;
	}
};

export function write_job_marker(logpath, label) {
	return append_job_line(logpath, job_marker_line(label));
};

export function start_job(http, argv, logname, lockname) {
	if (type(argv) != "array" || length(argv) == 0) {
		api.fail(http, "backend script not found: " + as_text(argv));
		return false;
	}
	let path = paths.script(argv[0]);
	if (path == null || !paths.file_exists(path)) {
		api.fail(http, "backend script not found: " + as_text(argv[0]));
		return false;
	}
	let rest = [];
	for (let i = 1; i < length(argv); i++)
		push(rest, as_text(argv[i]));
	if (job_running(lockname)) {
		api.fail(http, "another install/update is already running");
		return false;
	}
	let log = job_log_dir() + "/" + logname;
	write_job_marker(log, join(" ", argv));
	let full = [ path ];
	for (let a in rest)
		push(full, a);
	let spawned = exec.detached(full, log);
	if (spawned.pid == null) {
		let why = spawned.reason != null ? (": " + spawned.reason) : "";
		api.fail(http, "could not start the job" + why);
		return false;
	}
	let pid = spawned.pid;
	if (pid == 0)
		append_job_line(log, job_note_line("job started, but the wrapper shell reported no process id"));
	api.json_out(http, {
		ok: true,
		started: true,
		pid: pid,
		lock: lockname,
		log: logname
	});
	return true;
};

export function job_status(lockname, logname, want) {
	let running = job_running(lockname);
	let logpath = paths.logs_dir() + "/" + logname;
	if (!file_exists(logpath))
		logpath = JOB_LOG_FALLBACK_DIR + "/" + logname;
	let lines = [];
	if (file_exists(logpath)) {
		let out = api.tail(logpath, want);
		lines = split_lines(out);
		if (length(lines) > 0 && lines[length(lines) - 1] == "")
			lines = slice(lines, 0, length(lines) - 1);
		lines = current_run(lines);
	}
	return {
		running: running,
		lock: lockname,
		log: logname,
		lines: lines,
		runtime_installed: paths.runtime_installed()
	};
};

export function act_job(http) {
	let lockname = http.formvalue("lock");
	if (lockname == null)
		lockname = "install";
	if (type(lockname) != "string" || !match(lockname, /^[a-z]+$/)) {
		api.fail(http, "invalid lock name");
		return false;
	}
	let logname = http.formvalue("log");
	if (logname == null)
		logname = "fcc-runtime.log";
	if (type(logname) != "string" || !match(logname, /^[A-Za-z0-9_.-]+$/))
		logname = "fcc-runtime.log";
	let raw = http.formvalue("lines");
	if (raw == null)
		raw = "40";
	let want = validate.valid_int(raw, 1, 500);
	if (want == null)
		want = 40;
	api.json_out(http, job_status(lockname, logname, want));
	return true;
};

export function act_log(http) {
	let name = http.formvalue("name");
	if (name == null)
		name = "fcc-runtime.log";
	if (type(name) != "string" || !match(name, /^[A-Za-z0-9_.-]+$/) || length(name) > 64) {
		api.fail(http, "invalid log name");
		return false;
	}
	let raw = http.formvalue("lines");
	if (raw == null)
		raw = "200";
	let want = validate.valid_int(raw, 1, 2000);
	if (want == null)
		want = 200;
	let path = paths.logs_dir() + "/" + name;
	if (!file_exists(path))
		path = JOB_LOG_FALLBACK_DIR + "/" + name;
	if (!file_exists(path)) {
		api.json_out(http, { name: name, lines: [], missing: true });
		return true;
	}
	let lines = split_lines(api.tail(path, want));
	api.json_out(http, { name: name, path: path, lines: lines });
	return true;
};
