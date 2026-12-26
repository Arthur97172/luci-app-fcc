// luci-app-fcc — where things live.
//
// The install base comes from UCI (fcc.main.install_path) as a *base*: the FCC
// root is <base>/fcc unless the base already ends in /fcc. The shared paths
// and lock/log constants come from runtime.conf, the same file common.sh
// sources, so the API and the shell cannot drift apart.

import * as fs from 'fs';
import * as uci from 'uci';
import * as exec from 'fcc.exec';
import * as validate from 'fcc.validate';

let state = require('fcc.paths_state');

function env_or(name, fallback) {
	let v = getenv(name);
	return (v != null && v != "") ? v : fallback;
};

function runtime_conf_path() {
	let p = getenv("FCC_RUNTIME_CONF");
	if (p != null && p != "")
		return p;
	p = "/usr/share/luci-app-fcc/runtime.conf";
	if (fs.access(p) != null)
		return p;
	let lib = env_or("FCC_LIBEXEC", "/usr/libexec/fcc");
	p = lib + "/../../share/luci-app-fcc/runtime.conf";
	if (fs.access(p) != null)
		return p;
	return null;
};

function load_runtime_conf() {
	let vals = {};
	let path = runtime_conf_path();
	if (path == null)
		return vals;
	let raw = null;
	try {
		raw = fs.readfile(path);
	}
	catch (e) {
		raw = null;
	}
	if (raw == null)
		return vals;
	for (let line in split(raw, "\n")) {
		let t = trim(line);
		if (t == "" || substr(t, 0, 1) == "#")
			continue;
		let eq = index(t, "=");
		if (eq <= 0)
			continue;
		let key = trim(substr(t, 0, eq));
		let rest = trim(substr(t, eq + 1));
		if (length(rest) >= 2 &&
		    ((substr(rest, 0, 1) == "\"" && substr(rest, length(rest) - 1, 1) == "\"") ||
		     (substr(rest, 0, 1) == "'" && substr(rest, length(rest) - 1, 1) == "'")))
			rest = substr(rest, 1, length(rest) - 2);
		let def = rest;
		let m = match(rest, /^\$\{([A-Z0-9_]+):-([^}]*)\}$/);
		if (m)
			def = m[2];
		let env = getenv(key);
		vals[key] = (env != null && env != "") ? env : def;
	}
	return vals;
};

let conf_cache = null;

export function runtime_conf(key, fallback) {
	if (conf_cache == null)
		conf_cache = load_runtime_conf();
	if (conf_cache[key] != null)
		return conf_cache[key];
	let env = getenv(key);
	if (env != null && env != "")
		return env;
	return fallback;
};

export const LIBEXEC = env_or("FCC_LIBEXEC", "/usr/libexec/fcc");
// state lives in fcc.paths_state so every module instance sees the same values.
export function set_libexec(dir) {
	state.libexec_override = dir;
};

export function reset_libexec() {
	state.libexec_override = null;
};
export const AGENTS_CONF = runtime_conf("FCC_AGENTS_CONF", "/usr/share/luci-app-fcc/agents.conf");
export const VERSION_FILE = runtime_conf("FCC_VERSION_FILE", "/usr/share/luci-app-fcc/VERSION");
export const DEFAULT_BASE = runtime_conf("FCC_DEFAULT_BASE", "/opt");
export const DEFAULT_BACKUP = runtime_conf("FCC_DEFAULT_BACKUP", "/tmp/fcc");
export const ASSET_DIR = env_or("FCC_ASSET_DIR", "/www/luci-static/resources/fcc");

export function read_file(path) {
	if (path == null)
		return null;
	try {
		let data = fs.readfile(path);
		return data == null ? null : data;
	}
	catch (e) {
		return null;
	}
};

export function file_exists(path) {
	if (path == null)
		return false;
	try {
		return fs.access(path) != null;
	}
	catch (e) {
		return false;
	}
};

export function mtime(path) {
	if (path == null)
		return null;
	try {
		let st = fs.stat(path);
		if (st == null)
			return null;
		let t = st.mtime;
		return (type(t) == "int" || type(t) == "double") ? t : null;
	}
	catch (e) {
		return null;
	}
};

export function writable(path) {
	if (path == null)
		return false;
	try {
		let ok = fs.access(path, "w");
		return ok != null && ok != false;
	}
	catch (e) {
		return false;
	}
};

export function asset_version() {
	let t = mtime(VERSION_FILE);
	if (t == null)
		t = mtime(ASSET_DIR + "/fcc.css");
	if (t == null)
		t = 0;
	return sprintf("%d", t);
};

export function luci_version() {
	let v = read_file(VERSION_FILE);
	if (v != null)
		v = trim(v);
	if (v == null || v == "")
		return "0.0.0";
	return v;
};

export function set_uci_cursor(c) {
	state.cursor_override_set = true;
	state.cursor_override = c;
	state.cursor_cached = c;
};

export function reset_uci_cursor() {
	state.cursor_override_set = false;
	state.cursor_override = null;
	state.cursor_cached = null;
};

export function uci_cursor() {
	if (state.cursor_override_set)
		return state.cursor_override;
	if (state.cursor_cached != null)
		return state.cursor_cached;
	try {
		let c = uci.cursor();
		if (c != null)
			state.cursor_cached = c;
	}
	catch (e) {
		return null;
	}
	return state.cursor_cached;
};

function cursor_get(c, cfg, sec, opt) {
	if (c == null)
		return null;
	try {
		return c.get(cfg, sec, opt);
	}
	catch (e) {
		return null;
	}
};

export function install_base() {
	let c = uci_cursor();
	let raw = cursor_get(c, "fcc", "main", "install_path");
	if (raw == null)
		raw = DEFAULT_BASE;
	let ok = validate.valid_install_path(raw);
	return ok != null ? ok : DEFAULT_BASE;
};

export function fcc_root() {
	let base = install_base();
	if (length(base) >= 4 && substr(base, length(base) - 4) == "/fcc")
		return base;
	return base + "/fcc";
};

export function runtime_dir()  { return fcc_root() + "/runtime"; };
export function bin_dir()      { return fcc_root() + "/bin"; };
export function data_dir()     { return fcc_root() + "/data"; };
export function cache_dir()    { return fcc_root() + "/cache"; };
export function logs_dir()     { return fcc_root() + "/logs"; };
export function sessions_dir() { return fcc_root() + "/sessions"; };

export function backup_dir() {
	let c = uci_cursor();
	let raw = cursor_get(c, "fcc", "main", "backup_path");
	if (raw == null)
		raw = DEFAULT_BACKUP;
	let ok = validate.valid_backup_path(raw);
	if (ok != null)
		return ok;
	ok = validate.valid_backup_path(DEFAULT_BACKUP);
	return ok != null ? ok : "/tmp/fcc";
};

export function script(name) {
	if (type(name) != "string" || !match(name, /^[a-z]+$/))
		return null;
	let ov = state.libexec_override;
	return (ov != null ? ov : LIBEXEC) + "/" + name + ".sh";
};

export function server_binary() {
	let candidates = [
		bin_dir() + "/fcc-server",
		runtime_dir() + "/bin/fcc-server",
		fcc_root() + "/venv/bin/fcc-server"
	];
	for (let c in candidates) {
		if (file_exists(c))
			return c;
	}
	let found = exec.run_line("/bin/sh", [ "-c", "command -v fcc-server" ]);
	if (found != "")
		return found;
	return null;
};

export function runtime_installed() {
	return server_binary() != null;
};

export function runtime_metadata() {
	let raw = read_file(fcc_root() + "/runtime.json");
	if (raw == null)
		return null;
	try {
		return json(raw);
	}
	catch (e) {
		return null;
	}
};
