// luci-app-fcc — input validation rules.
//
// Every validator returns the normalized value on success or null on failure.
// Callers use null as "rejected"; a missing value is null before the call and
// is the caller's job to distinguish. The rules mirror the shell's own checks
// in common.sh and remote.sh, so a value saved through the API is already safe
// to pass as one argv word later.

function has_forbidden_path_chars(p) {
	const forbidden = "'\"`$;&|<>(){}*!?~";
	for (let i = 0; i < length(p); i++) {
		let ch = substr(p, i, 1);
		if (match(ch, /\s/) || index(forbidden, ch) != -1)
			return true;
	}
	return false;
};

function collapse_slashes(p) {
	while (index(p, "//") != -1)
		p = replace(p, "//", "/");
	return p;
};

function system_dirs() {
	return [ "/", "/proc", "/sys", "/dev", "/tmp", "/var", "/etc", "/usr",
		"/bin", "/sbin", "/lib", "/lib64", "/rom", "/overlay", "/root" ];
};

function is_system_path(p, allow_tmp_subtree) {
	for (let d in system_dirs()) {
		if (p == d)
			return true;
		if (allow_tmp_subtree && d == "/tmp")
			continue;
		if (d != "/" && substr(p, 0, length(d)) == d && substr(p, length(d), 1) == "/")
			return true;
	}
	return false;
};

function has_traversal(p) {
	return (index(p, "../") != -1) || (substr(p, length(p) - 2) == "..") || (substr(p, 0, 2) == "..");
};

export function valid_agent(id) {
	if (type(id) != "string")
		return null;
	if (length(id) < 1 || length(id) > 16)
		return null;
	if (!match(id, /^[a-z0-9]+$/))
		return null;
	return id;
};

export function valid_session(name) {
	if (type(name) != "string")
		return null;
	if (!match(name, /^fcc-[a-z0-9]+-[0-9][0-9][0-9]$/))
		return null;
	return name;
};

export function valid_host(h) {
	if (type(h) != "string")
		return null;
	if (length(h) < 1 || length(h) > 253)
		return null;
	if (!match(h, /^[A-Za-z0-9][A-Za-z0-9.-]*$/))
		return null;
	return h;
};

export function valid_int(v, min, max) {
	let n;
	if (type(v) == "string") {
		let t = trim(v);
		if (t == "")
			return null;
		if (!match(t, /^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$/))
			return null;
		n = +t;
	}
	else if (type(v) == "int" || type(v) == "double") {
		n = v;
	}
	else {
		return null;
	}
	if (type(n) != "int" && type(n) != "double")
		return null;
	if (n != n)
		return null;
	if (n % 1 != 0)
		return null;
	if (min != null && n < min)
		return null;
	if (max != null && n > max)
		return null;
	if (type(n) == "double")
		n = +sprintf("%.0f", n);
	return n;
};

export function valid_install_path(p) {
	if (type(p) != "string")
		return null;
	p = trim(p);
	if (p == "" || length(p) > 255)
		return null;
	if (substr(p, 0, 1) != "/")
		return null;
	if (has_forbidden_path_chars(p))
		return null;
	p = collapse_slashes(p);
	if (substr(p, length(p) - 1) == "/")
		p = substr(p, 0, length(p) - 1);
	if (p == "")
		return null;
	if (has_traversal(p))
		return null;
	if (is_system_path(p, false))
		return null;
	return p;
};

export function valid_backup_path(p) {
	if (type(p) != "string")
		return null;
	let out = "";
	for (let i = 0; i < length(p); i++) {
		let ch = substr(p, i, 1);
		if (!match(ch, /\s/))
			out += ch;
	}
	p = out;
	if (p == "" || length(p) > 255)
		return null;
	if (substr(p, 0, 1) != "/")
		return null;
	if (has_forbidden_path_chars(p))
		return null;
	p = collapse_slashes(p);
	if (substr(p, length(p) - 1) == "/")
		p = substr(p, 0, length(p) - 1);
	if (p == "")
		return null;
	if (has_traversal(p))
		return null;
	if (is_system_path(p, true))
		return null;
	return p;
};

export function valid_bind(b) {
	if (type(b) != "string")
		return null;
	if (!match(b, /^[0-9a-fA-F:.]+$/))
		return null;
	if (length(b) < 2 || length(b) > 45)
		return null;
	return b;
};

export function valid_remote_host(h) {
	if (type(h) != "string")
		return null;
	h = trim(h);
	if (length(h) < 7 || length(h) > 15)
		return null;
	let m = match(h, /^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$/);
	if (!m)
		return null;
	let parts = [ m[1], m[2], m[3], m[4] ];
	for (let o in parts) {
		if (length(o) > 1 && substr(o, 0, 1) == "0")
			return null;
		if (+o > 255)
			return null;
	}
	let a = +parts[0], b = +parts[1];
	if (a == 10)
		return h;
	if (a == 192 && b == 168)
		return h;
	if (a == 172 && b >= 16 && b <= 31)
		return h;
	if (a == 169 && b == 254)
		return h;
	return null;
};

function valid_remote_word(v) {
	if (type(v) != "string")
		return null;
	v = trim(v);
	if (length(v) < 1 || length(v) > 64)
		return null;
	if (substr(v, 0, 1) == "-")
		return null;
	if (!match(v, /^[A-Za-z0-9_.@-]+$/))
		return null;
	return v;
};

export function valid_remote_user(u) {
	return valid_remote_word(u);
};

export function valid_remote_service(s) {
	return valid_remote_word(s);
};

const REMOTE_PLATFORMS = [ "linux", "macos", "openwrt", "windows" ];

export function valid_remote_platform(p) {
	if (type(p) != "string")
		return null;
	for (let x in REMOTE_PLATFORMS)
		if (x == p)
			return p;
	return null;
};

export function valid_remote_workdir(p, platform) {
	if (type(p) != "string")
		return null;
	p = trim(p);
	if (p == "" || length(p) > 255)
		return null;
	if (match(p, /[[:cntrl:]]/))
		return null;
	if (index(p, "'") != -1 || index(p, "\"") != -1)
		return null;
	if (platform == "windows") {
		let drive = length(p) >= 3 && match(substr(p, 0, 1), /^[A-Za-z]$/) &&
			substr(p, 1, 1) == ":" && (substr(p, 2, 1) == "/" || substr(p, 2, 1) == "\\");
		let unc = substr(p, 0, 2) == "\\\\";
		if (!drive && !unc)
			return null;
		for (let seg in split(p, /[\/\\]+/)) {
			if (seg == "..")
				return null;
		}
		return p;
	}
	if (substr(p, 0, 1) != "/")
		return null;
	if (index(p, "~") != -1)
		return null;
	for (let seg in split(p, "/")) {
		if (seg == "..")
			return null;
	}
	return p;
};

export function service_is_a_platform_name(s) {
	if (type(s) != "string")
		return false;
	let low = lc(s);
	for (let x in REMOTE_PLATFORMS)
		if (x == low)
			return true;
	return false;
};

export function valid_fingerprint(f) {
	if (type(f) != "string")
		return null;
	let m = match(f, /^SHA256:([A-Za-z0-9+\/=]+)$/);
	if (!m)
		return null;
	let rest = m[1];
	if (length(rest) < 40 || length(rest) > 44)
		return null;
	if (index(rest, "=") != -1 && !match(rest, /^[A-Za-z0-9+\/]+=*$/))
		return null;
	return f;
};

