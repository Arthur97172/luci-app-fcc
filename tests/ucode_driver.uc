// luci-app-fcc — exercises the ucode modules and runtime primitives outside
// LuCI. Run with `ucode -L ucode tests/ucode_driver.uc`; tests/test_ucode.sh
// feeds every ok/fail line into the shared shell harness.

import * as fs from 'fs';
import * as socket from 'socket';
import * as uloop from 'uloop';
import * as paths from 'fcc.paths';
import * as validate from 'fcc.validate';
import * as agents from 'fcc.agents';
import * as codec from 'fcc.codec';
import * as exec from 'fcc.exec';
import * as api from 'fcc.api';
import * as jobs from 'fcc.jobs';
import * as proxy from 'fcc.proxy';
import * as httpclient from 'fcc.httpclient';
import { make, uptime_secs } from './ucode_helpers.uc';

let ctrl = require('controller.fcc');

// stdin probe mode: the shell harness pipes a large body in and checks that
// fs.stdin reads it whole (LuCI's http.content() caps at 100 kB).
if (getenv("FCC_UCODE_STDIN_PROBE")) {
	let data = fs.stdin.read("all");
	printf("STDIN %d\n", length(data));
	exit(0);
}

// lock probe mode: test_ucode.sh asks the same lock questions as the shell's
// fcc_lock_dir()/fcc_lock_held() to prove the two implementations agree.
if (getenv("FCC_UCODE_LOCK_PROBE")) {
	printf("dir=%s\n", jobs.lock_dir());
	printf("window=%s\n", "" + jobs.FCC_LOCK_STALE_SECS);
	let name = getenv("FCC_PROBE_LOCK");
	printf("running=%s\n", jobs.job_running(name) ? "true" : "false");
	exit(0);
}

let t = make();

// ---------------------------------------------------------------------------
// fs.popen: argv quoting and exit status
// ---------------------------------------------------------------------------
{
	let p = fs.popen("'printf' 'hello'", "r");
	t.eq("popen/returns_handle", type(p), "resource");
	let out = p.read("all");
	let code = p.close();
	t.eq("popen/stdout", out, "hello");
	t.eq("popen/status", code, 0);

	let bad = fs.popen("'/bin/sh' '-c' 'exit 3'", "r");
	bad.read("all");
	t.eq("popen/propagates_status", bad.close(), 3);

	// A quoted word containing shell metacharacters stays one word.
	let q = fs.popen("'/bin/sh' '-c' 'printf %s \"$1\"' 'sh' 'a;b'", "r");
	let qout = q.read("all");
	q.close();
	t.eq("popen/quotes_every_word", qout, "a;b");
}

// ---------------------------------------------------------------------------
// uloop timer: a 10 ms tick loop in a standalone process
// ---------------------------------------------------------------------------
{
	uloop.init();
	let ticks = 0;
	let timer;
	let before = uptime_secs();
	timer = uloop.timer(10, () => {
		ticks++;
		if (ticks >= 10)
			uloop.end();
		else
			timer.set(10);
	});
	let rc = uloop.run(-1);
	uloop.done();
	let after = uptime_secs();
	t.eq("uloop/run_returns", rc, 0);
	t.eq("uloop/ticks", ticks, 10);
	t.check("uloop/elapsed_at_least_50ms",
		before && after && (after - before) >= 0.05,
		sprintf("before=%J after=%J", before, after));
	t.check("uloop/elapsed_under_2s",
		before && after && (after - before) < 2,
		sprintf("before=%J after=%J", before, after));
}

// ---------------------------------------------------------------------------
// socket: loopback connect, send/recv, poll timeout, chunked bytes
// ---------------------------------------------------------------------------
{
	let srv = socket.listen("127.0.0.1", 0);
	t.check("socket/listen_returns_socket", srv != null, "listen failed");
	let addr = srv.sockname();
	t.eq("socket/listen_address", addr?.address, "127.0.0.1");
	t.check("socket/listen_ephemeral_port",
		type(addr?.port) == "int" && addr.port > 0,
		sprintf("port=%J", addr?.port));

	let cli = socket.connect("127.0.0.1", addr.port, null, 1000);
	t.check("socket/connect_loopback", cli != null, "connect failed");
	if (cli) {
		let sent = cli.send("ping\n");
		t.eq("socket/send_bytes", sent, 5);
		let peer = srv.accept();
		t.check("socket/accept", peer != null, "accept failed");
		if (peer) {
			let got = peer.recv(16);
			t.eq("socket/recv_request", got, "ping\n");
			let chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n";
			peer.send(chunked);
			let r = socket.poll(1000, cli);
			t.eq("socket/poll_ready", r?.[0]?.[1] & socket.POLLIN, socket.POLLIN);
			let resp = cli.recv(4096);
			t.eq("socket/recv_chunked_wire", resp, chunked);

			// No data available: poll returns with no readiness events after
			// the timeout instead of blocking forever.
			let before = uptime_secs();
			let idle = socket.poll(60, cli);
			let after = uptime_secs();
			t.eq("socket/poll_timeout_revents", idle?.[0]?.[1], 0);
			t.check("socket/poll_timeout_waits",
				before && after && (after - before) >= 0.05,
				sprintf("before=%J after=%J", before, after));
			peer.close();
		}
		cli.close();
	}
	srv.close();

	// A refused loopback connection reports an error instead of hanging.
	let refused = socket.connect("127.0.0.1", 1, null, 200);
	t.check("socket/refused_returns_null", refused == null, "connected to port 1?");
	t.check("socket/refused_sets_error", socket.error() != null, "no error reported");
}

// ---------------------------------------------------------------------------
// fs read helpers used by the API layer
// ---------------------------------------------------------------------------
{
	let raw = fs.readfile("/proc/uptime");
	t.check("fs/readfile_works", type(raw) == "string" && length(raw) > 0, "empty");
	t.check("fs/access_missing", fs.access("/nonexistent/fcc-probe") == null,
		"missing path exists");
}

function fake_http(method, form, env) {
	let state = {
		method: method,
		form: form == null ? {} : form,
		env: env == null ? {} : env,
		body: null,
		content_type: null,
		status_code: null,
		status_msg: null,
		headers: [],
		cookies: {},
		events: null
	};
	let h = {
		getenv: (name) => {
			if (name == "REQUEST_METHOD")
				return state.method;
			return state.env[name] == null ? null : state.env[name];
		},
		formvalue: (name) => state.form[name] == null ? null : state.form[name],
		prepare_content: (mime) => { state.content_type = mime; },
		write: (text) => { state.body = text; },
		status: (code, msg) => { state.status_code = code; state.status_msg = msg; },
		header: (name, value) => {
			push(state.headers, name + ": " + value);
			if (state.events != null)
				push(state.events, "header");
		},
		getcookie: (name) => state.cookies[name] == null ? null : state.cookies[name]
	};
	return { http: h, state: state };
};

function fake_uci(init) {
	let store = {};
	if (init != null) {
		for (let k in init)
			store[k] = init[k];
	}
	let commits = 0;
	let writes = [];
	let cursor = {
		get: (cfg, sec, opt) => store[opt] == null ? null : store[opt],
		set: (cfg, sec, opt, val) => {
			store[opt] = val;
			push(writes, opt + "=" + val);
		},
		commit: (cfg) => { commits++; }
	};
	return {
		cursor: cursor,
		store: store,
		writes: writes,
		commits: () => commits,
		clear_log: () => {
			while (length(writes) > 0)
				pop(writes);
			commits = 0;
		},
		get: (opt) => store[opt] == null ? null : store[opt]
	};
};

function ctrl_tmpdir() {
	// valid_install_path rejects /tmp, so keep the fake install tree under the
	// working directory where the controller tests can still create files.
	let d = exec.run_line("/bin/sh", [ "-c",
		"d=\"$PWD/.ucode-ctrl-$$-$(date +%s)\"; mkdir -p \"$d\" && printf '%s' \"$d\"" ]);
	if (d == "")
		d = sprintf("%s/.ucode-ctrl-%d", exec.run_line("/bin/sh", [ "-c", "pwd" ]), time());
	exec.run_argv("/bin/mkdir", [ "-p", d ]);
	return d;
};

function write_script(dir, name, body) {
	let p = dir + "/" + name + ".sh";
	fs.writefile(p, "#!/bin/sh\n" + body + "\n");
	exec.run_argv("/bin/chmod", [ "+x", p ]);
	return p;
};

function logging_script(dir, log, name, body) {
	let pre = "printf '%s|' " + exec.shquote(name) + " >> " + exec.shquote(log) + "\n" +
		"for a in \"$@\"; do printf '%s|' \"$a\" >> " + exec.shquote(log) + "; done\n" +
		"printf '\\n' >> " + exec.shquote(log) + "\n";
	return write_script(dir, name, pre + body);
};

function file_text(path) {
	let v = paths.read_file(path);
	return v == null ? "" : v;
};

function file_line(path) {
	return trim(file_text(path));
};

function fake_env_http(method, form, extra) {
	return fake_http(method, form, extra);
};

function jparse(text) {
	try {
		return json(text);
	}
	catch (e) {
		return null;
	}
};

// ---------------------------------------------------------------------------
// Proxy + HTTP client (tests/test_proxy.sh, gated by FCC_UCODE_PROXY_TEST)
// ---------------------------------------------------------------------------

function proxy_fake_stdin(text) {
	let pos = 0;
	let obj = {};
	obj.reads = 0;
	obj.read = function (n) {
		obj.reads++;
		if (n == "all") {
			let out = substr(text, pos);
			pos = length(text);
			return out;
		}
		let want = +n;
		if (pos >= length(text))
			return "";
		let out = substr(text, pos, want);
		pos += length(out);
		return out;
	};
	return obj;
};

function proxy_written(pf) {
	return pf.state.body == null ? "" : pf.state.body;
};

function proxy_headers(pf) {
	let out = [];
	for (let line in pf.state.headers) {
		let at = index(line, ": ");
		if (at < 0)
			continue;
		push(out, {
			name: substr(line, 0, at),
			lname: lc(substr(line, 0, at)),
			value: substr(line, at + 2)
		});
	}
	return out;
};

function proxy_header_count(pf, lname) {
	let n = 0;
	for (let h in proxy_headers(pf)) {
		if (h.lname == lname)
			n++;
	}
	return n;
};

function proxy_header_value(pf, lname) {
	for (let h in proxy_headers(pf)) {
		if (h.lname == lname)
			return h.value;
	}
	return null;
};

function proxy_serve(method, env, body) {
	let pf = fake_http(method, {}, env);
	let input = proxy_fake_stdin(body == null ? "" : body);
	pf.input = input;
	proxy.serve(pf.http, input);
	return pf;
};

function proxy_use_uci(port, target, remote_port) {
	paths.set_uci_cursor(fake_uci({
		port: "" + port,
		control_target: target,
		remote_admin_port: "" + remote_port
	}).cursor);
};

function proxy_log_for(logfile) {
	return jparse(file_text(logfile));
};

function proxy_log_count(logfile) {
	let d = proxy_log_for(logfile);
	return d == null ? 0 : d.count;
};

function proxy_now_ms() {
	let c = clock(true);
	return c[0] * 1000 + c[1] / 1000000;
};

function proxy_repeat(ch, n) {
	let parts = [];
	let block = "";
	while (length(block) < 1024 && length(block) < n)
		block += ch;
	let left = n;
	while (left > 0) {
		if (left >= length(block)) {
			push(parts, block);
			left -= length(block);
		}
		else {
			push(parts, substr(block, 0, left));
			left = 0;
		}
	}
	return join("", parts);
};

if (getenv("FCC_UCODE_PROXY_TEST") != null && getenv("FCC_UCODE_PROXY_TEST") != "") {
	let test_port = +getenv("FCC_PROXY_TEST_PORT");
	let logfile = getenv("FCC_PROXY_SERVER_LOG");
	let bodyfile = getenv("FCC_PROXY_SERVER_BODY");
	let tmp = ctrl_tmpdir();
	let base = "/cgi-bin/luci/admin/services/fcc/adminproxy";
	let dead = socket.listen("127.0.0.1", 0);
	let dead_port = dead.sockname().port;
	dead.close();

	proxy_use_uci(test_port, "local", 8082);
	t.eq("proxy/upstream_is_loopback", proxy.upstream(),
		"http://127.0.0.1:" + test_port);
	proxy_use_uci(8082, "local", 8082);
	t.eq("proxy/upstream_default_port", proxy.upstream(), "http://127.0.0.1:8082");
	proxy_use_uci(test_port, "local", 8082);

	// ---------------------------------------------------------------------
	// HTTP client: real loopback socket against tests/ucode_proxy_server.uc
	// ---------------------------------------------------------------------
	let hc = httpclient.request({
		host: "127.0.0.1", port: test_port, method: "GET",
		path: "/admin/chunked", timeout: 5000
	});
	t.check("httpclient/chunked_status",
		hc != null && hc.status == 200 && hc.reason == "OK",
		sprintf("response=%J", hc));
	t.eq("httpclient/chunked_body", hc?.body, "hello");
	t.eq("httpclient/chunked_header_kept",
		hc?.headers?.["transfer-encoding"], "chunked");
	t.check("httpclient/chunked_chunks",
		type(hc?.chunks) == "array" && join("", hc.chunks) == "hello",
		sprintf("chunks=%J", hc?.chunks));

	hc = httpclient.request({
		host: "127.0.0.1", port: test_port, method: "GET",
		path: "/admin/close", timeout: 5000
	});
	t.eq("httpclient/close_framed_body", hc?.body, "closed-body");

	let bad = httpclient.request({
		host: "192.168.5.20", port: test_port, method: "GET",
		path: "/admin", timeout: 1000
	});
	t.check("httpclient/rejects_non_loopback",
		bad != null && bad.kind == "invalid" && bad.error != null,
		sprintf("response=%J", bad));

	let refused = httpclient.request({
		host: "127.0.0.1", port: dead_port, method: "GET",
		path: "/admin", timeout: 1000
	});
	t.check("httpclient/refused_kind",
		refused != null && refused.kind == "refused" && refused.error != null,
		sprintf("response=%J", refused));

	// ---------------------------------------------------------------------
	// Where the request goes
	// ---------------------------------------------------------------------
	let pf = proxy_serve("GET", { REQUEST_URI: base }, "");
	let lg = proxy_log_for(logfile);
	let sent_count = proxy_log_count(logfile);
	t.eq("serve/status_ok", pf.state.status_code, 200);
	t.eq("serve/reason_ok", pf.state.status_msg, "OK");
	t.eq("serve/body_relayed", proxy_written(pf), '{"ok":true}');
	if (lg != null) {
		t.eq("serve/upstream_target", lg.target, "/admin");
		t.eq("serve/method_forwarded", lg.method, "GET");
		t.eq("serve/host_is_loopback_authority", lg.headers.host,
			"127.0.0.1:" + test_port);
		t.eq("serve/identity_encoding", lg.headers["accept-encoding"], "identity");
		t.eq("serve/connection_close", lg.headers.connection, "close");
	}
	else {
		t.check("serve/server_log", false, "no upstream log written");
	}

	pf = proxy_serve("GET", {
		REQUEST_URI: base,
		HTTP_ORIGIN: "http://192.168.5.3",
		HTTP_REFERER: "http://192.168.5.3/cgi-bin/luci",
		HTTP_X_CUSTOM: "no",
		HTTP_COOKIE: "sysauth=secret"
	}, "");
	lg = proxy_log_for(logfile);
	if (lg != null) {
		t.check("serve/origin_not_forwarded", lg.headers.origin == null);
		t.check("serve/referer_not_forwarded", lg.headers.referer == null);
		t.check("serve/unrelated_headers_not_forwarded", lg.headers["x-custom"] == null);
		t.check("serve/cookie_not_forwarded", lg.headers.cookie == null);
	}
	else {
		t.check("serve/origin_server_log", false, "no upstream log written");
	}

	function target_for(uri, qs, extra) {
		let env = { REQUEST_URI: uri };
		if (qs != null)
			env.QUERY_STRING = qs;
		if (extra != null) {
			for (let k in extra)
				env[k] = extra[k];
		}
		proxy_serve("GET", env, "");
		let d = proxy_log_for(logfile);
		return d == null ? null : d.target;
	};

	t.eq("serve/path_and_query",
		target_for(base + "/code/abc?x=1", "x=1"), "/admin/code/abc?x=1");
	t.eq("serve/no_query_no_question_mark",
		target_for(base, ""), "/admin");
	t.eq("serve/trailing_slash_dropped",
		target_for(base + "/", null), "/admin");
	t.eq("serve/page_below_the_base",
		target_for(base + "/integrations", null), "/admin/integrations");
	t.eq("serve/root_mounted_luci",
		target_for("/admin/services/fcc/adminproxy/admin/x.js", null),
		"/admin/admin/x.js");
	t.eq("serve/script_name_path_info_fallback",
		target_for(null, null, {
			REQUEST_URI: null,
			SCRIPT_NAME: "/cgi-bin/luci",
			PATH_INFO: "/admin/services/fcc/adminproxy/x"
		}), "/admin/x");

	// ---------------------------------------------------------------------
	// LAN mode: tunnel only, no local fallback
	// ---------------------------------------------------------------------
	proxy_use_uci(test_port, "lan", 8082);
	t.eq("lan/upstream_is_the_tunnel", proxy.upstream(), "http://127.0.0.1:18082");

	let empty_lib = tmp + "/empty-libexec";
	exec.run_argv("/bin/mkdir", [ "-p", empty_lib ]);
	paths.set_libexec(empty_lib);
	let before_lan = proxy_log_count(logfile);
	pf = proxy_serve("GET", { REQUEST_URI: base }, "");
	let lan_body = proxy_written(pf);
	t.eq("lan/no_tunnel_is_502", pf.state.status_code, 502);
	t.contains("lan/failure_names_the_tunnel", lan_body, "SSH tunnel");
	t.absent("lan/failure_does_not_name_the_local_port", lan_body,
		"127.0.0.1:" + test_port);
	t.contains("lan/missing_script_detail", lan_body,
		"the remote control script is missing");
	t.eq("lan/no_request_sent_without_tunnel",
		proxy_log_count(logfile), before_lan);

	let fake_lib = tmp + "/fake-libexec";
	exec.run_argv("/bin/mkdir", [ "-p", fake_lib ]);
	let rlog = tmp + "/remote.log";
	write_script(fake_lib, "remote",
		"printf '%s|' remote >> " + exec.shquote(rlog) + "\n" +
		"for a in \"$@\"; do printf '%s|' \"$a\" >> " + exec.shquote(rlog) + "; done\n" +
		"printf '\\n' >> " + exec.shquote(rlog) + "\n" +
		"printf '%s\\n' '{\"error\":\"no key configured\"}'");
	paths.set_libexec(fake_lib);
	pf = proxy_serve("GET", { REQUEST_URI: base }, "");
	lan_body = proxy_written(pf);
	t.eq("lan/ensure_tunnel_failure_is_502", pf.state.status_code, 502);
	t.contains("lan/ensure_tunnel_error_relayed", lan_body, "no key configured");
	t.contains("lan/tunnel_ensure_called", file_text(rlog), "remote|tunnel-ensure|");
	paths.reset_libexec();

	// ---------------------------------------------------------------------
	// Tunnel refusal diagnosis
	// ---------------------------------------------------------------------
	let rfile = tmp + "/tunnel.log";
	function refusal_for(text) {
		fs.writefile(rfile, text);
		return proxy.tunnel_refusal(rfile);
	};
	let said = refusal_for("channel 1: open failed: administratively prohibited: open failed\n");
	t.contains("refusal/forwarding_off_is_named", said, "refuses port forwarding");
	t.contains("refusal/forwarding_off_points_at_the_setting", said,
		"AllowTcpForwarding");
	said = refusal_for("channel 1: open failed: connect failed: Connection refused\n");
	t.contains("refusal/nothing_listening_is_named", said,
		"nothing there answers on 127.0.0.1:8082");
	said = refusal_for("channel 1: open failed: connect failed: Connection refused\n" +
		"channel 1: open failed: administratively prohibited: open failed\n");
	t.contains("refusal/newest_line_wins", said, "refuses port forwarding");
	t.eq("refusal/unrecognised_line_stays_quiet",
		refusal_for("Connection closed by 192.168.10.156 port 22\n"), null);
	t.eq("refusal/no_log_stays_quiet",
		proxy.tunnel_refusal(tmp + "/nonexistent-tunnel.log"), null);

	proxy_use_uci(test_port, "local", 8082);

	// ---------------------------------------------------------------------
	// HTML / JS / JSON / redirect rewrites
	// ---------------------------------------------------------------------
	pf = proxy_serve("GET", { REQUEST_URI: base + "/html" }, "");
	let body = proxy_written(pf);
	t.contains("html/css_url_rewritten", body, base + "/static/app.css");
	t.contains("html/js_url_rewritten", body, base + "/static/app.js");
	t.absent("html/no_bare_admin_url_left", body, '"/admin/static');
	t.contains("html/shim_injected", body, "__fccPath");
	t.contains("html/shim_has_base", body, 'var base = "' + base + '"');
	t.contains("html/shim_has_poll", body, "var poll = 2000");
	t.contains("html/shim_shadows_native_event_attributes", body,
		"Object.defineProperty(obj, name");
	t.absent("html/shim_does_not_assign_native_accessors", body,
		"this.onerror =");
	t.contains("html/shim_maps_eventsource_url", body,
		"new Native(url(u))");
	let onerror_at = index(body, "src.onerror =");
	let forward_at = index(body, "for (var type in listeners) forward");
	t.check("html/shim_error_handler_precedes_forwarded_listeners",
		onerror_at >= 0 && forward_at >= 0 && onerror_at < forward_at,
		sprintf("onerror=%J forward=%J", onerror_at, forward_at));
	t.absent("html/shim_placeholders_substituted", body, "__FCC_BASE__");
	t.absent("html/shim_placeholders_substituted_poll", body, "__FCC_POLL__");
	let shim_at = index(body, "__fccPath");
	let app_at = index(body, "/static/app.js");
	t.check("html/shim_precedes_the_app",
		shim_at >= 0 && app_at >= 0 && shim_at < app_at,
		sprintf("shim=%J app=%J", shim_at, app_at));

	pf = proxy_serve("GET", { REQUEST_URI: base + "/static/app.js" }, "");
	body = proxy_written(pf);
	t.contains("js/pathname_goes_through_helper", body, "window.__fccPath()");
	t.absent("js/pathname_read_removed", body, "window.location.pathname");
	t.contains("js/literals_untouched", body, '"/admin/code"');

	pf = proxy_serve("GET", { REQUEST_URI: base + "/json" }, "");
	body = proxy_written(pf);
	t.contains("json/admin_url_rewritten", body, '"admin_url":"' + base + '"');
	t.contains("json/other_data_untouched", body, '"note":"see /admin/help"');

	pf = proxy_serve("GET", { REQUEST_URI: base + "/json-foreign" }, "");
	body = proxy_written(pf);
	t.contains("json/foreign_admin_url_kept", body,
		'"admin_url":"http://192.168.5.3:8082/admin"');

	pf = proxy_serve("GET", { REQUEST_URI: base + "/redirect" }, "");
	t.eq("redirect/status_relayed", pf.state.status_code, 307);
	t.eq("redirect/location_rewritten",
		proxy_header_value(pf, "location"), base + "/");
	t.eq("redirect/location_not_duplicated", proxy_header_count(pf, "location"), 1);

	pf = proxy_serve("GET", { REQUEST_URI: base + "/redirect-lower" }, "");
	t.eq("lowercase/location_rewritten",
		proxy_header_value(pf, "location"), base + "/");
	t.eq("lowercase/location_not_relayed_twice", proxy_header_count(pf, "location"), 1);

	pf = proxy_serve("GET", { REQUEST_URI: base + "/redirect-external" }, "");
	t.eq("redirect/external_location_kept",
		proxy_header_value(pf, "location"), "https://example.com/admin/");

	pf = proxy_serve("GET", { REQUEST_URI: base + "/html-lower" }, "");
	t.eq("lowercase/content_type_kept",
		proxy_header_value(pf, "content-type"), "text/html; charset=utf-8");
	t.eq("lowercase/content_type_not_relayed_twice",
		proxy_header_count(pf, "content-type"), 1);
	t.contains("lowercase/html_still_rewritten", proxy_written(pf),
		base + "/static/app.css");

	pf = proxy_serve("GET", { REQUEST_URI: base + "/chunked" }, "");
	t.eq("chunked/body_decoded", proxy_written(pf), "hello");
	t.eq("headers/transfer_encoding_dropped",
		proxy_header_count(pf, "transfer-encoding"), 0);

	// ---------------------------------------------------------------------
	// Event feed: first complete event, early socket close
	// ---------------------------------------------------------------------
	let t0 = proxy_now_ms();
	pf = proxy_serve("GET", { REQUEST_URI: base + "/feed" }, "");
	let elapsed = proxy_now_ms() - t0;
	body = proxy_written(pf);
	t.contains("feed/first_event_relayed", body, "event: feed.ready");
	t.contains("feed/first_event_payload_relayed", body, '{"sessions":[]}');
	t.absent("feed/coalesced_second_event_dropped", body, "session.updated");
	t.check("feed/connection_closed_early", elapsed < 2000,
		sprintf("elapsed_ms=%J", elapsed));

	pf = proxy_serve("GET", { REQUEST_URI: base + "/feed-split" }, "");
	body = proxy_written(pf);
	t.contains("feed/split_event_reassembled", body, 'data: {"a":1}');
	t.absent("feed/split_event_stops_at_first", body, "session.updated");

	pf = proxy_serve("GET", { REQUEST_URI: base + "/feed-partial" }, "");
	t.eq("feed/unterminated_event_not_written", proxy_written(pf), "");
	t.check("feed/unterminated_status_ok",
		pf.state.status_code == null || pf.state.status_code == 200,
		sprintf("status=%J", pf.state.status_code));

	// ---------------------------------------------------------------------
	// Failure, limits, bodies and headers
	// ---------------------------------------------------------------------
	proxy_use_uci(dead_port, "local", 8082);
	pf = proxy_serve("GET", { REQUEST_URI: base }, "");
	let failure = proxy_written(pf);
	t.eq("failure/status_is_502", pf.state.status_code, 502);
	t.eq("failure/reason_is_bad_gateway", pf.state.status_msg, "Bad Gateway");
	t.contains("failure/names_the_upstream", failure,
		"http://127.0.0.1:" + dead_port);
	t.contains("failure/points_at_the_config_page", failure, "Configuration");
	t.contains("failure/connection_error_named", failure, "Connection refused");
	t.contains("failure/content_type_html", proxy_header_value(pf, "content-type"),
		"text/html");
	proxy_use_uci(test_port, "local", 8082);

	let before_big = proxy_log_count(logfile);
	pf = proxy_serve("POST", {
		REQUEST_URI: base,
		CONTENT_LENGTH: "1048577",
		CONTENT_TYPE: "application/json"
	}, "short");
	t.eq("limit/declared_oversized_refused", pf.state.status_code, 413);
	t.eq("limit/declared_oversized_not_read", pf.input.reads, 0);
	t.eq("limit/declared_oversized_not_forwarded",
		proxy_log_count(logfile), before_big);
	pf = proxy_serve("POST", {
		REQUEST_URI: base,
		CONTENT_TYPE: "application/json"
	}, proxy_repeat("a", 1048577));
	t.eq("limit/oversized_body_refused", pf.state.status_code, 413);
	t.eq("limit/oversized_body_not_forwarded",
		proxy_log_count(logfile), before_big);
	t.contains("limit/refusal_is_text", proxy_written(pf),
		"request body too large for the FCC Admin proxy");

	let big = proxy_repeat("a", 1048576);
	let before_cap = proxy_log_count(logfile);
	pf = proxy_serve("POST", {
		REQUEST_URI: base,
		CONTENT_LENGTH: "1048576",
		CONTENT_TYPE: "application/json",
		HTTP_ACCEPT: "application/json"
	}, big);
	lg = proxy_log_for(logfile);
	t.eq("limit/body_at_cap_response", pf.state.status_code, 200);
	t.eq("limit/body_at_cap_forwarded_count",
		proxy_log_count(logfile), before_cap + 1);
	if (lg != null) {
		t.eq("limit/post_method_forwarded", lg.method, "POST");
		t.eq("limit/content_type_forwarded",
			lg.headers["content-type"], "application/json");
		t.eq("limit/accept_forwarded", lg.headers.accept, "application/json");
		t.eq("limit/body_at_cap_forwarded", lg.body_len, 1048576);
	}
	else {
		t.check("limit/cap_server_log", false, "no upstream log written");
	}
	t.eq("limit/body_file_matches_cap", length(file_text(bodyfile)), 1048576);

	pf = proxy_serve("HEAD", { REQUEST_URI: base + "/html" }, "");
	t.eq("head/no_body_written", proxy_written(pf), "");
	t.eq("head/status_ok", pf.state.status_code, 200);

	pf = proxy_serve("GET", { REQUEST_URI: base + "/304" }, "");
	t.eq("not_modified/status", pf.state.status_code, 304);
	t.eq("not_modified/no_body_written", proxy_written(pf), "");

	pf = proxy_serve("GET", { REQUEST_URI: base + "/204" }, "");
	t.eq("no_content/status", pf.state.status_code, 204);
	t.eq("no_content/no_body_written", proxy_written(pf), "");

	pf = proxy_serve("GET", { REQUEST_URI: base + "/headers" }, "");
	t.eq("headers/content_type_kept",
		proxy_header_value(pf, "content-type"), "text/html; charset=utf-8");
	t.eq("headers/content_type_once", proxy_header_count(pf, "content-type"), 1);
	t.eq("headers/content_length_dropped",
		proxy_header_count(pf, "content-length"), 0);
	t.eq("headers/connection_dropped",
		proxy_header_count(pf, "connection"), 0);
	t.eq("headers/keep_alive_dropped",
		proxy_header_count(pf, "keep-alive"), 0);
	t.eq("headers/proxy_authenticate_dropped",
		proxy_header_count(pf, "proxy-authenticate"), 0);
	t.eq("headers/upstream_header_relayed",
		proxy_header_value(pf, "x-upstream"), "yes");

	paths.reset_uci_cursor();
	paths.reset_libexec();
	exec.run_argv("/bin/rm", [ "-rf", tmp ]);

	let failed = t.finish();
	exit(0);
}

// ---------------------------------------------------------------------------
// validate — the same boundaries as validate.uc
// ---------------------------------------------------------------------------
{
	t.eq("valid_agent/accepts", validate.valid_agent("claude"), "claude");
	t.check("valid_agent/rejects_upper", validate.valid_agent("Claude") == null);
	t.check("valid_agent/rejects_dash", validate.valid_agent("a-b") == null);
	t.check("valid_agent/rejects_empty", validate.valid_agent("") == null);
	t.check("valid_agent/rejects_nil", validate.valid_agent(null) == null);
	t.check("valid_agent/rejects_long", validate.valid_agent("aaaaaaaaaaaaaaaaa") == null);
	t.check("valid_agent/rejects_number", validate.valid_agent(42) == null);

	t.eq("valid_session/accepts", validate.valid_session("fcc-claude-001"), "fcc-claude-001");
	t.check("valid_session/rejects_2digits", validate.valid_session("fcc-claude-01") == null);
	t.check("valid_session/rejects_4digits", validate.valid_session("fcc-claude-0001") == null);
	t.check("valid_session/rejects_injection", validate.valid_session("fcc-claude-001; id") == null);
	t.check("valid_session/rejects_dash_agent", validate.valid_session("fcc-a-b-001") == null);

	t.eq("valid_host/accepts_ipv4", validate.valid_host("192.168.10.157"), "192.168.10.157");
	t.eq("valid_host/accepts_name", validate.valid_host("openwrt.lan"), "openwrt.lan");
	t.check("valid_host/rejects_space", validate.valid_host("192.168.10.157 --host") == null);
	t.check("valid_host/rejects_semicolon", validate.valid_host("192.168.10.157; id") == null);
	t.check("valid_host/rejects_leading_dash", validate.valid_host("-oProxyCommand=x") == null);
	t.check("valid_host/rejects_slash", validate.valid_host("192.168.10.157/24") == null);
	let longhost = "";
	for (let i = 0; i < 254; i++)
		longhost += "a";
	t.eq("valid_host/accepts_one", validate.valid_host("a"), "a");
	t.check("valid_host/rejects_long", validate.valid_host(longhost) == null);

	t.eq("valid_int/in_range", validate.valid_int("80", 20, 500), 80);
	t.eq("valid_int/no_bounds", validate.valid_int("7"), 7);
	t.check("valid_int/above", validate.valid_int(501, 20, 500) == null);
	t.check("valid_int/not_number", validate.valid_int("80x", 20, 500) == null);
	t.check("valid_int/float", validate.valid_int("80.5", 20, 500) == null);
	t.check("valid_int/empty", validate.valid_int("", 20, 500) == null);
	t.check("valid_int/null", validate.valid_int(null, 20, 500) == null);

	t.eq("valid_install_path/opt", validate.valid_install_path("/opt"), "/opt");
	t.eq("valid_install_path/trailing", validate.valid_install_path("/mnt/sda1/"), "/mnt/sda1");
	t.eq("valid_install_path/dupeslash", validate.valid_install_path("/mnt//sda1"), "/mnt/sda1");
	t.eq("valid_install_path/trim", validate.valid_install_path("  /opt  "), "/opt");
	t.check("valid_install_path/rejects_root", validate.valid_install_path("/") == null);
	t.check("valid_install_path/rejects_etc", validate.valid_install_path("/etc/fcc") == null);
	t.check("valid_install_path/rejects_tmp", validate.valid_install_path("/tmp/fcc") == null);
	t.check("valid_install_path/rejects_relative", validate.valid_install_path("opt/fcc") == null);
	t.check("valid_install_path/rejects_traversal", validate.valid_install_path("/opt/../../etc") == null);
	t.check("valid_install_path/rejects_semicolon", validate.valid_install_path("/opt;id") == null);
	t.check("valid_install_path/rejects_dollar", validate.valid_install_path("/opt/$(id)") == null);
	t.check("valid_install_path/rejects_space", validate.valid_install_path("/op t") == null);
	t.check("valid_install_path/rejects_glob", validate.valid_install_path("/opt/*") == null);
	t.check("valid_install_path/rejects_nil", validate.valid_install_path(null) == null);

	t.eq("valid_backup_path/tmp", validate.valid_backup_path("/tmp/fcc"), "/tmp/fcc");
	t.eq("valid_backup_path/trim", validate.valid_backup_path(" /tmp/fcc "), "/tmp/fcc");
	t.check("valid_backup_path/rejects_tmp_root", validate.valid_backup_path("/tmp") == null);
	t.check("valid_backup_path/rejects_etc", validate.valid_backup_path("/etc/fcc") == null);
	t.check("valid_backup_path/rejects_traversal", validate.valid_backup_path("/tmp/../etc") == null);
	t.check("valid_backup_path/rejects_injection", validate.valid_backup_path("/tmp/fcc;id") == null);
	t.check("valid_backup_path/rejects_nil", validate.valid_backup_path(null) == null);

	t.eq("valid_bind/loopback", validate.valid_bind("127.0.0.1"), "127.0.0.1");
	t.eq("valid_bind/ipv6", validate.valid_bind("::1"), "::1");
	t.check("valid_bind/rejects_hostname", validate.valid_bind("localhost") == null);
	t.check("valid_bind/rejects_short", validate.valid_bind("1") == null);
	t.check("valid_bind/rejects_injection", validate.valid_bind("127.0.0.1;id") == null);

	t.eq("valid_remote_host/lan", validate.valid_remote_host("192.168.5.20"), "192.168.5.20");
	t.eq("valid_remote_host/trim", validate.valid_remote_host("  10.0.0.1  "), "10.0.0.1");
	t.check("valid_remote_host/rejects_public", validate.valid_remote_host("8.8.8.8") == null);
	t.check("valid_remote_host/rejects_octal", validate.valid_remote_host("192.168.05.1") == null);
	t.check("valid_remote_host/rejects_port", validate.valid_remote_host("192.168.5.20:22") == null);
	t.eq("valid_remote_user/dotted", validate.valid_remote_user("john.doe"), "john.doe");
	t.check("valid_remote_user/rejects_dash", validate.valid_remote_user("-oProxyCommand") == null);
	t.eq("valid_remote_platform/openwrt", validate.valid_remote_platform("openwrt"), "openwrt");
	t.check("valid_remote_platform/rejects_bsd", validate.valid_remote_platform("bsd") == null);
	t.eq("valid_remote_workdir/posix", validate.valid_remote_workdir("/home/arthur/claude", "linux"), "/home/arthur/claude");
	t.eq("valid_remote_workdir/dots", validate.valid_remote_workdir("/home/a/notes..old", "linux"), "/home/a/notes..old");
	t.check("valid_remote_workdir/rejects_traversal", validate.valid_remote_workdir("/home/../etc", "linux") == null);
	t.check("valid_remote_workdir/rejects_squote", validate.valid_remote_workdir("/home/a'b", "linux") == null);
	t.check("valid_remote_workdir/rejects_tilde", validate.valid_remote_workdir("~/claude", "linux") == null);
	t.eq("valid_remote_workdir/windows_drive", validate.valid_remote_workdir("C:\\Users\\arthur", "windows"), "C:\\Users\\arthur");
	t.check("valid_remote_workdir/windows_traversal", validate.valid_remote_workdir("C:\\Users\\..\\Windows", "windows") == null);
	t.check("valid_remote_workdir/windows_relative", validate.valid_remote_workdir("Users\\arthur", "windows") == null);
	let fp = "SHA256:";
	for (let i = 0; i < 43; i++)
		fp += "A";
	t.eq("valid_fingerprint/accepts", validate.valid_fingerprint(fp), fp);
	t.check("valid_fingerprint/rejects_short", validate.valid_fingerprint("SHA256:AAAA") == null);
	t.check("service_is_a_platform_name/openwrt", validate.service_is_a_platform_name("OpenWrt"));
	t.check("service_is_a_platform_name/rejects_fcc", !validate.service_is_a_platform_name("fcc"));
}

// ---------------------------------------------------------------------------
// agents
// ---------------------------------------------------------------------------
{
	let list = agents.load();
	t.eq("agents/count", length(list), 11);
	let ids = [];
	for (let a in list)
		push(ids, a.id);
	t.eq("agents/ids", join(",", ids),
		"claude,codex,pi,opencode,cline,hermes,dsh,grok,muse,aider,agy");
	let claude = agents.get("claude");
	t.check("agents/get_claude", claude != null);
	if (claude != null) {
		t.eq("agents/claude_name", claude.name, "Claude Code");
		t.eq("agents/claude_launcher", claude.launcher, "fcc-claude");
		t.eq("agents/claude_probe", claude.probe, "claude");
		t.eq("agents/claude_default", claude.default, true);
		t.eq("agents/claude_size", claude.size_mb, 140);
		t.eq("agents/claude_ram", claude.min_ram_mb, 180);
	}
	t.eq("agents/hermes_probe_empty", agents.get("hermes").probe, "");
	t.eq("agents/agy_launcher", agents.get("agy").launcher, "fcc-agy");
	t.eq("agents/agy_probe", agents.get("agy").probe, "agy");
	t.check("agents/cline_not_default", agents.get("cline").default == false);
	t.check("agents/exists_yes", agents.exists("codex"));
	t.check("agents/exists_no", !agents.exists("nosuchagent"));
	t.check("agents/get_rejects_bad_id", agents.get("../../etc") == null);
	t.check("agents/get_rejects_nil", agents.get(null) == null);
}

// ---------------------------------------------------------------------------
// paths — under the repository env overrides test_ucode.sh exports
// ---------------------------------------------------------------------------
{
	let root = getenv("FCC_TEST_ROOT");
	let vfile = getenv("FCC_VERSION_FILE");
	t.eq("paths/script_ok", paths.script("status"), paths.LIBEXEC + "/status.sh");
	t.check("paths/script_rejects_digits", paths.script("status1") == null);
	t.check("paths/script_rejects_slash", paths.script("../etc/passwd") == null);
	t.check("paths/script_rejects_empty", paths.script("") == null);
	let want_ver = trim(fs.readfile(root + "/VERSION"));
	t.eq("paths/luci_version", paths.luci_version(), want_ver);
	let vst = fs.stat(vfile);
	t.check("paths/VERSION_exists", vst != null);
	if (vst != null)
		t.eq("paths/asset_version", paths.asset_version(), sprintf("%d", vst.mtime));
	let ib = paths.install_base();
	t.check("paths/install_base", ib == "/opt" || ib == "/opt/fcc");
	t.eq("paths/fcc_root", paths.fcc_root(), "/opt/fcc");
	t.eq("paths/sessions_dir", paths.sessions_dir(), "/opt/fcc/sessions");
	t.eq("paths/backup_dir", paths.backup_dir(), "/tmp/fcc");
	t.eq("paths/runtime_installed_matches_binary",
		paths.runtime_installed(), paths.server_binary() != null);
	t.eq("jobs/stale_secs_from_conf", jobs.FCC_LOCK_STALE_SECS, 3600);
	t.eq("jobs/marker_from_conf", jobs.JOB_MARKER, "===== fcc job start ");
}

// ---------------------------------------------------------------------------
// codec
// ---------------------------------------------------------------------------
{
	t.eq("codec/base64_f", codec.base64_encode("f"), "Zg==");
	t.eq("codec/base64_fo", codec.base64_encode("fo"), "Zm8=");
	t.eq("codec/base64_foo", codec.base64_encode("foo"), "Zm9v");
	t.eq("codec/base64_foobar", codec.base64_encode("foobar"), "Zm9vYmFy");
	t.eq("codec/base64_nil", codec.base64_encode(null), "");
	let bin = "";
	for (let i = 0; i < 256; i++)
		bin += chr(i);
	let enc = codec.base64_encode(bin);
	t.eq("codec/base64_allbytes_rt", codec.base64_decode(enc), bin);
	let esc = chr(27);
	let escseq = esc + "[0m" + esc + "[1;32mok" + esc + "[0m";
	t.eq("codec/base64_esc_rt", codec.base64_decode(codec.base64_encode(escseq)), escseq);
	t.eq("codec/base64_decode_accepts_newline", codec.base64_decode("Zm9v\nYmFy"), "foobar");
	t.check("codec/base64_decode_rejects_junk", codec.base64_decode("!!!!") == null);
	t.check("codec/base64_decode_rejects_bad_pad", codec.base64_decode("Zg=") == null);
	t.check("codec/base64_decode_rejects_too_much_pad", codec.base64_decode("Zg===") == null);
	t.check("codec/base64_decode_rejects_nil", codec.base64_decode(null) == null);
	t.eq("codec/hex_empty", codec.bytes_to_hex(""), "");
	t.eq("codec/hex_abc", codec.bytes_to_hex("abc"), "61 62 63");
	t.eq("codec/hex_ctrl", codec.bytes_to_hex(chr(3) + chr(13) + chr(1) + chr(2)), "03 0d 01 02");
	t.eq("codec/hex_high", codec.bytes_to_hex(chr(255)), "ff");
}

// ---------------------------------------------------------------------------
// exec — exit status and argument quoting
// ---------------------------------------------------------------------------
{
	t.eq("exec/shquote_plain", exec.shquote("abc"), "'abc'");
	t.eq("exec/shquote_empty", exec.shquote(""), "''");
	t.eq("exec/shquote_nil", exec.shquote(null), "''");
	t.eq("exec/shquote_quote", exec.shquote("a'b"), "'a'\\''b'");
	t.eq("exec/shquote_injection", exec.shquote("; rm -rf /"), "'; rm -rf /'");
	let r = exec.run_argv("/bin/sh", [ "-c", "printf hello" ]);
	t.eq("exec/run_argv_stdout", r.output, "hello");
	t.eq("exec/run_argv_status", r.code, 0);
	t.eq("exec/run_argv_status_3", exec.run_argv("/bin/sh", [ "-c", "exit 3" ]).code, 3);
	let q = exec.run_argv("/bin/sh", [ "-c", "printf %s \"$1\"", "sh", "a;b" ]);
	t.eq("exec/run_argv_quotes_word", q.output, "a;b");
	let q2 = exec.run_argv("/bin/sh", [ "-c", "printf %s \"$1\"", "sh", "$(id);'x'" ]);
	t.eq("exec/run_argv_no_injection", q2.output, "$(id);'x'");
	let h1 = exec.exec_start("/bin/sh", [ "-c", "printf one" ]);
	let h2 = exec.exec_start("/bin/sh", [ "-c", "printf two" ]);
	let r2 = exec.exec_wait(h2);
	let r1 = exec.exec_wait(h1);
	t.eq("exec/two_in_flight_first", r1.output, "one");
	t.eq("exec/two_in_flight_second", r2.output, "two");
	t.eq("exec/parse_pid", exec.parse_spawn_output("FCCPID 4242\n").pid, 4242);
	t.eq("exec/parse_noise_pid", exec.parse_spawn_output("sh: 9: not found\nFCCPID 11\n").pid, 11);
	t.eq("exec/parse_silence_started", exec.parse_spawn_output("").pid, 0);
	t.eq("exec/parse_whitespace_started", exec.parse_spawn_output("  \n\t\n").pid, 0);
	let bad = exec.parse_spawn_output("sh: can't create /x: Read-only file system\n");
	t.check("exec/parse_complaint_fails", bad.pid == null && bad.reason != null);
	t.contains("exec/parse_complaint_quotes_reason", bad.reason, "Read-only file system");
	let miss = exec.detached([ "/nonexistent/fcc-not-here" ], "/dev/null");
	t.check("exec/detached_missing_reason", miss.pid == null && index(miss.reason, "/nonexistent/fcc-not-here") >= 0);
	let ok = exec.detached([ "/bin/true" ], "/dev/null");
	t.check("exec/detached_starts_job", ok.pid != null, sprintf("reason=%J", ok.reason));
	let empty = exec.detached([], "/dev/null");
	t.check("exec/detached_empty_refused", empty.pid == null && empty.reason != "");
}

// ---------------------------------------------------------------------------
// api
// ---------------------------------------------------------------------------
{
	let f = fake_http("POST", {});
	api.json_out(f.http, { ok: true, pid: 7 });
	t.eq("api/json_out_content_type", f.state.content_type, "application/json");
	let d = jparse(f.state.body);
	t.check("api/json_out_body", d != null && d.ok == true && d.pid == 7, sprintf("body=%J", f.state.body));

	let err = fake_http("GET", {});
	api.fail(err.http, "bad request");
	t.eq("api/fail_status", err.state.status_code, 400);
	t.eq("api/fail_reason", err.state.status_msg, "Bad Request");
	let ed = jparse(err.state.body);
	t.check("api/fail_body", ed != null && ed.error == "bad request", sprintf("body=%J", err.state.body));

	let get = fake_http("GET", {});
	t.eq("api/require_post_rejects_get", api.require_post(get.http), false);
	let gd = jparse(get.state.body);
	t.check("api/require_post_get_error", get.state.status_code == 400 && gd != null &&
		gd.error == "this action requires POST", sprintf("body=%J", get.state.body));
	let post = fake_http("POST", {});
	t.eq("api/require_post_accepts_post", api.require_post(post.http), true);
	t.check("api/require_post_post_writes_nothing", post.state.body == null);

	t.check("api/looks_like_json_object", api.looks_like_json("{\"a\":1}"));
	t.check("api/looks_like_json_array_trimmed", api.looks_like_json("  [1,2] \n"));
	t.check("api/looks_like_json_pretty_newline", api.looks_like_json("{\n  \"a\": 1\n}"));
	t.check("api/looks_like_json_rejects_plain", !api.looks_like_json("hello"));
	t.check("api/looks_like_json_rejects_empty", !api.looks_like_json(""));
	t.check("api/looks_like_json_rejects_tab", !api.looks_like_json("{\"a\":\t1}"));
	t.check("api/looks_like_json_rejects_cr", !api.looks_like_json("{\"a\":\r1}"));

	let missing = fake_http("GET", {});
	t.eq("api/relay_missing_script", api.relay(missing.http, "nosuch", []), false);
	let md = jparse(missing.state.body);
	t.check("api/relay_missing_error", missing.state.status_code == 400 && md != null &&
		index(md.error, "backend script not found: nosuch") >= 0, sprintf("body=%J", missing.state.body));
	t.eq("api/run_missing_code", api.run("nosuch", []).code, 127);

	let tp = sprintf("/tmp/fcc-ucode-tail-%d-%d", time(), length(f.state.body));
	fs.writefile(tp, "a\nb\nc\n");
	t.eq("api/tail_two_lines", api.tail(tp, 2), "b\nc\n");
	fs.unlink(tp);
}

// ---------------------------------------------------------------------------
// jobs
// ---------------------------------------------------------------------------
{
	let m = jobs.job_marker_line("agent install aider");
	t.eq("jobs/marker_prefix", substr(m, 0, length(jobs.JOB_MARKER)), jobs.JOB_MARKER);
	t.eq("jobs/marker_suffix", substr(m, length(m) - 6, 6), " =====");
	t.contains("jobs/marker_names_run", m, "agent install aider");
	t.absent("jobs/marker_one_line", m, "\n");
	t.check("jobs/JOB_MARKER_plain_text", index(jobs.JOB_MARKER, "%") == -1);
	let note = jobs.job_note_line("job started, but the wrapper shell reported no process id");
	t.check("jobs/note_not_marker", substr(note, 0, length(jobs.JOB_MARKER)) != jobs.JOB_MARKER);
	t.contains("jobs/note_names_fcc", note, "fcc:");
	t.contains("jobs/note_text", note, "no process id");
	t.absent("jobs/note_one_line", note, "\n");
	t.eq("jobs/current_run_note_stays",
		join(",", jobs.current_run([ "old", jobs.JOB_MARKER + "x", note ])), note);
	t.eq("jobs/current_run_none", join(",", jobs.current_run([ "a", "b" ])), "a,b");
	t.eq("jobs/current_run_last_marker",
		join(",", jobs.current_run([ "old", jobs.JOB_MARKER + "x", "new" ])), "new");
	t.eq("jobs/current_run_earlier",
		join(",", jobs.current_run([ jobs.JOB_MARKER + "one", "a", jobs.JOB_MARKER + "two", "b" ])), "b");
	t.eq("jobs/current_run_marker_last", join(",", jobs.current_run([ "old", jobs.JOB_MARKER + "x" ])), "");
	t.eq("jobs/current_run_empty", length(jobs.current_run([])), 0);
	t.eq("jobs/current_run_prefix_only",
		join(",", jobs.current_run([ "saw " + jobs.JOB_MARKER + "x", "kept" ])),
		"saw " + jobs.JOB_MARKER + "x,kept");

	t.check("jobs/lock_dir_candidate", jobs.lock_dir() == "/var/lock" || jobs.lock_dir() == "/tmp");
	t.eq("jobs/lock_dir_rule", jobs.lock_dir() == "/var/lock",
		paths.file_exists("/var/lock") && paths.writable("/var/lock"));
	t.eq("jobs/lock_path_shape", jobs.lock_path("install"), jobs.lock_dir() + "/fcc-install.lock");
	t.eq("jobs/job_running_absent", jobs.job_running("driverabsent"), false);

	let lockname = "ucodefresh";
	let lockpath = jobs.lock_path(lockname);
	exec.run_argv("/bin/rm", [ "-rf", lockpath ]);
	let mk = exec.run_argv("/bin/mkdir", [ "-p", lockpath ]);
	t.eq("jobs/lock_fixture_mkdir", mk.code, 0);
	fs.writefile(lockpath + "/pid", "1");
	t.eq("jobs/job_running_live_pid", jobs.job_running(lockname), true);
	fs.writefile(lockpath + "/pid", "4194303");
	t.eq("jobs/job_running_dead_pid_fresh", jobs.job_running(lockname), false);
	fs.unlink(lockpath + "/pid");
	t.eq("jobs/job_running_fresh_no_pid", jobs.job_running(lockname), true);
	let touch = exec.which("touch");
	t.check("jobs/touch_available", touch != null, "touch is missing");
	if (touch != null) {
		exec.run_argv(touch, [ "-t", "202001010000", lockpath ]);
		t.eq("jobs/job_running_stale_no_pid", jobs.job_running(lockname), false);
	}
	exec.run_argv("/bin/rm", [ "-rf", lockpath ]);
}


// ---------------------------------------------------------------------------
// controller — ucode actions against fake HTTP, UCI and backend scripts
// ---------------------------------------------------------------------------
{
	let tmp = ctrl_tmpdir();
	let libexec = tmp + "/libexec";
	let answers = tmp + "/answers";
	exec.run_argv("/bin/mkdir", [ "-p", libexec, answers ]);
	let log = tmp + "/calls.log";
	let q = (v) => exec.shquote(v);
	let pr = (text) => "printf '%s\\n' " + q(text);
	let clear_log = () => {
		try { fs.unlink(log); }
		catch (e) {}
	};
	let calls = () => trim(replace(file_text(log), /\n+$/, ""));
	let answer = (name, text) => fs.writefile(answers + "/" + name + ".answer", text);
	let unanswer = (name) => {
		try { fs.unlink(answers + "/" + name + ".answer"); }
		catch (e) {}
	};
	let fail_marker = (name, on) => {
		let m = answers + "/" + name + ".fail";
		if (on)
			fs.writefile(m, "1\n");
		else {
			try { fs.unlink(m); }
			catch (e) {}
		}
	};
	let base = tmp + "/base";
	exec.run_argv("/bin/mkdir", [ "-p", base + "/fcc/bin", base + "/fcc/logs" ]);
	fs.writefile(base + "/fcc/bin/fcc-server", "");
	let simple_script = (name, def) => logging_script(libexec, log, name,
		"if [ -f " + q(answers + "/" + name + ".answer") + " ]; then cat " +
		q(answers + "/" + name + ".answer") + "; else " + pr(def) + "; fi");

	simple_script("status", "{\"ok\":true}");
	simple_script("doctor", "{\"ok\":true}");
	simple_script("remote", "{\"ok\":true}");
	simple_script("agent", "{\"ok\":true}");
	simple_script("server", "{\"ok\":true}");
	simple_script("service", "{\"ok\":true,\"firewall\":\"unchanged\"}");
	logging_script(libexec, log, "session",
		"if [ -f " + q(answers + "/session.answer") + " ]; then cat " +
		q(answers + "/session.answer") + "; else " + pr("{\"ok\":true}") + "; fi\n" +
		"if [ -f " + q(answers + "/session.fail") + " ]; then exit 1; fi");
	logging_script(libexec, log, "update",
		"if [ \"$1\" = \"runtime\" ] || [ \"$1\" = \"luci\" ]; then " + pr("update-done") + "\n" +
		"elif [ -f " + q(answers + "/update.answer") + " ]; then cat " +
		q(answers + "/update.answer") + "\n" +
		"else " + pr("{\"ok\":true}") + "; fi");
	logging_script(libexec, log, "install",
		"if grep -q '===== fcc job start ' " + q(base + "/fcc/logs/fcc-runtime.log") + "; then " + pr("marker=yes") + "\n" +
		"else " + pr("marker=no") + "; fi\n" + pr("install-done"));

	paths.set_libexec(libexec);
	let use_uci = (init) => {
		let u = fake_uci(init);
		paths.set_uci_cursor(u.cursor);
		return u;
	};
	let call_action = (name, method, form, env) => {
		let f = fake_http(method, form, env);
		http = f.http;
		dispatcher = {
			lang: "en",
			error404: () => { f.state.not_found = true; }
		};
		include = null;
		let handled = ctrl.action_api(name);
		return {
			state: f.state,
			body: f.state.body,
			json: jparse(f.state.body),
			handled: handled
		};
	};
	// config_get: saved values, runtime flag and defaults.
	let u = use_uci({
		install_path: base,
		port: "9001",
		bind: "192.168.10.156",
		log_level: "warning",
		enabled: "1",
		auto_start: "0",
		backup_path: tmp + "/backup"
	});
	let r = call_action("config_get", "GET", {});
	t.eq("ctrl/config_get_ct", r.state.content_type, "application/json");
	t.check("ctrl/config_get_json", r.json != null && r.json.config != null,
		sprintf("body=%J", r.body));
	if (r.json != null && r.json.config != null) {
		t.eq("ctrl/config_get_bind", r.json.config.bind, "192.168.10.156");
		t.eq("ctrl/config_get_port", r.json.config.port, 9001);
		t.eq("ctrl/config_get_log_level", r.json.config.log_level, "warning");
		t.eq("ctrl/config_get_enabled", r.json.config.enabled, "1");
		t.eq("ctrl/config_get_auto_start", r.json.config.auto_start, "0");
		t.eq("ctrl/config_get_install_path", r.json.config.install_path, base);
		t.eq("ctrl/config_get_backup_path", r.json.config.backup_path, tmp + "/backup");
		t.eq("ctrl/config_get_fcc_root", r.json.fcc_root, base + "/fcc");
		t.eq("ctrl/config_get_runtime_installed", r.json.runtime_installed, true);
		t.eq("ctrl/config_get_luci_version", r.json.luci_version, paths.luci_version());
	}

	u = use_uci({});
	r = call_action("config_get", "GET", {});
	if (r.json != null && r.json.config != null) {
		t.eq("ctrl/config_get_default_bind", r.json.config.bind, "127.0.0.1");
		t.eq("ctrl/config_get_default_port", r.json.config.port, 8082);
		t.eq("ctrl/config_get_default_path", r.json.config.install_path, "/opt");
		t.eq("ctrl/config_get_default_log", r.json.config.log_level, "info");
		t.eq("ctrl/config_get_default_enabled", r.json.config.enabled, "1");
		t.eq("ctrl/config_get_default_auto", r.json.config.auto_start, "1");
		t.eq("ctrl/config_get_default_backup", r.json.config.backup_path, "/tmp/fcc");
		t.eq("ctrl/config_get_default_root", r.json.fcc_root, "/opt/fcc");
	}
	else {
		t.check("ctrl/config_get_defaults_parse", false, sprintf("body=%J", r.body));
	}

	// config_set: writes UCI once, then calls only service.sh apply.
	u = use_uci({
		install_path: "/opt", port: "8080", bind: "127.0.0.1",
		log_level: "info", enabled: "0", auto_start: "1"
	});
	clear_log();
	answer("service", "{\"ok\":true,\"firewall\":\"configured\"}\n");
	r = call_action("config_set", "POST", {
		install_path: base,
		backup_path: tmp + "/backup",
		port: "9001",
		bind: "192.168.10.156",
		log_level: "warning",
		enabled: "1",
		auto_start: "0"
	});
	t.check("ctrl/config_set_ok", r.json != null && r.json.ok == true &&
		r.json.applied == true && r.json.restarted == true &&
		r.json.path_changed == true && r.json.firewall == "configured" &&
		r.json.fcc_root == base + "/fcc",
		sprintf("body=%J", r.body));
	t.eq("ctrl/config_set_commits", u.commits(), 1);
	t.eq("ctrl/config_set_writes", join(",", u.writes),
		"install_path=" + base + ",backup_path=" + tmp + "/backup" +
		",port=9001,bind=192.168.10.156,log_level=warning,enabled=1,auto_start=0");
	t.eq("ctrl/config_set_apply_argv", calls(), "service|apply|1|9001|192.168.10.156|");

	// Save settings (apply=0): same writes, no service.sh call.
	u = use_uci({
		install_path: base, port: "9001", bind: "192.168.10.156",
		log_level: "warning", enabled: "1", auto_start: "0"
	});
	clear_log();
	r = call_action("config_set", "POST", {
		install_path: base, port: "9002", bind: "127.0.0.1",
		log_level: "info", enabled: "1", auto_start: "1", apply: "0"
	});
	t.check("ctrl/config_set_noapply_ok", r.json != null && r.json.ok == true &&
		r.json.applied == false && r.json.restarted == false &&
		r.json.path_changed == false && r.json.firewall == "unchanged",
		sprintf("body=%J", r.body));
	t.eq("ctrl/config_set_noapply_commits", u.commits(), 1);
	t.eq("ctrl/config_set_noapply_port", u.get("port"), "9002");
	t.eq("ctrl/config_set_noapply_no_service", calls(), "");
	unanswer("service");

	// Validation refusals write nothing and call nothing.
	let bad_cases = [
		[ "invalid install path", { install_path: "/etc/fcc", port: "9001", bind: "127.0.0.1" } ],
		[ "invalid backup path", { install_path: base, backup_path: "/etc/fcc", port: "9001", bind: "127.0.0.1" } ],
		[ "invalid port", { install_path: base, port: "70000", bind: "127.0.0.1" } ],
		[ "invalid bind address", { install_path: base, port: "9001", bind: "localhost" } ],
		[ "invalid log level", { install_path: base, port: "9001", bind: "127.0.0.1", log_level: "loud" } ]
	];
	for (let bc in bad_cases) {
		u = use_uci({ install_path: "/opt" });
		clear_log();
		r = call_action("config_set", "POST", bc[1]);
		t.check("ctrl/config_set_refuse_" + replace(bc[0], / /g, "_"),
			r.state.status_code == 400 && r.json != null && r.json.error == bc[0] &&
			length(u.writes) == 0 && u.commits() == 0 && calls() == "",
			sprintf("status=%J body=%J writes=%J calls=%J",
				r.state.status_code, r.body, u.writes, calls()));
	}

	// Every state-changing action refuses GET with the old envelope.
	let mutating = [
		"status_refresh", "agent_versions", "install_runtime",
		"reinstall_runtime", "uninstall_runtime", "update_runtime", "update_luci",
		"server", "remote_set", "remote_mode", "remote_keygen",
		"remote_trust", "remote_forget", "remote_test", "remote_control",
		"session_create", "session_input", "session_resize",
		"session_close", "session_cleanup", "session_close_all",
		"session_close_later", "config_set"
	];
	u = use_uci({ install_path: base });
	clear_log();
	let bad_gate = [];
	for (let a in mutating) {
		r = call_action(a, "GET", {});
		if (r.state.status_code != 400 || r.json == null ||
		    r.json.error != "this action requires POST")
			push(bad_gate, a);
	}
	t.eq("ctrl/mutating_get_gate", join(",", bad_gate), "");
	t.eq("ctrl/mutating_get_no_calls", calls(), "");

	// Unknown and malformed action names call the dispatcher's 404.
	let f = fake_http("GET", {});
	http = f.http;
	let not_found = false;
	dispatcher = { error404: () => { not_found = true; } };
	let handled = ctrl.action_api("no_such_action");
	t.eq("ctrl/unknown_action_404", not_found, true);
	t.eq("ctrl/unknown_action_false", handled, false);
	t.check("ctrl/unknown_action_no_body", f.state.body == null);
	not_found = false;
	dispatcher = { error404: () => { not_found = true; } };
	t.eq("ctrl/bad_action_name_false", ctrl.action_api("Bad-Name"), false);
	t.eq("ctrl/bad_action_name_404", not_found, true);

	// Monitor relays: non-JSON refusal, pretty JSON, CR refusal, argv.
	u = use_uci({ install_path: base });
	clear_log();
	answer("status", "<html>the router did not answer</html>\n");
	r = call_action("status", "GET", {});
	t.check("ctrl/status_non_json", r.state.status_code == 400 &&
		r.json != null &&
		index(r.json.error, "status.sh answered with something that is not JSON") >= 0,
		sprintf("body=%J", r.body));
	t.eq("ctrl/status_argv", calls(), "status|");
	unanswer("status");

	clear_log();
	answer("update", "{\n  \"ok\": true,\n  \"list\": []\n}\n");
	r = call_action("update_check", "GET", {});
	t.eq("ctrl/update_check_pretty", r.body, "{\n  \"ok\": true,\n  \"list\": []\n}\n");
	t.eq("ctrl/update_check_argv", calls(), "update|check|");
	unanswer("update");

	clear_log();
	answer("doctor", "{\"ok\":true,\"note\":\"a\rb\"}\n");
	r = call_action("doctor", "GET", {});
	t.check("ctrl/doctor_cr_refused", r.state.status_code == 400 && r.json != null &&
		index(r.json.error, "doctor.sh answered with something that is not JSON") >= 0,
		sprintf("body=%J", r.body));
	unanswer("doctor");
	clear_log();
	r = call_action("doctor", "GET", { "agent": "bogus" });
	t.check("ctrl/doctor_unknown_agent", r.json != null && r.json.error == "unknown agent" &&
		calls() == "", sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("doctor", "GET", { "agent": "claude" });
	t.check("ctrl/doctor_agent_ok", r.json != null && r.json.ok == true &&
		calls() == "doctor|--json|--agents|claude|",
		sprintf("body=%J calls=%J", r.body, calls()));

	// Simple relays and remote configuration actions.
	clear_log();
	answer("remote", "{\"ok\":true,\"checked\":true,\"running\":true}\n");
	r = call_action("remote_running", "GET", {});
	t.check("ctrl/remote_running_relay", r.json != null && r.json.running == true &&
		r.json.checked == true && calls() == "remote|running|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("remote_get", "GET", {});
	t.eq("ctrl/remote_get_argv", calls(), "remote|status|");
	clear_log();
	r = call_action("remote_helper", "GET", {});
	t.eq("ctrl/remote_helper_argv", calls(), "remote|helper|");
	unanswer("remote");

	clear_log();
	answer("remote", "{\"ok\":true}\n");
	r = call_action("remote_keygen", "POST", {});
	t.check("ctrl/remote_keygen", r.json != null && r.json.ok == true &&
		calls() == "remote|keygen|", sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("remote_test", "POST", {});
	t.eq("ctrl/remote_test_argv", calls(), "remote|test|");

	u = use_uci({ install_path: base, remote_fingerprint: "SHA256:old" });
	clear_log();
	r = call_action("remote_forget", "POST", {});
	t.check("ctrl/remote_forget", r.json != null && r.json.ok == true &&
		u.get("remote_fingerprint") == "" && u.commits() == 1 &&
		calls() == "remote|forget|",
		sprintf("body=%J writes=%J calls=%J", r.body, u.writes, calls()));

	let fp = "SHA256:";
	for (let i = 0; i < 43; i++)
		fp += "A";
	clear_log();
	r = call_action("remote_trust", "POST", { "fingerprint": "SHA256:short" });
	t.check("ctrl/remote_trust_bad_fp", r.json != null &&
		r.json.error == "invalid fingerprint" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	answer("remote", "{\"ok\":true,\"fingerprint\":\"" + fp + "\"}\n");
	u.clear_log();
	r = call_action("remote_trust", "POST", { "fingerprint": fp });
	t.check("ctrl/remote_trust_ok", r.json != null && r.json.ok == true &&
		u.get("remote_fingerprint") == fp && u.commits() == 1 &&
		calls() == "remote|trust|" + fp + "|",
		sprintf("body=%J stored=%J calls=%J", r.body, u.get("remote_fingerprint"), calls()));
	unanswer("remote");

	// Log and job slices.
	fs.writefile(base + "/fcc/logs/test.log", "one\ntwo\n");
	r = call_action("log", "GET", { "name": "test.log", "lines": "5" });
	t.check("ctrl/log_reads_tail", r.json != null && r.json.name == "test.log" &&
		join(",", r.json.lines) == "one,two,", sprintf("body=%J", r.body));
	clear_log();
	r = call_action("log", "GET", { "name": "../x" });
	t.check("ctrl/log_bad_name", r.json != null && r.json.error == "invalid log name" &&
		calls() == "", sprintf("body=%J", r.body));

	fs.writefile(base + "/fcc/logs/fcc-runtime.log",
		"old\n===== fcc job start 2020-01-01T00:00:00Z: x =====\ncurrent\nlast\n");
	r = call_action("job", "GET", { "lock": "install", "log": "fcc-runtime.log", "lines": "10" });
	t.check("ctrl/job_current_run", r.json != null && r.json.lock == "install" &&
		r.json.log == "fcc-runtime.log" && join(",", r.json.lines) == "current,last",
		sprintf("body=%J", r.body));
	clear_log();
	r = call_action("job", "GET", { "lock": "Bad Name" });
	t.check("ctrl/job_bad_lock", r.json != null && r.json.error == "invalid lock name" &&
		calls() == "", sprintf("body=%J", r.body));

	// Agents: local list, LAN status lifting, malformed and failed answers.
	u = use_uci({ install_path: base });
	clear_log();
	answer("agent", "{\"claude\":{\"name\":\"Claude Code\",\"installed\":true}}\n");
	r = call_action("agents", "GET", {});
	t.check("ctrl/agents_local", r.json != null && r.json.ok == true &&
		r.json.target == "local" && r.json.agents.claude.installed == true &&
		calls() == "agent|list|", sprintf("body=%J calls=%J", r.body, calls()));
	unanswer("agent");

	u = use_uci({ install_path: base, control_target: "lan", remote_host: "192.168.5.3" });
	clear_log();
	answer("remote", "{\"ok\":true,\"host\":\"192.168.5.3\",\"agents\":{\"claude\":{\"name\":\"Claude Code\"}},\"status\":{\"server\":{\"running\":true},\"agents\":{\"claude\":{\"ignored\":true}}}}\n");
	r = call_action("agents", "GET", {});
	t.check("ctrl/agents_lan", r.json != null && r.json.ok == true &&
		r.json.target == "lan" && r.json.host == "192.168.5.3" &&
		r.json.server.running == true && r.json.agents.claude.name == "Claude Code" &&
		r.json.status == null,
		sprintf("body=%J", r.body));
	t.eq("ctrl/agents_lan_argv", calls(), "remote|agents|");
	clear_log();
	answer("remote", "{\"ok\":true,\"host\":\"192.168.5.3\",\"status\":{\"server\":{\"running\":false},\"agents\":{\"codex\":{\"name\":\"Codex\"}}}}\n");
	r = call_action("agents", "GET", { "state": "1" });
	t.check("ctrl/agents_lan_state", r.json != null && r.json.ok == true &&
		r.json.agents.codex.name == "Codex" && r.json.server.running == false &&
		calls() == "remote|agents|state|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	answer("remote", "hello\n");
	r = call_action("agents", "GET", {});
	t.check("ctrl/agents_unreadable", r.json != null && r.json.ok == false &&
		r.json.target == "lan" && r.json.reason == "unreadable" && r.json.error == "hello",
		sprintf("body=%J", r.body));
	clear_log();
	answer("remote", "{\"ok\":false,\"reason\":\"no-host-key\",\"error\":\"untrusted\"}\n");
	r = call_action("agents", "GET", {});
	t.check("ctrl/agents_reason", r.json != null && r.json.ok == false &&
		r.json.reason == "no-host-key" && r.json.error == "untrusted",
		sprintf("body=%J", r.body));

	u = use_uci({ install_path: base });
	clear_log();
	answer("agent", "{\"ok\":true,\"versions\":{\"claude\":\"1.0\"}}\n");
	r = call_action("agent_versions", "POST", {});
	t.check("ctrl/agent_versions_local", r.json != null && r.json.ok == true &&
		calls() == "agent|versions|--refresh|",
		sprintf("body=%J calls=%J", r.body, calls()));
	unanswer("agent");
	u = use_uci({ install_path: base, control_target: "lan", remote_host: "192.168.5.3" });
	clear_log();
	answer("remote", "{\"ok\":true,\"agents\":{\"claude\":{\"version\":\"1\"}}}\n");
	r = call_action("agent_versions", "POST", {});
	t.check("ctrl/agent_versions_lan", r.json != null && r.json.ok == true &&
		r.json.target == "lan" && calls() == "remote|agents|--refresh|",
		sprintf("body=%J calls=%J", r.body, calls()));
	unanswer("remote");

	// Console target descriptions and console answers.
	u = use_uci({
		install_path: base, control_target: "local",
		remote_host: "192.168.5.3", remote_user: "fcc",
		remote_workdir_enabled: "1", remote_workdir: "/home/arthur/project"
	});
	clear_log();
	answer("agent", "{\"claude\":{\"name\":\"Claude Code\",\"installed\":true}}\n");
	r = call_action("console", "GET", {});
	t.check("ctrl/console_local", r.json != null && r.json.ok == true &&
		r.json.target == "local" && r.json.fcc_root == base + "/fcc" &&
		r.json.agents.claude.installed == true &&
		calls() == "agent|list|",
		sprintf("body=%J calls=%J", r.body, calls()));
	unanswer("agent");

	u.store.control_target = "lan";
	clear_log();
	answer("remote", "{\"ok\":true,\"host\":\"192.168.5.3\",\"status\":{\"server\":{\"running\":true},\"agents\":{\"claude\":{\"name\":\"Claude Code\",\"installed\":true}}}}\n");
	r = call_action("console", "GET", {});
	t.check("ctrl/console_lan", r.json != null && r.json.ok == true &&
		r.json.target == "lan" && r.json.host == "192.168.5.3" &&
		r.json.user == "fcc" && r.json.workdir_enabled == true &&
		r.json.workdir == "/home/arthur/project" &&
		r.json.running == true && r.json.agents.claude.installed == true &&
		r.json.status == null && calls() == "remote|console|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	answer("remote", "{\"ok\":false,\"reason\":\"no-host-key\",\"error\":\"the remote host key has not been trusted\"}\n");
	r = call_action("console", "GET", {});
	t.check("ctrl/console_refused", r.json != null && r.json.ok == false &&
		r.json.reason == "no-host-key" &&
		r.json.error == "the remote host key has not been trusted" &&
		r.json.host == "192.168.5.3" && r.json.user == "fcc" &&
		r.json.workdir_enabled == true && r.json.workdir == "/home/arthur/project",
		sprintf("body=%J", r.body));
	clear_log();
	answer("remote", "hello\n");
	r = call_action("console", "GET", {});
	t.check("ctrl/console_unreadable", r.json != null && r.json.ok == false &&
		r.json.reason == "unreadable" && r.json.error == "hello" &&
		r.json.host == "192.168.5.3",
		sprintf("body=%J", r.body));
	unanswer("remote");

	clear_log();
	r = call_action("console_target", "GET", {});
	t.check("ctrl/console_target", r.json != null && r.json.target == "lan" &&
		r.json.host == "192.168.5.3" && r.json.user == "fcc" &&
		r.json.workdir_enabled == true &&
		r.json.workdir == "/home/arthur/project" &&
		r.json.fcc_root == base + "/fcc" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));


	// Sessions: argv shaping, capture/output splitting, validation.
	u = use_uci({ install_path: base });
	clear_log();
	answer("session", "{\"ok\":true}\n");
	r = call_action("sessions", "GET", {});
	t.check("ctrl/sessions_relay", r.json != null && r.json.ok == true &&
		calls() == "session|list|", sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_create", "POST",
		{ agent: "claude", cols: "80", rows: "24" });
	t.check("ctrl/session_create_plain", r.json != null && r.json.ok == true &&
		calls() == "session|create|claude|80|24|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_create", "POST",
		{ agent: "claude", cols: "bad", rows: "bad" });
	t.eq("ctrl/session_create_defaults", calls(), "session|create|claude|80|24|");
	clear_log();
	r = call_action("session_create", "POST", {},
		{ SERVER_ADDR: "192.168.10.157" });
	t.check("ctrl/session_create_unknown", r.json != null &&
		r.json.error == "unknown agent" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_create", "POST",
		{ agent: "dsh", cols: "80", rows: "24", host: "192.168.12.1" },
		{ SERVER_ADDR: "192.168.10.157" });
	t.eq("ctrl/session_create_dsh_server_addr", calls(),
		"session|create|dsh|80|24|192.168.10.157|");
	clear_log();
	r = call_action("session_create", "POST",
		{ agent: "dsh", cols: "80", rows: "24", host: "192.168.12.1" },
		{ SERVER_ADDR: "127.0.0.1" });
	t.eq("ctrl/session_create_dsh_proxy_hint", calls(),
		"session|create|dsh|80|24|192.168.12.1|");
	clear_log();
	r = call_action("session_create", "POST",
		{ agent: "dsh", cols: "80", rows: "24", host: "openwrt.lan" },
		{ SERVER_ADDR: "127.0.0.1" });
	t.eq("ctrl/session_create_dsh_name_hint", calls(),
		"session|create|dsh|80|24|");
	clear_log();
	r = call_action("session_create", "POST",
		{ agent: "claude", cols: "80", rows: "24" },
		{ SERVER_ADDR: "192.168.10.157" });
	t.eq("ctrl/session_create_claude_no_hint", calls(),
		"session|create|claude|80|24|");
	clear_log();
	answer("session", "{\"ok\":false,\"reason\":\"unreachable\",\"error\":\"ssh refused\"}\n");
	fail_marker("session", true);
	r = call_action("session_create", "POST",
		{ agent: "claude", cols: "80", rows: "24" });
	t.check("ctrl/session_create_refusal", r.json != null &&
		r.json.ok == false && r.json.reason == "unreachable",
		sprintf("body=%J", r.body));
	t.eq("ctrl/session_create_refusal_argv", calls(),
		"session|create|claude|80|24|");
	fail_marker("session", false);

	// output: header JSON plus base64 body; invalid names and failures.
	clear_log();
	answer("session", "{\"name\":\"fcc-claude-001\",\"offset\":12,\"alive\":true,\"eof\":false}\nline1" + chr(27) + "[31m\n");
	r = call_action("session_output", "GET",
		{ name: "fcc-claude-001", offset: "12", wait: "5" });
	let out_body = "line1" + chr(27) + "[31m\n";
	t.check("ctrl/session_output_split",
		r.json != null && r.json.offset == 12 && r.json.alive == true &&
		r.json.data == codec.base64_encode(out_body) &&
		calls() == "session|output|fcc-claude-001|12|5|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_output", "GET", { name: "bad name" });
	t.check("ctrl/session_output_bad_name", r.json != null &&
		r.json.error == "invalid session" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	answer("session", "{\"offset\":0}\n");
	fail_marker("session", true);
	r = call_action("session_output", "GET", { name: "fcc-claude-001" });
	t.check("ctrl/session_output_failed", r.json != null &&
		r.json.error == "session not found",
		sprintf("body=%J", r.body));
	fail_marker("session", false);
	clear_log();
	answer("session", "no-newline");
	r = call_action("session_output", "GET", { name: "fcc-claude-001" });
	t.check("ctrl/session_output_malformed", r.json != null &&
		r.json.error == "malformed session output",
		sprintf("body=%J", r.body));

	// capture: forces the session name and base64s the body.
	clear_log();
	answer("session", "{\"offset\":42,\"alive\":true}\nhello capture\n");
	r = call_action("session_capture", "GET", { name: "fcc-claude-001" });
	t.check("ctrl/session_capture_split",
		r.json != null && r.json.name == "fcc-claude-001" &&
		r.json.offset == 42 &&
		r.json.data == codec.base64_encode("hello capture\n") &&
		calls() == "session|capture|fcc-claude-001|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	answer("session", "header-without-newline");
	r = call_action("session_capture", "GET", { name: "fcc-claude-001" });
	t.check("ctrl/session_capture_malformed", r.json != null &&
		r.json.error == "malformed session capture",
		sprintf("body=%J", r.body));
	clear_log();
	answer("session", "{\"offset\":0}\n");
	fail_marker("session", true);
	r = call_action("session_capture", "GET", { name: "fcc-claude-001" });
	t.check("ctrl/session_capture_failed", r.json != null &&
		r.json.error == "session not found",
		sprintf("body=%J", r.body));
	fail_marker("session", false);

	// input: base64 decoded to hex words; empty input calls nothing.
	clear_log();
	answer("session", "{\"ok\":true}\n");
	let typed = "ls\n";
	r = call_action("session_input", "POST",
		{ name: "fcc-claude-001", data: codec.base64_encode(typed) });
	t.check("ctrl/session_input_hex", r.json != null && r.json.ok == true &&
		calls() == "session|input|fcc-claude-001|" + codec.bytes_to_hex(typed) + "|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_input", "POST",
		{ name: "fcc-claude-001", data: "" });
	t.check("ctrl/session_input_empty", r.json != null && r.json.ok == true &&
		calls() == "", sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_input", "POST",
		{ name: "fcc-claude-001", data: "!!!" });
	t.check("ctrl/session_input_bad_b64", r.json != null &&
		r.json.error == "invalid input encoding" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_input", "POST", { name: "bad", data: "eA==" });
	t.check("ctrl/session_input_bad_name", r.json != null &&
		r.json.error == "invalid session" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));

	// resize, close, cleanup, close-all, close-later.
	clear_log();
	r = call_action("session_resize", "POST",
		{ name: "fcc-claude-001", cols: "100", rows: "30" });
	t.check("ctrl/session_resize", r.json != null && r.json.ok == true &&
		calls() == "session|resize|fcc-claude-001|100|30|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_resize", "POST",
		{ name: "fcc-claude-001", cols: "5", rows: "30" });
	t.check("ctrl/session_resize_bad", r.json != null &&
		r.json.error == "invalid size" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	fail_marker("session", true);
	r = call_action("session_resize", "POST",
		{ name: "fcc-claude-001", cols: "100", rows: "30" });
	t.check("ctrl/session_resize_failed", r.json != null &&
		r.json.error == "could not resize the session",
		sprintf("body=%J", r.body));
	fail_marker("session", false);

	clear_log();
	r = call_action("session_close", "POST", { name: "fcc-claude-001" });
	t.check("ctrl/session_close_ok", r.json != null && r.json.ok == true &&
		calls() == "session|close|fcc-claude-001|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	fail_marker("session", true);
	r = call_action("session_close", "POST", { name: "fcc-claude-001" });
	t.check("ctrl/session_close_failed", r.json != null && r.json.ok == false,
		sprintf("body=%J", r.body));
	fail_marker("session", false);
	clear_log();
	answer("session", "{\"ok\":true}\n");
	r = call_action("session_close_all", "POST", {});
	t.check("ctrl/session_close_all", r.json != null && r.json.ok == true &&
		calls() == "session|close-all|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_cleanup", "POST", {});
	t.check("ctrl/session_cleanup", r.json != null && r.json.ok == true &&
		calls() == "session|cleanup|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_close_later", "POST", { name: "fcc-claude-001" });
	t.check("ctrl/session_close_later_default", r.json != null &&
		r.json.ok == true && calls() == "session|close-later|fcc-claude-001|8|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("session_close_later", "POST",
		{ name: "fcc-claude-001", grace: "120" });
	t.eq("ctrl/session_close_later_grace", calls(),
		"session|close-later|fcc-claude-001|120|");
	clear_log();
	fail_marker("session", true);
	r = call_action("session_close_later", "POST", { name: "fcc-claude-001" });
	t.check("ctrl/session_close_later_failed", r.json != null &&
		r.json.error == "session not found", sprintf("body=%J", r.body));
	fail_marker("session", false);
	unanswer("session");

	// remote_set: reset rules, host-change forget, field-change tunnel-stop.
	u = use_uci({
		install_path: base,
		remote_host: "192.168.5.3",
		remote_user: "root",
		remote_ssh_port: "22",
		remote_admin_port: "8082"
	});
	clear_log();
	r = call_action("remote_set", "POST", {
		host: "192.168.5.3", user: "root", ssh_port: "22",
		admin_port: "8082", platform: "openwrt", service: "OpenWrt",
		workdir_enabled: "1", workdir: "  /home/arthur/claude  "
	});
	t.check("ctrl/remote_set_workdir_service_reset",
		r.json != null && r.json.ok == true && r.json.changed == false &&
		r.json.trust_reset == false && r.json.service_reset == true &&
		r.json.workdir_reset == false && u.commits() == 1 &&
		u.get("remote_service") == "fcc" &&
		u.get("remote_workdir") == "/home/arthur/claude" &&
		u.get("remote_workdir_enabled") == "1" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));

	clear_log();
	u.clear_log();
	r = call_action("remote_set", "POST", {
		host: "192.168.5.4", user: "root", ssh_port: "22",
		admin_port: "8082", platform: "linux", service: "MyService",
		workdir_enabled: "0", workdir: "/home/arthur/claude"
	});
	t.check("ctrl/remote_set_host_changed",
		r.json != null && r.json.ok == true && r.json.changed == true &&
		r.json.trust_reset == true && r.json.service_reset == false &&
		u.get("remote_host") == "192.168.5.4" &&
		u.get("remote_fingerprint") == "" &&
		calls() == "remote|forget|",
		sprintf("body=%J writes=%J calls=%J", r.body, u.writes, calls()));

	clear_log();
	u.clear_log();
	r = call_action("remote_set", "POST", {
		host: "192.168.5.4", user: "fcc", ssh_port: "22",
		admin_port: "8082", platform: "linux", service: "MyService",
		workdir_enabled: "0", workdir: "/home/arthur/claude"
	});
	t.check("ctrl/remote_set_user_changed",
		r.json != null && r.json.ok == true && r.json.changed == true &&
		r.json.trust_reset == false &&
		calls() == "remote|tunnel-stop|",
		sprintf("body=%J calls=%J", r.body, calls()));

	clear_log();
	u.clear_log();
	r = call_action("remote_set", "POST", {
		host: "192.168.5.4", user: "fcc", ssh_port: "22",
		admin_port: "8082", platform: "linux", service: "MyService",
		workdir_enabled: "1", workdir: "/home/../etc"
	});
	t.check("ctrl/remote_set_bad_workdir",
		r.json != null && r.json.error == "invalid working directory" &&
		length(u.writes) == 0 && u.commits() == 0 && calls() == "",
		sprintf("body=%J writes=%J calls=%J", r.body, u.writes, calls()));
	clear_log();
	r = call_action("remote_set", "POST", {
		host: "192.168.5.4", user: "fcc", ssh_port: "22",
		admin_port: "8082", platform: "linux", service: "MyService",
		workdir_enabled: "1", workdir: ""
	});
	t.check("ctrl/remote_set_empty_workdir",
		r.json != null && r.json.error == "a working directory is required" &&
		calls() == "", sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	u.clear_log();
	r = call_action("remote_set", "POST", {
		host: "192.168.5.4", user: "fcc", ssh_port: "22",
		admin_port: "8082", platform: "linux", service: "MyService",
		workdir_enabled: "0", workdir: "relative/path"
	});
	t.check("ctrl/remote_set_reset_workdir",
		r.json != null && r.json.ok == true && r.json.workdir_reset == true &&
		u.get("remote_workdir") == "" && u.get("remote_workdir_enabled") == "0",
		sprintf("body=%J stored=%J", r.body, u.get("remote_workdir")));

	// Runtime lifecycle jobs: argv, marker-before-fork, lock-before-spawn.
	let wait_for = (path, needle, tries) => {
		for (let i = 0; i < tries; i++) {
			if (index(file_text(path), needle) >= 0)
				return true;
			exec.run_argv("/bin/sleep", [ "0.05" ]);
		}
		return false;
	};
	let remove_file = (path) => {
		try { fs.unlink(path); }
		catch (e) {}
	};
	u = use_uci({ install_path: base });
	let runtime_log = base + "/fcc/logs/fcc-runtime.log";
	let update_log = base + "/fcc/logs/fcc-update.log";
	remove_file(runtime_log);
	clear_log();
	answer("service", "{\"ok\":true,\"firewall\":\"unchanged\"}\n");
	r = call_action("install_runtime", "POST", {});
	t.check("ctrl/install_runtime_started",
		r.json != null && r.json.ok == true && r.json.started == true &&
		r.json.lock == "install" && r.json.log == "fcc-runtime.log" &&
		(type(r.json.pid) == "int" || type(r.json.pid) == "double"),
		sprintf("body=%J", r.body));
	t.check("ctrl/install_runtime_log_written",
		wait_for(runtime_log, "install-done", 40),
		sprintf("log=%J", file_text(runtime_log)));
	let rlog = file_text(runtime_log);
	t.check("ctrl/install_runtime_marker_before_fork",
		index(rlog, "===== fcc job start ") >= 0 &&
		index(rlog, "marker=yes") >= 0 &&
		index(rlog, "===== fcc job start ") < index(rlog, "install-done"),
		sprintf("log=%J", rlog));
	t.eq("ctrl/install_runtime_argv", calls(),
		"install|runtime|--all-agents|");
	r = call_action("job", "GET",
		{ lock: "install", log: "fcc-runtime.log", lines: "100" });
	t.check("ctrl/job_after_install", r.json != null &&
		index(join("\n", r.json.lines), "marker=yes") >= 0 &&
		index(join("\n", r.json.lines), "install-done") >= 0 &&
		index(join("\n", r.json.lines), "===== fcc job start ") < 0,
		sprintf("body=%J", r.body));

	remove_file(runtime_log);
	clear_log();
	r = call_action("install_runtime", "POST", { agent: "codex" });
	t.check("ctrl/install_runtime_agent_started",
		r.json != null && r.json.ok == true,
		sprintf("body=%J", r.body));
	wait_for(runtime_log, "install-done", 40);
	t.eq("ctrl/install_runtime_agent_argv", calls(),
		"install|runtime|--agents|codex|");
	clear_log();
	answer("remote", "{\"ok\":true}\n");
	r = call_action("install_runtime", "POST", { agent: "bogus" });
	t.check("ctrl/install_runtime_unknown",
		r.json != null && r.json.error == "unknown agent" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));

	remove_file(runtime_log);
	clear_log();
	r = call_action("reinstall_runtime", "POST", {});
	t.check("ctrl/reinstall_runtime_started",
		r.json != null && r.json.ok == true, sprintf("body=%J", r.body));
	wait_for(runtime_log, "install-done", 40);
	t.eq("ctrl/reinstall_runtime_argv", calls(), "install|reinstall|");
	remove_file(runtime_log);
	clear_log();
	r = call_action("uninstall_runtime", "POST", { purge: "1" });
	t.check("ctrl/uninstall_runtime_started",
		r.json != null && r.json.ok == true, sprintf("body=%J", r.body));
	wait_for(runtime_log, "install-done", 40);
	t.eq("ctrl/uninstall_runtime_argv", calls(),
		"install|uninstall|--purge|");

	remove_file(update_log);
	clear_log();
	r = call_action("update_runtime", "POST", {});
	t.check("ctrl/update_runtime_started",
		r.json != null && r.json.ok == true && r.json.lock == "update" &&
		r.json.log == "fcc-update.log", sprintf("body=%J", r.body));
	t.check("ctrl/update_runtime_log_written",
		wait_for(update_log, "update-done", 40),
		sprintf("log=%J", file_text(update_log)));
	t.eq("ctrl/update_runtime_argv", calls(), "update|runtime|");

	remove_file(update_log);
	clear_log();
	r = call_action("update_luci", "POST", {});
	t.check("ctrl/update_luci_started",
		r.json != null && r.json.ok == true && r.json.lock == "update" &&
		r.json.log == "fcc-update.log", sprintf("body=%J", r.body));
	t.check("ctrl/update_luci_log_written",
		wait_for(update_log, "update-done", 40),
		sprintf("log=%J", file_text(update_log)));
	t.eq("ctrl/update_luci_argv", calls(), "update|luci|");

	remove_file(update_log);
	clear_log();
	r = call_action("update_luci", "POST", { mode: "reinstall", allow_downgrade: "1" });
	t.check("ctrl/update_luci_reinstall_started",
		r.json != null && r.json.ok == true, sprintf("body=%J", r.body));
	t.check("ctrl/update_luci_reinstall_log_written",
		wait_for(update_log, "update-done", 40),
		sprintf("log=%J", file_text(update_log)));
	t.eq("ctrl/update_luci_reinstall_argv", calls(), "update|luci|reinstall|1|");

	remove_file(update_log);
	clear_log();
	r = call_action("update_luci", "POST", { mode: "bogus" });
	t.check("ctrl/update_luci_invalid_mode",
		r.state.status_code == 400 && r.json != null &&
		r.json.error == "invalid update mode" && calls() == "",
		sprintf("status=%J body=%J calls=%J", r.state.status_code, r.body, calls()));

	let lockpath = jobs.lock_path("install");
	if (!paths.file_exists(lockpath)) {
		exec.run_argv("/bin/mkdir", [ "-p", lockpath ]);
		remove_file(runtime_log);
		clear_log();
		r = call_action("install_runtime", "POST", {});
		t.check("ctrl/install_runtime_locked",
			r.json != null &&
			r.json.error == "another install/update is already running" &&
			calls() == "",
			sprintf("body=%J calls=%J", r.body, calls()));
		exec.run_argv("/bin/rm", [ "-rf", lockpath ]);
	}
	else {
		t.check("ctrl/install_runtime_locked", true, "lock already present; skipped fixture");
	}

	let empty_lib = tmp + "/empty";
	exec.run_argv("/bin/mkdir", [ "-p", empty_lib ]);
	paths.set_libexec(empty_lib);
	clear_log();
	r = call_action("install_runtime", "POST", {});
	t.check("ctrl/install_runtime_missing_script",
		r.json != null && r.json.error == "backend script not found: install",
		sprintf("body=%J", r.body));
	paths.set_libexec(libexec);

	// Server policy: only server.sh, never init.d/remote/session directly.
	u = use_uci({ install_path: base, control_target: "lan" });
	clear_log();
	answer("server", "{\"ok\":true,\"op\":\"start\",\"remote_stopped\":true}\n");
	r = call_action("server", "POST", { op: "start" });
	t.check("ctrl/server_start_switches_local",
		r.json != null && r.json.ok == true && r.json.remote_stopped == true &&
		u.get("control_target") == "local" && u.commits() == 1 &&
		calls() == "server|start|",
		sprintf("body=%J target=%J calls=%J",
			r.body, u.get("control_target"), calls()));
	clear_log();
	u.clear_log();
	r = call_action("server", "POST", { op: "stop" });
	t.check("ctrl/server_stop_delegates",
		r.json != null && r.json.ok == true && u.commits() == 0 &&
		u.get("control_target") == "local" && calls() == "server|stop|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("server", "POST", { op: "bogus" });
	t.check("ctrl/server_bad_op", r.json != null &&
		r.json.error == "invalid operation" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	answer("server", "<html>nope</html>\n");
	r = call_action("server", "POST", { op: "stop" });
	t.check("ctrl/server_non_json", r.state.status_code == 400 &&
		r.json != null &&
		index(r.json.error,
			"the backend script server.sh answered with something that is not JSON") >= 0,
		sprintf("body=%J", r.body));
	unanswer("server");

	u = use_uci({ install_path: base, control_target: "lan" });
	clear_log();
	answer("server", "{\"ok\":true,\"mode\":\"local\",\"remote_stopped\":true}\n");
	r = call_action("remote_mode", "POST", { mode: "local" });
	t.check("ctrl/remote_mode_local",
		r.json != null && r.json.ok == true && r.json.mode == "local" &&
		r.json.remote_stopped == true &&
		u.get("control_target") == "local" && u.commits() == 1 &&
		calls() == "server|remote-mode|local|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	u.clear_log();
	answer("server", "{\"ok\":true,\"mode\":\"lan\",\"local_stopped\":true}\n");
	r = call_action("remote_mode", "POST", { mode: "lan" });
	t.check("ctrl/remote_mode_lan",
		r.json != null && r.json.ok == true && r.json.mode == "lan" &&
		r.json.local_stopped == true &&
		u.get("control_target") == "lan" && u.commits() == 1 &&
		calls() == "server|remote-mode|lan|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	u.clear_log();
	r = call_action("remote_mode", "POST", { mode: "elsewhere" });
	t.check("ctrl/remote_mode_bad", r.json != null &&
		r.json.error == "invalid control target" &&
		length(u.writes) == 0 && u.commits() == 0 && calls() == "",
		sprintf("body=%J writes=%J calls=%J", r.body, u.writes, calls()));

	clear_log();
	answer("server", "{\"ok\":true,\"op\":\"start\"}\n");
	r = call_action("remote_control", "POST", { op: "start" });
	t.check("ctrl/remote_control_start",
		r.json != null && r.json.ok == true &&
		calls() == "server|remote-control|start|",
		sprintf("body=%J calls=%J", r.body, calls()));
	clear_log();
	r = call_action("remote_control", "POST", { op: "bogus" });
	t.check("ctrl/remote_control_bad_op", r.json != null &&
		r.json.error == "invalid operation" && calls() == "",
		sprintf("body=%J calls=%J", r.body, calls()));
	unanswer("server");
	paths.set_libexec(empty_lib);
	clear_log();
	r = call_action("remote_control", "POST", { op: "stop" });
	t.check("ctrl/remote_control_missing_script",
		r.json != null && r.json.error == "backend script not found: server",
		sprintf("body=%J", r.body));
	paths.set_libexec(libexec);

	// Page rendering: cookies, scope and the popout session gate.
	let events = [];
	let included = [];
	let pf = fake_http("GET", { session: "fcc-claude-001" }, { HTTPS: null });
	pf.state.cookies.sysauth_http = "0123456789abcdef";
	pf.state.events = events;
	http = pf.http;
	dispatcher = {
		lang: "zh_cn",
		build_url: function(a, b, c, d) {
			return "/cgi-bin/luci/" + join("/", [ a, b, c, d ]);
		}
	};
	include = function(name, scope) {
		push(events, "include");
		push(included, { name: name, scope: scope });
		return true;
	};
	let page_ok = ctrl.action_page("popout");
	t.eq("ctrl/page_popout_ok", page_ok, true);
	t.eq("ctrl/page_popout_include", length(included), 1);
	if (length(included) > 0) {
		t.eq("ctrl/page_popout_template", included[0].name, "fcc/popout");
		t.eq("ctrl/page_popout_session", included[0].scope.session, "fcc-claude-001");
		t.eq("ctrl/page_popout_api", included[0].scope.fcc_api,
			"/cgi-bin/luci/admin/services/fcc/api");
		t.eq("ctrl/page_popout_term", included[0].scope.fcc_term, "/cgi-bin/fcc-term");
		t.eq("ctrl/page_popout_popout", included[0].scope.fcc_popout,
			"/cgi-bin/luci/admin/services/fcc/popout");
		t.eq("ctrl/page_popout_admin", included[0].scope.fcc_admin,
			"/cgi-bin/luci/admin/services/fcc/adminproxy");
		t.eq("ctrl/page_popout_lang", included[0].scope.lang, "zh_cn");
		t.eq("ctrl/page_popout_asset", included[0].scope.v, paths.asset_version());
	}
	t.eq("ctrl/page_popout_order", join(",", events), "header,include");
	t.eq("ctrl/page_popout_cookie_count", length(pf.state.headers), 1);
	if (length(pf.state.headers) > 0) {
		t.eq("ctrl/page_popout_cookie", pf.state.headers[0],
			"Set-Cookie: fcc_term=0123456789abcdef; path=/cgi-bin/fcc-term; HttpOnly; SameSite=strict");
	}

	events = [];
	included = [];
	pf = fake_http("GET", {}, { HTTPS: "on" });
	pf.state.cookies.sysauth_https = "fedcba0987654321";
	pf.state.events = events;
	http = pf.http;
	page_ok = ctrl.action_page("console");
	t.eq("ctrl/page_console_ok", page_ok, true);
	t.eq("ctrl/page_console_order", join(",", events), "header,include");
	if (length(included) > 0) {
		t.eq("ctrl/page_console_template", included[0].name, "fcc/console");
		t.eq("ctrl/page_console_session", included[0].scope.session, "");
	}
	else {
		t.check("ctrl/page_console_included", false, "include not called");
	}
	if (length(pf.state.headers) > 0) {
		t.eq("ctrl/page_console_secure_cookie", pf.state.headers[0],
			"Set-Cookie: fcc_term=fedcba0987654321; path=/cgi-bin/fcc-term; HttpOnly; SameSite=strict; secure");
	}
	else {
		t.check("ctrl/page_console_secure_cookie", false, "no cookie header");
	}

	events = [];
	included = [];
	pf = fake_http("GET", {}, {});
	pf.state.cookies.sysauth_http = "not-hex!";
	pf.state.events = events;
	http = pf.http;
	page_ok = ctrl.action_page("console");
	t.check("ctrl/page_no_bad_cookie",
		page_ok == true && length(pf.state.headers) == 0 &&
		length(included) == 1 && join(",", events) == "include",
		sprintf("headers=%J events=%J", pf.state.headers, events));

	events = [];
	included = [];
	pf = fake_http("GET", { session: "bad" }, {});
	pf.state.cookies.sysauth_http = "0123456789abcdef";
	pf.state.events = events;
	http = pf.http;
	page_ok = ctrl.action_page("popout");
	t.check("ctrl/page_popout_bad_session",
		page_ok == false && pf.state.status_code == 400 &&
		pf.state.body == "unknown session\n" &&
		pf.state.content_type == "text/plain" &&
		length(pf.state.headers) == 0 && length(included) == 0 &&
		length(events) == 0,
		sprintf("status=%J body=%J events=%J",
			pf.state.status_code, pf.state.body, events));

	http = null;
	dispatcher = null;
	include = null;
	paths.reset_uci_cursor();
	paths.reset_libexec();
	exec.run_argv("/bin/rm", [ "-rf", tmp ]);
}

let failed = t.finish();
exit(0);
