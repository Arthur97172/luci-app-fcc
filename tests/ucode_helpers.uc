// luci-app-fcc — tiny assertion helpers for the ucode test driver.
//
// Mirrors tests/lua_driver.lua: print one `ok`/`fail` line per check, then a
// final `RESULT <total> <fail>` line. The driver always exits 0 so the shell
// harness can report every failure, not just the first.

import { readfile } from "fs";

export function make() {
	let state = { total: 0, failed: 0 };

	function check(name, cond, detail) {
		state.total++;
		if (cond)
			printf("ok %s\n", name);
		else {
			state.failed++;
			printf("fail %s|%s\n", name, detail ?? "assertion failed");
		}
	}

	function eq(name, got, want) {
		check(name, got == want,
			sprintf("want [%J], got [%J]", want, got));
	}

	function ne(name, got, want) {
		check(name, got != want, sprintf("expected anything but [%J]", want));
	}

	function contains(name, haystack, needle) {
		let h = type(haystack) == "string" ? haystack : "";
		check(name, index(h, needle) >= 0,
			sprintf("[%J] does not contain [%J]", h, needle));
	}

	function absent(name, haystack, needle) {
		let h = type(haystack) == "string" ? haystack : "";
		check(name, index(h, needle) < 0,
			sprintf("[%J] unexpectedly contains [%J]", h, needle));
	}

	function finish() {
		printf("RESULT %d %d\n", state.total, state.failed);
		return state.failed;
	}

	return {
		check: check,
		eq: eq,
		ne: ne,
		contains: contains,
		absent: absent,
		finish: finish,
		stats: () => state
	};
};

export function uptime_secs() {
	let raw = readfile("/proc/uptime");
	if (!raw) return null;
	return +match(raw, /^([0-9.]+)/)?.[1];
};
