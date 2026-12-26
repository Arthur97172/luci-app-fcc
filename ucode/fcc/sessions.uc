// luci-app-fcc — session backend helpers shared by the controller actions.
//
// session.sh owns tmux and the session lifecycle; these helpers only shape its
// argv, decode its JSON and decide the dsh bind-address hint.

import * as api from 'fcc.api';
import * as paths from 'fcc.paths';
import * as validate from 'fcc.validate';
import * as config from 'fcc.config';

export function close_target(target) {
	let out = api.run("session", [ "close-target", target ]);
	let d = api.decode(trim(out.output));
	if (type(d) == "object") {
		let n = validate.valid_int(d.closed, null, null);
		return n != null ? n : 0;
	}
	return 0;
};

export function console_runtime(c) {
	let r = config.remote_settings(c);
	return {
		host: r.host,
		user: r.user,
		workdir: r.workdir,
		workdir_enabled: r.workdir_enabled,
		fcc_root: paths.fcc_root()
	};
};

export function pane_bind_hint(http) {
	let candidates = [ http.getenv("SERVER_ADDR"), http.formvalue("host") ];
	for (let c in candidates) {
		if (c == null)
			continue;
		let h = validate.valid_host(c);
		if (h != null &&
		    match(h, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) &&
		    !match(h, /^127\./))
			return h;
	}
	return null;
};
