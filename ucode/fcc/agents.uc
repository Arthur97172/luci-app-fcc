// luci-app-fcc — the agent registry, read from the single source of truth.
//
// root/usr/share/luci-app-fcc/agents.conf is shared by the shell backend, the
// UI and the tests. Format:
//   id|Friendly Name|launcher|default_install|approx_size_mb|min_ram_mb|probe

import * as paths from 'fcc.paths';
import * as validate from 'fcc.validate';

function to_num(v) {
	if (type(v) != "string")
		return 0;
	let t = trim(v);
	if (t == "")
		return 0;
	if (!match(t, /^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$/))
		return 0;
	let n = +t;
	return n != n ? 0 : n;
};

export function load() {
	let raw = paths.read_file(paths.AGENTS_CONF);
	let list = [];
	if (raw == null)
		return list;
	for (let line in split(raw, "\n")) {
		if (match(line, /^\s*#/) || match(line, /^\s*$/))
			continue;
		let fields = [];
		for (let part in split(line, "|"))
			push(fields, trim(part));
		let id = length(fields) >= 1 ? fields[0] : "";
		if (id == "" || !match(id, /^[a-z0-9]+$/))
			continue;
		let name = length(fields) >= 2 ? fields[1] : id;
		let launcher = length(fields) >= 3 ? fields[2] : ("fcc-" + id);
		push(list, {
			id: id,
			name: name,
			launcher: launcher,
			default: (length(fields) >= 4 && fields[3] == "1"),
			size_mb: length(fields) >= 5 ? to_num(fields[4]) : 0,
			min_ram_mb: length(fields) >= 6 ? to_num(fields[5]) : 0,
			probe: length(fields) >= 7 ? fields[6] : ""
		});
	}
	return list;
};

export function get(id) {
	if (validate.valid_agent(id) == null)
		return null;
	for (let a in load()) {
		if (a.id == id)
			return a;
	}
	return null;
};

export function exists(id) {
	return get(id) != null;
};
