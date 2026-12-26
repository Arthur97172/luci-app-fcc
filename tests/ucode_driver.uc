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
import { make, uptime_secs } from './ucode_helpers.uc';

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

function fake_http(method, form) {
	let state = {
		method: method,
		form: form == null ? {} : form,
		body: null,
		content_type: null,
		status_code: null,
		status_msg: null
	};
	let h = {
		getenv: (name) => name == "REQUEST_METHOD" ? state.method : null,
		formvalue: (name) => state.form[name] == null ? null : state.form[name],
		prepare_content: (mime) => { state.content_type = mime; },
		write: (text) => { state.body = text; },
		status: (code, msg) => { state.status_code = code; state.status_msg = msg; }
	};
	return { http: h, state: state };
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
// validate — the same boundaries as util.lua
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

let failed = t.finish();
exit(0);
