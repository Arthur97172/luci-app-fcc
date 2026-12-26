#!/bin/sh
# luci-app-fcc — terminal fast-transport subcommands.
#
# Called by the ucode fcc-term CGI (term.uc) instead of sourcing the full
# session manager. Three jobs, each self-validating its arguments so the shell
# boundary stays inert even if the CGI is ever bypassed:
#
#   session-term.sh pane <name>
#       Print {"ok":true} immediately, then one JSON line describing the pane's
#       grid/lifecycle. The ready line is what lets the CGI overlap its wait
#       with this process instead of waiting for tmux first.
#   session-term.sh recheck <name>
#       Print only the pane JSON line (used after the session died mid-wait).
#   session-term.sh alive <name>
#       Silent; exit 0 while tmux knows the session and its pane is still
#       running, 1 otherwise. remain-on-exit keeps a dead session's name, so
#       has-session alone would call a dead pane alive.
#   session-term.sh input <name> <hex...>
#       Validate and forward hex bytes to tmux send-keys -H.
#
# JSON is compact, one line per record; exit status 2 means a rejected
# argument, 1 means tmux could not deliver the input.

set -u
. "${FCC_LIBDIR:-${FCC_LIBEXEC:-/usr/libexec/fcc}}/session-lib.sh"

SESSDIR="$(session_default_dir)"
if [ -z "${FCC_SESSIONS_DIR:-}" ]; then
	if [ ! -d "$SESSDIR" ] || [ ! -w "$SESSDIR" ]; then
		SESSDIR="/tmp/fcc-sessions"
	fi
fi

term_pane() {
	_tp_name="${1:-}"
	session_valid_name "$_tp_name" || {
		printf '{"error":"invalid session"}\n'
		return 2
	}
	maybe_trim "$_tp_name"

	_tp_out="$(out_file "$_tp_name")"
	_tp_base="$(base_file "$_tp_name")"
	if [ ! -e "$_tp_out" ] || [ ! -e "$_tp_base" ]; then
		if session_exists "$_tp_name"; then
			[ -e "$_tp_out" ] || : > "$_tp_out" 2>/dev/null
			[ -e "$_tp_base" ] || printf '0' > "$_tp_base" 2>/dev/null
		fi
	fi

	printf '{"ok":true}\n'
	session_pane_info "$_tp_name"
	return 0
}

term_recheck() {
	_tr_name="${1:-}"
	session_valid_name "$_tr_name" || {
		printf '{"error":"invalid session"}\n'
		return 2
	}
	session_pane_info "$_tr_name"
	return 0
}

term_alive() {
	_ta_name="${1:-}"
	session_valid_name "$_ta_name" || return 2
	session_live "$_ta_name"
}

term_input() {
	_ti_name="${1:-}"
	session_valid_name "$_ti_name" || {
		printf '{"error":"invalid session"}\n'
		return 2
	}
	shift
	_ti_hex="$*"
	case "$_ti_hex" in
		*[!0-9A-Fa-f\ ]*)
			printf '{"error":"invalid input encoding"}\n'
			return 2
			;;
	esac
	[ -n "$_ti_hex" ] || {
		printf '{"ok":true}\n'
		return 0
	}
	session_send_hex "$_ti_name" "$_ti_hex"
	_ti_rc=$?
	if [ "$_ti_rc" -eq 2 ]; then
		printf '{"error":"invalid input encoding"}\n'
		return 2
	fi
	if [ "$_ti_rc" -ne 0 ]; then
		printf '{"error":"session not found"}\n'
		return 1
	fi
	printf '{"ok":true}\n'
	return 0
}

case "${1:-}" in
	pane)    term_pane "${2:-}" ;;
	recheck) term_recheck "${2:-}" ;;
	alive)   term_alive "${2:-}" ;;
	input)
		if [ "$#" -gt 0 ]; then
			shift
		fi
		term_input "$@"
		;;
	*)
		printf '{"error":"unknown action"}\n'
		exit 2
		;;
esac
