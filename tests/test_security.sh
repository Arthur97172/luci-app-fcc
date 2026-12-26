#!/bin/sh
# luci-app-fcc — security policy checks.
#
# These encode the security requirements of DESIGN_SPEC.md sections 29, 30 and
# 87 as executable assertions, so a later edit cannot quietly undo one:
#
#   * no credential is ever stored in UCI, and none is committed
#   * the FCC port is never bound to the WAN
#   * every state-changing API action requires POST
#   * the ACL grants the fcc config and the backend scripts, nothing wider
#   * the runtime installer is fetched over HTTPS and never piped to a shell
#   * the UI does not poll faster than the spec allows, and runs no
#     Node/Python WebSocket server

TESTS_NAME="security"

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$(dirname -- "$0")/lib.sh"

CTRL="$ROOT/ucode/controller/fcc.uc"
MENU="$ROOT/root/usr/share/luci/menu.d/luci-app-fcc.json"
ACL="$ROOT/root/usr/share/rpcd/acl.d/luci-app-fcc.json"

# Everything that would be published. DESIGN_SPEC.md and CLAUDE.md are excluded
# deliberately: they are the specification and the working notes, they are not
# part of the package, and the push explicitly leaves them out (which
# test_local_notes_are_ignored below enforces).
shipped_files() {
	find "$ROOT/root" "$ROOT/htdocs" "$ROOT/luasrc" "$ROOT/ucode" "$ROOT/po" \
	     "$ROOT/scripts" "$ROOT/tests" "$ROOT/.github" -type f 2>/dev/null
	printf '%s\n' "$ROOT/Makefile" "$ROOT/VERSION" "$ROOT/LICENSE" "$ROOT/.gitignore"
	# Both READMEs. README.md is the Chinese default, README.en.md the English
	# one; they cross-link at the top.
	for _sh_r in "$ROOT"/README*.md; do
		[ -f "$_sh_r" ] && printf '%s\n' "$_sh_r"
	done
}

# The body of one controller function, from its declaration to the closing
# brace at column zero.
action_body() {
	awk -v fn="$1" '
		index($0, "function " fn "(") == 1 { inside = 1 }
		inside { print }
		inside && $0 == "};" { exit }
	' "$CTRL"
}

# One route block from the ucode menu definition.
menu_route() {
	awk -v key="\t\"$1\": {" '
		index($0, key) == 1 { inside = 1 }
		inside { print }
		inside && /^\t\},?$/ { exit }
	' "$MENU"
}

# Actions that change state. Each must refuse a GET, so that a browser prefetch,
# an <img> tag or a link cannot start an install or type into a terminal.
#
# agent_install and agent_remove were here until the Configuration page's agent
# table was removed (section 104.25); the actions went with it. reinstall_runtime
# is new and is the one that removes the runtime before installing again.
mutating_actions() {
	cat <<'EOF'
act_agent_versions
act_config_set
act_install_runtime
act_reinstall_runtime
act_remote_control
act_remote_forget
act_remote_keygen
act_remote_mode
act_remote_set
act_remote_test
act_remote_trust
act_server
act_session_cleanup
act_session_close
act_session_close_all
act_session_close_later
act_session_create
act_session_input
act_session_resize
act_status_refresh
act_uninstall_runtime
act_update_runtime
EOF
}

# ---------------------------------------------------------------------------
# Credentials
# ---------------------------------------------------------------------------

test_no_credentials_are_committed() {
	_ts_hits=""
	while IFS= read -r _ts_pat; do
		case "$_ts_pat" in ''|\#*) continue ;; esac
		_ts_found="$(shipped_files | while IFS= read -r _ts_f; do
			[ "$_ts_f" = "$ROOT/tests/secrets.patterns" ] && continue
			grep -nE -- "$_ts_pat" "$_ts_f" 2>/dev/null | sed "s#^#$(printf '%s' "$_ts_f" | sed "s#^$ROOT/##"):#"
		done)"
		if [ -n "$_ts_found" ]; then
			_ts_hits="$_ts_hits
$_ts_found"
		fi
	done < "$ROOT/tests/secrets.patterns"
	assert_eq "" "$(printf '%s' "$_ts_hits" | sed '/^$/d')" "no credential pattern matches a shipped file"
}

test_no_credentials_in_uci_config() {
	# Section 29: API keys live in FCC's own configuration, managed by FCC.
	# luci-app-fcc only links to FCC Admin; it never holds a key.
	_ts_cfg="$(cat "$ROOT/root/etc/config/fcc")"
	for _ts_opt in key token secret password apikey api_key credential bearer; do
		case "$_ts_cfg" in
			*"option $_ts_opt"*) fail "the UCI config must not carry an option named $_ts_opt" ;;
			*) pass ;;
		esac
	done
	# The only section is `fcc main`; no provider sections, no credentials.
	assert_eq "1" "$(grep -c '^config ' "$ROOT/root/etc/config/fcc")" \
		"the UCI config has exactly one section"
}

test_local_notes_are_not_published() {
	# The specification and the working notes stay local. They are gitignored so
	# that a `git add .` cannot publish them by accident.
	_ts_ignored="$(cat "$ROOT/.gitignore")"
	assert_contains "$_ts_ignored" "DESIGN_SPEC.md" "DESIGN_SPEC.md is gitignored"
	assert_contains "$_ts_ignored" "CLAUDE.md" "CLAUDE.md is gitignored"
}

test_redaction_covers_the_token_formats() {
	# The backend logs command output; fcc_redact() is the last line of defence
	# if something credential-shaped ever reaches a log line.
	#
	# The samples are assembled from parts so this file does not itself contain a
	# token-shaped literal — test_no_credentials_are_committed scans it too.
	_ts_gh='ghp_'
	_ts_sample1="${_ts_gh}abcdefghijklmnopqrstuvwxyz"
	_ts_sample2="${_ts_gh}0123456789abcdefghij"
	_ts_sample3='sk-abcdef123456789'

	_ts_red="$(FCC_LIBDIR="$ROOT/root/usr/libexec/fcc" \
		sh -c '. "$1/common.sh"; fcc_redact' _ "$ROOT/root/usr/libexec/fcc" <<EOF
Authorization: Bearer $_ts_sample3
api_key=$_ts_sample1
token: $_ts_sample2
EOF
)"
	assert_not_contains "$_ts_red" "$_ts_sample3" "a bearer token is redacted"
	assert_not_contains "$_ts_red" "$_ts_sample1" "an api_key value is redacted"
	assert_not_contains "$_ts_red" "$_ts_sample2" "a token value is redacted"
	assert_contains "$_ts_red" "REDACTED" "redaction marks what it removed"
}

# ---------------------------------------------------------------------------
# Network exposure (section 87: 8082 is never on the WAN)
# ---------------------------------------------------------------------------

test_port_defaults_to_loopback() {
	assert_contains "$(cat "$ROOT/root/etc/config/fcc")" "option bind '127.0.0.1'" \
		"the shipped bind default is loopback"
	assert_contains "$(cat "$ROOT/root/etc/init.d/fcc")" 'HOST="$_ss_bind"' \
		"the init script passes the UCI bind to the server"
	assert_contains "$(cat "$ROOT/root/etc/init.d/fcc")" 'valid_bind "$_ss_bind" || _ss_bind=127.0.0.1' \
		"an invalid bind falls back to loopback, not to all interfaces"
}

test_init_forces_host_over_upstream_default() {
	# Upstream's own default for HOST is 0.0.0.0. The init script must set HOST
	# explicitly, or the server would listen on the WAN.
	_ts_init="$(cat "$ROOT/root/etc/init.d/fcc")"
	assert_contains "$_ts_init" "Upstream defaults HOST to 0.0.0.0" \
		"the init script records why HOST is forced"
	assert_contains "$_ts_init" 'HOST="$_ss_bind"' "HOST is forced from UCI"
}

test_bind_is_validated_in_both_layers() {
	# The UI and the init script both reject a non-literal bind, so a hostname
	# that resolves to a WAN address cannot be typed in.
	assert_contains "$(cat "$ROOT/ucode/fcc/validate.uc")" "export function valid_bind" \
		"the ucode layer validates the bind address"
	assert_contains "$(cat "$ROOT/root/etc/init.d/fcc")" "valid_bind()" \
		"the init layer validates the bind address"
}

# ---------------------------------------------------------------------------
# Request handling (section 30)
# ---------------------------------------------------------------------------

test_mutating_actions_require_post() {
	_ts_bad=""
	for _ts_a in $(mutating_actions); do
		case "$(action_body "$_ts_a")" in
			*"require_post(http)"*) : ;;
			*) _ts_bad="$_ts_bad $_ts_a" ;;
		esac
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "every state-changing action requires POST"
}

test_every_action_is_declared() {
	# A new act_* function that nobody routed is dead code; a route to a missing
	# function is a 500. Both are caught by comparing the two lists.
	#
	# Two ways to be routed, because there are two kinds of route: the JSON API
	# is one leaf per entry in the actions table, and a route that serves a page
	# rather than an action — the FCC Admin proxy — is its own entry() call with
	# a literal function name. Collecting both keeps the check strict: an act_*
	# that appears in neither list still fails.
	_ts_declared="$(grep -o '^function act_[a-z_]*' "$CTRL" | sed 's/^function //' | LC_ALL=C sort)"
	_ts_routed="$({
		sed -n '/^let ACTIONS = {/,/^};$/p' "$CTRL" | grep -o 'act_[a-z_]*'
		grep -o 'return act_[a-z_]*' "$CTRL" | sed 's/^return //'
	} | LC_ALL=C sort -u)"
	assert_eq "$_ts_routed" "$_ts_declared" "every act_* function is routed and every route has a function"
}

test_the_proxy_route_is_a_leaf() {
	# The proxy is a ucode function route now, not a Lua call bridge. It still
	# needs the two things a hand-written entry needs: a terminal route, so the
	# dispatcher does not treat it as a parent, and no title, so the menu does
	# not list it. Without the title absent the page would appear as a menu
	# entry named "adminproxy".
	_ts_route="$(menu_route admin/services/fcc/adminproxy)"
	assert_contains "$_ts_route" '"type": "function"' "the proxy route is a ucode function route"
	assert_contains "$_ts_route" '"module": "luci.controller.fcc"' \
		"the proxy route loads the ucode controller"
	assert_contains "$_ts_route" '"function": "action_adminproxy"' "the proxy route calls action_adminproxy"
	assert_contains "$_ts_route" '"firstchild_ineligible": true' "the route is a leaf"
	assert_not_contains "$_ts_route" '"title"' \
		"and it has no title, so it is not a menu entry"
	assert_file "$ROOT/ucode/fcc/proxy.uc"
	assert_no "the Lua proxy module is gone" test -e "$ROOT/luasrc/fcc/adminproxy.lua"
}

test_require_post_rejects_non_post() {
	# The guard pair. is_post() does the comparison and must fail closed: a
	# missing REQUEST_METHOD has to read as GET, not as "allow".
	_ts_api="$(cat "$ROOT/ucode/fcc/api.uc")"
	assert_contains "$_ts_api" 'http.getenv("REQUEST_METHOD")' "is_post reads the request method"
	assert_contains "$_ts_api" 'method = "GET"' "a missing request method is treated as GET"
	assert_contains "$_ts_api" 'return method == "POST"' "is_post compares against POST"
	assert_contains "$_ts_api" "if (is_post(http))" "require_post delegates to is_post"
	assert_contains "$_ts_api" 'fail(http, "this action requires POST")' \
		"require_post fails with the old error message"
	assert_contains "$_ts_api" "return false" "require_post returns false when the method is wrong"
}

# ---------------------------------------------------------------------------
# ACL
# ---------------------------------------------------------------------------

test_acl_is_scoped_to_fcc() {
	_ts_acl="$(cat "$ACL")"
	assert_not_contains "$_ts_acl" '"uci": [ "*" ]' "the ACL does not grant every UCI config"
	assert_not_contains "$_ts_acl" '"*"' "the ACL contains no wildcard grant"
	assert_contains "$_ts_acl" '"uci": [ "fcc" ]' "the ACL grants the fcc config"
}

test_acl_has_no_unauthenticated_section() {
	# An "unauthenticated" block would expose the API before login.
	assert_not_contains "$(cat "$ACL")" "unauthenticated" "the ACL has no unauthenticated section"
}

test_acl_grants_exec_only_on_our_scripts() {
	_ts_bad=""
	for _ts_p in $(grep -o '"/usr/[^"]*"' "$ACL" | tr -d '"' | LC_ALL=C sort -u); do
		case "$_ts_p" in
			/usr/libexec/fcc/*.sh|/usr/bin/fcc-env) : ;;
			*) _ts_bad="$_ts_bad $_ts_p" ;;
		esac
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "the ACL execs only this package's scripts"
}

# ---------------------------------------------------------------------------
# Runtime installer (section 40)
# ---------------------------------------------------------------------------

test_installer_is_https_only() {
	_ts_install="$(cat "$ROOT/root/usr/libexec/fcc/install.sh")"
	assert_contains "$_ts_install" "refusing non-HTTPS installer URL" "a non-HTTPS installer URL is refused"
	assert_contains "$_ts_install" "https://raw.githubusercontent.com" "the default installer URL is HTTPS"
	assert_contains "$_ts_install" "--proto '=https'" "curl is pinned to HTTPS"
}

test_installer_is_hashed_before_it_runs() {
	_ts_install="$(cat "$ROOT/root/usr/libexec/fcc/install.sh")"
	assert_contains "$_ts_install" "sha256_of" "the installer is hashed"
	assert_contains "$_ts_install" "installer-hashes.log" "the hash is recorded"
}

test_install_path_is_validated_before_use() {
	# The path the runtime is installed into is exec'd from, so it is the most
	# dangerous input in the package.
	assert_contains "$(cat "$ROOT/root/usr/libexec/fcc/common.sh")" "fcc_canon_base" \
		"the shell canonicalises the install path"
	assert_contains "$(cat "$ROOT/ucode/fcc/validate.uc")" "export function valid_install_path" \
		"the ucode layer validates the install path"
}

# ---------------------------------------------------------------------------
# Section 87: no forbidden runtime, no aggressive polling
# ---------------------------------------------------------------------------

test_no_websocket_server() {
	# The Web Console uses an HTTP byte stream with absolute offsets instead.
	# A Node/Python WebSocket server is explicitly forbidden, and uhttpd has no
	# WebSocket support to fall back on.
	_ts_bad=""
	for _ts_f in "$ROOT"/htdocs/luci-static/resources/fcc/fcc-*.js \
	              "$ROOT"/root/usr/libexec/fcc/*.sh "$CTRL"; do
		grep -nE 'new[[:space:]]+WebSocket|ws://|wss://' "$_ts_f" >/dev/null 2>&1 \
			&& _ts_bad="$_ts_bad $(basename "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "no WebSocket client or server anywhere"
}

test_polling_is_not_aggressive() {
	# Section 87 forbids 100 ms polling. Every interval in the UI must be at
	# least a second, and the terminal's long-poll must be a long poll.
	_ts_bad=""
	for _ts_f in "$ROOT"/htdocs/luci-static/resources/fcc/fcc-*.js; do
		_ts_line="$(grep -n 'setInterval' "$_ts_f")"
		[ -n "$_ts_line" ] || continue
		for _ts_ms in $(printf '%s\n' "$_ts_line" | grep -oE ',[[:space:]]*[0-9]+\)' | grep -oE '[0-9]+'); do
			[ "$_ts_ms" -ge 1000 ] || _ts_bad="$_ts_bad $(basename "$_ts_f"):${_ts_ms}ms"
		done
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "no polling interval is under one second"
}

test_terminal_long_polls() {
	# The console must not spin: it waits for the backend, which caps the wait.
	assert_contains "$(cat "$ROOT/htdocs/luci-static/resources/fcc/fcc-terminal.js")" "wait" \
		"the terminal sends a wait parameter"
	_ts_sh="$(cat "$ROOT/root/usr/libexec/fcc/session.sh")"
	assert_contains "$_ts_sh" '[ "$_ou_wait" -le 25 ] || _ou_wait=25' \
		"the backend caps the long-poll wait"
	# The fast CGI is the other place a wait can be granted; the same cap.
	assert_contains "$(cat "$ROOT/ucode/fcc/term.uc")" "WAIT_MAX = 25" \
		"the fast transport caps the long-poll wait at the same 25 s"
	assert_contains "$(cat "$ROOT/root/www/cgi-bin/fcc-term")" "fcc.term" \
		"the CGI delegates to the ucode terminal module"
}

test_no_persistent_daemon() {
	# Section 87: no persistent Python/Node daemon. The only long-lived process
	# this router starts is the FCC server itself, supervised by procd, plus
	# tmux panes.
	#
	# remote.sh is the one backend file that names nohup, and it does so for
	# the LAN machine: the upstream install there registers no service — no
	# systemd unit, no launchd job, no Windows service — so a Start click
	# starts the launcher detached on that machine, which is what a person
	# would type into its terminal. Nothing is started on this router, and the
	# two checks below keep that exception where it belongs.
	_ts_bad=""
	for _ts_f in "$ROOT"/root/usr/libexec/fcc/*.sh "$ROOT"/root/etc/init.d/fcc; do
		[ "$(basename "$_ts_f")" = "remote.sh" ] && continue
		grep -nE 'nohup|start-stop-daemon|--daemon' "$_ts_f" >/dev/null 2>&1 \
			&& _ts_bad="$_ts_bad $(basename "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "the backend starts no daemon of its own"
	assert_eq "1" "$(grep -c 'nohup' "$ROOT/root/usr/libexec/fcc/remote.sh")" \
		"remote.sh names nohup once, for the LAN machine"
	assert_contains "$(sed -n '/^fcc_remote_bare_control_script()/,/^}/p' "$ROOT/root/usr/libexec/fcc/remote.sh")" \
		'nohup "$s"' "and it is the launcher the far side runs"
}

test_no_shell_interpolation_of_user_input() {
	# Section 30: nothing user-supplied is concatenated into a shell command.
	# In ucode every argv word goes through shquote(); the transitional Lua
	# helpers keep using shell_quote() until they are removed.
	_ts_bad=""
	for _ts_f in "$ROOT"/ucode/fcc/*.uc "$CTRL" "$ROOT/root/www/cgi-bin/fcc-term"; do
		[ "$(basename "$_ts_f")" = "exec.uc" ] && continue
		grep -nE 'os\.execute|fs\.popen' "$_ts_f" >/dev/null 2>&1 \
			&& _ts_bad="$_ts_bad $(basename "$_ts_f"):shell"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "no ad-hoc shell execution anywhere"
	_ts_exec="$(cat "$ROOT/ucode/fcc/exec.uc")"
	assert_contains "$_ts_exec" "let parts = [ shquote(cmd) ];" \
		"exec_start quotes the command word"
	assert_contains "$_ts_exec" "push(parts, shquote(a));" \
		"and quotes every argument word"
	assert_contains "$(cat "$ROOT/luasrc/fcc/util.lua")" "local parts = { shell_quote(cmd) }" \
		"the transitional Lua helper quotes every word it passes"
}

test_fast_transport_guards() {
	# root/www/cgi-bin/fcc-term answers outside LuCI's dispatcher, so none of
	# the dispatcher's protections apply to it unless it repeats them itself.
	# Each assertion below is one of those protections.
	_ts_cgi="$ROOT/root/www/cgi-bin/fcc-term"
	_ts_term="$ROOT/ucode/fcc/term.uc"
	assert_file "$_ts_cgi"
	assert_file "$_ts_term"
	_ts_cgi_src="$(cat "$_ts_cgi")"
	_ts_src="$(cat "$_ts_term")"
	assert_contains "$_ts_cgi_src" "import * as term from 'fcc.term';" \
		"the CGI keeps its logic in the ucode terminal module"

	assert_contains "$_ts_src" 'HTTP_ORIGIN' \
		"it checks the Origin the browser states"
	assert_contains "$_ts_src" 'HTTP_REFERER' \
		"and falls back to the Referer when a browser sends no Origin"
	assert_contains "$_ts_src" '"session", "get"' \
		"it proves the cookie against ubus, as the dispatcher does"
	assert_contains "$_ts_src" 'type(got.values.token) == "string"' \
		"and requires the live-login token LuCI stores in session values"
	assert_contains "$_ts_src" '"luci-app-fcc"' \
		"and requires this package's access group"
	assert_contains "$_ts_src" 'validate.valid_session' \
		"it validates the session name"
	assert_contains "$_ts_src" '"this action requires POST"' \
		"typing is refused over GET"
	assert_contains "$_ts_src" 'origin_state() !== true' \
		"and a POST with no stated origin fails closed"
	assert_contains "$_ts_src" 'match(hex, /[^0-9A-Fa-f]/)' \
		"keystrokes are hex, and nothing else"

	# The session id reaches this endpoint as a copy of LuCI's cookie, because
	# LuCI scopes its own to /cgi-bin/luci. The copy has to be as strict as the
	# original, and it has to be the only path it travels.
	assert_contains "$_ts_src" 'if (found.fcc_term != null)' \
		"it reads the republished session cookie"
	assert_contains "$_ts_src" 'match(sid, /[^0-9A-Fa-f]/)' \
		"and refuses a session id that is not plain hex"
	_ts_ctrl="$(cat "$CTRL")"
	assert_contains "$_ts_ctrl" 'if (page == "console" || page == "popout")' \
		"the controller republishes the cookie for both fast pages"
	assert_contains "$_ts_ctrl" 'HttpOnly; SameSite=strict' \
		"the republished cookie is HttpOnly and SameSite=strict"
	assert_contains "$_ts_ctrl" '"Set-Cookie", "fcc_term=" + sid' \
		"and scopes the copy as fcc_term"
	assert_contains "$_ts_ctrl" '"; path=" + term' \
		"and limits it to the fast endpoint's own path"
}

tests_main
