#!/bin/sh
# luci-app-fcc — Web Console session helpers shared by session.sh and the
# fast transport's session-term.sh.
#
# Sourced, never executed: no `set -u` here (the callers own their shell
# options), and every name follows the per-function-tagged-local contract
# described at the top of common.sh. The only top-level entries are constants
# and the function definitions themselves.

SESSION_TMUX="${FCC_TMUX:-tmux}"
MAX_OUT_BYTES="${MAX_OUT_BYTES:-${FCC_MAX_OUT_BYTES:-4194304}}"
TRIM_TO_BYTES="${TRIM_TO_BYTES:-${FCC_TRIM_TO_BYTES:-1048576}}"

out_file()  { printf '%s/%s.out'  "$SESSDIR" "$1"; }
base_file() { printf '%s/%s.base' "$SESSDIR" "$1"; }
# Which machine the session's agent runs on: `local`, or `lan` for a pane that
# is an ssh client to the machine the Configuration tab points at. Written once
# when the session is created, because the target can change afterwards while
# the session keeps running where it started — the tab badge has to describe
# the session, not the page's current setting.
target_file() { printf '%s/%s.target' "$SESSDIR" "$1"; }
# A pending close armed by the standalone browser window, and the counter that
# tells a closed window apart from a reloaded one. See cmd_close_later().
closing_file() { printf '%s/%s.closing' "$SESSDIR" "$1"; }
gen_file()     { printf '%s/%s.gen'     "$SESSDIR" "$1"; }

session_exists() {
	"$SESSION_TMUX" has-session -t "$1" 2>/dev/null
}

# A session whose pane process has exited. Sessions are created with
# remain-on-exit on, so tmux keeps the dead pane instead of destroying the
# session outright: that is the only way to answer section 74's "Exit code: N"
# after the agent has already gone. cmd_cleanup() is what eventually reaps them.
session_dead() {
	[ "$("$SESSION_TMUX" display-message -p -t "$1" '#{pane_dead}' 2>/dev/null)" = "1" ]
}

# The dead pane's exit status, or nothing when tmux cannot report one (an older
# tmux without pane_dead_status, or a session that is still alive). Reporting no
# code is better than reporting a wrong one.
session_exit_code() {
	_sxc_v="$("$SESSION_TMUX" display-message -p -t "$1" '#{pane_dead_status}' 2>/dev/null)"
	case "$_sxc_v" in ''|*[!0-9]*) return 1 ;; esac
	printf '%s' "$_sxc_v"
}

# True while the pane's process is still running: the session exists and the
# pane is not dead.
session_live() {
	session_exists "$1" || return 1
	session_dead "$1" && return 1
	return 0
}

# Validate the session id grammar without consulting agents.conf. This is the
# fast path's self-validation: the CGI has already rejected unknown agents, and
# the grammar alone keeps every name handed to tmux or a path builder inert.
session_valid_name() {
	_sv_name="${1:-}"
	case "$_sv_name" in
		fcc-*-[0-9][0-9][0-9]) : ;;
		*) return 1 ;;
	esac
	_sv_agent="${_sv_name#fcc-}"
	_sv_agent="${_sv_agent%-[0-9][0-9][0-9]}"
	[ -n "$_sv_agent" ] || return 1
	[ "${#_sv_agent}" -le 16 ] || return 1
	case "$_sv_agent" in *[!a-z0-9]*) return 1 ;; esac
	return 0
}

# One compact JSON line describing the pane's grid and lifecycle state. Any
# value tmux cannot report becomes null, and alive is false unless tmux
# explicitly says the pane is not dead.
session_pane_info() {
	_spi_v="$("$SESSION_TMUX" display-message -p -t "$1" '#{pane_width}x#{pane_height}x#{pane_dead}x#{pane_dead_status}' 2>/dev/null)"
	_spi_cols=null
	_spi_rows=null
	_spi_alive=false
	_spi_exit=null
	case "$_spi_v" in
		*x*x*x*)
			_spi_c="${_spi_v%%x*}"
			_spi_rest="${_spi_v#*x}"
			_spi_r="${_spi_rest%%x*}"
			_spi_rest="${_spi_rest#*x}"
			_spi_d="${_spi_rest%%x*}"
			_spi_code="${_spi_rest#*x}"
			case "$_spi_c" in ''|*[!0-9]*) : ;; *) _spi_cols="$_spi_c" ;; esac
			case "$_spi_r" in ''|*[!0-9]*) : ;; *) _spi_rows="$_spi_r" ;; esac
			[ "$_spi_d" = "0" ] && _spi_alive=true
			if [ "$_spi_d" = "1" ]; then
				case "$_spi_code" in ''|*[!0-9]*) : ;; *) _spi_exit="$_spi_code" ;; esac
			fi
			;;
	esac
	printf '{"cols":%s,"rows":%s,"alive":%s,"exit_code":%s}\n' \
		"$_spi_cols" "$_spi_rows" "$_spi_alive" "$_spi_exit"
}

# Send hex-encoded bytes to a pane. tmux's `send-keys -H` expects one hex byte
# per argv word: a contiguous word like 6869 is silently ignored, while
# `-H 68 69` types "hi". Split contiguous and space-separated input into pairs
# with shell builtins only, so a keystroke spawns no helper process.
session_send_hex() {
	_ssh_name="${1:-}"
	if [ "$#" -gt 0 ]; then
		shift
	fi
	_ssh_hexs="$*"
	case "$_ssh_hexs" in *[!0-9A-Fa-f\ ]*) return 2 ;; esac
	_ssh_nib=""
	set --
	for _ssh_word in $_ssh_hexs; do
		_ssh_w="$_ssh_word"
		while [ -n "$_ssh_w" ]; do
			_ssh_rest="${_ssh_w#?}"
			_ssh_ch="${_ssh_w%"$_ssh_rest"}"
			_ssh_w="$_ssh_rest"
			if [ -z "$_ssh_nib" ]; then
				_ssh_nib="$_ssh_ch"
			else
				set -- "$@" "$_ssh_nib$_ssh_ch"
				_ssh_nib=""
			fi
		done
	done
	[ -z "$_ssh_nib" ] || return 2
	[ "$#" -gt 0 ] || return 0
	"$SESSION_TMUX" send-keys -t "$_ssh_name" -H "$@" 2>/dev/null
}

# Trim the scrollback file when it grows too large, advancing the base offset so
# absolute offsets stay meaningful for connected clients. The tail is copied
# back over the same inode rather than renamed into place: `tmux pipe-pane`'s
# `cat >> file` holds the original inode, so an atomic rename would leave the
# pane writing to an unlinked file and every later byte would be invisible.
maybe_trim() {
	_mt_name="$1"
	_mt_f="$(out_file "$_mt_name")"; _mt_b="$(base_file "$_mt_name")"
	[ -r "$_mt_f" ] || return 0
	_mt_sz="$(wc -c < "$_mt_f" 2>/dev/null)"
	_mt_sz="${_mt_sz##* }"
	case "$_mt_sz" in ''|*[!0-9]*) return 0 ;; esac
	[ "$_mt_sz" -le "$MAX_OUT_BYTES" ] && return 0
	_mt_base="$(cat "$_mt_b" 2>/dev/null || echo 0)"
	case "$_mt_base" in ''|*[!0-9]*) _mt_base=0 ;; esac
	_mt_drop=$(( _mt_sz - TRIM_TO_BYTES ))
	[ "$_mt_drop" -gt 0 ] || return 0
	_mt_tmp="$_mt_f.tmp.$$"
	if ! tail -c "$TRIM_TO_BYTES" "$_mt_f" > "$_mt_tmp" 2>/dev/null; then
		rm -f "$_mt_tmp"
		return 0
	fi
	_mt_keep="$(wc -c < "$_mt_tmp" 2>/dev/null)"
	_mt_keep="${_mt_keep##* }"
	case "$_mt_keep" in ''|*[!0-9]*)
		rm -f "$_mt_tmp"
		return 0
		;;
	esac
	if cat "$_mt_tmp" > "$_mt_f" 2>/dev/null; then
		printf '%s' "$(( _mt_base + _mt_sz - _mt_keep ))" > "$_mt_b"
	fi
	rm -f "$_mt_tmp"
}

# Canonicalise a base path the same way common.sh's fcc_canon_base() does, using
# builtins only. session-term.sh runs on every pane poll and must not pay for a
# dozen helper forks before it can print the ready line.
session_canon_base() {
	_scb_raw="${1:-}"
	_scb_clean=""
	while [ -n "$_scb_raw" ]; do
		_scb_rest="${_scb_raw#?}"
		_scb_ch="${_scb_raw%"$_scb_rest"}"
		_scb_raw="$_scb_rest"
		case "$_scb_ch" in
			' '|'	'|'
'|'
') : ;;
			*) _scb_clean="$_scb_clean$_scb_ch" ;;
		esac
	done
	[ -n "$_scb_clean" ] || _scb_clean="${FCC_DEFAULT_BASE:-/opt}"
	case "$_scb_clean" in
		*[\ \'\"\`\$\;\&\|\<\>\(\)\{\}\*\!\?\~]*)
			return 1
			;;
	esac
	case "$_scb_clean" in
		/*) : ;;
		*) return 1 ;;
	esac
	_scb_out=""
	_scb_slash=0
	while [ -n "$_scb_clean" ]; do
		_scb_rest="${_scb_clean#?}"
		_scb_ch="${_scb_clean%"$_scb_rest"}"
		_scb_clean="$_scb_rest"
		if [ "$_scb_ch" = "/" ]; then
			[ "$_scb_slash" = 1 ] && continue
			_scb_slash=1
		else
			_scb_slash=0
		fi
		_scb_out="$_scb_out$_scb_ch"
	done
	[ -n "$_scb_out" ] || _scb_out="/"
	case "$_scb_out" in
		*/) _scb_out="${_scb_out%/}" ;;
	esac
	[ -n "$_scb_out" ] || _scb_out="/"
	case "$_scb_out" in
		/|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/tmp|/tmp/*|\
		/var|/var/*|/etc|/etc/*|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|\
		/lib|/lib/*|/lib64|/lib64/*|/rom|/rom/*|/overlay|/overlay/*|\
		/root|/root/*)
			return 1
			;;
	esac
	case "$_scb_out" in
		*/../*|*/..|../*|..)
			return 1
			;;
	esac
	printf '%s' "$_scb_out"
	return 0
}

# Read fcc.main.install_path from /etc/config/fcc without forking. Only a named
# `main` section is considered, matching `uci get fcc.main.install_path`.
session_read_install_path() {
	_sri_conf="${FCC_UCI_CONF:-/etc/config/fcc}"
	_sri_in_main=0
	_sri_value=""
	[ -r "$_sri_conf" ] || return 1
	case "$-" in
		*f*) _sri_hadf=1 ;;
		*) _sri_hadf=0; set -f ;;
	esac
	while IFS= read -r _sri_line || [ -n "$_sri_line" ]; do
		set -- $_sri_line
		case "${1:-}" in
			config)
				if [ "${2:-}" = "fcc" ]; then
					_sri_name="${3:-}"
					case "$_sri_name" in
						\'*\') _sri_name="${_sri_name#\'}"; _sri_name="${_sri_name%\'}" ;;
						\"*\") _sri_name="${_sri_name#\"}"; _sri_name="${_sri_name%\"}" ;;
					esac
					if [ "$_sri_name" = "main" ]; then
						_sri_in_main=1
					else
						_sri_in_main=0
					fi
				else
					_sri_in_main=0
				fi
				;;
			option)
				if [ "$_sri_in_main" = 1 ] && [ "${2:-}" = "install_path" ]; then
					_sri_value="${3:-}"
					case "$_sri_value" in
						\'*\') _sri_value="${_sri_value#\'}"; _sri_value="${_sri_value%\'}" ;;
						\"*\") _sri_value="${_sri_value#\"}"; _sri_value="${_sri_value%\"}" ;;
					esac
				fi
				;;
		esac
	done < "$_sri_conf"
	[ "$_sri_hadf" = 1 ] || set +f
	[ -n "$_sri_value" ] || return 1
	printf '%s' "$_sri_value"
}

session_default_dir() {
	if [ -n "${FCC_SESSIONS_DIR:-}" ]; then
		printf '%s' "$FCC_SESSIONS_DIR"
		return 0
	fi
	_sdd_raw="$(session_read_install_path 2>/dev/null || true)"
	_sdd_base="$(session_canon_base "${_sdd_raw:-${FCC_DEFAULT_BASE:-/opt}}")" \
		|| _sdd_base="$(session_canon_base "${FCC_DEFAULT_BASE:-/opt}")" \
		|| _sdd_base=/opt
	case "$_sdd_base" in
		*/) _sdd_base="${_sdd_base%/}" ;;
	esac
	case "/$_sdd_base/" in
		*/fcc/) : ;;
		*) _sdd_base="$_sdd_base/fcc" ;;
	esac
	printf '%s/sessions' "$_sdd_base"
}
