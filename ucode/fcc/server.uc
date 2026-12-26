// luci-app-fcc — ucode side of server/service policy.
//
// The one-server rule, init.d calls, session cleanup and firewall changes live
// in server.sh and service.sh. This module only invokes those entries and
// decodes their JSON, so the controller never calls init.d, remote.sh,
// session.sh or firewall.sh directly.

import * as paths from 'fcc.paths';
import * as exec from 'fcc.exec';
import * as api from 'fcc.api';

function run_entry(name, args) {
	let path = paths.script(name);
	if (path == null || !paths.file_exists(path))
		return { error: "backend script not found: " + name };
	let r = exec.run_argv(path, args);
	return { output: r.output, code: r.code };
};

export function apply_service(enabled, port, bind) {
	return run_entry("service", [ "apply", enabled, "" + port, bind ]);
};

export function server_action(op) {
	return run_entry("server", [ op ]);
};

export function remote_mode(mode) {
	return run_entry("server", [ "remote-mode", mode ]);
};

export function remote_control(op) {
	return run_entry("server", [ "remote-control", op ]);
};

export function parse_json_output(r) {
	if (r == null || r.error != null)
		return null;
	let out = trim(r.output == null ? "" : r.output);
	if (out == "")
		return null;
	return api.decode(out);
};
