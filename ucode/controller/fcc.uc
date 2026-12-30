// luci-app-fcc — LuCI controller in ucode.
//
// Four pages, one JSON API. Every action validates its input with
// fcc.validate, keeps the same request parameters/defaults/error strings as the
// Lua controller it replaces, and calls the shell backend through an explicit
// argv. State-changing actions require POST.

import * as api from 'fcc.api';
import * as paths from 'fcc.paths';
import * as validate from 'fcc.validate';
import * as agents from 'fcc.agents';
import * as jobs from 'fcc.jobs';
import * as codec from 'fcc.codec';
import * as config from 'fcc.config';
import * as sessions from 'fcc.sessions';
import * as server from 'fcc.server';
import * as proxy from 'fcc.proxy';

function as_text(v) {
	if (v == null)
		return "";
	return type(v) == "string" ? v : ("" + v);
};

function form_text(http, name, fallback) {
	let v = http.formvalue(name);
	if (v == null)
		return fallback != null ? fallback : "";
	return as_text(v);
};

function json_out(http, value) {
	api.json_out(http, value);
};

function fail(http, msg) {
	api.fail(http, msg);
};

function ok_out(http) {
	api.json_out(http, { ok: true });
};

function script_error(name, text) {
	let snippet = substr(trim(as_text(text)), 0, 300);
	return "the backend script " + name + ".sh answered with something that is not JSON: " + snippet;
};

function relay_entry(http, r, script_name) {
	if (r.error != null) {
		fail(http, r.error);
		return false;
	}
	let out = as_text(r.output);
	let body = out == "" ? "{}" : out;
	if (!api.looks_like_json(body)) {
		fail(http, script_error(script_name, out));
		return false;
	}
	json_out(http, body);
	return true;
};

// ---------------------------------------------------------------------------
// URLs, page rendering and the fast-transport cookie
// ---------------------------------------------------------------------------

function term_path(api_url) {
	let idx = index(api_url, "/luci/");
	if (idx > 0)
		return substr(api_url, 0, idx) + "/fcc-term";
	return "";
};

function page_urls(env) {
	let d = env.dispatcher;
	let api_url = "/admin/services/fcc/api";
	let popout_url = "/admin/services/fcc/popout";
	let admin_url = "/admin/services/fcc/adminproxy";
	if (d != null && type(d.build_url) == "function") {
		try { let u = d.build_url("admin", "services", "fcc", "api"); if (u != null) api_url = u; }
		catch (e) {}
		try { let u = d.build_url("admin", "services", "fcc", "popout"); if (u != null) popout_url = u; }
		catch (e) {}
		try { let u = d.build_url("admin", "services", "fcc", "adminproxy"); if (u != null) admin_url = u; }
		catch (e) {}
	}
	return {
		api: api_url,
		term: term_path(api_url),
		popout: popout_url,
		admin: admin_url
	};
};

function publish_term_cookie(http, term) {
	if (term == "")
		return;
	let sid = null;
	if (type(http.getcookie) == "function") {
		sid = http.getcookie("sysauth_https");
		if (sid == null)
			sid = http.getcookie("sysauth_http");
	}
	if (sid == null || type(sid) != "string" || !match(sid, /^[0-9A-Fa-f]+$/))
		return;
	let secure = (http.getenv("HTTPS") == "on") ? "; secure" : "";
	http.header("Set-Cookie", "fcc_term=" + sid + "; path=" + term +
		"; HttpOnly; SameSite=strict" + secure);
};

function page_scope(env, name) {
	let u = page_urls(env);
	let lang = "en";
	if (env.dispatcher != null && env.dispatcher.lang != null)
		lang = env.dispatcher.lang;
	return {
		v: paths.asset_version(),
		fcc_api: u.api,
		fcc_term: u.term,
		fcc_popout: u.popout,
		fcc_admin: u.admin,
		lang: lang,
		session: name
	};
};

function host_env() {
	return { http: http, dispatcher: dispatcher, include: include };
};

function action_page(page) {
	let env = host_env();
	let http = env.http;
	let scope = page_scope(env, "");
	if (page == "popout") {
		if (validate.valid_session(http.formvalue("session")) == null) {
			http.status(400, "Bad Request");
			http.prepare_content("text/plain");
			http.write("unknown session\n");
			return false;
		}
		scope.session = validate.valid_session(http.formvalue("session"));
	}
	if (page == "console" || page == "popout")
		publish_term_cookie(http, scope.fcc_term);
	env.include("fcc/" + page, scope);
	return true;
};

function action_console() {
	return action_page("console");
};

function action_config() {
	return action_page("config");
};

function action_info() {
	return action_page("info");
};

function action_install() {
	return action_page("install");
};

function action_popout() {
	return action_page("popout");
};

function action_adminproxy() {
	let env = host_env();
	return proxy.serve(env.http);
};

// ---------------------------------------------------------------------------
// Monitor
// ---------------------------------------------------------------------------

function act_status(env, http) {
	api.relay(http, "status", []);
};

function act_status_refresh(env, http) {
	if (!api.require_post(http))
		return;
	api.relay(http, "status", [ "--refresh-versions" ]);
};

function act_doctor(env, http) {
	let argv = [ "--json" ];
	let want = http.formvalue("agent");
	if (want != null && want != "") {
		let id = validate.valid_agent(want);
		if (id == null || !agents.exists(id)) {
			fail(http, "unknown agent");
			return;
		}
		argv = [ "--json", "--agents", id ];
	}
	api.relay(http, "doctor", argv);
};

function act_update_check(env, http) {
	api.relay(http, "update", [ "check" ]);
};

function act_log(env, http) {
	jobs.act_log(http);
};

function act_job(env, http) {
	jobs.act_job(http);
};

// ---------------------------------------------------------------------------
// Agents
// ---------------------------------------------------------------------------

function relay_agents(http, args) {
	let out = trim(as_text(api.run("remote", args).output));
	let d = api.decode(out);
	if (type(d) != "object") {
		json_out(http, {
			ok: false,
			target: "lan",
			reason: "unreadable",
			error: substr(out, 0, 300)
		});
		return;
	}
	if (d.ok != true) {
		json_out(http, {
			ok: false,
			target: "lan",
			reason: d.reason != null ? d.reason : "unreadable",
			error: d.error != null ? d.error : ""
		});
		return;
	}
	let list = type(d.agents) == "object" ? d.agents : {};
	if (length(list) == 0 && type(d.status) == "object" && type(d.status.agents) == "object")
		list = d.status.agents;
	let srv = null;
	if (type(d.server) == "object")
		srv = d.server;
	else if (type(d.status) == "object" && type(d.status.server) == "object")
		srv = d.status.server;
	json_out(http, {
		ok: true,
		target: "lan",
		host: d.host != null ? d.host : "",
		agents: list,
		server: srv
	});
};

function act_agents(env, http) {
	let c = paths.uci_cursor();
	let target = config.control_target(c);
	if (target == "local") {
		let out = trim(as_text(api.run("agent", [ "list" ]).output));
		if (!api.looks_like_json(out))
			out = "{}";
		json_out(http, "{\"ok\":true,\"target\":\"local\",\"agents\":" + out + "}");
		return;
	}
	if (http.formvalue("state") == "1")
		relay_agents(http, [ "agents", "state" ]);
	else
		relay_agents(http, [ "agents" ]);
};

function act_agent_versions(env, http) {
	if (!api.require_post(http))
		return;
	let target = config.control_target(paths.uci_cursor());
	if (target == "lan") {
		relay_agents(http, [ "agents", "--refresh" ]);
		return;
	}
	api.relay(http, "agent", [ "versions", "--refresh" ]);
};

// ---------------------------------------------------------------------------
// Runtime lifecycle jobs
// ---------------------------------------------------------------------------

function act_install_runtime(env, http) {
	if (!api.require_post(http))
		return;
	let argv = [ "install", "runtime", "--all-agents" ];
	let want = http.formvalue("agent");
	if (want != null && want != "") {
		let id = validate.valid_agent(want);
		if (id == null || !agents.exists(id)) {
			fail(http, "unknown agent");
			return;
		}
		argv = [ "install", "runtime", "--agents", id ];
	}
	jobs.start_job(http, argv, "fcc-runtime.log", "install");
};

function act_reinstall_runtime(env, http) {
	if (!api.require_post(http))
		return;
	jobs.start_job(http, [ "install", "reinstall" ], "fcc-runtime.log", "install");
};

function act_uninstall_runtime(env, http) {
	if (!api.require_post(http))
		return;
	let purge = (http.formvalue("purge") == "1");
	let argv = [ "install", "uninstall" ];
	if (purge)
		push(argv, "--purge");
	jobs.start_job(http, argv, "fcc-runtime.log", "install");
};

function act_update_runtime(env, http) {
	if (!api.require_post(http))
		return;
	jobs.start_job(http, [ "update", "runtime" ], "fcc-update.log", "update");
};

function act_update_luci(env, http) {
	if (!api.require_post(http))
		return;
	let mode = http.formvalue("mode");
	let argv = [ "update", "luci" ];
	if (mode != null && mode != "") {
		if (mode != "install" && mode != "reinstall") {
			fail(http, "invalid update mode");
			return;
		}
		push(argv, mode);
		if (mode == "reinstall" && http.formvalue("allow_downgrade") == "1")
			push(argv, "1");
	}
	jobs.start_job(http, argv, "fcc-update.log", "update");
};

// ---------------------------------------------------------------------------
// Server control (policy lives in server.sh)
// ---------------------------------------------------------------------------

function is_server_op(op) {
	if (type(op) != "string")
		return false;
	return op == "start" || op == "stop" || op == "restart" ||
		op == "enable" || op == "disable" || op == "reload";
};

function act_server(env, http) {
	if (!api.require_post(http))
		return;
	let op = http.formvalue("op");
	if (!is_server_op(op)) {
		fail(http, "invalid operation");
		return;
	}
	if (op == "start" || op == "restart" || op == "reload") {
		let c = paths.uci_cursor();
		if (c != null)
			config.set_control_target(c, "local");
	}
	relay_entry(http, server.server_action(op), "server");
};

// ---------------------------------------------------------------------------
// Remote target configuration
// ---------------------------------------------------------------------------

function act_remote_get(env, http) {
	api.relay(http, "remote", [ "status" ]);
};

function cget(c, opt) {
	if (c == null)
		return null;
	try {
		return c.get("fcc", "main", opt);
	}
	catch (e) {
		return null;
	}
};

function act_remote_set(env, http) {
	if (!api.require_post(http))
		return;
	let c = paths.uci_cursor();
	if (c == null) {
		fail(http, "configuration is unavailable");
		return;
	}

	let host = trim(form_text(http, "host", ""));
	if (host != "") {
		host = validate.valid_remote_host(host);
		if (host == null) {
			fail(http, "invalid remote address");
			return;
		}
	}

	let user = trim(form_text(http, "user", ""));
	if (user != "") {
		user = validate.valid_remote_user(user);
		if (user == null) {
			fail(http, "invalid remote user");
			return;
		}
	}

	let sport = validate.valid_int(form_text(http, "ssh_port", "22"), 1, 65535);
	if (sport == null) {
		fail(http, "invalid SSH port");
		return;
	}

	let aport = validate.valid_int(form_text(http, "admin_port", "8082"), 1, 65535);
	if (aport == null) {
		fail(http, "invalid Admin port");
		return;
	}

	let platform = validate.valid_remote_platform(form_text(http, "platform", "linux"));
	if (platform == null) {
		fail(http, "invalid platform");
		return;
	}

	let service = validate.valid_remote_service(form_text(http, "service", "fcc"));
	if (service == null) {
		fail(http, "invalid service name");
		return;
	}

	let wd_enabled = (http.formvalue("workdir_enabled") == "1");
	let workdir = trim(form_text(http, "workdir", ""));
	let workdir_reset = false;
	if (workdir != "") {
		let valid = validate.valid_remote_workdir(workdir, platform);
		if (valid != null) {
			workdir = valid;
		}
		else if (wd_enabled) {
			fail(http, "invalid working directory");
			return;
		}
		else {
			workdir = "";
			workdir_reset = true;
		}
	}
	if (wd_enabled && workdir == "") {
		fail(http, "a working directory is required");
		return;
	}

	let service_reset = false;
	if (validate.service_is_a_platform_name(service)) {
		service = "fcc";
		service_reset = true;
	}

	let old_host = as_text(cget(c, "remote_host"));
	let old_user = as_text(cget(c, "remote_user"));
	let old_sport = as_text(cget(c, "remote_ssh_port"));
	if (old_sport == "")
		old_sport = "22";
	let old_aport = as_text(cget(c, "remote_admin_port"));
	if (old_aport == "")
		old_aport = "8082";

	let host_changed = (old_host != host) || (old_sport != as_text(sport));
	let changed = host_changed || (old_user != user) || (old_aport != as_text(aport));

	config.save_remote(c, {
		host: host,
		user: user,
		ssh_port: sport,
		admin_port: aport,
		platform: platform,
		service: service,
		workdir_enabled: wd_enabled,
		workdir: workdir
	}, host_changed);

	if (host_changed)
		api.run("remote", [ "forget" ]);
	else if (changed)
		api.run("remote", [ "tunnel-stop" ]);

	json_out(http, {
		ok: true,
		changed: changed,
		trust_reset: host_changed,
		service_reset: service_reset,
		workdir_reset: workdir_reset
	});
};

function act_remote_mode(env, http) {
	if (!api.require_post(http))
		return;
	let c = paths.uci_cursor();
	if (c == null) {
		fail(http, "configuration is unavailable");
		return;
	}
	let mode = http.formvalue("mode");
	if (mode != "local" && mode != "lan") {
		fail(http, "invalid control target");
		return;
	}
	config.set_control_target(c, mode);
	relay_entry(http, server.remote_mode(mode), "server");
};

function act_remote_keygen(env, http) {
	if (!api.require_post(http))
		return;
	api.relay(http, "remote", [ "keygen" ]);
};

function act_remote_trust(env, http) {
	if (!api.require_post(http))
		return;
	let fp = validate.valid_fingerprint(form_text(http, "fingerprint", ""));
	if (fp == null) {
		fail(http, "invalid fingerprint");
		return;
	}
	let out = api.run("remote", [ "trust", fp ]).output;
	let first = "";
	let nl = index(out, "\n");
	first = nl == -1 ? out : substr(out, 0, nl);
	let d = api.decode(first);
	let trusted = false;
	if (type(d) == "object" && d.ok == true) {
		let stored = validate.valid_fingerprint(d.fingerprint);
		if (stored != null) {
			let c = paths.uci_cursor();
			if (c == null) {
				fail(http, "configuration is unavailable");
				return;
			}
			c.set("fcc", "main", "remote_fingerprint", stored);
			c.commit("fcc");
			trusted = true;
		}
	}
	if (!trusted && trim(out) == "") {
		fail(http, "could not trust the remote host key");
		return;
	}
	let t = trim(out);
	json_out(http, t != "" ? t : "{}");
};

function act_remote_forget(env, http) {
	if (!api.require_post(http))
		return;
	let c = paths.uci_cursor();
	if (c != null) {
		c.set("fcc", "main", "remote_fingerprint", "");
		c.commit("fcc");
	}
	api.relay(http, "remote", [ "forget" ]);
};

function act_remote_test(env, http) {
	if (!api.require_post(http))
		return;
	api.relay(http, "remote", [ "test" ]);
};

function is_remote_op(op) {
	return type(op) == "string" && (op == "start" || op == "stop" || op == "restart");
};

function act_remote_control(env, http) {
	if (!api.require_post(http))
		return;
	let op = http.formvalue("op");
	if (!is_remote_op(op)) {
		fail(http, "invalid operation");
		return;
	}
	let r = server.remote_control(op);
	if (r.error != null) {
		fail(http, r.error);
		return;
	}
	let out = as_text(r.output);
	if (r.code == 127 && trim(out) == "") {
		fail(http, "backend script not found: remote");
		return;
	}
	let body = out == "" ? "{}" : out;
	if (!api.looks_like_json(body)) {
		fail(http, script_error("remote", out));
		return;
	}
	json_out(http, out == "" ? body : out);
};

function act_remote_running(env, http) {
	api.relay(http, "remote", [ "running" ]);
};

function act_remote_helper(env, http) {
	api.relay(http, "remote", [ "helper" ]);
};

// ---------------------------------------------------------------------------
// Console and session actions
// ---------------------------------------------------------------------------

function act_sessions(env, http) {
	api.relay(http, "session", [ "list" ]);
};

function act_console_target(env, http) {
	let c = paths.uci_cursor();
	let target = config.control_target(c);
	let r = sessions.console_runtime(c);
	json_out(http, {
		target: target,
		host: r.host,
		user: r.user,
		workdir_enabled: r.workdir_enabled,
		workdir: r.workdir,
		fcc_root: r.fcc_root
	});
};

function act_console(env, http) {
	let c = paths.uci_cursor();
	let target = config.control_target(c);
	if (target == "local") {
		let raw = as_text(api.run("agent", [ "list" ]).output);
		let out = api.looks_like_json(raw) ? trim(raw) : "{}";
		json_out(http, "{\"ok\":true,\"target\":\"local\",\"fcc_root\":" +
			sprintf("%J", paths.fcc_root()) + ",\"agents\":" + out + "}");
		return;
	}
	let out = trim(as_text(api.run("remote", [ "console" ]).output));
	let d = api.decode(out);
	let rt = sessions.console_runtime(c);
	if (type(d) != "object") {
		json_out(http, {
			ok: false,
			target: "lan",
			host: rt.host,
			user: rt.user,
			workdir_enabled: rt.workdir_enabled,
			workdir: rt.workdir,
			fcc_root: rt.fcc_root,
			reason: "unreadable",
			error: substr(out, 0, 300)
		});
		return;
	}
	if (d.ok != true) {
		json_out(http, {
			ok: false,
			target: "lan",
			host: rt.host,
			user: rt.user,
			workdir_enabled: rt.workdir_enabled,
			workdir: rt.workdir,
			fcc_root: rt.fcc_root,
			reason: d.reason != null ? d.reason : "unreadable",
			error: d.error != null ? d.error : ""
		});
		return;
	}
	let status = type(d.status) == "object" ? d.status : {};
	let srv = type(status.server) == "object" ? status.server : {};
	let running = (srv.running == true);
	let list = type(status.agents) == "object" ? status.agents : {};
	json_out(http, {
		ok: true,
		target: "lan",
		host: d.host != null ? d.host : "",
		user: rt.user,
		workdir_enabled: rt.workdir_enabled,
		workdir: rt.workdir,
		fcc_root: rt.fcc_root,
		running: running,
		agents: list
	});
};

function act_session_create(env, http) {
	if (!api.require_post(http))
		return;
	let id = validate.valid_agent(http.formvalue("agent"));
	if (id == null || !agents.exists(id)) {
		fail(http, "unknown agent");
		return;
	}
	let cols = validate.valid_int(form_text(http, "cols", "80"), 20, 500);
	if (cols == null)
		cols = 80;
	let rows = validate.valid_int(form_text(http, "rows", "24"), 5, 300);
	if (rows == null)
		rows = 24;
	let argv = [ "create", id, as_text(cols), as_text(rows) ];
	if (id == "dsh") {
		let bind = sessions.pane_bind_hint(http);
		if (bind != null)
			push(argv, bind);
	}
	let r = api.run("session", argv);
	if (r.code != 0) {
		let text = trim(as_text(r.output));
		let d = api.looks_like_json(text) ? api.decode(text) : null;
		if (type(d) == "object" && d.ok == false && d.reason != null) {
			json_out(http, text);
			return;
		}
		fail(http, text != "" ? text : "could not create the session");
		return;
	}
	json_out(http, as_text(r.output));
};

function act_session_output(env, http) {
	let name = validate.valid_session(http.formvalue("name"));
	if (name == null) {
		fail(http, "invalid session");
		return;
	}
	let offset = validate.valid_int(form_text(http, "offset", "0"), 0, 1099511627776);
	if (offset == null)
		offset = 0;
	let wait = validate.valid_int(form_text(http, "wait", "0"), 0, 25);
	if (wait == null)
		wait = 0;
	let r = api.run("session", [ "output", name, as_text(offset), as_text(wait) ]);
	if (r.code != 0) {
		fail(http, "session not found");
		return;
	}
	let out = as_text(r.output);
	let nl = index(out, "\n");
	if (nl == -1) {
		fail(http, "malformed session output");
		return;
	}
	let header = substr(out, 0, nl);
	let body = substr(out, nl + 1);
	let h = api.decode(header);
	if (type(h) != "object")
		h = { name: name, offset: offset, reset: false, alive: true, eof: false };
	h.data = codec.base64_encode(body);
	json_out(http, h);
};

function act_session_input(env, http) {
	if (!api.require_post(http))
		return;
	let name = validate.valid_session(http.formvalue("name"));
	if (name == null) {
		fail(http, "invalid session");
		return;
	}
	let raw = codec.base64_decode(form_text(http, "data", ""));
	if (raw == null) {
		fail(http, "invalid input encoding");
		return;
	}
	if (raw == "")
		return ok_out(http);
	let hex = codec.bytes_to_hex(raw);
	let r = api.run("session", [ "input", name, hex ]);
	if (r.code != 0) {
		let text = trim(as_text(r.output));
		fail(http, text != "" ? text : "session not found");
		return;
	}
	ok_out(http);
};

function act_session_resize(env, http) {
	if (!api.require_post(http))
		return;
	let name = validate.valid_session(http.formvalue("name"));
	if (name == null) {
		fail(http, "invalid session");
		return;
	}
	let cols = validate.valid_int(http.formvalue("cols"), 20, 500);
	let rows = validate.valid_int(http.formvalue("rows"), 5, 300);
	if (cols == null || rows == null) {
		fail(http, "invalid size");
		return;
	}
	let r = api.run("session", [ "resize", name, as_text(cols), as_text(rows) ]);
	if (r.code != 0) {
		fail(http, "could not resize the session");
		return;
	}
	ok_out(http);
};

function act_session_capture(env, http) {
	let name = validate.valid_session(http.formvalue("name"));
	if (name == null) {
		fail(http, "invalid session");
		return;
	}
	let r = api.run("session", [ "capture", name ]);
	if (r.code != 0) {
		fail(http, "session not found");
		return;
	}
	let out = as_text(r.output);
	let nl = index(out, "\n");
	if (nl == -1) {
		fail(http, "malformed session capture");
		return;
	}
	let h = api.decode(substr(out, 0, nl));
	if (type(h) != "object")
		h = { name: name };
	h.name = name;
	h.data = codec.base64_encode(substr(out, nl + 1));
	json_out(http, h);
};

function act_session_close(env, http) {
	if (!api.require_post(http))
		return;
	let name = validate.valid_session(http.formvalue("name"));
	if (name == null) {
		fail(http, "invalid session");
		return;
	}
	let r = api.run("session", [ "close", name ]);
	json_out(http, { ok: r.code == 0 });
};

function act_session_cleanup(env, http) {
	if (!api.require_post(http))
		return;
	let r = api.run("session", [ "cleanup" ]);
	json_out(http, { ok: r.code == 0 });
};

function act_session_close_all(env, http) {
	if (!api.require_post(http))
		return;
	api.relay(http, "session", [ "close-all" ]);
};

function act_session_close_later(env, http) {
	if (!api.require_post(http))
		return;
	let name = validate.valid_session(http.formvalue("name"));
	if (name == null) {
		fail(http, "invalid session");
		return;
	}
	let grace = validate.valid_int(form_text(http, "grace", "8"), 0, 120);
	if (grace == null)
		grace = 8;
	let r = api.run("session", [ "close-later", name, as_text(grace) ]);
	if (r.code != 0) {
		fail(http, "session not found");
		return;
	}
	ok_out(http);
};

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

function act_config_get(env, http) {
	let c = paths.uci_cursor();
	json_out(http, {
		config: config.read(c),
		fcc_root: paths.fcc_root(),
		runtime_installed: paths.runtime_installed(),
		luci_version: paths.luci_version()
	});
};

function act_config_set(env, http) {
	if (!api.require_post(http))
		return;
	let c = paths.uci_cursor();
	if (c == null) {
		fail(http, "configuration is unavailable");
		return;
	}
	let newpath = validate.valid_install_path(form_text(http, "install_path", ""));
	if (newpath == null) {
		fail(http, "invalid install path");
		return;
	}
	let bp_raw = http.formvalue("backup_path");
	let newbackup = null;
	if (bp_raw != null) {
		newbackup = validate.valid_backup_path(bp_raw);
		if (newbackup == null) {
			fail(http, "invalid backup path");
			return;
		}
	}
	let port = validate.valid_int(form_text(http, "port", "8082"), 1, 65535);
	if (port == null) {
		fail(http, "invalid port");
		return;
	}
	let bind = validate.valid_bind(form_text(http, "bind", ""));
	if (bind == null) {
		fail(http, "invalid bind address");
		return;
	}
	let level = form_text(http, "log_level", "info");
	if (!config.log_level_valid(level)) {
		fail(http, "invalid log level");
		return;
	}
	let enabled = (http.formvalue("enabled") == "1") ? "1" : "0";
	let auto_start = (http.formvalue("auto_start") == "1") ? "1" : "0";
	let apply = (http.formvalue("apply") != "0");

	let path_changed = config.save(c, {
		install_path: newpath,
		port: port,
		bind: bind,
		log_level: level,
		enabled: enabled,
		auto_start: auto_start
	}, newbackup);

	let fw = "unchanged";
	if (apply) {
		let r = server.apply_service(enabled, port, bind);
		if (r.error != null) {
			fail(http, r.error);
			return;
		}
		let out = as_text(r.output);
		if (!api.looks_like_json(out)) {
			fail(http, script_error("service", out));
			return;
		}
		let d = api.decode(out);
		if (type(d) == "object" && d.firewall != null)
			fw = d.firewall;
		else
			fw = "failed";
	}

	json_out(http, {
		ok: true,
		applied: apply,
		restarted: apply,
		path_changed: path_changed,
		firewall: fw,
		fcc_root: paths.fcc_root()
	});
};

// ---------------------------------------------------------------------------
// Action routing
// ---------------------------------------------------------------------------

let ACTIONS = {
	status: act_status,
	status_refresh: act_status_refresh,
	agents: act_agents,
	agent_versions: act_agent_versions,
	sessions: act_sessions,
	session_create: act_session_create,
	session_output: act_session_output,
	session_input: act_session_input,
	session_resize: act_session_resize,
	session_capture: act_session_capture,
	session_close: act_session_close,
	session_cleanup: act_session_cleanup,
	session_close_all: act_session_close_all,
	session_close_later: act_session_close_later,
	console: act_console,
	console_target: act_console_target,
	server: act_server,
	install_runtime: act_install_runtime,
	reinstall_runtime: act_reinstall_runtime,
	uninstall_runtime: act_uninstall_runtime,
	job: act_job,
	doctor: act_doctor,
	update_check: act_update_check,
	update_runtime: act_update_runtime,
	update_luci: act_update_luci,
	config_get: act_config_get,
	config_set: act_config_set,
	log: act_log,
	remote_get: act_remote_get,
	remote_set: act_remote_set,
	remote_mode: act_remote_mode,
	remote_keygen: act_remote_keygen,
	remote_trust: act_remote_trust,
	remote_forget: act_remote_forget,
	remote_test: act_remote_test,
	remote_control: act_remote_control,
	remote_running: act_remote_running,
	remote_helper: act_remote_helper
};

function action_api(...args) {
	let env = host_env();
	let http = env.http;
	let name = length(args) > 0 ? args[0] : null;
	if (type(name) != "string" || !match(name, /^[a-z_]+$/) || ACTIONS[name] == null) {
		try {
			if (env.dispatcher != null && type(env.dispatcher.error404) == "function")
				env.dispatcher.error404();
		}
		catch (e) {}
		return false;
	}
	return ACTIONS[name](env, http);
};

return {
	action_page: action_page,
	action_console: action_console,
	action_config: action_config,
	action_info: action_info,
	action_install: action_install,
	action_popout: action_popout,
	action_adminproxy: action_adminproxy,
	action_api: action_api
};
