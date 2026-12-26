// luci-app-fcc — HTTP/API response helpers.
//
// All actions use the same envelope: a JSON body with Content-Type
// application/json, errors as HTTP 400 {"error":"..."}, and state-changing
// actions behind require_post(). The http object is passed in rather than
// imported so tests can drive handlers with a fake one.

import * as paths from 'fcc.paths';
import * as exec from 'fcc.exec';

function as_text(v) {
	if (v == null)
		return "";
	return type(v) == "string" ? v : ("" + v);
};

export function encode(value) {
	return sprintf("%J", value);
};

export function decode(text) {
	if (type(text) != "string" || text == "")
		return null;
	try {
		return json(text);
	}
	catch (e) {
		return null;
	}
};

export function json_out(http, value) {
	let body;
	if (value == null)
		body = "{}";
	else if (type(value) == "string")
		body = value;
	else
		body = sprintf("%J", value);
	try {
		http.prepare_content("application/json");
	}
	catch (e) {
	}
	http.write(body);
};

export function fail(http, msg) {
	try {
		http.status(400, "Bad Request");
	}
	catch (e) {
	}
	json_out(http, "{\"error\":" + sprintf("%J", as_text(msg)) + "}");
};

export function is_post(http) {
	let method = http.getenv("REQUEST_METHOD");
	if (method == null)
		method = "GET";
	return method == "POST";
};

export function require_post(http) {
	if (is_post(http))
		return true;
	fail(http, "this action requires POST");
	return false;
};

export function looks_like_json(text) {
	if (type(text) != "string")
		return false;
	let t = trim(text);
	if (t == "")
		return false;
	let first = substr(t, 0, 1);
	let last = substr(t, length(t) - 1, 1);
	if ((first != "{" && first != "[") || (last != "}" && last != "]"))
		return false;
	for (let i = 0; i < length(t); i++) {
		let o = ord(substr(t, i, 1));
		if (o == 0 || (o >= 1 && o <= 9) || (o >= 11 && o <= 31))
			return false;
	}
	return true;
};

export function script_json(script, args) {
	let path = paths.script(script);
	if (path == null || !paths.file_exists(path))
		return { output: null, error: "backend script not found: " + as_text(script) };
	let out = exec.run_argv(path, args).output;
	if (out == "")
		out = "{}";
	if (!looks_like_json(out)) {
		let snippet = substr(trim(out), 0, 300);
		return {
			output: null,
			error: "the backend script " + as_text(script) +
				".sh answered with something that is not JSON: " + snippet
		};
	}
	return { output: out, error: null };
};

export function relay(http, script, args) {
	let r = script_json(script, args);
	if (r.error != null) {
		fail(http, r.error);
		return false;
	}
	json_out(http, r.output);
	return true;
};

export function tail(path, n) {
	let bin = exec.which("tail");
	if (bin == null)
		return "";
	return exec.run_argv(bin, [ "-n", "" + n, path ]).output;
};

export function run(script, args) {
	let path = paths.script(script);
	if (path == null || !paths.file_exists(path))
		return { output: "", code: 127 };
	return exec.run_argv(path, args);
};
