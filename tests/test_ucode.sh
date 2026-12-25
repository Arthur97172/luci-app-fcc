#!/bin/sh
# luci-app-fcc — ucode driver and runtime primitive checks.
#
# The driver lives in tests/ucode_driver.uc and prints one ok/fail line per
# check. $UCODE may name an interpreter or a wrapper script; without one the
# suite fails rather than skips, because CI and the router both have ucode.

TESTS_NAME="ucode"

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$(dirname -- "$0")/lib.sh"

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

tests_main
