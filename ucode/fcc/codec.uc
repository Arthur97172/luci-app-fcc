// luci-app-fcc — byte codecs for the terminal transport.
//
// Terminal payloads are arbitrary bytes: ESC sequences, partial UTF-8 and NUL.
// They travel as base64, and keystrokes are decoded back to bytes and encoded
// as space-separated lowercase hex for `tmux send-keys -H`.

const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

export function base64_encode(data) {
	if (type(data) != "string")
		return "";
	// ucode's built-in encoder is linear and operates on bytes. Building the
	// result three bytes at a time with string appends is quadratic in a
	// multi-megabyte scrollback poll and stalls the CGI for minutes.
	return b64enc(data);
};

export function base64_decode(s) {
	if (type(s) != "string")
		return null;
	if (length(s) > 1048576)
		return null;
	if (match(s, /[^A-Za-z0-9+\/=\n\r]/))
		return null;
	let clean = "";
	for (let i = 0; i < length(s); i++) {
		let ch = substr(s, i, 1);
		if (ch != "\n" && ch != "\r")
			clean += ch;
	}
	if (clean == "")
		return "";
	let eq = index(clean, "=");
	if (eq != -1) {
		let data = substr(clean, 0, eq);
		let tail = substr(clean, eq);
		if (data == "")
			return null;
		if (!match(tail, /^=+$/))
			return null;
		if (length(tail) > 2)
			return null;
		if (length(clean) % 4 != 0)
			return null;
		if (length(data) % 4 != 4 - length(tail))
			return null;
	}
	else if (length(clean) % 4 == 1) {
		return null;
	}

	let out = "";
	let buf = 0;
	let bits = 0;
	for (let i = 0; i < length(clean); i++) {
		let ch = substr(clean, i, 1);
		if (ch == "=")
			break;
		let v = index(B64, ch);
		if (v == -1)
			return null;
		buf = buf * 64 + v;
		bits += 6;
		if (bits >= 8) {
			bits -= 8;
			out += chr((buf >> bits) & 255);
			buf = buf & ((1 << bits) - 1);
		}
	}
	return out;
};

export function bytes_to_hex(data) {
	if (type(data) != "string")
		return "";
	let out = [];
	for (let i = 0; i < length(data); i++)
		push(out, sprintf("%02x", ord(substr(data, i, 1))));
	return join(" ", out);
};
