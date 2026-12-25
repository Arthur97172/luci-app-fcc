// luci-app-fcc — exercises the ucode modules and runtime primitives outside
// LuCI. Run with `ucode -L ucode tests/ucode_driver.uc`; tests/test_ucode.sh
// feeds every ok/fail line into the shared shell harness.

import * as fs from 'fs';
import * as socket from 'socket';
import * as uloop from 'uloop';
import { make, uptime_secs } from './ucode_helpers.uc';

// stdin probe mode: the shell harness pipes a large body in and checks that
// fs.stdin reads it whole (LuCI's http.content() caps at 100 kB).
if (getenv("FCC_UCODE_STDIN_PROBE")) {
	let data = fs.stdin.read("all");
	printf("STDIN %d\n", length(data));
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

let failed = t.finish();
exit(0);
