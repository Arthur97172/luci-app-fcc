#!/bin/sh
# luci-app-fcc — the LuCI reverse proxy for the FCC Admin UI.
#
# "Open FCC Admin" used to send the browser to http://<router>:8082/admin and
# the server answered {"detail":"Admin UI is local-only"}. Upstream refuses
# every admin route unless the TCP peer is loopback, so no bind address can fix
# it — the page's old advice to bind the server to the router's LAN address was
# advice that could not work.
#
# The fix is a reverse proxy under LuCI (DESIGN_SPEC.md section 13, recorded as
# section 104.22): the request reaches the FCC server from the router itself, so
# the peer is loopback, and access stays behind LuCI's own authentication — a
# stronger gate than the loopback check it stands in for.
#
# The behaviour runs in tests/ucode_driver.uc against a real loopback HTTP/SSE
# upstream (tests/ucode_proxy_server.uc), because what matters is what reaches
# the upstream socket and what comes back to the browser. This file supplies
# the interpreter, starts the upstream, reports every check through the shared
# harness, and adds the packaging checks that need the tree.

TESTS_NAME="proxy"

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$(dirname -- "$0")/lib.sh"

CTRL="$ROOT/ucode/controller/fcc.uc"
MOD="$ROOT/ucode/fcc/proxy.uc"
HTTPCLIENT="$ROOT/ucode/fcc/httpclient.uc"
OLD_MOD="$ROOT/luasrc/fcc/adminproxy.lua"
MENU="$ROOT/root/usr/share/luci/menu.d/luci-app-fcc.json"
REMOTE="$ROOT/root/usr/libexec/fcc/remote.sh"
MAKEFILE="$ROOT/Makefile"
VIEW="$ROOT/ucode/template/fcc/config.ut"

_find_ucode() {
	if [ -n "${UCODE:-}" ] && [ -x "$UCODE" ]; then printf '%s' "$UCODE"; return 0; fi
	if command -v ucode >/dev/null 2>&1; then command -v ucode; return 0; fi
	return 1
}

UCODE_BIN="$(_find_ucode || true)"

_tp_out=""
_tp_rc=1
_tp_server_pid=""
_tp_tmp=""

start_upstream() {
	_tp_tmp="$(mktemp -d)"
	_tp_port_file="$_tp_tmp/port"
	_tp_log="$_tp_tmp/request.json"
	_tp_body="$_tp_tmp/body"
	FCC_PROXY_SERVER_PORT_FILE="$_tp_port_file" \
	FCC_PROXY_SERVER_LOG="$_tp_log" \
	FCC_PROXY_SERVER_BODY="$_tp_body" \
	"$UCODE_BIN" -L "$ROOT/ucode" "$ROOT/tests/ucode_proxy_server.uc" \
		> "$_tp_tmp/server.out" 2>&1 &
	_tp_server_pid=$!
	_tp_i=0
	while [ ! -s "$_tp_port_file" ] && [ "$_tp_i" -lt 100 ]; do
		if ! kill -0 "$_tp_server_pid" 2>/dev/null; then
			return 1
		fi
		sleep 0.05
		_tp_i=$((_tp_i + 1))
	done
	[ -s "$_tp_port_file" ] || return 1
	_tp_port="$(cat "$_tp_port_file")"
	return 0
}

stop_upstream() {
	if [ -n "$_tp_server_pid" ]; then
		kill "$_tp_server_pid" 2>/dev/null
		wait "$_tp_server_pid" 2>/dev/null
		_tp_server_pid=""
	fi
	if [ -n "$_tp_tmp" ]; then
		rm -rf "$_tp_tmp"
		_tp_tmp=""
	fi
}

run_driver() {
	if [ -n "$_tp_out" ] || [ "$_tp_rc" -eq 0 ]; then return 0; fi
	if [ -z "$UCODE_BIN" ]; then return 1; fi
	if ! start_upstream; then
		if [ -n "$_tp_tmp" ]; then
			_tp_out="upstream did not start: $(cat "$_tp_tmp/server.out" 2>/dev/null)"
		else
			_tp_out="upstream did not start"
		fi
		stop_upstream
		return 0
	fi
	_tp_file="$(mktemp)"
	FCC_UCODE_PROXY_TEST=1 \
	FCC_PROXY_TEST_PORT="$_tp_port" \
	FCC_PROXY_SERVER_LOG="$_tp_log" \
	FCC_PROXY_SERVER_BODY="$_tp_body" \
	FCC_TEST_ROOT="$ROOT" \
	FCC_AGENTS_CONF="$ROOT/root/usr/share/luci-app-fcc/agents.conf" \
	FCC_VERSION_FILE="$ROOT/VERSION" \
	"$UCODE_BIN" -L "$ROOT/ucode" "$ROOT/tests/ucode_driver.uc" > "$_tp_file" 2>&1
	_tp_rc=$?
	_tp_out="$(cat "$_tp_file")"
	rm -f "$_tp_file"
	stop_upstream
	return 0
}

report_driver() {
	if [ -z "$UCODE_BIN" ]; then
		fail "no ucode interpreter found (set UCODE or put ucode on PATH)"
		return
	fi
	run_driver
	_tp_f="$(mktemp)"
	printf '%s\n' "$_tp_out" > "$_tp_f"
	_tp_n=0
	while IFS= read -r _tp_line; do
		case "$_tp_line" in
			'ok '*)   pass; _tp_n=$((_tp_n + 1)) ;;
			'fail '*) fail "$(printf '%s' "${_tp_line#fail }" | tr '|' ':')"; _tp_n=$((_tp_n + 1)) ;;
		esac
	done < "$_tp_f"
	rm -f "$_tp_f"
	if [ "$_tp_n" -eq 0 ]; then
		fail "ucode proxy driver produced no checks: $(printf '%s' "$_tp_out" | head -c 300)"
	fi
	_tp_r="$(printf '%s\n' "$_tp_out" | sed -n 's/^RESULT \([0-9][0-9]*\) \([0-9][0-9]*\)$/\1 \2/p' | tail -1)"
	assert_eq "$_tp_n" "$(printf '%s' "$_tp_r" | cut -d' ' -f1)" "driver reported every proxy check in RESULT"
	assert_eq "0" "$(printf '%s' "$_tp_r" | cut -d' ' -f2)" "driver RESULT has no proxy failures"
}

# ---------------------------------------------------------------------------

test_the_proxy_behaves() {
	report_driver
}

test_the_module_is_installed() {
	assert_file "$MOD"
	assert_file "$HTTPCLIENT"
	assert_contains "$(cat "$MAKEFILE")" './ucode/fcc/proxy.uc $(1)/usr/share/ucode/fcc/proxy.uc' \
		"the manifest installs the proxy module"
	assert_contains "$(cat "$MAKEFILE")" './ucode/fcc/httpclient.uc $(1)/usr/share/ucode/fcc/httpclient.uc' \
		"the manifest installs the HTTP client module"
	assert_not_contains "$(cat "$MAKEFILE")" 'adminproxy.lua' \
		"the old Lua proxy is no longer installed"
	assert_no "the old Lua proxy is gone from the tree" test -f "$OLD_MOD"
}

test_the_module_compiles() {
	if [ -z "$UCODE_BIN" ]; then
		fail "no ucode interpreter found (set UCODE or put ucode on PATH)"
		return
	fi
	"$UCODE_BIN" -L "$ROOT/ucode" -e \
		"import * as p from 'fcc.proxy'; import * as h from 'fcc.httpclient';" \
		>/dev/null 2>&1
	assert_eq "0" "$?" "the proxy and HTTP client modules compile"
}

test_the_route_is_behind_luci_auth() {
	assert_contains "$(cat "$MENU")" '"admin/services/fcc/adminproxy"' \
		"the proxy route is inside the admin tree"
	assert_contains "$(cat "$MENU")" '"admin/services/fcc/adminproxy/*"' \
		"the wildcard proxy route is inside the admin tree"
	assert_contains "$(cat "$MENU")" '"luci-app-fcc"' \
		"the proxy route requires the luci-app-fcc ACL"
	assert_contains "$(cat "$MENU")" '"action_adminproxy"' \
		"the route calls the ucode controller action"
	assert_not_contains "$(cat "$MENU")" 'luci.fcc.adminproxy' \
		"the menu no longer calls the Lua bridge"
	assert_contains "$(cat "$CTRL")" 'function action_adminproxy()' \
		"the controller exports the proxy action"
	assert_not_contains "$(cat "$MOD")" '"main", "bind"' \
		"the proxy never reads the bind address"
	assert_contains "$(cat "$MOD")" 'return "http://127.0.0.1:" + port();' \
		"its upstream is loopback, always"
	assert_not_contains "$(cat "$MOD")" 'http.content' \
		"the proxy reads the request body from stdin, not LuCI's capped helper"
	assert_not_contains "$(cat "$MOD")" 'formvalue' \
		"the proxy does not use LuCI form decoding"
	assert_contains "$(cat "$MOD")" 'fs.stdin' \
		"the proxy reads the raw request body from fs.stdin"
}

test_the_link_and_the_proxy_agree_on_the_route() {
	_ts_route="$(grep -o 'ROUTE = "[^"]*"' "$MOD" | sed 's/^ROUTE = "//; s/"$//')"
	assert_eq "/admin/services/fcc/adminproxy" "$_ts_route" \
		"the proxy declares the admin route"
	assert_contains "$(cat "$CTRL")" 'let admin_url = "/admin/services/fcc/adminproxy";' \
		"the controller's default Admin URL is that route"
	assert_contains "$(cat "$CTRL")" 'd.build_url("admin", "services", "fcc", "adminproxy")' \
		"and the dispatcher builds the same route"
	assert_contains "$(cat "$VIEW")" '{{ fcc_admin }}' \
		"the Admin link points at the controller's Admin URL"
}

test_lan_mode_goes_through_the_tunnel() {
	assert_contains "$(cat "$MOD")" 'return "http://127.0.0.1:" + TUNNEL_PORT' \
		"LAN mode dials the local end of the SSH forward"
	assert_contains "$(cat "$MOD")" 'Host: host_header(),' \
		"and sets the Host header rather than forwarding the browser's"
	assert_contains "$(sed -n '/function host_header/,/^};/p' "$MOD")" \
		'remote_admin_port()' \
		"the LAN Host names the remote server's Admin port"
	assert_contains "$(cat "$MOD")" 'ensure_tunnel()' \
		"the tunnel is ensured before the request is forwarded"
	assert_contains "$(cat "$MOD")" 'TUNNEL_PID = "/tmp/fcc-remote-tunnel.pid"' \
		"from the pid file remote.sh writes"
	assert_not_contains "$(cat "$MOD")" '"remote_host"' \
		"the proxy never dials the stored LAN address directly"
}

test_a_tunnel_that_carries_nothing_says_why() {
	assert_contains "$(cat "$MOD")" 'tunnel_refusal()' \
		"a failed dial in LAN mode asks the tunnel log why"
	assert_contains "$(cat "$MOD")" 'TUNNEL_LOG = "/tmp/fcc-remote-tunnel.log"' \
		"the log remote.sh writes"
	assert_contains "$(cat "$REMOTE")" 'FCC_REMOTE_TUNNEL_LOG:-/tmp/fcc-remote-tunnel.log' \
		"and both sides spell it the same"
}

test_the_shim_survives_a_double_application() {
	assert_contains "$(cat "$MOD")" 'u.slice(0, 6) === "/admin" ? base + u.slice(6) : u' \
		"the shim's url() only rewrites a leading /admin"
	assert_contains "$(cat "$MOD")" 'window.__fccPath = function ()' \
		"and the current path is read back through a helper"
}

tests_main
