// luci-app-fcc — minimal loopback-only HTTP/1.1 client for the Admin proxy.
//
// LuCI's Lua httpclient is gone with the Lua stack; ucode-socket has exactly
// the primitives this needs (connect, poll, send/recv with flags, close). The
// client deliberately speaks plain HTTP to loopback only: TLS is never used
// here, and a non-loopback host is refused before a socket is opened. It
// replays the behaviour the proxy depends on: lowercase response headers,
// Content-Length and chunked framing (chunked wins when both are present),
// connection-close bodies, and stopping an SSE response after the first
// complete event so a stream that never ends cannot hang a LuCI request.

import * as socket from 'socket';

const DEFAULT_TIMEOUT_MS = 60000;
const READ_CHUNK = 65536;

function now_ms() {
	let c = clock(true);
	return c[0] * 1000 + c[1] / 1000000;
};

function invalid(what) {
	return { error: what, kind: "invalid" };
};

function loopback_host(host) {
	return host == "127.0.0.1" || host == "::1" || host == "localhost";
};

function retryable_errno(e) {
	// Linux EAGAIN == EWOULDBLOCK == 11 and EINTR == 4.
	return e == 11 || e == 4;
};

function wait_ready(sock, flags, deadline, kind) {
	let remaining = deadline - now_ms();
	if (remaining <= 0)
		return { error: "Connection timed out", kind: "timeout" };
	let ms = remaining < 1 ? 1 : int(remaining);
	let ev = socket.poll(ms, [ sock, flags ]);
	if (ev == null)
		return { error: "Connection failed", kind: kind };
	return { revents: ev[0][1] };
};

function send_all(sock, data, deadline) {
	let off = 0;
	while (off < length(data)) {
		let ready = wait_ready(sock,
			socket.POLLOUT | socket.POLLERR | socket.POLLHUP,
			deadline, "send");
		if (ready.error != null)
			return ready;
		if (ready.revents == 0)
			continue;
		let n = sock.send(substr(data, off), socket.MSG_DONTWAIT);
		if (n == null) {
			let e = socket.error(true);
			if (retryable_errno(e))
				continue;
			return {
				error: e == 104 || e == 32 ? "Connection reset by peer" : "Connection failed",
				kind: "send"
			};
		}
		if (n <= 0)
			return { error: "Connection failed", kind: "send" };
		off += n;
	}
	return null;
};

function fill(io, deadline) {
	while (true) {
		let ready = wait_ready(io.sock,
			socket.POLLIN | socket.POLLERR | socket.POLLHUP,
			deadline, "recv");
		if (ready.error != null)
			return ready;
		if (ready.revents == 0)
			continue;
		let part = io.sock.recv(READ_CHUNK, socket.MSG_DONTWAIT);
		if (part == null) {
			let e = socket.error(true);
			if (retryable_errno(e))
				continue;
			return {
				error: e == 104 || e == 32 ? "Connection reset by peer" : "Connection failed",
				kind: "recv"
			};
		}
		if (part == "") {
			io.eof = true;
			return null;
		}
		io.raw += part;
		return null;
	}
};

function protocol_error(what) {
	return { error: what, kind: "protocol" };
};

function parse_headers(head) {
	let lines = split(head, "\r\n");
	if (length(lines) == 0)
		return { error: "invalid HTTP response from upstream" };
	let first = lines[0];
	let a = index(first, " ");
	if (a < 0)
		return protocol_error("invalid HTTP response from upstream");
	let ver = substr(first, 0, a);
	let rest = substr(first, a + 1);
	let b = index(rest, " ");
	let code_s = b < 0 ? rest : substr(rest, 0, b);
	let reason = b < 0 ? "" : substr(rest, b + 1);
	if (!match(ver, /^HTTP\/[0-9]+\.[0-9]+$/) ||
	    length(code_s) != 3 || !match(code_s, /^[0-9]+$/))
		return protocol_error("invalid HTTP response from upstream");
	let headers = {};
	for (let i = 1; i < length(lines); i++) {
		let line = lines[i];
		if (line == "")
			continue;
		let colon = index(line, ":");
		if (colon <= 0)
			return protocol_error("invalid HTTP response header");
		let name = lc(trim(substr(line, 0, colon)));
		let value = trim(substr(line, colon + 1));
		if (name == "")
			return protocol_error("invalid HTTP response header");
		if (headers[name] == null)
			headers[name] = value;
		else
			headers[name] += ", " + value;
	}
	return {
		status: +code_s,
		reason: reason,
		headers: headers
	};
};

function sse_stop(text) {
	let at = index(text, "\n\n");
	if (at >= 0)
		return substr(text, 0, at + 2);
	return null;
};

function read_chunked(io, deadline, sse) {
	let body = "";
	let chunks = [];
	while (true) {
		let line_end = index(io.raw, "\r\n");
		while (line_end < 0) {
			if (io.eof)
				return protocol_error("truncated chunked response");
			let err = fill(io, deadline);
			if (err != null)
				return err;
			line_end = index(io.raw, "\r\n");
		}
		let line = substr(io.raw, 0, line_end);
		io.raw = substr(io.raw, line_end + 2);
		let semi = index(line, ";");
		if (semi >= 0)
			line = substr(line, 0, semi);
		line = trim(line);
		if (line == "" || !match(line, /^[0-9A-Fa-f]+$/))
			return protocol_error("invalid chunk size");
		let size = +("0x" + line);
		if (size == 0) {
			// Consume trailers up to the terminating blank line.
			while (true) {
				let end = index(io.raw, "\r\n");
				while (end < 0 && !io.eof) {
					let err = fill(io, deadline);
					if (err != null)
						return err;
					end = index(io.raw, "\r\n");
				}
				if (end < 0)
					break;
				let trailer = substr(io.raw, 0, end);
				io.raw = substr(io.raw, end + 2);
				if (trailer == "")
					break;
			}
			return { body: body, chunks: chunks };
		}
		while (length(io.raw) < size + 2) {
			if (io.eof)
				return protocol_error("truncated chunked response");
			let err = fill(io, deadline);
			if (err != null)
				return err;
		}
		let data = substr(io.raw, 0, size);
		let crlf = substr(io.raw, size, 2);
		io.raw = substr(io.raw, size + 2);
		if (crlf != "\r\n")
			return protocol_error("invalid chunk terminator");
		push(chunks, data);
		body += data;
		if (sse) {
			let first = sse_stop(body);
			if (first != null)
				return { body: first, chunks: [ first ] };
		}
	}
};

function read_response(io, method, deadline) {
	let head_end = index(io.raw, "\r\n\r\n");
	while (head_end < 0) {
		if (io.eof)
			return protocol_error("invalid HTTP response from upstream");
		let err = fill(io, deadline);
		if (err != null)
			return err;
		head_end = index(io.raw, "\r\n\r\n");
	}
	let parsed = parse_headers(substr(io.raw, 0, head_end));
	if (parsed.error != null)
		return parsed;
	io.raw = substr(io.raw, head_end + 4);

	let result = {
		status: parsed.status,
		reason: parsed.reason,
		headers: parsed.headers,
		body: "",
		chunks: []
	};

	if (method == "HEAD" || parsed.status < 200 ||
	    parsed.status == 204 || parsed.status == 304)
		return result;

	let ct = parsed.headers["content-type"];
	let sse = ct != null && match(lc(ct), /^text\/event-stream([ \t]*;|$)/) != null;
	let te = parsed.headers["transfer-encoding"];
	let cl = parsed.headers["content-length"];

	if (te != null && index(lc(te), "chunked") >= 0) {
		let grouped = read_chunked(io, deadline, sse);
		if (grouped.error != null)
			return grouped;
		result.body = grouped.body;
		result.chunks = grouped.chunks;
		return result;
	}

	if (cl != null) {
		let text = trim(cl);
		if (!match(text, /^[0-9]+$/))
			return protocol_error("invalid Content-Length");
		let want = +text;
		while (length(io.raw) < want) {
			if (io.eof)
				return protocol_error("truncated response body");
			let err = fill(io, deadline);
			if (err != null)
				return err;
		}
		let data = substr(io.raw, 0, want);
		io.raw = substr(io.raw, want);
		if (sse) {
			let first = sse_stop(data);
			if (first != null)
				data = first;
		}
		result.body = data;
		result.chunks = length(data) > 0 ? [ data ] : [];
		return result;
	}

	// No framing header: the body runs until the upstream closes. For SSE the
	// first complete event is enough; waiting for the close would hang.
	if (sse) {
		while (true) {
			let first = sse_stop(io.raw);
			if (first != null) {
				result.body = first;
				result.chunks = [ first ];
				return result;
			}
			if (io.eof) {
				result.body = io.raw;
				result.chunks = length(io.raw) > 0 ? [ io.raw ] : [];
				return result;
			}
			let err = fill(io, deadline);
			if (err != null)
				return err;
		}
	}
	while (!io.eof) {
		let err = fill(io, deadline);
		if (err != null)
			return err;
	}
	result.body = io.raw;
	result.chunks = length(io.raw) > 0 ? [ io.raw ] : [];
	return result;
};

function build_request(method, path, host, port, headers, body) {
	let lines = [];
	let has_host = false;
	for (let key in headers) {
		let value = headers[key];
		if (type(value) != "string")
			return { error: "invalid header", kind: "invalid" };
		let lname = lc(key);
		if (lname == "content-length")
			continue;
		if (lname == "host")
			has_host = true;
		if (index(value, "\r") >= 0 || index(value, "\n") >= 0)
			return { error: "invalid header", kind: "invalid" };
		push(lines, key + ": " + value);
	}
	if (!has_host) {
		let authority = host == "::1" ? "[::1]:" + port : host + ":" + port;
		push(lines, "Host: " + authority);
	}
	if (body != null)
		push(lines, "Content-Length: " + length(body));
	let head = method + " " + path + " HTTP/1.1\r\n" +
		join("\r\n", lines) + "\r\n\r\n";
	return { text: head + (body != null ? body : "") };
};

export function request(opts) {
	if (opts == null || type(opts) != "object")
		return invalid("invalid request");

	let host = opts.host;
	let port = opts.port;
	if (type(host) != "string" || !loopback_host(host))
		return invalid("upstream host is not loopback");
	if (type(port) != "int" || port < 1 || port > 65535)
		return invalid("invalid upstream port");

	let method = opts.method == null ? "GET" : opts.method;
	if (type(method) != "string" || !match(method, /^[A-Z]+$/))
		return invalid("invalid HTTP method");

	let path = opts.path == null ? "/" : opts.path;
	if (type(path) != "string" || index(path, "/") != 0 ||
	    index(path, "\r") >= 0 || index(path, "\n") >= 0 ||
	    index(path, " ") >= 0)
		return invalid("invalid request path");

	let headers = opts.headers == null ? {} : opts.headers;
	if (type(headers) != "object")
		return invalid("invalid request headers");
	for (let key in headers) {
		if (type(key) != "string" ||
		    !match(key, /^[A-Za-z0-9-]+$/))
			return invalid("invalid header name");
	}

	let body = opts.body;
	if (body != null && type(body) != "string")
		return invalid("invalid request body");

	let timeout = opts.timeout == null ? DEFAULT_TIMEOUT_MS : opts.timeout;
	if (type(timeout) != "int" || timeout <= 0)
		return invalid("invalid timeout");

	let built = build_request(method, path, host, port, headers, body);
	if (built.error != null)
		return built;

	let deadline = now_ms() + timeout;
	let sock = socket.connect(host, port, null, timeout);
	if (sock == null) {
		let e = socket.error(true);
		let msg = lc(socket.error() || "");
		if (e == 111 || index(msg, "refused") >= 0)
			return { error: "Connection refused", kind: "refused" };
		if (e == 110 || index(msg, "timed out") >= 0)
			return { error: "Connection timed out", kind: "timeout" };
		return { error: "Connection failed", kind: "connect" };
	}

	let result = null;
	let sent = send_all(sock, built.text, deadline);
	if (sent != null) {
		result = sent;
	}
	else {
		let io = { sock: sock, raw: "", eof: false };
		result = read_response(io, method, deadline);
	}
	try {
		sock.close();
	}
	catch (e) {
	}
	return result;
};
