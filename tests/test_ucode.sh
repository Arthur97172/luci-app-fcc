#!/bin/sh
# luci-app-fcc — ucode driver and runtime primitive checks.
#
# The driver lives in tests/ucode_driver.uc and prints one ok/fail line per
# check. $UCODE may name an interpreter or a wrapper script; without one the
# suite fails rather than skips, because CI and the router both have ucode.

TESTS_NAME="ucode"

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$(dirname -- "$0")/lib.sh"

# The modules resolve their paths from the same environment overrides the shell
# backend honours. Point them at this tree so the driver reads the real registry
# and VERSION even when the package is not installed.
FCC_TEST_ROOT="$ROOT"
FCC_AGENTS_CONF="$ROOT/root/usr/share/luci-app-fcc/agents.conf"
FCC_VERSION_FILE="$ROOT/VERSION"
FCC_LIBEXEC="$ROOT/root/usr/libexec/fcc"
FCC_RUNTIME_CONF="$ROOT/root/usr/share/luci-app-fcc/runtime.conf"
export FCC_TEST_ROOT FCC_AGENTS_CONF FCC_VERSION_FILE FCC_LIBEXEC FCC_RUNTIME_CONF

_find_ucode() {
	if [ -n "${UCODE:-}" ] && [ -x "$UCODE" ]; then printf '%s' "$UCODE"; return 0; fi
	if command -v ucode >/dev/null 2>&1; then command -v ucode; return 0; fi
	return 1
}

UCODE_BIN="$(_find_ucode || true)"

_drv_out=""
_drv_rc=1

run_driver() {
	if [ -n "$_drv_out" ] || [ "$_drv_rc" -eq 0 ]; then return 0; fi
	if [ -z "$UCODE_BIN" ]; then return 1; fi
	_f="$(mktemp)"
	"$UCODE_BIN" -L "$ROOT/ucode" "$ROOT/tests/ucode_driver.uc" > "$_f" 2>&1
	_drv_rc=$?
	_drv_out="$(cat "$_f")"
	rm -f "$_f"
	return 0
}

test_ucode_available() {
	if [ -z "$UCODE_BIN" ]; then
		fail "no ucode interpreter found (set UCODE or put ucode on PATH)"
		return
	fi
	pass
}

test_driver_checks() {
	if [ -z "$UCODE_BIN" ]; then
		fail "no ucode interpreter found"
		return
	fi
	run_driver
	_f="$(mktemp)"
	printf '%s\n' "$_drv_out" > "$_f"
	while IFS= read -r _line; do
		case "$_line" in
			'ok '*)   pass ;;
			'fail '*) fail "$(printf '%s' "${_line#fail }" | tr '|' ':')" ;;
		esac
	done < "$_f"
	rm -f "$_f"
	_n="$(printf '%s\n' "$_drv_out" | grep -cE '^(ok|fail) ')"
	_r="$(printf '%s\n' "$_drv_out" | sed -n 's/^RESULT \([0-9][0-9]*\) \([0-9][0-9]*\)$/\1 \2/p' | tail -1)"
	assert_eq "$_n" "$(printf '%s' "$_r" | cut -d' ' -f1)" "driver reported every check in RESULT"
	assert_eq "0" "$(printf '%s' "$_r" | cut -d' ' -f2)" "driver RESULT has no failures"
}

test_raw_stdin_over_100k() {
	if [ -z "$UCODE_BIN" ]; then
		fail "no ucode interpreter found"
		return
	fi
	out="$(head -c 200000 /dev/zero | tr '\0' A | \
		FCC_UCODE_STDIN_PROBE=1 "$UCODE_BIN" -L "$ROOT/ucode" "$ROOT/tests/ucode_driver.uc" 2>&1)"
	assert_eq "STDIN 200000" "$(printf '%s' "$out" | tr -d '\r\n')" \
		"fs.stdin reads a 200 kB body whole"
}

test_contract_fixture_is_valid_json() {
	f="$ROOT/tests/fixtures/api-contract.json"
	assert_file "$f"
	if [ -n "$UCODE_BIN" ]; then
		out="$("$UCODE_BIN" -e "import * as fs from 'fs'; let d = json(fs.readfile('$f')); if (!d || !d.actions) exit(1); printf('%d', length(d.actions));" 2>&1)"
		assert_eq "37" "$out" "api-contract.json declares every action"
	else
		fail "no ucode interpreter found"
	fi
}

test_fixture_covers_controller_actions() {
	f="$ROOT/tests/fixtures/api-contract.json"
	_missing=""
	for _a in $(sed -n 's/^[[:space:]]*\([a-z_]*\) = "act_[a-z_]*",.*/\1/p' "$ROOT/luasrc/controller/fcc.lua"); do
		if ! grep -q "\"$_a\": {" "$f"; then _missing="$_missing $_a"; fi
	done
	# The controller table uses multiple entries per line; fall back to grep.
	for _a in status status_refresh agents agent_versions sessions session_create \
		session_output session_input session_resize session_capture session_close \
		session_cleanup session_close_all session_close_later console \
		console_target server install_runtime reinstall_runtime uninstall_runtime \
		job doctor update_check update_runtime config_get config_set log \
		remote_get remote_set remote_mode remote_keygen remote_trust remote_forget \
		remote_test remote_control remote_running remote_helper; do
		if ! grep -q "\"$_a\": {" "$f"; then
			case " $_missing " in *" $_a "*) : ;; *) _missing="$_missing $_a" ;; esac
		fi
	done
	assert_eq "" "$(printf '%s' "$_missing" | sed 's/^ //')" \
		"api-contract.json covers every controller API action"
}

test_paths_env_overrides() {
	if [ -z "$UCODE_BIN" ]; then
		fail "no ucode interpreter found"
		return
	fi
	_td="$(mktemp -d)"
	mkdir -p "$_td/libexec" "$_td/base/fcc/bin" "$_td/base/fcc/runtime/bin" "$_td/assets"
	: > "$_td/base/fcc/bin/fcc-server"
	: > "$_td/base/fcc/runtime/bin/fcc-server"
	printf ' 9.9.9 \n' > "$_td/VERSION"
	touch -t 202101020304 "$_td/VERSION"
	: > "$_td/assets/fcc.css"
	touch -t 202201020304 "$_td/assets/fcc.css"
	printf 'foo|Foo|fcc-foo|1|10|20|foo\n' > "$_td/agents.conf"
	cat > "$_td/probe.uc" <<'UC'
import * as paths from 'fcc.paths';
import * as agents from 'fcc.agents';
print("root=" + paths.fcc_root() + "\n");
print("backup=" + paths.backup_dir() + "\n");
print("installed=" + (paths.runtime_installed() ? "true" : "false") + "\n");
print("binary=" + paths.server_binary() + "\n");
print("version=" + paths.luci_version() + "\n");
print("asset=" + paths.asset_version() + "\n");
let l = agents.load();
print("agentcount=" + length(l) + "\n");
print("agent=" + (length(l) > 0 ? l[0].name : "") + "\n");
UC
	_out="$(FCC_LIBEXEC="$_td/libexec" FCC_DEFAULT_BASE="$_td/base" \
		FCC_DEFAULT_BACKUP="$_td/backups" FCC_VERSION_FILE="$_td/VERSION" \
		FCC_ASSET_DIR="$_td/assets" FCC_AGENTS_CONF="$_td/agents.conf" \
		"$UCODE_BIN" -L "$ROOT/ucode" "$_td/probe.uc" 2>&1)"
	assert_contains "$_out" "root=$_td/base/fcc" "FCC_DEFAULT_BASE override reaches fcc_root"
	assert_contains "$_out" "backup=$_td/backups" "FCC_DEFAULT_BACKUP override reaches backup_dir"
	assert_contains "$_out" "installed=true" "runtime_installed finds bin/fcc-server"
	assert_contains "$_out" "binary=$_td/base/fcc/bin/fcc-server" \
		"server_binary prefers bin/fcc-server over runtime/bin"
	assert_contains "$_out" "version=9.9.9" "FCC_VERSION_FILE override reaches luci_version"
	_asset="$(date -r "$_td/VERSION" +%s 2>/dev/null)"
	assert_contains "$_out" "asset=$_asset" "asset_version uses VERSION mtime"
	assert_contains "$_out" "agentcount=1" "FCC_AGENTS_CONF override reaches agents.load"
	assert_contains "$_out" "agent=Foo" "custom agents.conf fields are parsed"

	_out="$(FCC_LIBEXEC="$_td/libexec" FCC_DEFAULT_BASE="$_td/base" \
		FCC_DEFAULT_BACKUP="$_td/backups" FCC_VERSION_FILE="$_td/no-such-version" \
		FCC_ASSET_DIR="$_td/assets" FCC_AGENTS_CONF="$_td/agents.conf" \
		"$UCODE_BIN" -L "$ROOT/ucode" "$_td/probe.uc" 2>&1)"
	_asset="$(date -r "$_td/assets/fcc.css" +%s 2>/dev/null)"
	assert_contains "$_out" "asset=$_asset" "asset_version falls back to fcc.css mtime"
	assert_contains "$_out" "version=0.0.0" "luci_version falls back to 0.0.0"
	rm -rf "$_td"
}

test_api_relay_contract() {
	if [ -z "$UCODE_BIN" ]; then
		fail "no ucode interpreter found"
		return
	fi
	_td="$(mktemp -d)"
	mkdir -p "$_td/libexec"
	cat > "$_td/libexec/good.sh" <<'SH'
#!/bin/sh
printf '%s\n' '{"ok":true,"n":1}'
SH
	cat > "$_td/libexec/bad.sh" <<'SH'
#!/bin/sh
printf '%s\n' 'nope'
SH
	cat > "$_td/libexec/empty.sh" <<'SH'
#!/bin/sh
exit 0
SH
	chmod +x "$_td/libexec/good.sh" "$_td/libexec/bad.sh" "$_td/libexec/empty.sh"
	cat > "$_td/probe.uc" <<'UC'
import * as api from 'fcc.api';
let probe = (script) => {
	let st = { body: null, code: null, ct: null };
	let h = {
		getenv: (name) => "GET",
		formvalue: (name) => null,
		prepare_content: (m) => { st.ct = m; },
		write: (t) => { st.body = t; },
		status: (c, m) => { st.code = c; }
	};
	let ok = api.relay(h, script, []);
	print(script + "|ok=" + ok + "|code=" + (st.code == null ? "" : st.code) +
		"|ct=" + (st.ct == null ? "" : st.ct) + "\n");
	print("BODY:" + (st.body == null ? "" : st.body) + "\n");
};
probe("good");
probe("bad");
probe("empty");
UC
	_out="$(FCC_LIBEXEC="$_td/libexec" "$UCODE_BIN" -L "$ROOT/ucode" "$_td/probe.uc" 2>&1)"
	assert_contains "$_out" "good|ok=true|code=|ct=application/json" \
		"relay forwards a JSON backend answer with the JSON content type"
	assert_contains "$_out" 'BODY:{"ok":true,"n":1}' "relay preserves stdout verbatim"
	assert_contains "$_out" "bad|ok=false|code=400|ct=application/json" \
		"relay turns a non-JSON answer into a 400 error"
	assert_contains "$_out" "backend script bad.sh answered with something that is not JSON: nope" \
		"relay names the script and quotes its output"
	assert_contains "$_out" "empty|ok=true" "an empty backend answer becomes {}"
	rm -rf "$_td"
}

ucode_lock_probe() {
	FCC_UCODE_LOCK_PROBE=1 FCC_PROBE_LOCK="$1" \
		"$UCODE_BIN" -L "$ROOT/ucode" "$ROOT/tests/ucode_driver.uc" 2>&1
}

sh_lock() {
	sh -c '. "$1/common.sh"; eval "$2"' _ "$ROOT/root/usr/libexec/fcc" "$1" 2>&1
}

test_lock_rules_match_the_shell() {
	if [ -z "$UCODE_BIN" ]; then
		fail "no ucode interpreter found"
		return
	fi
	_ts_dir="$(sh_lock 'fcc_lock_dir')"
	_ts_win="$(sh_lock 'printf "%s" "$FCC_LOCK_STALE_SECS"')"
	_ts_lock="$_ts_dir/fcc-ucodeprobe.lock"
	rm -rf "$_ts_lock"

	_ts_out="$(ucode_lock_probe ucodeprobe)"
	assert_contains "$_ts_out" "dir=$_ts_dir" "ucode and shell choose the same lock directory"
	assert_contains "$_ts_out" "window=$_ts_win" "ucode and shell use the same staleness window"
	assert_contains "$_ts_out" "running=false" "an absent lock is not running"
	assert_no "and the shell does not report an absent lock held" \
		sh_lock 'fcc_lock_held ucodeprobe'

	mkdir -p "$_ts_lock"
	printf '%s' "$$" > "$_ts_lock/pid"
	_ts_out="$(ucode_lock_probe ucodeprobe)"
	assert_contains "$_ts_out" "running=true" "ucode sees a fresh lock as held"
	assert_ok "and the shell agrees it is held" sh_lock 'fcc_lock_held ucodeprobe'
	assert_no "and neither side will start a second job" \
		sh_lock 'fcc_lock_acquire ucodeprobe >/dev/null'

	printf '%s' 4194303 > "$_ts_lock/pid"
	_ts_out="$(ucode_lock_probe ucodeprobe)"
	assert_contains "$_ts_out" "running=false" \
		"ucode sees a fresh lock naming a dead process as not running"
	assert_no "and the shell does not report it held" sh_lock 'fcc_lock_held ucodeprobe'
	assert_ok "and the next job may take it at once" \
		sh_lock 'fcc_lock_acquire ucodeprobe >/dev/null'
	sh_lock 'fcc_lock_release "$(fcc_lock_dir)/fcc-ucodeprobe.lock"' >/dev/null

	mkdir -p "$_ts_lock"
	touch -t 202001010000 "$_ts_lock"
	_ts_out="$(ucode_lock_probe ucodeprobe)"
	assert_contains "$_ts_out" "running=false" "ucode sees a stale lock as not running"
	assert_no "and the shell does not report a stale lock held" sh_lock 'fcc_lock_held ucodeprobe'
	assert_ok "and the next job may take a stale lock" sh_lock 'fcc_lock_acquire ucodeprobe'
	sh_lock 'fcc_lock_release "$(fcc_lock_dir)/fcc-ucodeprobe.lock"' >/dev/null
	rm -rf "$_ts_lock"
}

tests_main
