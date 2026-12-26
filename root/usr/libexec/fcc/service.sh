#!/bin/sh
# luci-app-fcc — service apply policy.
#
# The controller stores fcc.main in UCI and then hands the values to this
# script. What "apply" means is policy: enable + restart when enabled, stop +
# disable when not, and reconcile the LAN-only firewall rule for a wildcard
# bind. Every command is run with an explicit argv; no request text reaches a
# shell string.
#
# Usage:
#   service.sh apply <enabled> <port> <bind>

set -u
. "${FCC_LIBDIR:-/usr/libexec/fcc}/common.sh"

_FCC_SV_LIB="${FCC_LIBDIR:-/usr/libexec/fcc}"
_FCC_SV_INIT="${FCC_INIT_SCRIPT:-/etc/init.d/fcc}"

# Locals are prefixed `_fsv_` (POSIX sh has one global scope with common.sh).

fsv_init() {
	[ -x "$_FCC_SV_INIT" ] || return 0
	"$_FCC_SV_INIT" "$@" >/dev/null 2>&1 || true
	return 0
}

fsv_cmd_apply() {
	_fsv_enabled="${1:-}"
	_fsv_port="${2:-}"
	_fsv_bind="${3:-}"

	case "$_fsv_enabled" in
		0|1) : ;;
		*)
			printf '{"ok":false,"error":"invalid enabled value"}\n'
			return 1 ;;
	esac
	case "$_fsv_port" in
		''|*[!0-9]*)
			printf '{"ok":false,"error":"invalid port"}\n'
			return 1 ;;
	esac
	if [ "$_fsv_port" -lt 1 ] || [ "$_fsv_port" -gt 65535 ]; then
		printf '{"ok":false,"error":"invalid port"}\n'
		return 1
	fi
	case "$_fsv_bind" in
		''|*[!0-9a-fA-F:.]*)
			printf '{"ok":false,"error":"invalid bind address"}\n'
			return 1 ;;
	esac

	if [ "$_fsv_enabled" = "1" ]; then
		fsv_init enable
		fsv_init restart
	else
		fsv_init stop
		fsv_init disable
	fi

	_fsv_fw="unchanged"
	if [ -f "$_FCC_SV_LIB/firewall.sh" ]; then
		case "$_fsv_bind" in
			0.0.0.0|::)
				if "$_FCC_SV_LIB/firewall.sh" ensure "$_fsv_port" >/dev/null 2>&1; then
					_fsv_fw="lan-allow"
				else
					_fsv_fw="failed"
				fi ;;
			*)
				"$_FCC_SV_LIB/firewall.sh" remove >/dev/null 2>&1 || true
				_fsv_fw="removed" ;;
		esac
	fi

	printf '{"ok":true,"firewall":%s}\n' "$(fcc_json_str "$_fsv_fw")"
	return 0
}

case "${1:-}" in
	apply)
		shift
		fsv_cmd_apply "${1:-}" "${2:-}" "${3:-}" ;;
	*)
		printf '{"ok":false,"error":"unknown command"}\n'
		exit 1 ;;
esac
