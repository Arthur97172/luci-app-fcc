// luci-app-fcc — a tiny loopback HTTP/SSE upstream for tests/test_proxy.sh.
//
// The proxy is tested end to end against a real socket rather than a stubbed
// HTTP client: chunked framing, connection-close framing, header case and SSE
// early termination are exactly the things a fake client would hide. The
// server binds an ephemeral loopback port, writes the port to
// FCC_PROXY_SERVER_PORT_FILE, records the newest request as JSON in
// FCC_PROXY_SERVER_LOG and its raw body in FCC_PROXY_SERVER_BODY, then answers
// by path.

import * as fs from 'fs';
import * as socket from 'socket';

let portfile = getenv("FCC_PROXY_SERVER_PORT_FILE");
let logfile = getenv("FCC_PROXY_SERVER_LOG");
let bodyfile = getenv("FCC_PROXY_SERVER_BODY");

if (portfile == null || logfile == null || bodyfile == null) {
	printf("FCC_PROXY_SERVER_* variables are required\n");
	exit(1);
}

let count = 0;
let held = [];

function send_all(peer, text) {
	let off = 0;
	while (off < length(text)) {
		let n = peer.send(substr(text, off));
		if (n == null || n <= 0)
			return false;
		off += n;
	}
	return true;
};

function read_request(peer) {
	let all = "";
	while (true) {
		let at = index(all, "\r\n\r\n");
		if (at != -1)
			break;
		let part = peer.recv(65536);
		if (part == null || part == "")
			return null;
		all += part;
		if (length(all) > 65536)
			return null;
	}
	let head_end = index(all, "\r\n\r\n");
	let head = substr(all, 0, head_end);
	let body = substr(all, head_end + 4);
	let lines = split(head, "\r\n");
	if (length(lines) == 0)
		return null;
	let first = split(lines[0], " ");
	let method = length(first) > 0 && first[0] != null ? first[0] : "";
	let target = length(first) > 1 && first[1] != null ? first[1] : "";
	let headers = {};
	let cl = 0;
	for (let i = 1; i < length(lines); i++) {
		let p = index(lines[i], ":");
		if (p == -1)
			continue;
		let name = lc(trim(substr(lines[i], 0, p)));
		let value = trim(substr(lines[i], p + 1));
		headers[name] = value;
		if (name == "content-length" && match(value, /^[0-9]+$/))
			cl = +value;
	}
	while (length(body) < cl) {
		let part = peer.recv(65536);
		if (part == null || part == "")
			break;
		body += part;
	}
	if (length(body) > cl)
		body = substr(body, 0, cl);
	return { method: method, target: target, headers: headers, body: body };
};

function record(req) {
	count++;
	fs.writefile(bodyfile, req.body);
	let picked = {};
	for (let name in [ "host", "accept-encoding", "connection", "content-type",
	                   "accept", "origin", "referer", "x-custom", "cookie" ]) {
		if (req.headers[name] != null)
			picked[name] = req.headers[name];
	}
	fs.writefile(logfile, sprintf("%J", {
		count: count,
		method: req.method,
		target: req.target,
		headers: picked,
		body_len: length(req.body)
	}));
};

function close_peer(peer) {
	try {
		peer.close();
	}
	catch (e) {
	}
};

function respond(peer, status_line, headers, body) {
	let out = status_line + "\r\n";
	for (let h in headers)
		out += h + "\r\n";
	out += "\r\n";
	if (body != null)
		out += body;
	send_all(peer, out);
	close_peer(peer);
};

function handle(peer, req) {
	record(req);
	let q = index(req.target, "?");
	let path = q == -1 ? req.target : substr(req.target, 0, q);
	let is_head = req.method == "HEAD";
	let html = '<link href="/admin/static/app.css"><script src="/admin/static/app.js"></script>';

	switch (path) {
	case "/admin/html":
		respond(peer, "HTTP/1.1 200 OK",
			[ "Content-Type: text/html; charset=utf-8" ],
			is_head ? "" : html);
		return;

	case "/admin/html-lower":
		respond(peer, "HTTP/1.1 200 OK",
			[ "content-type: text/html; charset=utf-8" ],
			is_head ? "" : html);
		return;

	case "/admin/static/app.js":
		respond(peer, "HTTP/1.1 200 OK",
			[ "Content-Type: application/javascript" ],
			is_head ? "" : 'if (window.location.pathname === "/admin/code") { go(); }');
		return;

	case "/admin/json":
		respond(peer, "HTTP/1.1 200 OK",
			[ "Content-Type: application/json" ],
			is_head ? "" : '{"admin_url":"http://127.0.0.1:8082/admin","note":"see /admin/help"}');
		return;

	case "/admin/json-foreign":
		respond(peer, "HTTP/1.1 200 OK",
			[ "Content-Type: application/json" ],
			is_head ? "" : '{"admin_url":"http://192.168.5.3:8082/admin"}');
		return;

	case "/admin/redirect":
		respond(peer, "HTTP/1.1 307 Temporary Redirect",
			[ "Content-Type: text/html", "Location: /admin/" ], "");
		return;

	case "/admin/redirect-lower":
		respond(peer, "HTTP/1.1 307 Temporary Redirect",
			[ "content-type: text/html", "location: /admin/" ], "");
		return;

	case "/admin/redirect-external":
		respond(peer, "HTTP/1.1 307 Temporary Redirect",
			[ "Content-Type: text/html", "Location: https://example.com/admin/" ], "");
		return;

	case "/admin/chunked":
		send_all(peer, "HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n");
		send_all(peer, "5\r\nhel");
		sleep(15);
		send_all(peer, "lo\r\n");
		sleep(15);
		send_all(peer, "0\r\n\r\n");
		close_peer(peer);
		return;

	case "/admin/close":
		respond(peer, "HTTP/1.1 200 OK",
			[ "Content-Type: text/plain", "Connection: close" ], "closed-body");
		return;

	case "/admin/headers":
		respond(peer, "HTTP/1.1 200 OK",
			[ "Content-Type: text/html; charset=utf-8",
			  "Content-Length: 13",
			  "Connection: close",
			  "Keep-Alive: timeout=5",
			  "Proxy-Authenticate: Basic realm=\"fcc\"",
			  "X-Upstream: yes" ],
			"<html></html>");
		return;

	case "/admin/304":
		respond(peer, "HTTP/1.1 304 Not Modified",
			[ "Content-Type: text/html" ], "");
		return;

	case "/admin/204":
		respond(peer, "HTTP/1.1 204 No Content",
			[ "Content-Type: text/html" ], "");
		return;

	case "/admin/feed": {
		send_all(peer, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n");
		send_all(peer,
			"event: feed.ready\ndata: {\"sessions\":[]}\n\n" +
			"event: session.updated\ndata: {\"id\":\"x\"}\n\n");
		push(held, peer);
		return;
	}

	case "/admin/feed-split":
		send_all(peer, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n");
		send_all(peer, "event: feed.ready\n");
		sleep(30);
		send_all(peer, "data: {\"a\":1}\n");
		sleep(30);
		send_all(peer, "\n");
		sleep(30);
		send_all(peer, "event: session.updated\n\n");
		close_peer(peer);
		return;

	case "/admin/feed-partial":
		send_all(peer, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n");
		send_all(peer, "event: feed.ready\n");
		close_peer(peer);
		return;

	default:
		respond(peer, "HTTP/1.1 200 OK",
			[ "Content-Type: application/json" ],
			is_head ? "" : '{"ok":true}');
		return;
	}
};

let listener = socket.listen("127.0.0.1", 0);
if (listener == null) {
	printf("listen failed: %s\n", socket.error());
	exit(1);
}
let addr = listener.sockname();
fs.writefile(portfile, "" + addr.port);

while (true) {
	let ev = socket.poll(-1, listener);
	if (ev == null)
		continue;
	let peer = listener.accept();
	if (peer == null)
		continue;
	try {
		let req = read_request(peer);
		if (req != null)
			handle(peer, req);
		else
			close_peer(peer);
	}
	catch (e) {
		close_peer(peer);
	}
}
