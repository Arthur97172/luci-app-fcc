#!/bin/sh
# luci-app-fcc — static checks over every shell script in the package.
#
# These run on the development host, not on the router. The router-side
# behaviour of the backend is exercised by tests/test_runtime.sh.
#
# bashism-scan: ignore
#   The portability checks below have to spell their needles out literally,
#   which makes this file match itself. It is excluded from its own scans —
#   it is host-side test code and never runs on the router anyway.

TESTS_NAME="shell"

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$(dirname -- "$0")/lib.sh"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Every file in the tree whose first line is a sh shebang. This is how the
# package's executable scripts are identified: root/etc/init.d/fcc,
# root/usr/bin/fcc-env and root/etc/uci-defaults/99-fcc have no .sh extension.
shell_files() {
	find "$ROOT/root" "$ROOT/scripts" "$ROOT/tests" -type f 2>/dev/null \
		| LC_ALL=C sort \
		| while IFS= read -r _sh_f; do
			head -n1 "$_sh_f" 2>/dev/null | grep -q '^#!.*sh' && printf '%s\n' "$_sh_f"
		done
}

# The subset that must obey the prefixed-locals contract: everything except the
# test harness itself, which is host-side and never sourced by the backend.
backend_files() {
	shell_files | grep -v '/tests/'
}

# Files the bashism scans may look at. This file is excluded because it has to
# spell the needles out literally, which makes it match itself — see the
# "bashism-scan: ignore" marker below.
bashism_scan_files() {
	shell_files | while IFS= read -r _bs_f; do
		grep -q 'bashism-scan: ignore' "$_bs_f" || printf '%s\n' "$_bs_f"
	done
}

rel() { printf '%s' "$1" | sed "s#^$ROOT/##"; }

# Full-line comments stripped, for checks that grep for things a comment may
# legitimately mention (e.g. a note explaining why 0.0.0.0 is *not* used).
without_comments() {
	grep -v '^[[:space:]]*#' "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Shebangs
# ---------------------------------------------------------------------------

test_shebangs_are_posix() {
	_ts_bad=""
	for _ts_f in $(shell_files); do
		_ts_line="$(head -n1 "$_ts_f")"
		case "$_ts_line" in
			'#!/bin/sh'|'#!/bin/sh /etc/rc.common') : ;;
			*) _ts_bad="$_ts_bad $(rel "$_ts_f")[$_ts_line]" ;;
		esac
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "every script uses a /bin/sh shebang"
}

# ---------------------------------------------------------------------------
# Syntax
# ---------------------------------------------------------------------------

test_parses_with_dash() {
	_ts_bad=""
	for _ts_f in $(shell_files); do
		dash -n "$_ts_f" 2>/dev/null || _ts_bad="$_ts_bad $(rel "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "every script parses under dash -n"
}

test_parses_with_busybox_ash() {
	# busybox ash is what actually runs on OpenWrt; dash is the closest thing a
	# development host has. Checking both catches dialect drift in either
	# direction.
	if ! command -v busybox >/dev/null 2>&1; then
		skip "busybox not available"
		return
	fi
	_ts_bad=""
	for _ts_f in $(shell_files); do
		busybox ash -n "$_ts_f" 2>/dev/null || _ts_bad="$_ts_bad $(rel "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "every script parses under busybox ash -n"
}

# ---------------------------------------------------------------------------
# Portability
#
# The package targets busybox ash (OpenWrt's /bin/sh). bash is not installed on
# a stock router, so a bashism is a runtime failure, not a style question.
# ---------------------------------------------------------------------------

test_no_double_bracket_conditionals() {
	# Build the needle from parts so this file does not match itself.
	_ts_needle='['
	_ts_needle="${_ts_needle}["
	_ts_bad=""
	for _ts_f in $(bashism_scan_files); do
		# Strip POSIX character classes first: `[[:space:]]` is not a
		# conditional, and it is used heavily in the sed/grep/awk expressions.
		if sed -e 's/\[\[:[a-z]*:\]\]//g' "$_ts_f" | grep -qF "$_ts_needle"; then
			_ts_bad="$_ts_bad $(rel "$_ts_f")"
		fi
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "no [[ conditionals"
}

test_no_bash_function_keyword() {
	_ts_bad=""
	for _ts_f in $(shell_files); do
		grep -q '^[[:space:]]*function[[:space:]]' "$_ts_f" && _ts_bad="$_ts_bad $(rel "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "no 'function' keyword"
}

test_no_local_keyword() {
	# The contract is deliberately not `local`: `local` is not POSIX, busybox
	# ash's version has surprising scoping, and the prefixed-global rule keeps
	# the same discipline across every script.
	_ts_bad=""
	for _ts_f in $(backend_files); do
		grep -q '^[[:space:]]*local[[:space:]]' "$_ts_f" && _ts_bad="$_ts_bad $(rel "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "no 'local' keyword in backend scripts"
}

test_no_equals_in_test_brackets() {
	# `[ "$a" == "$b" ]` works in bash and is a silent string-vs-pattern trap in
	# ash. POSIX is `=`.
	_ts_bad=""
	for _ts_f in $(bashism_scan_files); do
		grep -qE '\[[^]]*[[:space:]]==[[:space:]]' "$_ts_f" && _ts_bad="$_ts_bad $(rel "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "no '==' inside [ ]"
}

# ---------------------------------------------------------------------------
# The prefixed-locals contract
# ---------------------------------------------------------------------------

test_locals_are_prefixed() {
	_ts_out=""
	for _ts_f in $(backend_files); do
		_ts_hits="$(awk -v file="$(rel "$_ts_f")" -f "$ROOT/tests/locals.awk" "$_ts_f")"
		if [ -n "$_ts_hits" ]; then
			_ts_out="$_ts_out
$_ts_hits"
		fi
	done
	assert_eq "" "$(printf '%s' "$_ts_out" | sed '/^$/d')" "every backend local carries its function prefix"
}

test_the_locals_checker_still_discriminates() {
	# The check above passes when the checker reports nothing — which is also
	# what it does when it is broken. mawk, the awk Debian and Ubuntu install by
	# default, does not implement the interval expression the pattern used to be
	# written with, so it flagged every correctly-prefixed local and the suite
	# went red on any machine without gawk. Feeding the checker one name of each
	# kind is what tells "found nothing" apart from "cannot see anything".
	_ts_dir="$(mktemp -d)"
	_ts_sample="$_ts_dir/locals-sample.sh"
	{
		printf 'good_fn() {\n'
		printf '\t_gg_ok=1\n'
		printf '\tPLAIN_CONST=2\n'
		printf '}\n'
		printf 'bad_fn() {\n'
		printf '\t_leaky=3\n'
		printf '}\n'
	} > "$_ts_sample"

	_ts_report="$(awk -v file="sample.sh" -f "$ROOT/tests/locals.awk" "$_ts_sample")"
	rm -rf "$_ts_dir"
	assert_contains "$_ts_report" "bad_fn() assigns unprefixed '_leaky'" \
		"the checker still catches an unprefixed local"
	assert_not_contains "$_ts_report" "_gg_ok" \
		"a prefixed local is accepted"
	assert_not_contains "$_ts_report" "PLAIN_CONST" \
		"an ALL_CAPS name is accepted"
}

test_contract_is_documented() {
	# The rule is only enforceable if the next person to edit these files knows
	# about it, so common.sh must keep saying so.
	assert_contains "$(cat "$ROOT/root/usr/libexec/fcc/common.sh")" \
		"ONE global scope" "common.sh documents the shared-scope contract"
}

# ---------------------------------------------------------------------------
# Backend structure
# ---------------------------------------------------------------------------

test_backend_scripts_are_strict() {
	# `set -u` is what turns a mistyped variable into a loud failure instead of
	# an empty string silently becoming an argument.
	#
	# common.sh is the exception: it is *sourced*, so setting -u there would
	# change the shell options of whatever sourced it.
	_ts_bad=""
	for _ts_f in "$ROOT"/root/usr/libexec/fcc/*.sh; do
		case "$(basename "$_ts_f")" in
			common.sh|session-lib.sh) continue ;; # sourced, never run on its own
		esac
		grep -q '^set -u' "$_ts_f" || _ts_bad="$_ts_bad $(basename "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "every executed backend script sets -u"
}

test_common_is_sourceable() {
	# The mirror of the rule above: common.sh must NOT set -u, or sourcing it
	# would silently tighten a caller that did not ask for it.
	assert_eq "0" "$(grep -c '^set -' "$ROOT/root/usr/libexec/fcc/common.sh")" \
		"common.sh sets no shell options"
}

test_session_lib_is_sourceable() {
	# The shared session helper is sourced by session.sh and session-term.sh;
	# it must likewise leave the caller's shell options alone.
	assert_eq "0" "$(grep -c '^set -' "$ROOT/root/usr/libexec/fcc/session-lib.sh")" \
		"session-lib.sh sets no shell options"
	assert_contains "$(cat "$ROOT/root/usr/libexec/fcc/session.sh")" \
		'session-lib.sh' "session.sh sources the shared session helpers"
}

test_backend_scripts_source_common() {
	_ts_bad=""
	for _ts_f in "$ROOT"/root/usr/libexec/fcc/*.sh; do
		case "$(basename "$_ts_f")" in
			common.sh|session-lib.sh) continue ;; # sourced, never run on its own
			# Started by procd with the log path and the server command as
			# arguments; nothing drives it from the controller, so it has
			# neither a ${1:-} contract nor any use for the helpers.
			server-run.sh) continue ;;
			# The fast terminal helper shares session-lib.sh instead of
			# common.sh, so it stays small on the per-keystroke path.
			session-term.sh) continue ;;
		esac
		grep -q 'FCC_LIBDIR:-/usr/libexec/fcc}/common.sh' "$_ts_f" \
			|| _ts_bad="$_ts_bad $(basename "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "every backend script sources common.sh via FCC_LIBDIR"
}

test_backend_scripts_read_arguments() {
	# Every backend script is driven from the controller, so each one has to
	# look at $1. Multi-command scripts dispatch with `case "${1:-}" in`;
	# single-purpose ones (status.sh, doctor.sh) just test a flag. Both read it
	# as ${1:-}, which is what makes them safe under `set -u`.
	_ts_bad=""
	for _ts_f in "$ROOT"/root/usr/libexec/fcc/*.sh; do
		case "$(basename "$_ts_f")" in
			common.sh|session-lib.sh) continue ;; # sourced, never run on its own
			# Started by procd with the log path and the server command as
			# arguments; nothing drives it from the controller, so it has
			# neither a ${1:-} contract nor any use for the helpers.
			server-run.sh) continue ;;
		esac
		grep -q '\${1:-}' "$_ts_f" || _ts_bad="$_ts_bad $(basename "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "every backend script reads \${1:-}"
}

test_multi_command_scripts_dispatch() {
	_ts_bad=""
	for _ts_f in agent session session-term install update; do
		grep -q '^case "\${1:-}" in' "$ROOT/root/usr/libexec/fcc/$_ts_f.sh" \
			|| _ts_bad="$_ts_bad $_ts_f.sh"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "multi-command scripts dispatch on \$1"
}

test_backend_scripts_are_executable() {
	_ts_bad=""
	for _ts_f in "$ROOT"/root/usr/libexec/fcc/*.sh "$ROOT"/root/usr/bin/fcc-env \
	            "$ROOT"/root/etc/init.d/fcc "$ROOT"/root/etc/uci-defaults/99-fcc; do
		[ -x "$_ts_f" ] || _ts_bad="$_ts_bad $(rel "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "every installed script is executable"
}

# ---------------------------------------------------------------------------
# Section 87 prohibitions that are visible in the shell layer
# ---------------------------------------------------------------------------

test_no_shell_string_execution() {
	# Section 30: arguments are passed as an explicit argv, never concatenated
	# into a command string. `eval` and `sh -c "$var"` are the two ways that
	# rule gets broken.
	_ts_bad=""
	for _ts_f in $(backend_files); do
		grep -nE '^[^#]*\beval\b' "$_ts_f" | grep -v 'eval-able' >/dev/null 2>&1 \
			&& _ts_bad="$_ts_bad $(rel "$_ts_f"):eval"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "no eval in the backend"
}

test_no_pipe_to_shell() {
	# Section 40: the installer is downloaded to a file, hashed, then executed.
	# It is never piped into a shell.
	_ts_bad=""
	for _ts_f in $(backend_files); do
		# Comments are stripped first: install.sh's header explains the rule by
		# naming the thing it forbids.
		without_comments "$_ts_f" | grep -qE '\|[[:space:]]*(sh|ash|bash)([[:space:]]|$)' \
			&& _ts_bad="$_ts_bad $(rel "$_ts_f")"
	done
	assert_eq "" "$(printf '%s' "$_ts_bad" | sed 's/^ //')" "nothing is piped into a shell"
}

test_no_wan_bind_default() {
	# Section 87: 8082 must never be exposed on the WAN. The shipped default is
	# loopback, and the init script pins it.
	assert_contains "$(cat "$ROOT/root/etc/config/fcc")" "option bind '127.0.0.1'" \
		"the shipped bind default is loopback"
	# The literal is allowed where it is *compared*: section 50's rule has to
	# recognise a wildcard bind to decide whether the LAN-only firewall rule is
	# needed, and that is code keeping the WAN out rather than letting it in.
	# What must not exist is a default — an assignment that would make the
	# server listen on every interface.
	_ts_hits="$(grep -rnE "(option[[:space:]]+bind[[:space:]]+['\"]?0\.0\.0\.0|(bind|host|HOST)[[:space:]]*[=:][[:space:]]*['\"]?0\.0\.0\.0)" \
		"$ROOT/root" "$ROOT/luasrc" "$ROOT/htdocs" 2>/dev/null \
		| grep -v '==' | grep -v ':[[:space:]]*#' | grep -v '^[^:]*:[0-9]*:[[:space:]]*#')"
	assert_eq "" "$_ts_hits" "no bind default is a wildcard address"
}

# ---------------------------------------------------------------------------
# Server and service policy scripts
#
# These run the real backend scripts with fake init.d, remote.sh, session.sh
# and firewall.sh, recording every argv. That is how the one-server rule and
# the apply branches are checked without touching a router.
# ---------------------------------------------------------------------------

ts_lab_make() {
	_ts_lab="$(mktemp -d)"
	_ts_lib="$_ts_lab/lib"
	_ts_ans="$_ts_lab/answers"
	_ts_log="$_ts_lab/calls.log"
	_ts_init="$_ts_lab/init-fcc"
	mkdir -p "$_ts_lib" "$_ts_ans"
	cp "$ROOT/root/usr/libexec/fcc/common.sh" "$_ts_lib/common.sh"
	: > "$_ts_log"

	cat > "$_ts_init" <<'EOF'
#!/bin/sh
printf 'init %s\n' "$*" >> "$FCC_TEST_LOG"
_ans="$FCC_TEST_ANSWER_DIR/init-exit"
if [ -f "$_ans" ]; then
	exit "$(cat "$_ans")"
fi
exit 0
EOF

	cat > "$_ts_lib/remote.sh" <<'EOF'
#!/bin/sh
printf 'remote %s\n' "$*" >> "$FCC_TEST_LOG"
case "${1:-}" in
	control)
		_ans="$FCC_TEST_ANSWER_DIR/remote-control-${2:-}"
		if [ -f "$_ans" ]; then
			cat "$_ans"
			exit 0
		fi
		printf '{"ok":true,"running":false}\n'
		;;
	tunnel-stop)
		_ans="$FCC_TEST_ANSWER_DIR/remote-tunnel-exit"
		if [ -f "$_ans" ]; then
			exit "$(cat "$_ans")"
		fi
		exit 0
		;;
	*)
		printf '{"ok":true}\n'
		;;
esac
EOF

	cat > "$_ts_lib/session.sh" <<'EOF'
#!/bin/sh
printf 'session %s\n' "$*" >> "$FCC_TEST_LOG"
exit 0
EOF

	cat > "$_ts_lib/firewall.sh" <<'EOF'
#!/bin/sh
printf 'firewall %s\n' "$*" >> "$FCC_TEST_LOG"
_ans="$FCC_TEST_ANSWER_DIR/firewall-exit"
if [ -f "$_ans" ]; then
	exit "$(cat "$_ans")"
fi
exit 0
EOF

	chmod +x "$_ts_init" "$_ts_lib/remote.sh" "$_ts_lib/session.sh" "$_ts_lib/firewall.sh"
}

ts_lab_rm() {
	rm -rf "$_ts_lab"
}

ts_run_server() {
	_ts_out="$(FCC_LIBDIR="$_ts_lib" FCC_INIT_SCRIPT="$_ts_init" \
		FCC_TEST_LOG="$_ts_log" FCC_TEST_ANSWER_DIR="$_ts_ans" \
		sh "$ROOT/root/usr/libexec/fcc/server.sh" "$@" 2>&1)"
	_ts_rc=$?
	_ts_calls="$(cat "$_ts_log")"
}

ts_run_service() {
	_ts_out="$(FCC_LIBDIR="$_ts_lib" FCC_INIT_SCRIPT="$_ts_init" \
		FCC_TEST_LOG="$_ts_log" FCC_TEST_ANSWER_DIR="$_ts_ans" \
		sh "$ROOT/root/usr/libexec/fcc/service.sh" "$@" 2>&1)"
	_ts_rc=$?
	_ts_calls="$(cat "$_ts_log")"
}

test_server_start_stops_lan_then_closes_lan_sessions() {
	ts_lab_make
	ts_run_server start
	assert_eq "0" "$_ts_rc" "server.sh start exits 0"
	assert_eq "$(printf 'remote control stop\nsession close-target lan\ninit start')" \
		"$_ts_calls" "local start stops the LAN server first and closes LAN sessions"
	assert_contains "$_ts_out" '"ok":true' "start reports success"
	assert_contains "$_ts_out" '"op":"start"' "start reports its operation"
	assert_contains "$_ts_out" '"remote_stopped":true' "start reports the LAN server stopped"
	ts_lab_rm
}

test_server_start_leaves_lan_sessions_when_stop_unconfirmed() {
	ts_lab_make
	printf '{"ok":false,"error":"unreachable"}\n' > "$_ts_ans/remote-control-stop"
	ts_run_server start
	assert_eq "0" "$_ts_rc" "start still succeeds when the LAN stop fails"
	assert_eq "$(printf 'remote control stop\ninit start')" \
		"$_ts_calls" "an unconfirmed LAN stop closes no LAN sessions"
	assert_contains "$_ts_out" '"remote_stopped":false' "unconfirmed stop is reported false"
	ts_lab_rm
}

test_server_stop_closes_local_sessions_only_on_success() {
	ts_lab_make
	ts_run_server stop
	assert_eq "0" "$_ts_rc" "server.sh stop exits 0"
	assert_eq "$(printf 'init stop\nsession close-target local')" \
		"$_ts_calls" "a confirmed local stop closes local sessions"
	assert_contains "$_ts_out" '"remote_stopped":false' "stop does not touch the LAN server"
	ts_lab_rm

	ts_lab_make
	printf '1\n' > "$_ts_ans/init-exit"
	ts_run_server stop
	assert_eq "$(printf 'init stop')" "$_ts_calls" \
		"a failed local stop closes no sessions"
	assert_contains "$_ts_out" '"ok":false' "a failed local stop reports not ok"
	ts_lab_rm
}

test_server_restart_and_reload_stop_lan_before_local() {
	ts_lab_make
	ts_run_server restart
	assert_eq "$(printf 'remote control stop\nsession close-target lan\ninit restart')" \
		"$_ts_calls" "restart stops the LAN server before restarting locally"
	ts_lab_rm

	ts_lab_make
	ts_run_server reload
	assert_eq "$(printf 'remote control stop\nsession close-target lan\ninit reload')" \
		"$_ts_calls" "reload stops the LAN server before reloading locally"
	ts_lab_rm
}

test_server_invalid_operation_is_rejected() {
	ts_lab_make
	ts_run_server explode
	assert_eq "1" "$_ts_rc" "invalid operation exits 1"
	assert_eq "" "$_ts_calls" "invalid operation runs no commands"
	assert_contains "$_ts_out" '"ok":false' "invalid operation answers JSON"
	ts_lab_rm
}

test_server_remote_mode_local_stops_lan_and_tunnel() {
	ts_lab_make
	ts_run_server remote-mode local
	assert_eq "0" "$_ts_rc" "remote-mode local exits 0"
	assert_eq "$(printf 'remote control stop\nsession close-target lan\nremote tunnel-stop')" \
		"$_ts_calls" "leaving the LAN stops its server, sessions and tunnel"
	assert_contains "$_ts_out" '"ok":true' "remote-mode local reports ok"
	assert_contains "$_ts_out" '"mode":"local"' "remote-mode local echoes its mode"
	assert_contains "$_ts_out" '"local_stopped":false' "remote-mode local does not stop local"
	assert_contains "$_ts_out" '"remote_stopped":true' "remote-mode local reports the LAN stop"
	ts_lab_rm
}

test_server_remote_mode_lan_stops_local_and_tunnel() {
	ts_lab_make
	ts_run_server remote-mode lan
	assert_eq "0" "$_ts_rc" "remote-mode lan exits 0"
	assert_eq "$(printf 'init stop\nsession close-target local\nremote tunnel-stop')" \
		"$_ts_calls" "switching to the LAN stops the local server, sessions and tunnel"
	assert_contains "$_ts_out" '"local_stopped":true' "remote-mode lan reports the local stop"
	assert_contains "$_ts_out" '"remote_stopped":false' "remote-mode lan does not stop the LAN"
	ts_lab_rm

	ts_lab_make
	printf '1\n' > "$_ts_ans/init-exit"
	ts_run_server remote-mode lan
	assert_eq "$(printf 'init stop\nremote tunnel-stop')" "$_ts_calls" \
		"a failed local stop keeps local sessions"
	assert_contains "$_ts_out" '"local_stopped":false' "failed local stop reported false"
	ts_lab_rm
}

test_server_remote_control_one_server_order() {
	ts_lab_make
	ts_run_server remote-control start
	assert_eq "0" "$_ts_rc" "remote-control start exits 0"
	assert_eq "$(printf 'init stop\nsession close-target local\nremote control start')" \
		"$_ts_calls" "starting the LAN server stops local first"
	assert_contains "$_ts_out" '"ok":true' "remote-control start relays the LAN answer"
	ts_lab_rm

	ts_lab_make
	ts_run_server remote-control stop
	assert_eq "0" "$_ts_rc" "remote-control stop exits 0"
	assert_eq "$(printf 'remote control stop\nsession close-target lan')" \
		"$_ts_calls" "stopping the LAN server closes LAN sessions without stopping local"
	assert_contains "$_ts_out" '"ok":true' "remote-control stop relays the LAN answer"
	ts_lab_rm

	ts_lab_make
	printf '{"ok":false,"error":"unreachable"}\n' > "$_ts_ans/remote-control-stop"
	ts_run_server remote-control stop
	assert_eq "$(printf 'remote control stop')" "$_ts_calls" \
		"an unconfirmed LAN stop closes no LAN sessions"
	ts_lab_rm
}

test_server_missing_remote_script_is_a_backend_error() {
	ts_lab_make
	rm -f "$_ts_lib/remote.sh"
	ts_run_server remote-control start
	assert_eq "127" "$_ts_rc" "missing remote.sh exits 127"
	ts_lab_rm
}

test_service_apply_enable_restart_and_wildcard_firewall() {
	ts_lab_make
	ts_run_service apply 1 8082 0.0.0.0
	assert_eq "0" "$_ts_rc" "service.sh apply exits 0"
	assert_eq "$(printf 'init enable\ninit restart\nfirewall ensure 8082')" \
		"$_ts_calls" "enabled wildcard apply enables, restarts and opens LAN only"
	assert_contains "$_ts_out" '"ok":true' "apply reports ok"
	assert_contains "$_ts_out" '"firewall":"lan-allow"' "wildcard apply reports the firewall rule"
	ts_lab_rm

	ts_lab_make
	ts_run_service apply 1 8083 ::
	assert_eq "$(printf 'init enable\ninit restart\nfirewall ensure 8083')" \
		"$_ts_calls" "IPv6 wildcard bind also gets the LAN-only rule"
	assert_contains "$_ts_out" '"firewall":"lan-allow"' "IPv6 wildcard reports lan-allow"
	ts_lab_rm
}

test_service_apply_disable_stop_and_remove_firewall() {
	ts_lab_make
	ts_run_service apply 0 8082 127.0.0.1
	assert_eq "0" "$_ts_rc" "disabled apply exits 0"
	assert_eq "$(printf 'init stop\ninit disable\nfirewall remove')" \
		"$_ts_calls" "disabled concrete bind stops, disables and removes any rule"
	assert_contains "$_ts_out" '"firewall":"removed"' "concrete bind reports rule removed"
	ts_lab_rm

	ts_lab_make
	ts_run_service apply 1 8082 192.168.1.10
	assert_eq "$(printf 'init enable\ninit restart\nfirewall remove')" \
		"$_ts_calls" "enabled concrete bind removes a stale wildcard rule"
	ts_lab_rm
}

test_service_apply_firewall_failure_and_missing_script() {
	ts_lab_make
	printf '1\n' > "$_ts_ans/firewall-exit"
	ts_run_service apply 1 8082 0.0.0.0
	assert_contains "$_ts_out" '"ok":true' "firewall failure does not fail the apply"
	assert_contains "$_ts_out" '"firewall":"failed"' "firewall failure is reported"
	ts_lab_rm

	ts_lab_make
	rm -f "$_ts_lib/firewall.sh"
	ts_run_service apply 1 8082 0.0.0.0
	assert_eq "$(printf 'init enable\ninit restart')" "$_ts_calls" \
		"no firewall.sh means no firewall call"
	assert_contains "$_ts_out" '"firewall":"unchanged"' "missing firewall.sh leaves the state unchanged"
	ts_lab_rm
}

test_service_apply_rejects_invalid_arguments() {
	ts_lab_make
	ts_run_service apply 2 8082 127.0.0.1
	assert_eq "1" "$_ts_rc" "invalid enabled exits 1"
	assert_eq "" "$_ts_calls" "invalid enabled runs no commands"
	assert_contains "$_ts_out" '"ok":false' "invalid enabled answers JSON"

	ts_run_service apply 1 70000 127.0.0.1
	assert_eq "1" "$_ts_rc" "out-of-range port exits 1"
	assert_eq "" "$_ts_calls" "out-of-range port runs no commands"

	ts_run_service apply 1 8082 'bad bind'
	assert_eq "1" "$_ts_rc" "invalid bind exits 1"
	assert_eq "" "$_ts_calls" "invalid bind runs no commands"
	ts_lab_rm
}

# ---------------------------------------------------------------------------
# Session fast transport: session-lib.sh and session-term.sh
# ---------------------------------------------------------------------------

ts_st_lab_make() {
	_ts_st_td="$(mktemp -d)"
	mkdir -p "$_ts_st_td/bin" "$_ts_st_td/sessions"
	cat > "$_ts_st_td/bin/tmux" <<'TMUX'
#!/bin/sh
case "$1" in
	has-session) exit "${ST_HAS:-0}" ;;
	display-message)
		_pane="${ST_PANE:-101x33x0x}"
		_rest="${_pane#*x}"; _rest="${_rest#*x}"
		_dead="${_rest%%x*}"; _code="${_rest#*x}"
		case "$*" in
			*'#{pane_width}x#{pane_height}x#{pane_dead}x#{pane_dead_status}') printf '%s' "$_pane" ;;
			*'#{pane_dead_status}') printf '%s' "$_code" ;;
			*'#{pane_dead}') printf '%s' "$_dead" ;;
			*) printf '%s' "$_pane" ;;
		esac ;;
	send-keys)
		[ "${ST_SENDFAIL:-0}" = "1" ] && exit 1
		shift
		printf '%s\n' "$*" >> "$ST_LOG"
		;;
	*) exit 1 ;;
esac
TMUX
	chmod +x "$_ts_st_td/bin/tmux"
	: > "$_ts_st_td/sent"
}

ts_st_lab_rm() { rm -rf "$_ts_st_td"; }

ts_st_run() {
	env FCC_LIBEXEC="$ROOT/root/usr/libexec/fcc" \
		FCC_TMUX="$_ts_st_td/bin/tmux" \
		FCC_SESSIONS_DIR="$_ts_st_td/sessions" \
		ST_LOG="$_ts_st_td/sent" \
		"$ROOT/root/usr/libexec/fcc/session-term.sh" "$@"
}

test_session_term_pane_reports_state_and_prepares_scratch() {
	ts_st_lab_make
	ST_PANE="101x33x1x9"
	export ST_PANE
	_ts_st_out="$(ts_st_run pane fcc-dsh-001 2>"$_ts_st_td/err")"
	_ts_st_rc=$?
	unset ST_PANE
	assert_eq "0" "$_ts_st_rc" "pane exits 0"
	assert_contains "$_ts_st_out" '{"ok":true}' "pane prints the ready record first"
	assert_contains "$_ts_st_out" '"cols":101' "pane reports its grid width"
	assert_contains "$_ts_st_out" '"rows":33' "pane reports its grid height"
	assert_contains "$_ts_st_out" '"alive":false' "pane reports a dead pane as dead"
	assert_contains "$_ts_st_out" '"exit_code":9' "pane reports the exit status"
	assert_file "$_ts_st_td/sessions/fcc-dsh-001.out"
	assert_file "$_ts_st_td/sessions/fcc-dsh-001.base"
	assert_eq "0" "$(cat "$_ts_st_td/sessions/fcc-dsh-001.base")" \
		"a new session starts with base offset zero"

	_ts_st_out="$(ts_st_run recheck fcc-dsh-001 2>/dev/null)"
	assert_contains "$_ts_st_out" '"cols":101' "recheck prints only the pane record"
	assert_not_contains "$_ts_st_out" '"ok":true' "recheck has no ready line"

	_ts_st_out="$(ts_st_run alive fcc-dsh-001 2>/dev/null)"
	assert_eq "0" "$?" "alive returns 0 while tmux knows the session"

	ST_PANE="101x33x1x9"
	export ST_PANE
	_ts_st_out="$(ts_st_run alive fcc-dsh-001 2>/dev/null)"
	_ts_st_rc=$?
	unset ST_PANE
	assert_eq "1" "$_ts_st_rc" \
		"alive returns 1 for a dead pane retained by remain-on-exit"
	ST_HAS=1
	export ST_HAS
	_ts_st_out="$(ts_st_run alive fcc-dsh-001 2>/dev/null)"
	_ts_st_rc=$?
	unset ST_HAS
	assert_eq "1" "$_ts_st_rc" "alive returns 1 when the session is gone"

	_ts_st_out="$(ts_st_run pane 'fcc-dsh-001;rm' 2>/dev/null)"
	assert_eq "2" "$?" "pane rejects a bad session name with status 2"
	assert_contains "$_ts_st_out" 'invalid session' "pane names the rejected session"
	ts_st_lab_rm
}

test_session_term_input_forwards_hex_to_tmux() {
	ts_st_lab_make
	_ts_st_out="$(ts_st_run input fcc-dsh-001 6c73 2>/dev/null)"
	assert_eq "0" "$?" "input exits 0"
	assert_eq '{"ok":true}' "$_ts_st_out" "input acknowledges valid bytes"
	assert_eq "-t fcc-dsh-001 -H 6c 73" "$(cat "$_ts_st_td/sent")" \
		"tmux receives one hex byte per argument"

	: > "$_ts_st_td/sent"
	_ts_st_out="$(ts_st_run input fcc-dsh-001 68 69 2>/dev/null)"
	assert_eq "0" "$?" "space-separated hex is accepted"
	assert_eq "-t fcc-dsh-001 -H 68 69" "$(cat "$_ts_st_td/sent")" \
		"space-separated hex reaches tmux unchanged"

	: > "$_ts_st_td/sent"
	_ts_st_out="$(ts_st_run input fcc-dsh-001 6 2>/dev/null)"
	assert_eq "2" "$?" "odd-length hex is rejected with status 2"
	assert_contains "$_ts_st_out" 'invalid input encoding' "odd-length hex names the encoding"
	_ts_st_out="$(ts_st_run input fcc-dsh-001 zz 2>/dev/null)"
	assert_eq "2" "$?" "non-hex data is rejected with status 2"
	assert_eq "" "$(cat "$_ts_st_td/sent")" "rejected bytes never reach tmux"

	ST_SENDFAIL=1
	export ST_SENDFAIL
	_ts_st_out="$(ts_st_run input fcc-dsh-001 6c73 2>/dev/null)"
	_ts_st_rc=$?
	unset ST_SENDFAIL
	assert_eq "1" "$_ts_st_rc" "a tmux send failure exits 1"
	assert_contains "$_ts_st_out" 'session not found' "a send failure reports the missing session"
	_ts_st_out="$(ts_st_run input 'fcc-nope-001;x' 41 2>/dev/null)"
	assert_eq "2" "$?" "input rejects a bad session name with status 2"
	assert_contains "$_ts_st_out" 'invalid session' "input names the rejected session"
	ts_st_lab_rm
}

test_session_term_trim_keeps_the_scrollback_inode() {
	ts_st_lab_make
	_ts_st_f="$_ts_st_td/sessions/fcc-dsh-001.out"
	head -c 4194305 /dev/zero | tr '\0' 'a' > "$_ts_st_f"
	printf '0' > "$_ts_st_td/sessions/fcc-dsh-001.base"
	_ts_st_ino_before="$(ls -i "$_ts_st_f" | awk '{print $1}')"
	ST_PANE="80x24x0x"
	export ST_PANE
	ts_st_run pane fcc-dsh-001 >/dev/null 2>&1
	unset ST_PANE
	_ts_st_ino_after="$(ls -i "$_ts_st_f" | awk '{print $1}')"
	assert_eq "$_ts_st_ino_before" "$_ts_st_ino_after" \
		"trimming keeps the scrollback inode"
	assert_eq "1048576" "$(wc -c < "$_ts_st_f" | tr -d ' ')" \
		"the scrollback is cut to the trim target"
	assert_eq "3145729" "$(cat "$_ts_st_td/sessions/fcc-dsh-001.base")" \
		"the base advances by exactly the dropped bytes"
	# pipe-pane's open append stream still reaches the visible file.
	printf 'ZZ' >> "$_ts_st_f"
	assert_eq "1048578" "$(wc -c < "$_ts_st_f" | tr -d ' ')" \
		"bytes appended after trimming land in the same file"
	assert_eq "ZZ" "$(tail -c 2 "$_ts_st_f")" \
		"and their content is visible at the end"
	ts_st_lab_rm
}

tests_main
