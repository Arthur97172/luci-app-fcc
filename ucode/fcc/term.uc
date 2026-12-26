// luci-app-fcc — the Web Console's fast transport (ucode CGI).
//
// Why this exists. Both of the console's hot requests have to avoid the LuCI
// dispatcher: one per keystroke, and the long-poll that carries its echo. A
// dispatcher request costs about 130 ms on a real router before the shell
// backend is even started, and the browser then waited up to another 0.2 s for
// the output poll's tick. This CGI answers the same two requests directly.
//
// This is not a second backend. It is the same tmux session and the same
// scrollback file session.sh owns; it spawns session-term.sh for the concrete
// shell work (mkdir/trim/pane info/send-keys) and answers with the exact shape
// of the API actions they mirror, so the page can switch between the two
// without knowing which answered.
//
// Endpoints, dispatched on ?action=:
//
//   GET  ?action=output&name=fcc-<agent>-NNN&offset=<abs>&wait=<seconds>
//        The same JSON as .../api/session_output.
//   POST ?action=input        body: name=...&data=<hex bytes>
//        The same JSON as .../api/session_input.
//
// Authentication is the LuCI session cookie, checked through ubus exactly as
// the dispatcher checks it: `session get` must know the id, and a session
// whose access groups are known must hold root or this package's ACL group.
// The id arrives as `fcc_term`, a copy the console and popout templates set
// with this file's path; the dispatcher's names are still read for anything
// else that calls this endpoint.
//
// A cookie alone is not enough for a state-changing POST: the CSRF gate is the
// Origin (or, when a browser sends none, Referer) that the browser itself sets.
// A GET is not gated that strictly: it changes nothing, and with no CORS
// headers another origin cannot read the answer.

import * as fs from 'fs';
import * as uloop from 'uloop';
import * as ubus from 'ubus';
import * as exec from 'fcc.exec';
import * as paths from 'fcc.paths';
import * as validate from 'fcc.validate';
import * as codec from 'fcc.codec';

// How often the long-poll looks for new bytes. A tick is one stat() and one
// small read, measured at 0.05 ms on the router, so 10 ms spends half a
// percent of one core while a poll is in flight. What it buys is the wait a
// keystroke's echo can sit on after the input request has already returned: at
// most 10 ms, a third of the old 30 ms step.
const TICK_MS = 10;
const TICKS_PER_SECOND = 1000 / TICK_MS;
const WAIT_MAX = 25;          // same server-side cap as session.sh
const INPUT_MAX = 8192;       // hex characters: 4 KiB of keys/paste per request
const POLL_CAP = 262144;      // bytes in one polling answer; the rest follows
const MAX_OUT = 4194304;      // session.sh's scrollback cap
const TRIM_TO = 1048576;      // session.sh's trim target

// ---------------------------------------------------------------------------
// HTTP
// ---------------------------------------------------------------------------

function respond(status, body) {
	let head = "Status: " + status + "\r\n" +
		"Content-Type: application/json; charset=utf-8\r\n" +
		"Cache-Control: no-store\r\n" +
		"X-Content-Type-Options: nosniff\r\n" +
		"\r\n";
	fs.stdout.write(head);
	if (body != null)
		fs.stdout.write(body);
	fs.stdout.flush();
};

const REASON = {
	"400": "Bad Request",
	"403": "Forbidden",
	"404": "Not Found",
	"409": "Conflict"
};

function fail(status, message) {
	respond(status + " " + (REASON["" + status] || "Error"),
		'{"error":' + sprintf("%J", message) + '}');
};

function ok() {
	respond("200 OK", '{"ok":true}');
};

function url_decode(s) {
	let out = "";
	let i = 0;
	let n = length(s);
	while (i < n) {
		let ch = substr(s, i, 1);
		if (ch == "+") {
			out += " ";
			i++;
		}
		else if (ch == "%" && i + 2 < n) {
			let hi = index("0123456789abcdef", lc(substr(s, i + 1, 1)));
			let lo = index("0123456789abcdef", lc(substr(s, i + 2, 1)));
			if (hi >= 0 && lo >= 0) {
				out += chr(hi * 16 + lo);
				i += 3;
			}
			else {
				out += ch;
				i++;
			}
		}
		else {
			out += ch;
			i++;
		}
	}
	return out;
};

function form_get(source, key) {
	if (source == null || source == "")
		return null;
	for (let pair in split(source, "&")) {
		if (pair == "")
			continue;
		let eq = index(pair, "=");
		if (eq >= 0) {
			let k = url_decode(substr(pair, 0, eq));
			if (k == key)
				return url_decode(substr(pair, eq + 1));
		}
		else if (url_decode(pair) == key) {
			return "";
		}
	}
	return null;
};

function query_get(key) {
	return form_get(getenv("QUERY_STRING"), key);
};

// Where did the browser say this request came from? true when the stated
// origin is this host, false when it is another one, and null when the browser
// stated nothing (same-origin GETs often omit both headers; a POST has to
// present one — see action_input).
function origin_state() {
	let host = getenv("HTTP_HOST");
	if (host == null)
		host = "";
	host = lc(host);
	if (host == "")
		return false;

	let origin = getenv("HTTP_ORIGIN");
	if (origin != null && origin != "") {
		let m = match(origin, /^[A-Za-z][A-Za-z0-9+.-]*:\/\/([^\/]+)$/);
		return m != null && lc(m[1]) == host;
	}

	let referer = getenv("HTTP_REFERER");
	if (referer != null && referer != "") {
		let m = match(referer, /^[A-Za-z][A-Za-z0-9+.-]*:\/\/([^\/?#]+)/);
		return m != null && lc(m[1]) == host;
	}

	return null;
};

// The LuCI session id from the cookie the page republished for this path, or
// the dispatcher's own cookie names for anything else that calls the endpoint.
function session_cookie() {
	let raw = getenv("HTTP_COOKIE");
	if (raw == null)
		raw = "";
	let found = {};
	for (let part in split(raw, ";")) {
		let seg = trim(part);
		let eq = index(seg, "=");
		if (eq <= 0)
			continue;
		let k = trim(substr(seg, 0, eq));
		let v = trim(substr(seg, eq + 1));
		if (k == "" || v == "")
			continue;
		if (match(k, /[ \t\r\n]/) || match(v, /[ \t\r\n]/))
			continue;
		if (k == "fcc_term" || k == "sysauth_https" ||
		    k == "sysauth_http" || k == "sysauth")
			found[k] = v;
	}
	if (found.fcc_term != null)
		return found.fcc_term;
	if (found.sysauth_https != null)
		return found.sysauth_https;
	if (found.sysauth_http != null)
		return found.sysauth_http;
	if (found.sysauth != null)
		return found.sysauth;
	return null;
};

function ubus_connect() {
	let sock = getenv("FCC_UBUS_SOCKET");
	try {
		if (sock != null && sock != "")
			return ubus.connect(sock, 5);
		return ubus.connect();
	}
	catch (e) {
		return null;
	}
};

// Fail unless the request carries a live, permitted LuCI session. Mirrors the
// dispatcher's own check: `session get` proves the id is live, and `session
// access` names the access groups. A map naming no groups is left to the
// caller; one naming groups must hold root or this package's ACL group.
function authenticated() {
	let sid = session_cookie();
	if (sid == null || sid == "" || match(sid, /[^0-9A-Fa-f]/))
		return false;

	let conn = ubus_connect();
	if (conn == null)
		return false;

	let good = false;
	try {
		let arg = { ubus_rpc_session: sid };
		let got = conn.call("session", "get", arg);
		// rpcd returns the session's data map under `values`; LuCI's own
		// dispatcher proves a live login by the string token it stores there.
		if (got != null && type(got) == "object" &&
		    type(got.values) == "object" &&
		    type(got.values.token) == "string") {
			good = true;
			let acl = conn.call("session", "access", arg);
			if (acl != null && type(acl) == "object" &&
			    acl["access-group"] != null) {
				let groups = acl["access-group"];
				let allowed = false;
				if (type(groups) == "object" &&
				    (groups.root != null ||
				     groups["luci-app-fcc"] != null))
					allowed = true;
				good = allowed;
			}
		}
	}
	catch (e) {
		good = false;
	}
	try {
		conn.disconnect();
	}
	catch (e) {
	}
	return good;
};

// ---------------------------------------------------------------------------
// Sessions
// ---------------------------------------------------------------------------

function session_term_path() {
	let v = getenv("FCC_SESSION_TERM");
	if (v != null && v != "")
		return v;
	v = getenv("FCC_LIBEXEC");
	if (v == null || v == "")
		v = getenv("FCC_LIBDIR");
	if (v == null || v == "")
		v = "/usr/libexec/fcc";
	return v + "/session-term.sh";
};

// Is this agent id one the package knows? Mirrors fcc_valid_agent().
function known_agent(id) {
	let raw = paths.read_file(paths.AGENTS_CONF);
	if (raw == null)
		return false;
	for (let line in split(raw, "\n")) {
		if (match(line, /^[ \t\r\n]*#/) || !match(line, /[^ \t\r\n]/))
			continue;
		let start = 0;
		while (start < length(line)) {
			let ch = substr(line, start, 1);
			if (ch == " " || ch == "\t" || ch == "\r" || ch == "\n")
				start++;
			else
				break;
		}
		let pipe = index(line, "|");
		let first = pipe >= start ? substr(line, start, pipe - start)
			: substr(line, start);
		if (first == id)
			return true;
	}
	return false;
};

// fcc-<known-agent>-<3 digits>, and nothing else. Mirrors fcc_valid_session().
function valid_session(name) {
	if (!validate.valid_session(name))
		return false;
	let m = match(name, /^fcc-([a-z0-9]+)-[0-9][0-9][0-9]$/);
	return m != null && known_agent(m[1]);
};

// The directory session.sh uses, including its /tmp fallback.
function sessions_dir() {
	let env = getenv("FCC_SESSIONS_DIR");
	if (env != null && env != "")
		return env;
	let dir = paths.sessions_dir();
	if (paths.writable(dir))
		return dir;
	return "/tmp/fcc-sessions";
};

function read_number(path) {
	let raw = paths.read_file(path);
	if (raw == null)
		return 0;
	let clean = "";
	for (let i = 0; i < length(raw); i++) {
		let ch = substr(raw, i, 1);
		if (ch == " " || ch == "\t" || ch == "\r" || ch == "\n")
			continue;
		clean += ch;
	}
	if (!match(clean, /^[0-9]+$/))
		return 0;
	let n = +clean;
	if (n != n)
		return 0;
	return n;
};

function parse_number(text, fallback) {
	if (text == null)
		return fallback;
	let s = trim(text);
	if (!match(s, /^[+-]?[0-9]+(\.[0-9]*)?$/))
		return fallback;
	let n = +s;
	if (n != n)
		return fallback;
	return n;
};

function session_alive(script, name) {
	return exec.run_argv(script, [ "alive", name ]).code == 0;
};

function read_slice(path, start, cap, all) {
	let handle = null;
	try {
		handle = fs.open(path, "r");
	}
	catch (e) {
		handle = null;
	}
	if (handle == null)
		return "";
	let data = "";
	try {
		handle.seek(start);
		let chunk = handle.read(all ? "all" : cap);
		if (chunk != null)
			data = chunk;
	}
	catch (e) {
		data = "";
	}
	try {
		handle.close();
	}
	catch (e) {
	}
	return data;
};

function parse_pane_line(line) {
	let info = { cols: null, rows: null, alive: false, exit_code: null };
	if (line == null || line == "")
		return info;
	let obj = null;
	try {
		obj = json(line);
	}
	catch (e) {
		obj = null;
	}
	if (obj == null || type(obj) != "object")
		return info;
	if (type(obj.alive) == "bool")
		info.alive = obj.alive;
	if (type(obj.cols) == "int" || type(obj.cols) == "double")
		info.cols = obj.cols;
	if (type(obj.rows) == "int" || type(obj.rows) == "double")
		info.rows = obj.rows;
	if (type(obj.exit_code) == "int" || type(obj.exit_code) == "double")
		info.exit_code = obj.exit_code;
	return info;
};

function first_line(text) {
	if (text == null)
		return null;
	let nl = index(text, "\n");
	let line = nl == -1 ? text : substr(text, 0, nl);
	if (length(line) > 0 && substr(line, length(line) - 1, 1) == "\r")
		line = substr(line, 0, length(line) - 1);
	return line;
};

// ---------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------

function action_output() {
	let name = query_get("name");
	if (name == null)
		name = "";
	if (!valid_session(name))
		return fail(400, "invalid session");

	let off = parse_number(query_get("offset"), 0);
	if (off < 0)
		off = 0;
	let wait = parse_number(query_get("wait"), 0);
	if (wait < 0)
		wait = 0;
	if (wait > WAIT_MAX)
		wait = WAIT_MAX;

	let dir = sessions_dir();
	let outf = dir + "/" + name + ".out";
	let basef = dir + "/" + name + ".base";
	let script = session_term_path();

	// Start the shell helper before waiting: its first line is the ready
	// signal after trim/file setup, and its second line is the pane record.
	// Both lines are read and the stream closed before the loop because the
	// loop's liveness probes spawn other popen() streams; on the router ucode
	// runtime a popen read while another popen handle is still open fails.
	let pane_h = exec.stream_start(script, [ "pane", name ]);
	exec.stream_read_line(pane_h);
	let pane_line = exec.stream_read_line(pane_h);
	exec.stream_close(pane_h);

	let died_in_wait = false;
	let ticks = int(wait * 1000 / TICK_MS);
	let state = { tick: 0, base: 0, size: 0, died: false };

	let step = () => {
		let base = read_number(basef);
		let st = null;
		try {
			st = fs.stat(outf);
		}
		catch (e) {
			st = null;
		}
		let size = (st != null && st.size != null) ? st.size : 0;
		state.base = base;
		state.size = size;
		if (base + size > off)
			return true;
		if (state.tick >= ticks)
			return true;
		if (state.tick % TICKS_PER_SECOND == 0) {
			if (!session_alive(script, name)) {
				state.died = true;
				return true;
			}
		}
		return false;
	};

	if (!step()) {
		uloop.init();
		let timer = null;
		timer = uloop.timer(TICK_MS, () => {
			state.tick++;
			if (step())
				uloop.end();
			else
				timer.set(TICK_MS);
		});
		uloop.run(-1);
		uloop.done();
	}
	died_in_wait = state.died;
	let base = state.base;

	let reset = false;
	if (off < base) {
		reset = true;
		off = base;
	}

	// wait=0 is how the page syncs its offset after painting a capture: the
	// answer is the stream's end, and the ordinary poll then starts there.
	// Every other poll reports the end of what it actually sent, so a partial
	// answer can never skip bytes.
	let want_all = (wait == 0);
	let data = read_slice(outf, off - base, POLL_CAP, want_all);
	let abs = 0;
	if (want_all) {
		let st = null;
		try {
			st = fs.stat(outf);
		}
		catch (e) {
			st = null;
		}
		abs = base + ((st != null && st.size != null) ? st.size : 0);
		if (abs < off)
			abs = off;
	}
	else {
		abs = off + length(data);
	}

	if (died_in_wait) {
		let res = exec.run_argv(script, [ "recheck", name ]);
		pane_line = first_line(res.output);
	}
	let info = parse_pane_line(pane_line);
	let alive = info.alive;

	let parts = [
		'"name":' + sprintf("%J", name),
		'"offset":' + abs,
		'"reset":' + (reset ? "true" : "false"),
		'"alive":' + (alive ? "true" : "false"),
		'"eof":' + (alive ? "false" : "true")
	];
	if (info.exit_code != null)
		push(parts, '"exit_code":' + info.exit_code);
	if (info.cols != null)
		push(parts, '"cols":' + info.cols);
	if (info.rows != null)
		push(parts, '"rows":' + info.rows);
	push(parts, '"data":' + sprintf("%J", codec.base64_encode(data)));
	respond("200 OK", "{" + join(",", parts) + "}");
};

function read_body(len) {
	let body = "";
	let remaining = len;
	while (remaining > 0) {
		let chunk = null;
		try {
			chunk = fs.stdin.read(remaining);
		}
		catch (e) {
			chunk = null;
		}
		if (chunk == null || chunk == "")
			break;
		body += chunk;
		remaining -= length(chunk);
	}
	return body;
};

function action_input() {
	let method = getenv("REQUEST_METHOD");
	if (method == null)
		method = "";
	if (method != "POST")
		return fail(400, "this action requires POST");
	if (origin_state() !== true)
		return fail(403, "this action needs a same-origin POST");

	let raw_len = getenv("CONTENT_LENGTH");
	if (raw_len == null)
		raw_len = "0";
	let len = parse_number(raw_len, 0);
	if (len != int(len))
		len = 0;
	len = int(len);
	if (len < 0 || len > 65536)
		return fail(400, "bad request");
	let body = len > 0 ? read_body(len) : "";

	let name = form_get(body, "name");
	if (name == null)
		name = "";
	if (!valid_session(name))
		return fail(400, "invalid session");

	let hex = form_get(body, "data");
	if (hex == null)
		hex = "";
	if (length(hex) > INPUT_MAX || match(hex, /[^0-9A-Fa-f]/) ||
	    (length(hex) % 2) != 0)
		return fail(400, "invalid input encoding");
	if (hex == "")
		return ok();

	let res = exec.run_argv(session_term_path(), [ "input", name, hex ]);
	if (res.code == 2)
		return fail(400, "invalid input encoding");
	if (res.code != 0)
		return fail(409, "session not found");
	ok();
};

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------

export function main() {
	let origin = origin_state();
	if (origin === false) {
		fail(403, "cross-origin request refused");
		return;
	}
	if (!authenticated()) {
		fail(403, "no session");
		return;
	}

	let action = query_get("action");
	if (action == null)
		action = "";
	if (action == "output")
		action_output();
	else if (action == "input")
		action_input();
	else
		fail(400, "unknown action");
};
