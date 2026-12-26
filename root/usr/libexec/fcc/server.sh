#!/bin/sh
# luci-app-fcc — FCC Server control policy.
#
# The one-server rule lives here: starting or restarting this router's server
# stops the LAN server first, switching to the LAN stops this router's server,
# and the matching agent sessions are closed only when the stop was confirmed.
# init.d, remote.sh and session.sh are concrete commands; this script owns the
# order between them and answers in JSON, so the ucode controller only commits
# UCI and relays the result.
#
# Usage:
#   server.sh start|stop|restart|enable|disable|reload
#   server.sh remote-mode local|lan
#   server.sh remote-control start|stop|restart

set -u
. "${FCC_LIBDIR:-/usr/libexec/fcc}/common.sh"

_FCC_SE_LIB="${FCC_LIBDIR:-/usr/libexec/fcc}"
_FCC_SE_INIT="${FCC_INIT_SCRIPT:-/etc/init.d/fcc}"

# All locals below are prefixed `_fse_` because POSIX sh has one global scope
# shared with the functions sourced from common.sh.

fse_remote() {
	# Run remote.sh and leave its stdout in _fse_remote_out. A missing script
	# follows the shell's own 127 convention, with no output.
	_fse_remote_out=""
	_fse_remote_missing=false
	if [ ! -f "$_FCC_SE_LIB/remote.sh" ]; then
		_fse_remote_code=127
		_fse_remote_missing=true
		return 0
	fi
	_fse_remote_out="$("$_FCC_SE_LIB/remote.sh" "$@" 2>/dev/null)"
	_fse_remote_code=$?
	return 0
}

fse_json_ok() {
	# remote.sh writes its documents compact, and every answer carries `ok` as
	# its first field. Only the literal true counts as confirmation.
	case "$1" in
		'{"ok":true,'*|'{"ok":true}'*) return 0 ;;
		*) return 1 ;;
	esac
}

fse_close_target() {
	if [ -f "$_FCC_SE_LIB/session.sh" ]; then
		"$_FCC_SE_LIB/session.sh" close-target "$1" >/dev/null 2>&1 || true
	fi
	return 0
}

fse_init() {
	if [ -x "$_FCC_SE_INIT" ]; then
		"$_FCC_SE_INIT" "$@" >/dev/null 2>&1 || true
	fi
	return 0
}

fse_stop_remote() {
	# Sets _fse_stopped=true only when the far side confirmed the stop. An
	# unreadable answer leaves sessions alone, the same way the controller did.
	_fse_stopped=false
	fse_remote control stop
	if fse_json_ok "$_fse_remote_out"; then
		fse_close_target lan
		_fse_stopped=true
	fi
	return 0
}

fse_tunnel_stop() {
	if [ -f "$_FCC_SE_LIB/remote.sh" ]; then
		"$_FCC_SE_LIB/remote.sh" tunnel-stop >/dev/null 2>&1 || true
	fi
	return 0
}

fse_cmd_local() {
	# server.sh <op> — one lifecycle verb on this router's FCC server.
	_fse_op="${1:-}"
	case "$_fse_op" in
		start|stop|restart|enable|disable|reload) : ;;
		*)
			printf '{"ok":false,"error":"invalid operation"}\n'
			return 1 ;;
	esac

	_fse_remote_stopped=false
	case "$_fse_op" in
		start|restart|reload)
			fse_stop_remote
			_fse_remote_stopped="$_fse_stopped" ;;
	esac

	_fse_out=""
	_fse_code=127
	if [ -x "$_FCC_SE_INIT" ]; then
		_fse_out="$("$_FCC_SE_INIT" "$_fse_op" 2>/dev/null)"
		_fse_code=$?
	fi
	if [ "$_fse_op" = "stop" ] && [ "$_fse_code" -eq 0 ]; then
		fse_close_target local
	fi

	printf '{"ok":%s,"op":%s,"remote_stopped":%s,"output":%s}\n' \
		"$( [ "$_fse_code" -eq 0 ] && printf true || printf false )" \
		"$(fcc_json_str "$_fse_op")" \
		"$_fse_remote_stopped" \
		"$(fcc_json_str "$(printf '%s' "$_fse_out" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')")"
	return 0
}

fse_cmd_remote_mode() {
	_fse_mode="${1:-}"
	case "$_fse_mode" in
		local|lan) : ;;
		*)
			printf '{"ok":false,"error":"invalid control target"}\n'
			return 1 ;;
	esac

	_fse_remote_stopped=false
	if [ "$_fse_mode" = "local" ]; then
		fse_stop_remote
		_fse_remote_stopped="$_fse_stopped"
	fi

	_fse_local_stopped=false
	if [ "$_fse_mode" = "lan" ]; then
		if [ -x "$_FCC_SE_INIT" ] && "$_FCC_SE_INIT" stop >/dev/null 2>&1; then
			_fse_local_stopped=true
			fse_close_target local
		fi
	fi
	fse_tunnel_stop

	printf '{"ok":true,"mode":%s,"local_stopped":%s,"remote_stopped":%s}\n' \
		"$(fcc_json_str "$_fse_mode")" \
		"$_fse_local_stopped" \
		"$_fse_remote_stopped"
	return 0
}

fse_cmd_remote_control() {
	_fse_op="${1:-}"
	case "$_fse_op" in
		start|stop|restart) : ;;
		*)
			printf '{"ok":false,"error":"invalid operation"}\n'
			return 1 ;;
	esac

	# The LAN is the other half of the one-server rule: starting or restarting
	# there stops this router's server first, and only a confirmed stop closes
	# the local sessions.
	if [ "$_fse_op" != "stop" ]; then
		if [ -x "$_FCC_SE_INIT" ] && "$_FCC_SE_INIT" stop >/dev/null 2>&1; then
			fse_close_target local
		fi
	fi

	fse_remote control "$_fse_op"
	if [ "$_fse_remote_missing" = "true" ]; then
		# No remote.sh at all: the controller turns this into the same
		# missing-backend error it raises for every other script.
		return 127
	fi
	if [ -z "$_fse_remote_out" ]; then
		_fse_remote_out="{}"
	fi
	if [ "$_fse_op" = "stop" ] && fse_json_ok "$_fse_remote_out"; then
		fse_close_target lan
	fi
	printf '%s\n' "$_fse_remote_out"
	return 0
}

case "${1:-}" in
	remote-mode)
		shift
		fse_cmd_remote_mode "${1:-}" ;;
	remote-control)
		shift
		fse_cmd_remote_control "${1:-}" ;;
	*)
		fse_cmd_local "${1:-}" ;;
esac
