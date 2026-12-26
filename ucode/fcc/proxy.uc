// luci-app-fcc — the LuCI reverse proxy that serves the FCC Admin UI.
//
// Why this exists
// ---------------
// The FCC Admin UI is served by the FCC server on its own port (UCI
// fcc.main.port, default 8082). Upstream refuses every admin route to a caller
// that is not on the local machine: free_claude_code/api/admin_security.py's
// require_loopback_admin() answers
//
//   403 {"detail":"Admin UI is local-only"}
//
// unless the TCP peer address is a loopback address, the Host header is a
// loopback authority, and the Origin header is absent or loopback.
//
// A browser on another machine fails the first check whatever the server is
// bound to. This module is the LuCI reverse proxy named by DESIGN_SPEC.md
// section 13: the request reaches the FCC server from the router itself, so
// all three checks pass, and the browser never talks to the FCC port at all.
// Access control is LuCI's: the route sits inside the admin tree and requires
// the luci-app-fcc ACL.
//
// What it has to repair
// ---------------------
// The SPA is written for a server whose root is /admin: URLs it builds begin
// there, and it reads window.location.pathname to choose a view. In HTML the
// /admin/ URLs are rewritten to this proxy's base (the browser parses them
// before any script runs). In JavaScript the literals stay untouched and a
// small shim ahead of the first asset maps at the browser boundary: fetch,
// EventSource, history.pushState/replaceState and window.__fccPath().
//
// JSON is not rewritten in general; only the admin_url field is, because the
// SPA navigates to it after a restart.
//
// The event feed cannot be streamed through LuCI, which collects a controller
// action's whole response before writing it. The first complete event is
// relayed and the connection closed; the shim reopens it quietly.

import * as fs from 'fs';
import * as paths from 'fcc.paths';
import * as exec from 'fcc.exec';
import * as api from 'fcc.api';
import * as httpclient from 'fcc.httpclient';

export const ROUTE = "/admin/services/fcc/adminproxy";
export const FCC_ROOT = "/admin";
export const DEFAULT_PORT = 8082;
export const TUNNEL_PORT = 18082;
export const TUNNEL_PID = "/tmp/fcc-remote-tunnel.pid";
export const TUNNEL_LOG = "/tmp/fcc-remote-tunnel.log";
export const MAX_REQUEST_BYTES = 1048576;
export const UPSTREAM_TIMEOUT = 60;
export const EVENT_RECONNECT_MS = 2000;

function env_of(http, name) {
	let v = http.getenv(name);
	return v == null ? "" : (type(v) == "string" ? v : "" + v);
};

// ---------------------------------------------------------------------------
// Where the request came from, and where the FCC server is
// ---------------------------------------------------------------------------

function browser_path(http) {
	let uri = env_of(http, "REQUEST_URI");
	if (uri != "") {
		let q = index(uri, "?");
		return q >= 0 ? substr(uri, 0, q) : uri;
	}
	return env_of(http, "SCRIPT_NAME") + env_of(http, "PATH_INFO");
};

export function split_request(http) {
	let full = browser_path(http);
	let i = index(full, ROUTE);
	if (i >= 0) {
		let base = substr(full, 0, i + length(ROUTE));
		let rest = substr(full, i + length(ROUTE));
		if (rest == "/")
			rest = "";
		return { base: base, rest: rest };
	}
	return { base: env_of(http, "SCRIPT_NAME") + ROUTE, rest: "" };
};

function uci_port(option) {
	let c = paths.uci_cursor();
	let raw = c != null ? c.get("fcc", "main", option) : null;
	if (raw == null)
		return DEFAULT_PORT;
	let s = trim("" + raw);
	if (!match(s, /^[0-9]+$/))
		return DEFAULT_PORT;
	let p = +s;
	if (p < 1 || p > 65535)
		return DEFAULT_PORT;
	return p;
};

export function port() {
	return uci_port("port");
};

export function target() {
	let c = paths.uci_cursor();
	let t = c != null ? c.get("fcc", "main", "control_target") : null;
	return t == "lan" ? "lan" : "local";
};

export function remote_admin_port() {
	return uci_port("remote_admin_port");
};

// ---------------------------------------------------------------------------
// The Admin tunnel (LAN mode)
// ---------------------------------------------------------------------------

function replace_nuls(s) {
	let out = "";
	let start = 0;
	for (let i = 0; i < length(s); i++) {
		if (ord(substr(s, i, 1)) == 0) {
			out += substr(s, start, i - start) + " ";
			start = i + 1;
		}
	}
	return out + substr(s, start);
};

function tunnel_pid() {
	let said = paths.read_file(TUNNEL_PID);
	if (said == null)
		return null;
	let m = match(said, /^[ \t\r\n]*([0-9]+)[ \t\r\n]*$/);
	if (!m)
		return null;
	let pid = m[1];
	let cmd = paths.read_file("/proc/" + pid + "/cmdline");
	if (cmd == null)
		return null;
	cmd = " " + replace_nuls(cmd) + " ";
	if (index(cmd, " -N ") < 0)
		return null;
	if (index(cmd, " -L 127.0.0.1:" + TUNNEL_PORT + ":127.0.0.1:") < 0)
		return null;
	return pid;
};

function tunnel_listening() {
	let raw = paths.read_file("/proc/net/tcp");
	if (raw == null)
		return false;
	let want = uc(sprintf("0100007F:%04X", TUNNEL_PORT));
	for (let line in split(raw, "\n")) {
		let m = match(line,
			/^[ \t]*[0-9]+:[ \t]+([0-9A-Fa-f]+:[0-9A-Fa-f]+)[ \t]+[0-9A-Fa-f]+:[0-9A-Fa-f]+[ \t]+([0-9A-Fa-f]+)/);
		if (m && uc(m[1]) == want && uc(m[2]) == "0A")
			return true;
	}
	return false;
};

export function ensure_tunnel() {
	if (tunnel_pid() != null && tunnel_listening())
		return { ok: true, error: null };
	let script = paths.script("remote");
	if (script == null || !paths.file_exists(script))
		return { ok: false, error: "the remote control script is missing" };
	let result = exec.run_argv(script, [ "tunnel-ensure" ]);
	if (tunnel_pid() != null && tunnel_listening())
		return { ok: true, error: null };
	let out = result != null && result.output != null ? "" + result.output : "";
	let nl = index(out, "\n");
	let first = nl >= 0 ? substr(out, 0, nl) : out;
	let d = api.decode(first);
	if (d != null && type(d) == "object" && type(d.error) == "string")
		return { ok: false, error: d.error };
	return { ok: false, error: "the SSH tunnel could not be started" };
};

export function tunnel_refusal(log_path) {
	let path = log_path != null ? log_path : TUNNEL_LOG;
	let said = paths.read_file(path);
	if (said == null)
		return null;
	let line = null;
	for (let l in split(said, "\n")) {
		if (l != "")
			line = l;
	}
	if (line == null)
		return null;
	line = trim(line);
	if (index(line, "administratively prohibited") >= 0) {
		return "The LAN machine's SSH server refuses port forwarding, so the " +
			"tunnel cannot reach its FCC server. Set AllowTcpForwarding to " +
			"\"local\" in that machine's sshd configuration and restart its " +
			"SSH service.";
	}
	if (index(line, "connect failed") >= 0) {
		return "The SSH tunnel reached the LAN machine, but nothing there " +
			"answers on 127.0.0.1:" + remote_admin_port() + ". Start the FCC " +
			"server on that machine and check that it listens on that address.";
	}
	return null;
};

export function upstream() {
	if (target() == "lan") {
		return "http://127.0.0.1:" + TUNNEL_PORT;
	}
	return "http://127.0.0.1:" + port();
};

function host_header() {
	if (target() == "lan")
		return "127.0.0.1:" + remote_admin_port();
	return "127.0.0.1:" + port();
};

// ---------------------------------------------------------------------------
// Rewriting
// ---------------------------------------------------------------------------

function rewrite_html_urls(body, base) {
	return replace(body, /(\/)admin(\/[^"']*)/g,
		(full, slash, rest) => base + rest);
};

function rewrite_pathname(body) {
	return replace(body, /window\.location\.pathname/g, "window.__fccPath()");
};

function rewrite_admin_url(body, base) {
	return replace(body, /("admin_url"\s*:\s*")([^"]*)(")/g,
		(full, head, value, tail) => {
			let m = match(value, /^https?:\/\/([^\/]+)\/admin$/);
			if (m) {
				let authority = replace(m[1], /:[0-9]+$/, "");
				if (authority == "127.0.0.1" ||
				    authority == "localhost" ||
				    authority == "[::1]")
					return head + base + tail;
			}
			return full;
		});
};

let SHIM = `<script>
/* luci-app-fcc — the Admin UI is served under a LuCI path, so its absolute
   /admin URLs and its window.location.pathname reads are translated here, at
   the browser boundary, and nowhere else. */
(function () {
  var base = "__FCC_BASE__";
  var poll = __FCC_POLL__;
  function url(u) {
    return typeof u === "string" && u.slice(0, 6) === "/admin" ? base + u.slice(6) : u;
  }
  window.__fccPath = function () {
    var p = window.location.pathname;
    return p.indexOf(base) === 0 ? "/admin" + p.slice(base.length) : p;
  };
  var nativeFetch = window.fetch;
  if (nativeFetch) {
    window.fetch = function (input, init) {
      return nativeFetch.call(this, url(input), init);
    };
  }
  function patch(name) {
    var native = window.history[name];
    if (!native) return;
    window.history[name] = function (state, title, u) {
      return native.call(window.history, state, title,
        u === undefined || u === null ? u : url(u));
    };
  }
  patch("pushState");
  patch("replaceState");

  var Native = window.EventSource;
  if (!Native) return;

  function Feed(u) {
    var self = this;
    var listeners = {};
    var real = null;
    var closed = false;
    var misses = 0;

    // Feed.prototype is EventSource.prototype, so those attributes are native
    // accessors with brand checks: assigning the handler fields directly would
    // call a setter that rejects a plain object with "Illegal invocation". Own
    // data properties shadow them, and readable ones stay readable.
    function prop(obj, name, value) {
      Object.defineProperty(obj, name, {
        value: value, writable: true, configurable: true
      });
    }

    prop(self, "url", url(u));
    prop(self, "readyState", 0);
    prop(self, "withCredentials", false);
    prop(self, "onerror", null);
    prop(self, "onopen", null);
    prop(self, "onmessage", null);

    function emit(type, event) {
      var group = listeners[type];
      if (group) for (var i = 0; i < group.length; i++) group[i].call(self, event);
      if (type === "error" && self.onerror) self.onerror.call(self, event);
      if (type === "open" && self.onopen) self.onopen.call(self, event);
      if (type === "message" && self.onmessage) self.onmessage.call(self, event);
    }

    // Every event type is forwarded, and the set is learned from the page's own
    // addEventListener calls rather than listed here, so an event the SPA adds
    // later needs no change in this file.
    function forward(src, type) {
      src.addEventListener(type, function (event) {
        if (real === src) emit(type, event);
      });
    }

    function open() {
      if (closed) return;
      var src = new Native(url(u));
      var answered = false;
      real = src;
      self.readyState = 0;
      src.onerror = function () {
        if (closed || real !== src) return;
        src.close();
        real = null;
        self.readyState = 0;
        if (answered) return void setTimeout(open, poll);
        if (++misses >= 3) return void emit("error", { type: "error" });
        setTimeout(open, poll);
      };
      for (var type in listeners) forward(src, type);
      // feed.ready is the one event watched here on its own account: it is the
      // proof that the server answered, and so what separates a feed the proxy
      // closed on purpose from a server that is not there.
      src.addEventListener("feed.ready", function () {
        answered = true;
        misses = 0;
        self.readyState = 1;
      });
    }

    this.addEventListener = function (type, fn) {
      if (!listeners[type]) {
        listeners[type] = [];
        if (real) forward(real, type);
      }
      listeners[type].push(fn);
    };
    this.removeEventListener = function (type, fn) {
      var group = listeners[type];
      if (!group) return;
      var at = group.indexOf(fn);
      if (at >= 0) group.splice(at, 1);
    };
    this.close = function () {
      closed = true;
      self.readyState = 2;
      if (real) { real.close(); real = null; }
    };

    open();
  }
  Feed.prototype = Native.prototype;
  Feed.CONNECTING = 0;
  Feed.OPEN = 1;
  Feed.CLOSED = 2;
  window.EventSource = Feed;
})();
</script>`;

function inject_shim(body, base) {
	let shim = replace(SHIM, /__FCC_BASE__/g, () => base);
	shim = replace(shim, /__FCC_POLL__/g, () => "" + EVENT_RECONNECT_MS);
	let lower = lc(body);
	let i = index(lower, "<script");
	if (i >= 0)
		return substr(body, 0, i) + shim + "\n" + substr(body, i);
	let h = index(lower, "</head>");
	if (h >= 0)
		return substr(body, 0, h) + shim + "\n" + substr(body, h);
	return shim + body;
};

// ---------------------------------------------------------------------------
// Forwarding
// ---------------------------------------------------------------------------

const DROP_HEADERS = {
	connection: true,
	"keep-alive": true,
	"content-length": true,
	"content-encoding": true,
	"transfer-encoding": true,
	"content-type": true,
	"proxy-authenticate": true,
	"proxy-authorization": true,
	te: true,
	trailer: true,
	upgrade: true
};

function find_header(response, name) {
	let want = lc(name);
	let headers = response != null ? response.headers : null;
	if (headers == null)
		return null;
	for (let key in headers) {
		if (type(key) == "string" && lc(key) == want)
			return { key: key, value: headers[key] };
	}
	return null;
};

function gateway_error(http, detail) {
	let where;
	if (target() == "lan")
		where = "the remote FCC server through the SSH tunnel";
	else
		where = "the FCC server on <code>" + upstream() + "</code>";
	http.status(502, "Bad Gateway");
	http.header("Content-Type", "text/html; charset=utf-8");
	http.write(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>FCC Admin unavailable</title>
<style>body{font:14px/1.5 system-ui,sans-serif;margin:2rem;max-width:44rem}
code{background:#f2f2f2;padding:.1rem .3rem;border-radius:3px}</style></head>
<body><h1>FCC Admin is not reachable</h1>
<p>LuCI could not reach ${where}.</p>
<p>${detail}</p>
<p>Start it from the <strong>Configuration</strong> page, or check
<strong>Basic Information</strong> for the server state and its log.</p>
</body></html>
`);
};

function reject_too_large(http) {
	http.status(413, "Payload Too Large");
	http.header("Content-Type", "text/plain; charset=utf-8");
	http.write("request body too large for the FCC Admin proxy\n");
};

function read_body(input, declared) {
	let parts = [];
	let total = 0;
	while (total <= MAX_REQUEST_BYTES) {
		let left = MAX_REQUEST_BYTES + 1 - total;
		if (left <= 0)
			break;
		let want = left;
		if (declared != null) {
			let remain = declared - total;
			if (remain <= 0)
				break;
			if (remain < want)
				want = remain;
		}
		let part = input.read(want);
		if (part == null || part == "")
			break;
		push(parts, part);
		total += length(part);
		if (total > MAX_REQUEST_BYTES)
			break;
	}
	return join("", parts);
};

export function serve(http, input) {
	if (input == null)
		input = fs.stdin;
	let req = split_request(http);
	let base = req.base;
	let rest = req.rest;

	let method = env_of(http, "REQUEST_METHOD");
	if (method == "")
		method = "GET";

	let body = null;
	if (method == "POST" || method == "PUT" || method == "PATCH") {
		let raw_cl = env_of(http, "CONTENT_LENGTH");
		let declared = null;
		if (raw_cl != "") {
			let text = trim(raw_cl);
			if (match(text, /^[0-9]+$/))
				declared = +text;
		}
		if (declared != null && declared > MAX_REQUEST_BYTES) {
			reject_too_large(http);
			return false;
		}
		body = read_body(input, declared);
		if (length(body) > MAX_REQUEST_BYTES) {
			reject_too_large(http);
			return false;
		}
	}

	if (target() == "lan") {
		let tunnel = ensure_tunnel();
		if (!tunnel.ok) {
			gateway_error(http,
				"The SSH tunnel to the remote FCC server could not be opened: " +
				tunnel.error + ".");
			return false;
		}
	}

	let path = FCC_ROOT + rest;
	let query = env_of(http, "QUERY_STRING");
	if (query != "")
		path += "?" + query;

	let headers = {
		Host: host_header(),
		"Accept-Encoding": "identity",
		Connection: "close"
	};
	let ctype = env_of(http, "CONTENT_TYPE");
	if (ctype != "")
		headers["Content-Type"] = ctype;
	let accept = env_of(http, "HTTP_ACCEPT");
	if (accept != "")
		headers["Accept"] = accept;

	let dial_port = target() == "lan" ? TUNNEL_PORT : port();
	let options = {
		host: "127.0.0.1",
		port: dial_port,
		method: method,
		path: path,
		headers: headers,
		timeout: UPSTREAM_TIMEOUT * 1000
	};
	if (body != null)
		options.body = body;

	let response = httpclient.request(options);
	if (response == null || response.error != null) {
		if (target() == "lan") {
			let why = tunnel_refusal();
			if (why != null) {
				gateway_error(http, why);
				return false;
			}
		}
		let detail = response != null && response.error != null
			? response.error : "unknown error";
		gateway_error(http, "The connection failed: " + detail + ".");
		return false;
	}

	let ct = find_header(response, "Content-Type");
	let mime = (ct != null && type(ct.value) == "string" && ct.value != "")
		? ct.value : "application/octet-stream";
	let lower = lc(mime);
	let code = response.status;

	let location = find_header(response, "Location");
	if (location != null && type(location.value) == "string" &&
	    substr(location.value, 0, 1) == "/") {
		let v = location.value;
		if (v == FCC_ROOT || substr(v, 0, length(FCC_ROOT) + 1) == FCC_ROOT + "/")
			response.headers[location.key] = base + substr(v, length(FCC_ROOT));
	}

	let reason = response.reason != null && response.reason != ""
		? response.reason : null;
	http.status(code, reason);
	for (let key in response.headers) {
		let value = response.headers[key];
		if (type(value) == "string" && DROP_HEADERS[lc(key)] == null)
			http.header(key, value);
	}
	http.header("Content-Type", mime);

	if (method == "HEAD" || code == 204 || code == 304)
		return true;

	if (index(lower, "text/event-stream") >= 0) {
		let out = response.body != null ? response.body : "";
		let stop = index(out, "\n\n");
		if (stop >= 0)
			http.write(substr(out, 0, stop + 2));
		return true;
	}

	let out = response.body != null ? response.body : "";
	if (index(lower, "text/html") >= 0) {
		out = inject_shim(rewrite_html_urls(out, base), base);
	}
	else if (index(lower, "javascript") >= 0) {
		out = rewrite_pathname(out);
	}
	else if (index(lower, "json") >= 0) {
		out = rewrite_admin_url(out, base);
	}
	http.write(out);
	return true;
};
