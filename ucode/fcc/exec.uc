// luci-app-fcc — process execution helpers.
//
// Never build a shell command by concatenating untrusted input: every word is
// quoted with shquote() and passed as a separate argv word. A command started
// with exec_start() reports its exit status through the __fcc_exit__ record the
// wrapper appends, since fs.popen() gives us the output stream only.

import * as fs from 'fs';

const STATUS_MARK = "\n__fcc_exit__:";

export function shquote(s) {
	if (s == null)
		s = "";
	else if (type(s) != "string")
		s = "" + s;
	return "'" + replace(s, "'", "'\\''") + "'";
};

export function which(name) {
	if (type(name) != "string" || !match(name, /^[A-Za-z0-9_.-]+$/))
		return null;
	for (let dir in [ "/usr/bin", "/bin", "/usr/sbin", "/sbin", "/usr/local/bin" ]) {
		let p = dir + "/" + name;
		if (fs.access(p) != null)
			return p;
	}
	return null;
};

function build_command(cmd, args) {
	let parts = [ shquote(cmd) ];
	if (args != null) {
		for (let a in args)
			push(parts, shquote(a));
	}
	return join(" ", parts);
};

export function exec_start(cmd, args) {
	let line = build_command(cmd, args) +
		" 2>/dev/null; printf '\\n__fcc_exit__:%s\\n' \"$?\"";
	try {
		return fs.popen(line, "r");
	}
	catch (e) {
		return null;
	}
};

// Start a program and read its raw stdout as a stream, without the exit-status
// wrapper exec_start() appends. Used by the terminal fast transport, whose
// shell helper announces readiness on its first line and prints a JSON record
// on its second while the caller overlaps its own wait with the helper's work.
export function stream_start(cmd, args) {
	let line = build_command(cmd, args) + " 2>/dev/null";
	try {
		return fs.popen(line, "r");
	}
	catch (e) {
		return null;
	}
};

export function stream_read_line(fh) {
	if (fh == null)
		return null;
	let line = null;
	try {
		line = fh.read("line");
	}
	catch (e) {
		return null;
	}
	if (line == null)
		return null;
	if (length(line) > 0 && substr(line, length(line) - 1, 1) == "\n")
		line = substr(line, 0, length(line) - 1);
	if (length(line) > 0 && substr(line, length(line) - 1, 1) == "\r")
		line = substr(line, 0, length(line) - 1);
	return line;
};

export function stream_close(fh) {
	if (fh == null)
		return -1;
	try {
		return fh.close();
	}
	catch (e) {
		return -1;
	}
};

export function exec_wait(fh) {
	if (fh == null)
		return { output: "", code: 127 };
	let out = "";
	try {
		out = fh.read("all") || "";
		fh.close();
	}
	catch (e) {
		return { output: "", code: 1 };
	}
	let last = -1;
	let from = 0;
	while (true) {
		let p = index(substr(out, from), STATUS_MARK);
		if (p == -1)
			break;
		last = from + p;
		from = last + 1;
	}
	if (last != -1) {
		let tail = substr(out, last + length(STATUS_MARK));
		let m = match(tail, /^([0-9]+)\n$/);
		if (m) {
			let code = +m[1];
			if (code != code)
				code = 1;
			return { output: substr(out, 0, last), code: code };
		}
	}
	if (out == "")
		return { output: "", code: 1 };
	return { output: out, code: 0 };
};

export function run_argv(cmd, args) {
	return exec_wait(exec_start(cmd, args));
};

export function run_line(cmd, args) {
	let out = run_argv(cmd, args).output;
	out = replace(out, /\s+$/, "");
	let nl = index(out, "\n");
	return nl == -1 ? out : substr(out, 0, nl);
};

export function run_silent(cmd, args) {
	run_argv(cmd, args);
};

function runnable(cmd) {
	if (type(cmd) != "string" || cmd == "")
		return false;
	if (index(cmd, "/") != -1)
		return fs.access(cmd) != null;
	return which(cmd) != null;
};

export function parse_spawn_output(out) {
	if (out == null)
		out = "";
	let m = match(out, /FCCPID\s+([0-9]+)/);
	if (m)
		return { pid: +m[1], reason: null };
	let said = replace(out, /\s+$/, "");
	if (said != "")
		return { pid: null, reason: "the shell reported no process id: " + said };
	return { pid: 0, reason: null };
};

export function detached(argv, logfile) {
	if (type(argv) == "string")
		argv = [ argv ];
	if (type(argv) != "array" || length(argv) == 0) {
		let cmd = (type(argv) == "array" && length(argv) > 0) ? argv[0] : "";
		if (type(cmd) != "string" || cmd == "")
			return { pid: null, reason: "no command was given" };
	}
	let cmd = argv[0];
	if (type(cmd) != "string" || cmd == "")
		return { pid: null, reason: "no command was given" };
	if (!runnable(cmd))
		return { pid: null, reason: cmd + " is missing or not executable" };

	let args = [];
	for (let i = 1; i < length(argv); i++)
		push(args, argv[i]);
	let log = shquote(logfile == null ? "/dev/null" : logfile);
	let job = build_command(cmd, args) + " >> " + log + " 2>&1 < /dev/null";
	let setsid = which("setsid");
	if (setsid != null)
		job = shquote(setsid) + " " + job;

	let fh;
	let out = "";
	try {
		fh = fs.popen("{ " + job + " & echo \"FCCPID $!\"; } 2>&1", "r");
		if (fh == null)
			return { pid: null, reason: "the shell could not be started" };
		out = fh.read("all") || "";
		fh.close();
	}
	catch (e) {
		return { pid: null, reason: "the shell could not be started" };
	}
	return parse_spawn_output(out);
};

export function spawn_detached(cmd, args, logfile) {
	let argv = [ cmd ];
	if (args != null) {
		for (let a in args)
			push(argv, a);
	}
	return detached(argv, logfile);
};
