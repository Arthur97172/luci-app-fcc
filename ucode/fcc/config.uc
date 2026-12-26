// luci-app-fcc — fcc.main configuration data.
//
// UCI access stays in ucode; the policy of how a saved value takes effect belongs
// to service.sh. Defaults here match the shipped /etc/config/fcc file.

import * as paths from 'fcc.paths';
import * as validate from 'fcc.validate';

export const LOG_LEVELS = [ "debug", "info", "warning", "error", "critical" ];

export function log_level_valid(level) {
	if (type(level) != "string")
		return false;
	for (let x in LOG_LEVELS)
		if (x == level)
			return true;
	return false;
};

function get(c, opt) {
	if (c == null)
		return null;
	try {
		return c.get("fcc", "main", opt);
	}
	catch (e) {
		return null;
	}
};

function as_text(v) {
	if (v == null)
		return "";
	return type(v) == "string" ? v : ("" + v);
};

function port_value(raw) {
	let n = validate.valid_int(raw, null, null);
	return n != null ? n : 8082;
};

export function read(c) {
	let g = (opt, def) => {
		let v = get(c, opt);
		return (v == null || v == "") ? def : v;
	};
	return {
		enabled: g("enabled", "1"),
		install_path: g("install_path", "/opt"),
		backup_path: paths.backup_dir(),
		port: port_value(g("port", "8082")),
		bind: g("bind", "127.0.0.1"),
		auto_start: g("auto_start", "1"),
		log_level: g("log_level", "info")
	};
};

export function current_install_path(c) {
	return get(c, "install_path");
};

export function save(c, values, newbackup) {
	let oldpath = get(c, "install_path");
	let path_changed = (oldpath != values.install_path);
	c.set("fcc", "main", "install_path", values.install_path);
	if (newbackup != null && newbackup != "")
		c.set("fcc", "main", "backup_path", newbackup);
	c.set("fcc", "main", "port", as_text(values.port));
	c.set("fcc", "main", "bind", values.bind);
	c.set("fcc", "main", "log_level", values.log_level);
	c.set("fcc", "main", "enabled", values.enabled);
	c.set("fcc", "main", "auto_start", values.auto_start);
	c.commit("fcc");
	return path_changed;
};

export function remote_settings(c) {
	return {
		host: as_text(get(c, "remote_host")),
		user: as_text(get(c, "remote_user")),
		workdir_enabled: get(c, "remote_workdir_enabled") == "1",
		workdir: as_text(get(c, "remote_workdir"))
	};
};

export function control_target(c) {
	return get(c, "control_target") == "lan" ? "lan" : "local";
};

export function set_control_target(c, target) {
	c.set("fcc", "main", "control_target", target);
	c.commit("fcc");
};

export function save_remote(c, v, host_changed) {
	c.set("fcc", "main", "remote_host", v.host);
	c.set("fcc", "main", "remote_user", v.user);
	c.set("fcc", "main", "remote_ssh_port", as_text(v.ssh_port));
	c.set("fcc", "main", "remote_admin_port", as_text(v.admin_port));
	c.set("fcc", "main", "remote_platform", v.platform);
	c.set("fcc", "main", "remote_service", v.service);
	c.set("fcc", "main", "remote_workdir_enabled", v.workdir_enabled ? "1" : "0");
	c.set("fcc", "main", "remote_workdir", v.workdir);
	if (host_changed)
		c.set("fcc", "main", "remote_fingerprint", "");
	c.commit("fcc");
};
