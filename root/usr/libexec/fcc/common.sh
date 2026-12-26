#!/bin/sh
# luci-app-fcc — common shell helpers.
#
# POSIX sh (busybox ash). This file is *sourced*, never executed directly.
# It provides path canonicalisation, UCI access, agent-registry parsing, JSON
# emission, logging with secret redaction and a few /proc readers.
#
# Security contract (DESIGN_SPEC.md section 30):
#   * No function here ever passes user input to `eval` or to a shell string.
#   * Agent ids and session ids are validated against fixed grammars.
#   * Filesystem paths are canonicalised and rejected if they point at system
#     directories.
#   * All command execution goes through explicit argv, never through a
#     concatenated command string.
#
# Variable-naming contract: POSIX sh has ONE global scope shared by every
# function, and callers run with `set -u`. A helper that assigns a bare name
# like `_name` therefore clobbers its caller's `_name`, and a helper that
# `unset`s it makes the caller die with "parameter not set". Every local in
# this file is therefore prefixed with a per-function tag (`_ug_`, `_lg_`, ...)
# and helpers never unset anything they did not create.

# ---------------------------------------------------------------------------
# Constants / defaults
# ---------------------------------------------------------------------------
# Shared runtime constants live in runtime.conf so the shell backend and the
# ucode API layer read one source. The path is found relative to FCC_LIBDIR
# when it is set (development trees and tests); the default resolves to
# /usr/share/luci-app-fcc/runtime.conf on an installed router.
_frc_conf="${FCC_RUNTIME_CONF:-${FCC_LIBDIR:-/usr/libexec/fcc}/../../share/luci-app-fcc/runtime.conf}"
if [ -r "$_frc_conf" ]; then
	. "$_frc_conf"
fi
unset _frc_conf

# Fallbacks for a tree that sources common.sh without the installed conf file.
FCC_AGENTS_CONF="${FCC_AGENTS_CONF:-/usr/share/luci-app-fcc/agents.conf}"
FCC_VERSION_FILE="${FCC_VERSION_FILE:-/usr/share/luci-app-fcc/VERSION}"
FCC_DEFAULT_BASE="${FCC_DEFAULT_BASE:-/opt}"
# Where an install sets its rollback copies aside (UCI fcc.main.backup_path).
#
# This used to be <root>/backup, on the same filesystem as the runtime — which
# is what made moving the previous runtime aside an instant rename. It is a
# setting of its own now, because the copy is the largest thing an install
# writes (a data/ copy measured 273 MB on the test router) and the install path
# is often the small flash the runtime itself barely fits on.
#
# /tmp is the default, and therefore the one path fcc_canon_backup_path()
# accepts that fcc_canon_base() refuses: on OpenWrt it is tmpfs, so a copy that
# is never read again disappears at the next reboot instead of occupying flash.
# The copy is deleted as soon as the run ends either way — on success it is not
# needed, on failure it has just been rolled back — so what normally lives here
# between runs is nothing at all.
FCC_DEFAULT_BACKUP="${FCC_DEFAULT_BACKUP:-/tmp/fcc}"
FCC_LOCK_DIR="${FCC_LOCK_DIR:-/var/lock}"
FCC_LOCK_FALLBACK_DIR="${FCC_LOCK_FALLBACK_DIR:-/tmp}"
FCC_LOCK_STALE_SECS="${FCC_LOCK_STALE_SECS:-3600}"
FCC_JOB_LOG_FALLBACK_DIR="${FCC_JOB_LOG_FALLBACK_DIR:-/tmp/fcc-logs}"
if [ -z "${FCC_JOB_MARKER:-}" ]; then
	FCC_JOB_MARKER='===== fcc job start '
fi
if [ -z "${FCC_JOB_NOTE_PREFIX:-}" ]; then
	FCC_JOB_NOTE_PREFIX='--- fcc: '
fi
FCC_HZ="${FCC_HZ:-100}"                 # clock ticks per second (OpenWrt default)
FCC_VERSION_CACHE_TTL="${FCC_VERSION_CACHE_TTL:-60}"
FCC_SESSION_PREFIX="fcc-"

# The free space, in MB, that an install must have. Two gates apply it and they
# are two views of one requirement — is there room for the FCC runtime and the
# agents on top of it — so the number lives in one place rather than being typed
# into each of them, where the two would eventually disagree. doctor.sh applies
# it before an install is allowed to start (section 3.6.4); install.sh applies
# it again immediately before it writes (section 23 step 3).
#
# MEASURED, not estimated. A one-agent install (Claude Code) on a stock OpenWrt
# 24.10.4 rootfs, with no system uv, so uv and its private Python were fetched:
#
#     peak  741 MB          settled  585 MB
#                           bin 54 · cache 211 · data 230 · runtime 90
#
# The peak is what this gate has to cover, and it is reached while the Claude
# Code binary is being downloaded — 240 MB by its own release manifest — with
# uv's cache and the uv-installed Python already on disk. A device below it does
# not install slowly, it fails part-way, and the failure arrives as an installer
# error rather than as "not enough space".
#
# The floor is a round 2 GB rather than the 741 MB measured, and the gap is the
# point: that figure is one agent at one moment. Three things sit on the same
# filesystem as the runtime besides it — the backup set (up to backup_keep,
# three, copies of data/), the new runtime written beside the old one during an
# update, and uv's cache, which grows with the Python it builds — while the
# cost of guessing low is an install that dies half-way and leaves a partial
# runtime on the device. The test router showed what 1 GB leaves: a failed
# attempt plus the retention it keeps put free space under the floor, and every
# retry was then refused before it started. 2 GB covers the measured peak, one
# backup set and one update's worth of overlap. It is also a number a person can
# hold against their free space without doing arithmetic.
#
# This replaces the 1 GB that followed the second router measurement, which in
# turn replaced the 768 MB after the first, which replaced the 512 MB the spec
# had recorded. 512 was written before anything was measured and sits 200 MB
# under the peak; 768 covered the peak but nothing above it; 1 GB covered the
# peak but not the backups. See DESIGN_SPEC.md section 54.
FCC_MIN_FREE_MB="${FCC_MIN_FREE_MB:-2048}"

fcc_die() { printf '%s\n' "fcc: $*" >&2; return 1; }

# ---------------------------------------------------------------------------
# LuCI-FCC's own version
# ---------------------------------------------------------------------------
fcc_luci_version() {
	if [ -r "$FCC_VERSION_FILE" ]; then
		tr -d ' \t\r\n' < "$FCC_VERSION_FILE"
	else
		echo "0.0.0"
	fi
}

# ---------------------------------------------------------------------------
# UCI access (never fails the caller)
# ---------------------------------------------------------------------------
fcc_uci_get() {
	# fcc_uci_get <section> <option> [default]
	_ug_v="$(uci -q get "fcc.$1.$2" 2>/dev/null)"
	if [ -z "$_ug_v" ]; then
		printf '%s' "${3:-}"
	else
		printf '%s' "$_ug_v"
	fi
}

# ---------------------------------------------------------------------------
# Server bind address
#
# The FCC Admin UI is served through LuCI (luci.fcc.adminproxy), and the proxy
# reaches the server at 127.0.0.1:<port>. That request has to arrive *from*
# loopback, because upstream refuses every admin route to anything else — see
# free_claude_code/api/admin_security.py, require_loopback_admin(), which checks
# the TCP peer address, the Host header and the Origin header and answers
#
#   403 {"detail":"Admin UI is local-only"}
#
# when any of them is not local. A browser on another machine fails the first
# check whatever the server is bound to, which is why "set the bind address to
# this router's LAN address" — the advice the Configuration page used to give —
# could only ever produce that 403. Section 104.23.
#
# A wildcard bind is the exception and is honoured as written: 0.0.0.0 covers
# 127.0.0.1 as well, so the proxy still reaches the server, and the FCC *API* is
# then reachable from the LAN — which is the one thing a wildcard bind is for,
# and why the LAN-only firewall rule in section 50 exists.
#
# Anything else names a single interface, and that interface is not loopback, so
# the server would be one the Admin UI cannot reach at all. Such a value is
# narrowed to 127.0.0.1. Narrowing is the safe direction: it can never expose
# the server on an interface the configuration did not name, and the reverse —
# widening a specific address to a wildcard — is exactly what must not happen.
# ---------------------------------------------------------------------------
fcc_effective_bind() {
	# fcc_effective_bind [configured] -> the address the server should listen on
	_eb_b="${1:-$(fcc_uci_get main bind 127.0.0.1)}"
	case "$_eb_b" in
		# Wildcards. These are bare literals, not the bracketed form a URL
		# authority uses: a bracket cannot appear in a stored bind at all
		# (valid_bind() accepts only [0-9a-fA-F:%.] — luasrc/fcc/util.lua),
		# so accepting one here would mean reporting a bind the init script
		# would never use. This function has to be the single decision point,
		# because status.sh calls it on the raw UCI value while init.d calls
		# it after valid_bind — the two only agree if anything valid_bind
		# would reject also narrows here.
		0.0.0.0|'::') printf '%s' "$_eb_b"; return 0 ;;
		# Loopback. 127.0.0.0/8 is all loopback, and ::1 is its IPv6 form.
		127.*|'::1') printf '%s' "$_eb_b"; return 0 ;;
	esac
	printf '%s' "127.0.0.1"
}

# ---------------------------------------------------------------------------
# The address a browser reached this router on
#
# DeepSeek Harness is the one agent whose interface is a web page, and it serves
# it on a single concrete address: `dsh web --host <literal>` refuses a
# wildcard, and its own default is the loopback of whichever machine it runs on
# — a URL no other machine's browser can open, which is what the console
# reported (this router, local mode: the window said "无法访问此地址" for
# http://127.0.0.1:3080/?token=…). The address it has to be given is therefore
# the one the browser is already using to drive this panel.
#
# Two sources name it and they answer different questions. SERVER_ADDR, which
# the controller reads from uhttpd, is the local end of the connection the
# request arrived on: it is right even when the browser typed a hostname, and it
# needs no lookup. The console also posts location.hostname, which is the
# literal itself when the user typed an address. Either way a value is only a
# *candidate* — fcc_pane_bind_host() checks it against this router's own
# addresses before it can reach a launcher, so no request can make dsh try to
# bind an address this machine does not own.
# ---------------------------------------------------------------------------

fcc_ipv4_literal() {
	# fcc_ipv4_literal <word> -> 0 when it is a dotted-quad IPv4 literal.
	#
	# The same grammar fcc_remote_valid_host() uses in remote.sh, without the
	# private-range requirement: loopback is a literal too, and whether it may be
	# used is the caller's decision rather than the parser's.
	_il_ip="${1:-}"
	case "$_il_ip" in
		''|*[!0-9.]*) return 1 ;;
	esac
	_il_ifs="$IFS"
	IFS=.
	set -- $_il_ip
	IFS="$_il_ifs"
	[ "$#" -eq 4 ] || return 1
	for _il_o in "$@"; do
		case "$_il_o" in
			''|*[!0-9]*) return 1 ;;
		esac
		[ "${#_il_o}" -le 3 ] || return 1
		[ "$_il_o" -le 255 ] || return 1
		# Leading zeroes are octal to some parsers and decimal to others.
		case "$_il_o" in
			0?*) return 1 ;;
		esac
	done
	return 0
}

fcc_own_ipv4s() {
	# One address per line: every IPv4 address configured on this router.
	ip -4 addr show 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p'
}

fcc_lan_ipv4() {
	# The lan interface's address, or nothing when it has none.
	#
	# The runtime answer is asked for first: a bridge's configured address and
	# the address it actually carries differ the moment DHCP is involved, and
	# network.sh asks ubus for the live one. The device and UCI fallbacks cover a
	# router whose /lib/functions is a different vintage — the test router at
	# 192.168.10.157 has network.sh and answers 192.168.12.1 there.
	_lan_ip=""
	if [ -r /lib/functions/network.sh ]; then
		_lan_ip="$(
			. /lib/functions/network.sh 2>/dev/null || exit 1
			network_get_ipaddr _lan_ip_v lan >/dev/null 2>&1 || exit 2
			printf '%s' "$_lan_ip_v"
		)"
	fi
	if [ -z "$_lan_ip" ]; then
		_lan_ip="$(ip -4 addr show dev br-lan 2>/dev/null \
			| sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | head -n 1)"
	fi
	if [ -z "$_lan_ip" ]; then
		_lan_ip="$(uci -q get network.lan.ipaddr 2>/dev/null)"
	fi
	printf '%s' "$_lan_ip"
}

fcc_pane_bind_host() {
	# fcc_pane_bind_host [candidate] -> the address a browser-facing launcher
	# should listen on, or failure when this router has no usable address.
	#
	# The candidate wins only when it is an address of this router. The request
	# that carried it was answered here, so the browser that made it can reach
	# it; a literal from anywhere else — a page left open across a renumbering, a
	# hand-made request — would only make the launcher die on a bind error.
	# Loopback is refused even though this router owns it: 127.0.0.1 names the
	# router to itself, and the browser asking is never on it.
	#
	# The fallback is the lan interface's address, which is what a router reached
	# by a hostname settles for: the name the browser typed cannot be turned into
	# a literal here, but the LAN address is reachable from the LAN segment. A
	# value from UCI is taken on trust only because nothing better exists — a
	# stale one makes dsh fail to bind and say so in the pane, which is a visible
	# failure rather than a silent one.
	_pb_c="${1:-}"
	if fcc_ipv4_literal "$_pb_c"; then
		case "$_pb_c" in
		127.*) : ;;
		*)
			for _pb_a in $(fcc_own_ipv4s); do
				if [ "$_pb_a" = "$_pb_c" ]; then
					printf '%s' "$_pb_c"
					return 0
				fi
			done ;;
		esac
	fi
	_pb_l="$(fcc_lan_ipv4)"
	fcc_ipv4_literal "$_pb_l" || return 1
	case "$_pb_l" in
		127.*) return 1 ;;
	esac
	printf '%s' "$_pb_l"
}

# ---------------------------------------------------------------------------
# Install-path canonicalisation
#
# UCI `install_path` is treated as a *base* directory. The FCC root is
# <base>/fcc, unless <base> already ends in /fcc. This lets a user type
# /mnt/sda and get /mnt/sda/fcc, while the shipped default /opt/fcc stays
# /opt/fcc. See DESIGN_SPEC.md section 27.
# ---------------------------------------------------------------------------
fcc_canon_base() {
	# fcc_canon_base <raw> -> canonical base path on stdout, or fail.
	_cb_raw="$1"
	# Trim surrounding whitespace.
	_cb_raw="$(printf '%s' "$_cb_raw" | tr -d ' \t\r\n')"
	[ -n "$_cb_raw" ] || _cb_raw="$FCC_DEFAULT_BASE"

	# Reject anything with shell/quote metacharacters outright.
	case "$_cb_raw" in
		*[\ \'\"\`\$\;\&\|\<\>\(\)\{\}\*\!\?\~]*) return 1 ;;
	esac
	# Must be absolute.
	case "$_cb_raw" in
		/*) : ;;
		*) return 1 ;;
	esac
	# Collapse duplicate slashes and drop a trailing slash.
	_cb_raw="$(printf '%s' "$_cb_raw" | sed -e 's#//*#/#g' -e 's#/$##')"
	[ -n "$_cb_raw" ] || _cb_raw="/"

	# Reject paths that live inside system directories.
	case "$_cb_raw" in
		/|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/tmp|/tmp/*|/var|/var/*|\
		/etc|/etc/*|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|\
		/lib64|/lib64/*|/rom|/rom/*|/overlay|/overlay/*|/root|/root/*)
			return 1 ;;
	esac
	# Reject path traversal segments.
	case "$_cb_raw" in
		*/../*|*/..|../*|..) return 1 ;;
	esac

	printf '%s' "$_cb_raw"
	return 0
}

fcc_root() {
	# fcc_root -> canonical FCC root (<base>/fcc) on stdout.
	#
	# Two fallbacks, not one: a rejected install_path must not fall through to an
	# equally rejected default. Each candidate is canonicalised on its own, and
	# only if both fail does the hard-coded /opt apply.
	_rt_base="$(fcc_canon_base "$(fcc_uci_get main install_path "$FCC_DEFAULT_BASE")")" \
		|| _rt_base="$(fcc_canon_base "$FCC_DEFAULT_BASE")" \
		|| _rt_base=/opt
	case "$_rt_base" in
		*/fcc) printf '%s' "$_rt_base" ;;
		*)     printf '%s/fcc' "$_rt_base" ;;
	esac
}

# ---------------------------------------------------------------------------
# Backup path
#
# The same canonicalisation as fcc_canon_base(), with one deliberate exception:
# /tmp is allowed. The shipped default is /tmp/fcc, and on OpenWrt /tmp is
# tmpfs — a rollback copy that is deleted as soon as the run ends does not need
# to survive a reboot, and putting it in RAM keeps several hundred megabytes off
# the flash the runtime is already tight in.
#
# The install path still refuses /tmp, and for the opposite reason: the runtime
# has to survive a reboot.
# ---------------------------------------------------------------------------
fcc_canon_backup_path() {
	# fcc_canon_backup_path <raw> -> canonical path on stdout, or fail.
	_bpb_raw="$1"
	_bpb_raw="$(printf '%s' "$_bpb_raw" | tr -d ' \t\r\n')"
	[ -n "$_bpb_raw" ] || return 1

	case "$_bpb_raw" in
		*[\ \'\"\`\$\;\&\|\<\>\(\)\{\}\*\!\?\~]*) return 1 ;;
	esac
	case "$_bpb_raw" in
		/*) : ;;
		*) return 1 ;;
	esac
	_bpb_raw="$(printf '%s' "$_bpb_raw" | sed -e 's#//*#/#g' -e 's#/$##')"
	[ -n "$_bpb_raw" ] || return 1

	# System directories. /tmp itself is on the list and /tmp/* is not: the
	# default lives under it, while the directory the whole system keeps its
	# scratch files in is not a place to drop backups.
	case "$_bpb_raw" in
		/|/proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/tmp|/var|/var/*|\
		/etc|/etc/*|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|\
		/lib64|/lib64/*|/rom|/rom/*|/overlay|/overlay/*|/root|/root/*)
			return 1 ;;
	esac
	case "$_bpb_raw" in
		*/../*|*/..|../*|..) return 1 ;;
	esac

	printf '%s' "$_bpb_raw"
	return 0
}

# Convenience accessors for the standard subdirectories.
fcc_dir_runtime() { printf '%s/runtime' "$(fcc_root)"; }
fcc_dir_bin()     { printf '%s/bin'     "$(fcc_root)"; }
fcc_dir_data()    { printf '%s/data'    "$(fcc_root)"; }
fcc_dir_cache()   { printf '%s/cache'   "$(fcc_root)"; }
fcc_dir_logs()    { printf '%s/logs'    "$(fcc_root)"; }
fcc_dir_sessions(){ printf '%s/sessions' "$(fcc_root)"; }

fcc_dir_backup()  {
	# The configured backup path, validated. Two fallbacks for the same reason
	# fcc_root() has two: a rejected setting must not fall through to a default
	# that is rejected just as firmly.
	_bd_raw="$(fcc_uci_get main backup_path "$FCC_DEFAULT_BACKUP")"
	_bd_p="$(fcc_canon_backup_path "$_bd_raw")" \
		|| _bd_p="$(fcc_canon_backup_path "$FCC_DEFAULT_BACKUP")" \
		|| _bd_p=/tmp/fcc
	printf '%s' "$_bd_p"
}

# The backup directories this package wrote, one per line.
#
# Only names matching backup_runtime()'s own stamp are listed. The path is a
# user setting now, so it can be a directory that holds more than our copies —
# and guessing wrong about a directory here destroys the only copy of a user's
# data. Everything else in it is somebody else's and is never touched.
fcc_backup_entries() {
	_be_dir="$(fcc_dir_backup)"
	[ -d "$_be_dir" ] || return 0
	for _be_e in "$_be_dir"/*; do
		[ -d "$_be_e" ] || continue
		case "${_be_e##*/}" in
			[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z)
				printf '%s\n' "$_be_e" ;;
		esac
	done
}

fcc_backup_clear() {
	# Remove every backup this package made, and nothing else. Prints how many.
	#
	# The directory itself is deliberately left in place: the path is a setting,
	# and it may be a directory the user made for other reasons (the install
	# base is one they are allowed to pick). Deleting the directory would delete
	# whatever else they keep there.
	_bc_n=0
	_bc_list="$(fcc_backup_entries)"
	[ -n "$_bc_list" ] || { printf '0'; return 0; }
	for _bc_d in $_bc_list; do
		rm -rf "$_bc_d" 2>/dev/null && _bc_n=$((_bc_n + 1))
	done
	printf '%s' "$_bc_n"
}

fcc_ensure_dirs() {
	for _ed_d in "$(fcc_dir_runtime)" "$(fcc_dir_bin)" "$(fcc_dir_data)" \
	              "$(fcc_dir_cache)" "$(fcc_dir_logs)" "$(fcc_dir_sessions)" \
	              "$(fcc_dir_backup)"; do
		[ -d "$_ed_d" ] || mkdir -p "$_ed_d" 2>/dev/null
	done
}

# ---------------------------------------------------------------------------
# Logging (with secret redaction)
# ---------------------------------------------------------------------------
fcc_redact() {
	# Strip obvious secrets from a log line. Best-effort, defence in depth.
	sed -e 's/\(sk-[A-Za-z0-9_-]\{6\}\)[A-Za-z0-9_-]*/\1***REDACTED***/g' \
	    -e 's/\(gh[pousr]_[A-Za-z0-9]\{4\}\)[A-Za-z0-9]*/\1***REDACTED***/g' \
	    -e 's/\([Aa]uthorization:[[:space:]]*[Bb]earer[[:space:]]\+\)[^[:space:]]\+/\1***REDACTED***/g' \
	    -e 's/\([Aa]pi[_-]\?[Kk]ey[=:][[:space:]]*\)[^[:space:]]\+/\1***REDACTED***/g' \
	    -e 's/\([Tt]oken[=:][[:space:]]*\)[^[:space:]]\+/\1***REDACTED***/g'
}

fcc_log() {
	# fcc_log <logfile-name> <message...>
	_lg_name="$1"; shift
	_lg_dir="$(fcc_dir_logs)"
	if ! mkdir -p "$_lg_dir" 2>/dev/null || [ ! -w "$_lg_dir" ]; then
		_lg_dir="$FCC_JOB_LOG_FALLBACK_DIR"
		mkdir -p "$_lg_dir" 2>/dev/null
	fi
	_lg_msg="$(printf '%s' "$*" | fcc_redact)"
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$_lg_msg" >> "$_lg_dir/$_lg_name" 2>/dev/null
}

# ---------------------------------------------------------------------------
# JSON emission helpers
# ---------------------------------------------------------------------------
fcc_json_str() {
	# Emit a quoted JSON string for the given value.
	#
	# Everything JSON refuses inside a string is escaped: the two structural
	# characters and every control character. The control half is not academic.
	# remote.sh pipes an SSH command's merged output through `tr '\n' ' '`, which
	# rewrites the LF of a CRLF answer and leaves the CR — so a Windows remote,
	# or any tool that writes a tab, put a raw control byte inside the document.
	# The page's JSON.parse() then threw on the whole body and the UI could only
	# say "Malformed response from the router", whatever the operation had
	# actually answered. Section 104.20 records the class of report this is.
	printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | \
		awk '
		BEGIN {
			# The escapes and the characters they stand for are built, not
			# written as literals. How many backslashes a gsub() replacement
			# needs differs between awk implementations, and this function runs
			# under busybox awk on the router and under whichever awk the host
			# has when the tests run; building the bytes makes the output the
			# same everywhere. A per-character loop has no such variance at all,
			# which is why it is a loop and not three gsub() calls.
			bs    = sprintf("%c", 92)
			esc_n = bs "n"
			esc_r = bs "r"
			esc_t = bs "t"
			esc_u = bs "u"
			for (i = 1; i <= 31; i++) ctl[sprintf("%c", i)] = i
			tab = sprintf("%c", 9)
			cr  = sprintf("%c", 13)
			printf "\""
		}
		{
			if (NR > 1) printf "%s", esc_n
			s = $0
			n = length(s)
			for (i = 1; i <= n; i++) {
				c = substr(s, i, 1)
				if (c == tab) { printf "%s", esc_t; continue }
				if (c == cr)  { printf "%s", esc_r; continue }
				if (c in ctl) {
					printf "%s%04x", esc_u, ctl[c]
					continue
				}
				printf "%s", c
			}
		}
		END { printf "\"" }'
}

fcc_json_bool() {
	case "$1" in
		1|true|yes|on) printf 'true' ;;
		*)             printf 'false' ;;
	esac
}

fcc_json_bool_or_null() {
	# A boolean the far side may simply not have answered: the server probe
	# leaves a fact out rather than guessing, and the page draws a dash for
	# null. `false` is an answer, so only a non-answer becomes null.
	case "$1" in
		1|true|yes|on)  printf 'true' ;;
		0|false|no|off) printf 'false' ;;
		*)              printf 'null' ;;
	esac
}

fcc_json_num_or_null() {
	# A whole number, or null. One leading minus is allowed, because a core
	# temperature is a signed reading: a device in a cold room reports below
	# zero, and turning that into null would make a sensor that answered look
	# like one that is not there (section 44). Nothing else is a number — a
	# bare minus, a minus in the middle, a decimal point — and every one of
	# those is null rather than an error, because the caller is building a
	# document, not validating input.
	_jn_v="$1"
	_jn_sign=""
	case "$_jn_v" in
		-*) _jn_v="${_jn_v#-}"; _jn_sign="-" ;;
	esac
	case "$_jn_v" in
		''|*[!0-9]*) printf 'null' ;;
		*)           printf '%s%s' "$_jn_sign" "$_jn_v" ;;
	esac
}

fcc_json_str_or_null() {
	if [ -n "$1" ]; then fcc_json_str "$1"; else printf 'null'; fi
}

# ---------------------------------------------------------------------------
# The runtime environment
#
# The FCC runtime keeps its Python, its tools and its data under the install
# root instead of $HOME/.local, and it decides where by reading these
# variables. Three things have to set them and all three must set the *same*
# values: this package's installer, the terminal that drives the upstream
# installer, and `fcc-env`'s `eval` form for an administrator over SSH. A
# terminal that starts without them does not fail loudly — it installs a second
# runtime into root's home directory, which is the kind of bug that is found
# months later on a full flash chip. So the list is written once, here, and the
# consumers render it rather than repeat it.
#
# The root is passed in rather than read from fcc_root() so a caller that has
# already resolved it — and a test pointing at a sandbox — cannot end up
# exporting a different one than it is installing into.
# ---------------------------------------------------------------------------
fcc_runtime_env_names() {
	printf '%s\n' HOME UV_INSTALL_DIR UV_TOOL_DIR UV_TOOL_BIN_DIR UV_CACHE_DIR \
		UV_PYTHON_INSTALL_DIR XDG_DATA_HOME XDG_CACHE_HOME XDG_BIN_HOME \
		XDG_CONFIG_HOME
}

fcc_runtime_env_value() {
	# fcc_runtime_env_value <root> <name> -> the value that name takes there
	case "$2" in
		HOME)                  printf '%s' "$1/data" ;;
		UV_INSTALL_DIR)        printf '%s' "$1/bin" ;;
		UV_TOOL_DIR)           printf '%s' "$1/runtime/uv-tools" ;;
		UV_TOOL_BIN_DIR)       printf '%s' "$1/bin" ;;
		UV_CACHE_DIR)          printf '%s' "$1/cache/uv" ;;
		UV_PYTHON_INSTALL_DIR) printf '%s' "$1/runtime/python" ;;
		XDG_DATA_HOME)         printf '%s' "$1/data/.local/share" ;;
		XDG_CACHE_HOME)        printf '%s' "$1/cache" ;;
		XDG_BIN_HOME)          printf '%s' "$1/bin" ;;
		XDG_CONFIG_HOME)       printf '%s' "$1/data/.config" ;;
		*) return 1 ;;
	esac
}

# Every directory under one root that can hold an executable this package runs:
# the runtime's own bin — the fcc-* launchers and the uv tools — followed by
# each agent CLI's install location.
#
# One list, two questions. "Is this agent installed?" (fcc_agent_installed
# below) probes these directories by absolute path, and "where does a pane look
# for the CLI it execs?" (the PATH fcc_runtime_env_exports renders) puts them on
# PATH. The two have to agree, and they did not: the Configuration page read
# "installed" off a directory the pane's PATH did not contain, so New Session
# started the launcher, the launcher could not find its CLI, and the pane died
# with exit code 127 and "Could not find Claude Code command: claude" (§104.21).
#
# Upstream keeps no such list. Its launcher resolves the client with a bare
# shutil.which(binary_name) — cli/launchers/common.py, resolve_client_binary —
# and exits 127 with the install hint when PATH has no answer. So this list is
# this package's own, and it is a consequence of the environment above rather
# than a guess: XDG_BIN_HOME and UV_TOOL_BIN_DIR are both <root>/bin and HOME is
# <root>/data, and the five below that bin are where each agent's installer puts
# its CLI under such a HOME — ~/.local/bin, ~/.cargo/bin, ~/.opencode/bin,
# ~/.local/share/pi-node/current/bin and ~/.grok/bin.
fcc_runtime_bin_dirs() {
	# fcc_runtime_bin_dirs <root> -> one directory per line, runtime bin first.
	_rbd_root="$1"
	printf '%s\n' \
		"$_rbd_root/bin" \
		"$_rbd_root/data/.local/bin" \
		"$_rbd_root/data/.cargo/bin" \
		"$_rbd_root/data/.opencode/bin" \
		"$_rbd_root/data/.local/share/pi-node/current/bin" \
		"$_rbd_root/data/.grok/bin"
}

fcc_runtime_bin_path() {
	# fcc_runtime_bin_path <root> -> those directories joined with ':', for
	# prepending to PATH. Joined by reading rather than with `for ... in $(...)`
	# so that a root containing whitespace could not split into two entries;
	# both path validators reject such a root today, and this does not depend on
	# that staying true.
	_rbp_root="$1"
	_rbp_out=""
	while IFS= read -r _rbp_d; do
		_rbp_out="${_rbp_out:+$_rbp_out:}$_rbp_d"
	done <<EOF
$(fcc_runtime_bin_dirs "$_rbp_root")
EOF
	printf '%s' "$_rbp_out"
}

fcc_shquote() {
	# Single-quote a value for a shell command line.
	#
	# Only ever called with values this package derived itself — paths built
	# from the install root — never with anything a user typed, so it is a
	# quoting convenience and not a sanitiser. It exists because the install
	# root is configurable and a path with a space in it would otherwise split
	# the export into two words and put the runtime somewhere unintended.
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

fcc_runtime_env_exports() {
	# fcc_runtime_env_exports <root> -> `export NAME='value'` lines.
	# Evaluable by a POSIX shell: `eval "$(fcc_runtime_env_exports /opt/fcc)"`.
	_fre_root="$1"
	for _fre_n in $(fcc_runtime_env_names); do
		printf 'export %s=%s\n' "$_fre_n" \
			"$(fcc_shquote "$(fcc_runtime_env_value "$_fre_root" "$_fre_n")")"
	done
	# PATH keeps whatever the caller already had: the runtime's directories go
	# first so its launchers win, but the system tools stay reachable — the
	# installer itself needs curl, tar and a compiler from the system.
	#
	# All of fcc_runtime_bin_dirs, not just <root>/bin. <root>/bin holds the
	# launchers and nothing else; the CLI each launcher execs is installed
	# somewhere else under the root, and upstream finds it with a bare PATH
	# lookup. A pane that got only <root>/bin therefore started its launcher
	# successfully and then watched it exit 127 on the CLI (§104.21).
	printf 'export PATH=%s:"$PATH"\n' \
		"$(fcc_shquote "$(fcc_runtime_bin_path "$_fre_root")")"
}

fcc_runtime_env_apply() {
	# fcc_runtime_env_apply <root> -> apply the same environment to *this* shell.
	#
	# The in-process twin of fcc_runtime_env_exports above, for a caller that is
	# about to run something as a child and wants the child to inherit it. Two
	# callers want exactly this — install.sh before it runs the upstream
	# installer, and `fcc-env shell` — and neither should be a second copy of the
	# list, which is how the pane's PATH came to be missing its agent
	# directories in the first place.
	#
	# `export "$name=$value"` performs the assignment itself, so no shell text is
	# ever built and nothing is passed to eval: the name is one of the fixed list
	# above and the value is a path this package derived.
	_rea_root="$1"
	for _rea_n in $(fcc_runtime_env_names); do
		export "$_rea_n=$(fcc_runtime_env_value "$_rea_root" "$_rea_n")"
	done
	# PATH extends rather than replaces, and the runtime's directories go first;
	# see fcc_runtime_env_exports above for why that is the whole list.
	#
	# The default is here because this runs in an environment this package does
	# not own. A job is started from a CGI, and while uhttpd does set PATH
	# today — /sbin:/usr/sbin:/bin:/usr/bin, measured on the test router — it
	# does not set HOME, and a `set -u` script that reads a variable the CGI
	# happens not to pass dies on the spot (§104.30). This is the one variable
	# in this function that comes from outside; the ten above are derived.
	PATH="$(fcc_runtime_bin_path "$_rea_root"):${PATH:-/sbin:/usr/sbin:/bin:/usr/bin}"
	export PATH
}

# ---------------------------------------------------------------------------
# Agent registry
# ---------------------------------------------------------------------------
fcc_agents_each() {
	# Iterate the registry. Prints the raw lines (id|name|cmd|default|size|ram|probe).
	[ -r "$FCC_AGENTS_CONF" ] || return 0
	grep -v '^[[:space:]]*#' "$FCC_AGENTS_CONF" | grep -v '^[[:space:]]*$'
}

fcc_valid_agent() {
	# fcc_valid_agent <id> -> 0 if the id is a known agent.
	[ -n "$1" ] || return 1
	case "$1" in
		*[!a-z0-9]*) return 1 ;;   # ids are lowercase alphanumeric only
	esac
	# Not `fcc_agents_each | cut -d'|' -f1 | grep -qx`.
	#
	# That shape is the only way in this backend to produce busybox's "cut:
	# standard output: Broken pipe": cut writes, grep -q stops at the first
	# match and closes the pipe, and cut is left writing into it. It stays
	# quiet under a normal shell only because SIGPIPE kills the writer before
	# it can report anything — LuCI runs its children with SIGPIPE ignored
	# (uhttpd sets it so a disconnected browser cannot kill the server), and
	# then the same write returns EPIPE and busybox prints the complaint. In a
	# job, stderr is the install log, so it lands next to whatever really went
	# wrong and reads like a second, unrelated problem.
	#
	# Measured on the smoke container: the message appears with SIGPIPE
	# ignored and disappears without it. Whether it appears for this pipeline
	# depends on whether cut has anything left to write when grep exits, and
	# that is a race rather than a property: the shipped ten-line registry fits
	# in the pipe buffer and stayed silent, while the same pipeline over a
	# registry larger than the buffer prints it every time — which is the
	# reproduction scripts/smoke.sh now asserts, both ways round. It was
	# reported from a router, where the race goes the other way: grep is a
	# process on a slow CPU and can finish before cut is scheduled to write at
	# all. Nothing here is large enough to be worth short-circuiting, so awk
	# reads the registry to the end and decides then, and no stage is ever cut
	# off mid-write. The id is already known to be lowercase alphanumeric, so
	# it is safe to hand to awk as a value.
	fcc_agents_each | awk -F'|' -v id="$1" '$1 == id { found = 1 } END { exit !found }'
}

fcc_agent_field() {
	# fcc_agent_field <id> <field-no 1..7> -> value or empty
	_af_line="$(fcc_agents_each | awk -F'|' -v id="$1" '$1==id{print; exit}')"
	[ -n "$_af_line" ] || return 1
	printf '%s' "$_af_line" | cut -d'|' -f"$2"
}

fcc_agent_command() { fcc_agent_field "$1" 3; }
fcc_agent_name()    { fcc_agent_field "$1" 2; }
fcc_agent_probe()   { fcc_agent_field "$1" 7; }

fcc_agent_by_launcher() {
	# fcc_agent_by_launcher <launcher> -> the id of the agent that launcher
	# belongs to, or nothing.
	#
	# Needed to read the upstream installer's agent prompt, which names the
	# agent by its launcher ("Install Claude Code for fcc-claude?") rather than
	# by the id this package uses. Matching on the launcher rather than on the
	# friendly name is deliberate: the name is display text that upstream is
	# free to reword, while the launcher is the contract — it is what the
	# installer actually creates and what the Web Console actually runs.
	#
	# awk reads the registry to the end rather than exiting on the match; see
	# the note in fcc_valid_agent() about busybox and broken pipes.
	fcc_agents_each | awk -F'|' -v c="$1" '$3 == c { id = $1 } END { if (id) print id }'
}

# ---------------------------------------------------------------------------
# Which agents are actually installed
#
# An agent is installed when its *own CLI* resolves — the agent id, which is
# the name upstream's find_installed_coding_agent() probes.
#
# It is not the FCC launcher, and that distinction is the whole function.
# `uv tool install free-claude-code` writes every fcc-* console script into
# <root>/bin in one go — the installer's own transcript lists all seventeen — so
# an fcc-* launcher being present says only that the FCC runtime is present.
# That is true of all eleven rows at once and is not the question anyone is
# asking. What proves an agent is there is the CLI behind the launcher:
# fcc-claude execs `claude`, and `claude` is what the installer installs,
# verifies, and re-finds on its next run. Probing the launcher makes every row
# read "installed" the moment FCC itself is installed, which is the bug.
#
# The search is fcc_runtime_bin_dirs() — the one list of directories an agent
# CLI can be installed into under a root — probed by absolute path, then PATH
# itself. The absolute probes come first because those directories are on PATH
# only for a process that has already applied the runtime environment, and none
# of this function's callers have: the doctor runs before it, status.sh runs
# under uhttpd, and update.sh runs from a job.
#
# (An earlier version of this comment said the search "mirrors upstream's
# add_known_bin_directories()". There is no such function in upstream — not in
# 1.2.41, 2.0.0 or 6.4.0. Upstream resolves the client with a bare
# shutil.which() and keeps no list at all; the list is this package's. The
# citation was wrong, and a wrong citation is worse than none: it sends the
# next reader looking for a function that was never there.)
#
# Reading the filesystem rather than a marker file means the answer stays true
# if someone removes an agent by hand, which is exactly when a stale marker
# would be believed. Upstream keeps no record of what it installed either.
# ---------------------------------------------------------------------------

# npm's global bin directory, asked at most once per process.
#
# `npm prefix -g` forks node, which is not free on a router, and only the two
# agents upstream installs with `npm install -g` need it. So it is asked
# lazily — from the one place that has already run out of cheap answers — and
# the answer is remembered.
_fcc_npm_bin=""
_fcc_npm_bin_asked=0
fcc_npm_bin_dir() {
	[ "$_fcc_npm_bin_asked" = 1 ] || {
		_fcc_npm_bin_asked=1
		if command -v npm >/dev/null 2>&1; then
			_fnb_prefix="$(npm prefix -g 2>/dev/null || npm config get prefix 2>/dev/null || true)"
			[ -n "$_fnb_prefix" ] && _fcc_npm_bin="$_fnb_prefix/bin"
		fi
	}
	[ -n "$_fcc_npm_bin" ] || return 1
	printf '%s' "$_fcc_npm_bin"
}

fcc_agent_installed() {
	# fcc_agent_installed <id> [root] -> 0 if that agent's own CLI resolves
	#
	# The id *is* the command name. Upstream's chooser calls
	# select_coding_agent <id> ..., and find_installed_coding_agent probes
	# exactly that word; all ten ids here are upstream's own. The registry's
	# `probe` column is a different thing — it names the CLI to *run* for a
	# version, and is empty for hermes, whose `--version` hangs. Asking whether
	# hermes is installed does not run it, so the id is safe where the probe
	# would not be.
	_fai_id="$1"
	_fai_root="${2:-${ROOT:-$(fcc_root)}}"
	fcc_valid_agent "$_fai_id" || return 1

	# PATH first: cheapest, and correct for a system-wide install. It is also
	# what upstream itself would see, since its own lookup is a bare
	# shutil.which() against PATH.
	command -v "$_fai_id" >/dev/null 2>&1 && return 0

	# Then the same directories the runtime environment puts on PATH, read from
	# the one list rather than written out again here. Read through a heredoc
	# rather than `for ... in $(...)` so a root with whitespace in it cannot
	# split into two entries, and so `return` reaches this function rather than
	# a subshell.
	while IFS= read -r _fai_d; do
		[ -x "$_fai_d/$_fai_id" ] && return 0
	done <<EOF
$(fcc_runtime_bin_dirs "$_fai_root")
EOF

	# npm's global bin, for the two agents upstream installs with
	# `npm install -g`. Upstream re-finds them the same way — through PATH,
	# which for an npm-installed agent means npm's own global bin.
	case "$_fai_id" in
		cline|dsh)
			_fai_npm="$(fcc_npm_bin_dir 2>/dev/null || true)"
			[ -n "$_fai_npm" ] && [ -x "$_fai_npm/$_fai_id" ] && return 0
			;;
	esac

	return 1
}

fcc_agy_connected() {
	# fcc_agy_connected <root> -> 0 when Antigravity CLI has been connected to
	# FCC on this router.
	#
	# Antigravity CLI is the one agent that will not start on its own:
	# upstream's launcher asks antigravity_integration.status() first and exits
	# 1 with "Connect it on the Integrations page first" when the answer is no.
	# That page is FCC's own admin UI, so the agent needs a one-time setup step
	# that the other ten do not.
	#
	# The test is the connection record upstream itself reads:
	# <HOME>/.fcc/antigravity-integration.json, where HOME is the directory the
	# panes run with (<root>/data — see fcc_runtime_env_exports()). A record
	# that is absent is a definite "not connected": status() answers None
	# before it looks at anything else. A record that is present is not judged
	# here — deciding whether it is usable means parsing JSON the way upstream
	# does, and being wrong in that direction would refuse a session that would
	# have worked. That case is left to the launcher and reported from its own
	# output.
	[ -f "${1:-$(fcc_root)}/data/.fcc/antigravity-integration.json" ]
}

fcc_installed_agents() {
	# Prints the installed agents as a space-separated set (leading space, so
	# callers can match with `case " $set " in`).
	_fia_root="${1:-$(fcc_root)}"
	_fia_out=""
	while IFS='|' read -r _fia_id _fia_rest; do
		case "$_fia_id" in ''|\#*) continue ;; esac
		fcc_agent_installed "$_fia_id" "$_fia_root" && _fia_out="$_fia_out $_fia_id"
	done <<-EOF
	$(fcc_agents_each)
	EOF
	printf '%s' "$_fia_out"
}

fcc_effective_agents() {
	# The set an install ends up with: what was asked for, plus what is already
	# there. Not a convenience — upstream's select_coding_agent() returns 0
	# *without prompting* when the launcher already resolves, so an agent that
	# is present stays present whatever answer its prompt would have received.
	# Any decision made from "the requested set" alone is therefore made about
	# the wrong set on a box that already has agents.
	printf '%s %s' "$(printf '%s' "${1:-}" | tr ',' ' ')" \
		"$(fcc_installed_agents "${2:-$(fcc_root)}")"
}

fcc_default_agents() {
	# The agents upstream installs when nobody tells it which ones — the
	# registry's default_install column, which mirrors the installer's own
	# defaults. Needed because "no selection" is not "no agents": it is a
	# decision to take upstream's set, and that set is what the pre-install
	# checks have to reason about.
	_fda_out=""
	while IFS='|' read -r _fda_id _fda_name _fda_cmd _fda_def _fda_rest; do
		case "$_fda_id" in ''|\#*) continue ;; esac
		[ "$_fda_def" = 1 ] && _fda_out="$_fda_out $_fda_id"
	done <<-EOF
	$(fcc_agents_each)
	EOF
	printf '%s' "$_fda_out"
}

fcc_all_agents() {
	# Every id in the registry, in registry order, space separated.
	#
	# This is what the Configuration page installs (section 104.25). It used to
	# be a set the user ticked, and the page carried a table to tick it in; the
	# table is gone and an install now takes the whole registry, so the list is
	# built from the registry itself rather than from anything a request said.
	# One install, every agent usable.
	_faa_out=""
	while IFS='|' read -r _faa_id _faa_rest; do
		case "$_faa_id" in ''|\#*) continue ;; esac
		_faa_out="$_faa_out $_faa_id"
	done <<-EOF
	$(fcc_agents_each)
	EOF
	# No leading space: the set is compared and printed as a string in places
	# that do not normalise IFS (the job's log line, the doctor's selection),
	# and one space at the front of "the whole registry" is not part of it.
	printf '%s' "${_faa_out# }"
}

# ---------------------------------------------------------------------------
# libc, and the agents the upstream installer cannot provide on this one
# ---------------------------------------------------------------------------
# OpenWrt is musl. Cline's upstream distribution has no musl build:
# `npm install -g cline` fetches a launcher plus a platform package,
# @cline/cli-linux-x64, and that package holds a single binary linked against
# glibc — its ELF interpreter is /lib64/ld-linux-x86-64.so.2. The npm metadata
# publishes six platform packages (linux/darwin/windows x x64/arm64) and no
# -musl variant of any of them (checked against cline@3.0.73 and the
# @cline/cli-linux-x64@3.0.73 tarball, 2026-10-21).
#
# Measured on the 24.10.8 test router: npm reports "added 331 packages", the
# postinstall hard-links the binary to node_modules/cline/bin/.cline, and
# `cline --version` then dies with
#
#     spawnSync .../cline/bin/.cline ENOENT
#
# even though the file is there and executable — the kernel cannot find its
# interpreter, so execve fails with ENOENT. The image has /lib/ld-musl-*.so.1
# and no /lib64/ld-linux-x86-64.so.2 at all. Upstream stops at the first agent
# that fails and keeps the completed changes rather than rolling back (§79), so
# a single glibc-only agent is the difference between "install every agent" and
# "install none of the later ones", FCC package and PATH setup included.
#
# So the upstream installer must never be handed Cline on musl — but that is a
# question about *upstream*, not about this system. Since 2026-10-29 there is a
# second source: https://github.com/Arthur97172/cline-build compiles
# cli-linux-x64-musl and cli-linux-arm64-musl from upstream's own release tags
# and publishes them as one GitHub release per version, with a manifest and a
# checksum. install.sh installs Cline from there on musl/x86_64 and musl/arm64,
# verifying the checksum before the binary goes anywhere near PATH.
#
# Two different verdicts therefore exist, and conflating them was how an
# installable agent came to look impossible:
#
#   fcc_agent_unsupported_reason   nothing can install it here. Only the CPUs
#                                  the unofficial builds do not cover.
#   fcc_agent_upstream_skip_reason the upstream installer must not be asked;
#                                  this package installs it itself.
#
# When upstream ships official musl packages, the second verdict goes away for
# Cline — delete the fetch in install.sh and its entry here, and upstream
# installs it like any other agent.
fcc_libc() {
	# fcc_libc -> "musl", "glibc" or "unknown"
	#
	# The loader's presence is the evidence, not `ldd --version`: BusyBox has no
	# ldd, and an installer can answer that question from a shim. This is the
	# same probe doctor.sh used to carry inline; both now ask it here so the
	# report and the install cannot disagree about the libc.
	for _fl_p in /lib/ld-musl-*.so.1 /lib/ld-musl-*.so; do
		[ -e "$_fl_p" ] && { printf 'musl'; return 0; }
	done
	for _fl_p in /lib/ld-linux*.so.* /lib64/ld-linux*.so.*; do
		[ -e "$_fl_p" ] && { printf 'glibc'; return 0; }
	done
	printf 'unknown'
}

# ---------------------------------------------------------------------------
# Cline on musl: the cline-build releases
# ---------------------------------------------------------------------------
# The base URL is the release's `latest/download` directory, which redirects to
# the newest release without an API call: GitHub's API allows 60 requests an
# hour per IP, and a whole LAN of routers behind one NAT would spend that on
# update checks alone.
#
# Asset names are Bun's cross-compile targets, and they are also the CPU names:
# x64 and arm64 are the two musl builds cline-build makes. A CPU outside those
# two has no build at all, which is the one remaining "cannot install here".
FCC_CLINE_BUILD_BASE="${FCC_CLINE_BUILD_BASE:-https://github.com/Arthur97172/cline-build/releases/latest/download}"

fcc_cline_build_arch() {
	# fcc_cline_build_arch -> x64, arm64, or nothing when there is no build
	case "$(uname -m 2>/dev/null)" in
		x86_64|amd64)  printf 'x64' ;;
		aarch64|arm64) printf 'arm64' ;;
	esac
}

fcc_cline_build_asset() {
	# fcc_cline_build_asset -> cli-linux-<arch>-musl
	_fcba_arch="$(fcc_cline_build_arch)"
	[ -n "$_fcba_arch" ] || return 1
	printf 'cli-linux-%s-musl' "$_fcba_arch"
}

fcc_cline_self_installable() {
	# 0 when this package installs Cline itself here.
	#
	# musl only: on glibc the upstream npm package is both official and the
	# newer of the two, so there is no reason to route around it.
	[ "$(fcc_libc)" = musl ] || return 1
	[ -n "$(fcc_cline_build_arch)" ]
}

fcc_agent_self_installable() {
	# fcc_agent_self_installable <id> -> 0 when install.sh installs it itself
	case "$1" in
		cline) fcc_cline_self_installable ;;
		*) return 1 ;;
	esac
}

fcc_self_installable_agents_in() {
	# fcc_self_installable_agents_in "<id[,id...]|id id...>" -> which of that
	# set this package installs itself, space separated, in registry order
	_fsia_set="$(printf '%s' "$1" | tr ',' ' ')"
	_fsia_out=""
	while IFS='|' read -r _fsia_id _fsia_rest; do
		case "$_fsia_id" in ''|\#*) continue ;; esac
		case " $_fsia_set " in
			*" $_fsia_id "*) ;;
			*) continue ;;
		esac
		fcc_agent_self_installable "$_fsia_id" && _fsia_out="$_fsia_out $_fsia_id"
	done <<-EOF
	$(fcc_agents_each)
	EOF
	printf '%s' "${_fsia_out# }"
}

fcc_agent_unsupported_reason() {
	# fcc_agent_unsupported_reason <id> -> why that agent cannot be installed
	# here by anything, or nothing when it can.
	#
	# A sentence, not a flag: it is what the install log and the doctor's agent
	# row print, so the person reading either learns what is wrong with Cline
	# rather than only that it is missing. See the comment above for the
	# measurement behind it, and note what is *not* in here: on x86_64 and
	# arm64 musl Cline is installable (from the cline-build release), so this
	# answers nothing and the row reads like any other agent's.
	case "$1" in
		cline)
			case "$(fcc_libc)" in
				musl)
					fcc_cline_self_installable && return 0
					printf 'Cline has no musl build for this CPU (%s); the unofficial musl builds exist for x86_64 and aarch64 only.' \
						"$(uname -m 2>/dev/null)"
					;;
			esac
			;;
	esac
}

fcc_agent_upstream_skip_reason() {
	# fcc_agent_upstream_skip_reason <id> -> why the upstream installer must not
	# be given this agent here, or nothing when it may.
	#
	# Distinct from fcc_agent_unsupported_reason: an agent can be installable
	# by this package and still be wrong for upstream, which is exactly Cline
	# on musl — upstream would fetch the glibc npm package and fail.
	case "$1" in
		cline)
			case "$(fcc_libc)" in
				musl)
					if fcc_cline_self_installable; then
						printf 'Cline is installed from the unofficial musl builds at github.com/Arthur97172/cline-build, not by the upstream installer.'
					else
						printf 'Cline has no musl build for this CPU and no unofficial one exists for it.'
					fi
					;;
			esac
			;;
	esac
}

fcc_agents_upstream_skip_in() {
	# fcc_agents_upstream_skip_in "<id[,id...]|id id...>" -> which of that set
	# the upstream installer must not be offered, space separated, in the
	# table's order, and empty when all of them may be handed over
	_fus_set="$(printf '%s' "$1" | tr ',' ' ')"
	_fus_out=""
	while IFS='|' read -r _fus_id _fus_rest; do
		case "$_fus_id" in ''|\#*) continue ;; esac
		case " $_fus_set " in
			*" $_fus_id "*) ;;
			*) continue ;;
		esac
		[ -n "$(fcc_agent_upstream_skip_reason "$_fus_id")" ] && _fus_out="$_fus_out $_fus_id"
	done <<-EOF
	$(fcc_agents_each)
	EOF
	printf '%s' "${_fus_out# }"
}

fcc_unsupported_agents_in() {
	# fcc_unsupported_agents_in "<id[,id...]|id id...>" -> which of that set
	# cannot be installed here, space separated, in the table's order, and
	# empty when all of them can
	_fua_set="$(printf '%s' "$1" | tr ',' ' ')"
	_fua_out=""
	while IFS='|' read -r _fua_id _fua_rest; do
		case "$_fua_id" in ''|\#*) continue ;; esac
		case " $_fua_set " in
			*" $_fua_id "*) ;;
			*) continue ;;
		esac
		[ -n "$(fcc_agent_unsupported_reason "$_fua_id")" ] && _fua_out="$_fua_out $_fua_id"
	done <<-EOF
	$(fcc_agents_each)
	EOF
	printf '%s' "${_fua_out# }"
}

fcc_agents_minus() {
	# fcc_agents_minus "<set>" "<set>" -> the first set's ids, in the order
	# given, with the second set's removed
	#
	# Both are the loose "<id[,id...]|id id...>" form every other set helper
	# takes. Used where a set has to be narrowed by an answer rather than by
	# the registry's order — the doctor's Node question, where an agent this
	# package installs itself needs no Node at all.
	_fam_drop=" $(printf '%s' "$2" | tr ',' ' ') "
	_fam_keep=""
	for _fam_id in $(printf '%s' "$1" | tr ',' ' '); do
		case "$_fam_drop" in
			*" $_fam_id "*) ;;
			*) _fam_keep="$_fam_keep $_fam_id" ;;
		esac
	done
	printf '%s' "${_fam_keep# }"
}

# ---------------------------------------------------------------------------
# bash: a prerequisite of six agents, and not a part of OpenWrt
# ---------------------------------------------------------------------------
# The upstream installer hands six of the eleven agents to their own installers,
# which are bash scripts: it calls `require_command bash` first and stops with
# "bash is required. Install it first, then rerun this installer." when it
# cannot find one. OpenWrt ships busybox ash as /bin/sh and no bash at all, so
# an install including any of these cannot succeed on a stock image until the
# package is added — which is worth saying *before* the download rather than
# after the failure.
#
# The set is upstream's condition, not a guess: it is exactly the agents named
# in that `if`. pi, cline, dsh and aider are not in it and install without bash.
# Antigravity CLI is the same requirement: upstream runs its bootstrapper with
# bash, and the bootstrapper itself is a bash script (`#!/bin/bash`, `set -euo
# pipefail`, `local`). It is the newest name in that condition — the list used
# to stop at muse — so a router that has bash for Claude Code needs nothing new,
# and one that has none still stops here rather than at the download.
FCC_BASH_AGENTS="claude opencode hermes grok muse agy"

fcc_agents_need_bash() {
	# fcc_agents_need_bash "<id[,id...]|id id...>" -> 0 if any of them needs bash
	_anb_set="$(printf '%s' "$1" | tr ',' ' ')"
	for _anb_a in $FCC_BASH_AGENTS; do
		case " $_anb_set " in
			*" $_anb_a "*) return 0 ;;
		esac
	done
	return 1
}

# ---------------------------------------------------------------------------
# Tools an agent installer needs, that this image's BusyBox may not provide
# ---------------------------------------------------------------------------
# Every entry here is a gap measured on a real router (OpenWrt 24.10.8 x86_64,
# BusyBox v1.36.1, and 25.12.6 x86_64 for the last of them), not a guess about
# what an installer might want. Three kinds have been seen, and the second is
# the reason this is a table rather than a single name.
#
# **The applet was not compiled in.** The Codex installer resolves the release
# it is about to install before it downloads anything, by piping the release
# JSON through
#
#     LC_ALL=C fold -b -w 4096 | LC_ALL=C awk '…'
#
# fold bounds the awk record size — the comment above it in upstream's script
# says compact single-line JSON stays fast because of those record boundaries —
# so the pipeline is not decoration. fold is POSIX and BusyBox provides it, but
# only when the applet was compiled in, and here it was not: `busybox fold`
# answers "fold: applet not found". The shell then prints
#
#     /tmp/fcc-install.XXXXXX: line 215: fold: not found
#
# the resolver gives up on releases.openai.com, gives up again on its GitHub
# fallback, and the installer stops with
#
#     error: Codex installation failed with exit code 1.
#
# which names an exit code and nothing else. Measured on the router with its own
# Codex installer: with fold absent the resolver exits 1; after `opkg install
# coreutils-fold` the same function prints "tag_name rust-v0.162.1" and exits 0.
#
# **The applet is there but the capability is not.** The Pi installer animates
# its logo with fractional sleeps — `sleep 0.075` through `sleep 0.45`, sixteen
# of them — and this BusyBox was built without fractional support, so the first
# one stops the installer dead:
#
#     sleep: invalid number '0.075'
#     error: Pi installation failed with exit code 1.
#
# `command -v sleep` finds it, `sleep --version` is not a BusyBox option, and
# the failure is a bare exit code again. `opkg install coreutils-sleep` gives
# GNU sleep 9.7 and the animation runs.
#
# **The tool is there but cannot do the job asked of it.** git is the same kind
# of gap one step further along: the Hermes installer clones its repository
#
#     git clone --filter=blob:none https://github.com/NousResearch/hermes-agent.git
#
# and `git` alone cannot do that. The HTTPS transport lives in a separate
# package on OpenWrt — git-http, which carries git-remote-https in
# /usr/lib/git-core — while `git` itself is a working binary that refuses the
# clone with "unable to find remote helper for 'https'". Measured on the router
# on 2026-10-21: a fresh 24.10.8 image has no git at all, so Hermes stops at
#
#     ✗ git is required. Install it with your system package manager.
#     error: Hermes Agent installation failed with exit code 1.
#
# and installing git alone would move the failure inside the clone. The check
# below therefore asks for both halves, and the package it names is git-http:
# that one depends on git, so installing it fills the gap either way.
#
# **The applet is missing while a sibling one is not.** sha512sum, measured on
# OpenWrt 25.12.6 x86_64 (BusyBox with sha256sum present) on 2026-10-29: this
# BusyBox has no sha512 applet at all —
#
#     $ busybox sha512sum --help
#     sha512sum: applet not found
#
# while `sha256sum` resolves to /usr/bin/sha256sum. The Antigravity CLI
# bootstrapper verifies its download before it extracts anything, with
#
#     actual_hash=$(sha512sum "$staging_payload" | cut -d' ' -f1 || true)
#
# and compares it to the manifest's sha512. With the command absent the
# substitution is empty (the `|| true` is why the script survives it) and the
# comparison cannot succeed, so the installer stops at its own message —
#
#     Security Halt: The downloaded payload checksum does not match the manifest.
#     The file may be corrupted or compromised. Installation aborted.
#
# which reads as a tampered download and is neither true nor retryable. Measured
# on the same router: with `apk add coreutils-sha512sum` the identical run
# printed "✓ Download complete and checksum verified.", extracted the musl
# build and `agy --version` answered 1.4.10. It is also why the table names the
# exact command rather than a class: "is there a hash tool here" is answered yes
# by sha256sum, which is a different algorithm.
#
# **The command exists and still cannot do it.** Found the hard way, on
# 2026-10-29, by installing Antigravity CLI from the panel on a router that had
# already been shown to have this gap: the image ships /usr/bin/sha512sum as a
# symlink to /bin/busybox —
#
#     $ command -v sha512sum
#     /usr/bin/sha512sum
#     $ ls -l /usr/bin/sha512sum
#     lrwxrwxrwx  /usr/bin/sha512sum -> /bin/busybox
#     $ sha512sum --help
#     sha512sum: applet not found
#
# — and `apk info -W /usr/bin/sha512sum` attributes that link to the busybox
# package itself, so it is the image's own state rather than something a person
# did. A presence test answers yes for it, the preflight passes, and the install
# dies at the Security Halt above: exactly the failure the absence causes, but
# carrying a fix that looks already applied. The check below therefore hashes
# the empty string — a working sha512sum answers a hash and exits 0, while the
# dangling applet link exits nonzero.
#
# The four are why the check below asks a *capability* question per tool rather
# than testing for the binary: for sleep, "is it installed" is the wrong
# question and answers yes.
#
# The agent lists name only what has been observed to need each tool. That is
# not a claim about the ones not listed: install.sh reports the tool name out of
# the installer's own transcript, so a gap this table has never heard of still
# reaches the log with the command in it and the line it failed on.
FCC_INSTALLER_TOOLS="fold sleep git sha512sum"

fcc_tool_package() {
	# fcc_tool_package <tool> -> the package that provides it here
	#
	# git-http, not git: the binary comes with git, but the HTTPS transport the
	# Hermes clone needs does not, and git-http depends on git.
	case "$1" in
		fold)     printf 'coreutils-fold' ;;
		sleep)    printf 'coreutils-sleep' ;;
		git)      printf 'git-http' ;;
		sha512sum) printf 'coreutils-sha512sum' ;;
	esac
}

fcc_tool_agents() {
	# fcc_tool_agents <tool> -> space separated ids whose installer needs it
	case "$1" in
		fold)      printf 'codex' ;;
		sleep)     printf 'pi' ;;
		git)       printf 'hermes' ;;
		sha512sum) printf 'agy' ;;
	esac
}

fcc_tool_works() {
	# fcc_tool_works <tool> -> 0 when the tool is usable *here*
	#
	# A capability probe, not a presence test. fold is asked whether it exists,
	# because BusyBox either has the applet compiled in or does not. sleep is
	# asked to do the thing the Pi installer asks of it, because the applet is
	# present on every image and only some of them can do it. git is asked for
	# its exec-path and then for git-remote-https in it, because a git that
	# cannot clone over HTTPS is present and useless for the Hermes install.
	# sha512sum is asked to hash, because an image can ship the name without the
	# applet behind it. Presence alone is never enough here.
	case "$1" in
		fold)  command -v fold >/dev/null 2>&1 ;;
		sleep) sleep 0.075 2>/dev/null ;;
		git)
			command -v git >/dev/null 2>&1 || return 1
			# Compiler-style variables, not locals: POSIX sh has one scope for
			# functions, so the name is prefixed like the rest of this file's.
			_fgw_exec="$(git --exec-path 2>/dev/null)" || return 1
			[ -n "$_fgw_exec" ] && [ -x "$_fgw_exec/git-remote-https" ]
			;;
		sha512sum)
			# Either name the bootstrapper itself accepts: it uses shasum on
			# darwin and sha512sum everywhere else, and both answer the same
			# question. Asked to hash, not merely found: this image ships
			# /usr/bin/sha512sum as a link to a BusyBox that has no such applet,
			# so the name resolves and the command fails (the comment above
			# has the transcript). Hashing the empty string is the smallest
			# question that separates the two.
			printf '' | sha512sum >/dev/null 2>&1 ||
				printf '' | shasum -a 512 >/dev/null 2>&1
			;;
		*)     command -v "$1" >/dev/null 2>&1 ;;
	esac
}

fcc_tool_purpose() {
	# fcc_tool_purpose <tool> -> one clause saying what needs it
	case "$1" in
		fold)      printf 'the Codex installer reads the latest release through it' ;;
		sleep)     printf 'the Pi installer animates its logo with fractional sleeps' ;;
		git)       printf 'the Hermes installer clones its repository and cannot without the HTTPS transport' ;;
		sha512sum) printf 'the Antigravity CLI installer verifies its download with it' ;;
	esac
}

# ---------------------------------------------------------------------------
# Node.js: the runtime three of the agents are installed with
# ---------------------------------------------------------------------------
# Pi, DeepSeek Harness and Cline are not binaries but npm packages, and their
# installers state a Node.js floor in upstream's own words:
#
#     Pi     requires Node.js 22.19.0 or newer
#     DSH    requires Node.js ^22.19.0 or >=24.0.0 and npm
#     Cline  requires npm
#
# This image satisfies none of them. OpenWrt ships node 20.20.2, below Pi's and
# DSH's floor, and the Pi installer's own remedy cannot work here either: it
# fetches https://nodejs.org/dist/latest-v22.x, which carries no musl build, so
# what lands on the box is a glibc binary. Measured on OpenWrt 24.10.8 x86_64:
# /lib64/ld-linux-x86-64.so.2 does not exist (the system is musl —
# /lib/ld-musl-x86_64.so.1 is what is there), the file is present and
# executable, and
#
#     node --version   ->   ash: node: not found        (rc 127)
#
# because the kernel cannot find the interpreter, so execve fails with ENOENT
# and the shell reports a missing command for a file that is right there. Pi's
# preflight reads that as an empty version and stops with "Pi requires Node.js
# 22.19.0 or newer. Found ." The same installer's 1853 lines contain the string
# "musl" zero times.
#
# So this package fetches the musl build itself, into the directory upstream's
# PATH entry already reserves for it:
#
#     ${XDG_DATA_HOME:-$HOME/.local/share}/pi-node/current/bin
#
# With a musl Node v22.23.3 there, Pi's preflight passes, it asks nothing about
# Node, and the install completes — verified on the router end to end, through
# "Pi was installed successfully."
#
# The floor is per agent because upstream's requirement is. Cline's installer
# checks that npm exists and never looks at its version, so a check demanding
# 22.19 of a Cline-only install would download 30 MB to satisfy a rule upstream
# does not have — and section 104.25 makes that download a real cost on a box
# whose flash is the reason the agent set was chosen at all.
FCC_NODE_AGENTS="pi dsh cline"

# Node.js publishes no musl build; its own project keeps them here. This is not
# nodejs.org/dist, which is where the Pi installer looks and where only the
# glibc builds are.
FCC_NODE_DIST_BASE="https://unofficial-builds.nodejs.org/download/release"

fcc_node_floor() {
	# fcc_node_floor <id> -> that agent's Node.js floor, "npm" when its
	# installer only needs npm, or nothing when it needs no Node.js at all
	case "$1" in
		pi|dsh) printf '22.19' ;;
		cline)  printf 'npm' ;;
	esac
}

fcc_node_arch() {
	# fcc_node_arch -> Node's own name for this CPU, or nothing when there is
	# no musl build for it
	case "$(uname -m 2>/dev/null)" in
		x86_64|amd64)  printf 'x64' ;;
		aarch64|arm64) printf 'arm64' ;;
		armv7l)        printf 'armv7l' ;;
	esac
}

fcc_node_version() {
	# fcc_node_version -> the version of the node on PATH, or nothing
	command -v node >/dev/null 2>&1 || return 1
	_nv_out="$(node --version 2>/dev/null)" || return 1
	_nv_v="${_nv_out#v}"
	case "$_nv_v" in
		[0-9]*.[0-9]*.[0-9]*) printf '%s' "$_nv_v" ;;
		*) return 1 ;;
	esac
}

fcc_node_supported() {
	# fcc_node_supported <version> -> 0 when upstream's agents accept it
	#
	# ^22.19.0 or >=24.0.0, transcribed from upstream's own
	# dsh_node_version_is_supported() rather than paraphrased: 23.x is *not*
	# accepted, and a check that accepted it would clear an install that then
	# fails at the agent — the failure this exists to prevent.
	_ns_v="$1"
	_ns_major="${_ns_v%%.*}"
	_ns_rest="${_ns_v#*.}"
	[ "$_ns_rest" != "$_ns_v" ] || return 1
	_ns_minor="${_ns_rest%%.*}"
	case "$_ns_major:$_ns_minor" in
		*[!0-9:]*|:*) return 1 ;;
	esac
	if [ "$_ns_major" -eq 22 ]; then
		[ "$_ns_minor" -ge 19 ]
		return
	fi
	[ "$_ns_major" -ge 24 ]
}

fcc_node_dir_ok_for() {
	# fcc_node_dir_ok_for <bin-dir> <id> -> 0 when that one directory has what
	# the agent's installer needs
	#
	# The same question as fcc_node_ok_for() below, asked of a directory rather
	# than of PATH. install.sh needs this form because of when it asks: the
	# runtime's own directories are added to PATH by run_installer(), which runs
	# after the Node is provisioned, so a check that reads PATH would report the
	# Node it installed a moment ago as missing and fetch it again on every
	# install.
	_ndo_dir="$1"
	_ndo_floor="$(fcc_node_floor "$2")"
	[ -n "$_ndo_floor" ] || return 0
	[ -x "$_ndo_dir/npm" ] || return 1
	[ "$_ndo_floor" = npm ] && return 0
	_ndo_v="$("$_ndo_dir/node" --version 2>/dev/null || true)"
	fcc_node_supported "${_ndo_v#v}"
}

fcc_node_ok_for() {
	# fcc_node_ok_for <id> -> 0 when this image already provides what that
	# agent's installer needs
	_nof_floor="$(fcc_node_floor "$1")"
	[ -n "$_nof_floor" ] || return 0
	case "$_nof_floor" in
		npm) command -v npm >/dev/null 2>&1 ;;
		*)
			command -v npm >/dev/null 2>&1 || return 1
			_nof_v="$(fcc_node_version)" || return 1
			fcc_node_supported "$_nof_v"
			;;
	esac
}

fcc_node_agents_in() {
	# fcc_node_agents_in "<id[,id...]|id id...>" -> which of FCC_NODE_AGENTS
	# that set contains, in the table's order
	_nai_set="$(printf '%s' "$1" | tr ',' ' ')"
	for _nai_id in $FCC_NODE_AGENTS; do
		case " $_nai_set " in
			*" $_nai_id "*) printf '%s ' "$_nai_id" ;;
		esac
	done
}

# ---------------------------------------------------------------------------
# The C++ runtime the fetched Node is linked against
# ---------------------------------------------------------------------------
# The musl Node build this package downloads is not linked against everything it
# needs. `readelf -d` on node-v22.23.3-linux-x64-musl/bin/node lists, among its
# NEEDED entries,
#
#     libstdc++.so.6
#     libgcc_s.so.1
#
# and a stock OpenWrt image has neither: the C++ runtime is a package of its own
# (libstdcpp6, under opkg and apk alike) and libgcc_s arrives with libgcc1.
# Measured on the test router — 25.12.5, x86_64, musl, 2026-10-19 — libgcc1 was
# installed and libstdcpp6 was not, and the Node the installer had just fetched
# and reported as installed then failed to load with
#
#     Error loading shared library libstdc++.so.6: No such file or directory
#     (needed by /opt/fcc/data/.local/share/pi-node/current/bin/node)
#
# followed by 1064 "Error relocating ... symbol not found" lines, because every
# C++ symbol in the binary resolves through that library. Installing libstdcpp6
# by hand and running the same binary printed v22.23.3 — so that one package is
# the whole of it, and no amount of care in the download can work around it.
#
# What it costs is the npm three, and the cost is not one agent's: upstream stops
# at the first agent it cannot install and rolls the entire run back (§79), so a
# missing library is the difference between an install that finishes and one that
# does not, with the reason a thousand lines deep in a transcript. Both places
# that can know the answer ask it: the doctor before anything is downloaded
# (doctor.sh), and provision_node() of the binary it actually fetched
# (install.sh).
FCC_NODE_LIBS="libstdc++.so.6 libgcc_s.so.1"

fcc_node_lib_package() {
	# fcc_node_lib_package <soname> -> the package that provides it here.
	#
	# The name is libstdcpp6 under opkg *and* apk. It is named after the
	# SONAME's major suffix (libstdc++.so.6), not after anything the package
	# manager does, and asking which manager is installed to decide is how this
	# got the wrong answer for 24.10 at first. The target feeds say so plainly:
	# 24.10.8 x86/64, mediatek/filogic, ramips/mt7621 and qualcommax/ipq807x
	# each carry "Package: libstdcpp6", and 25.12.6 ships libstdcpp6-14.3.0
	# as an .apk. OpenWrt made the libstdcpp -> libstdcpp6 rename back in 21.02;
	# an image that only knows the old name is older than either release this
	# package supports.
	case "$1" in
		libstdc++.so.6) printf 'libstdcpp6' ;;
		libgcc_s.so.1) printf 'libgcc1' ;;
	esac
}

fcc_node_lib_packages() {
	# fcc_node_lib_packages <soname...> -> the packages that provide them,
	# deduplicated, in the order given, or nothing when none is known
	_nlp_pkgs=""
	for _nlp_lib in "$@"; do
		_nlp_pkg="$(fcc_node_lib_package "$_nlp_lib")"
		[ -n "$_nlp_pkg" ] || continue
		case " $_nlp_pkgs " in
			*" $_nlp_pkg "*) ;;
			*) _nlp_pkgs="$_nlp_pkgs $_nlp_pkg" ;;
		esac
	done
	printf '%s' "${_nlp_pkgs# }"
}

fcc_node_lib_dirs() {
	# fcc_node_lib_dirs -> the directories the dynamic loader searches, one per
	# line.
	#
	# The loader's built-in path on this image is /lib:/usr/lib; /lib64 and
	# /usr/lib64 are in the list because the same question is asked on a build
	# host, where that is where a C++ runtime lives. LD_LIBRARY_PATH is honoured
	# because the loader honours it, and because it is how a test points this at
	# a fixture instead of at whatever the machine running the tests has.
	#
	# FCC_NODE_LIB_DIRS replaces the built-in list, which is what makes the two
	# answers below testable rather than a description of the test host.
	_nld_dirs="${FCC_NODE_LIB_DIRS:-/lib:/usr/lib:/lib64:/usr/lib64}"
	_nld_dirs="$_nld_dirs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
	# musl reads /etc/ld-musl-<arch>.path in place of its built-in path when
	# that file is there. It is added to the list rather than replacing it: this
	# answers "is the library anywhere the loader would look", and a directory
	# left out is a library called missing on a box that has it — which would
	# FAIL the doctor and block an install that works.
	for _nld_path in /etc/ld-musl-*.path; do
		[ -f "$_nld_path" ] || continue
		_nld_dirs="$_nld_dirs:$(tr '\n' ':' < "$_nld_path" 2>/dev/null)"
	done
	printf '%s\n' "$_nld_dirs" | tr ':' '\n'
}

fcc_node_missing_libs() {
	# fcc_node_missing_libs -> which of FCC_NODE_LIBS this image has nowhere the
	# loader would look, space separated, or nothing when it has them all.
	#
	# A presence check rather than a loader invocation, and the difference is
	# worth being plain about: the loader can only be asked to resolve a NEEDED
	# entry by being handed a binary that carries one, and the binary is the
	# thing that has not been downloaded yet — asking this question first is the
	# entire point. What the loader does with a NEEDED entry and no RUNPATH is
	# search these directories for that name, which is what this does. The
	# authoritative answer is the one provision_node() gets by running the Node
	# it fetched; this one exists to reach the user before 30 MB and a rollback.
	_nml_dirs="$(fcc_node_lib_dirs)"
	_nml_missing=""
	for _nml_lib in $FCC_NODE_LIBS; do
		_nml_found=""
		for _nml_dir in $_nml_dirs; do
			[ -n "$_nml_dir" ] || continue
			if [ -e "$_nml_dir/$_nml_lib" ]; then
				_nml_found=1
				break
			fi
		done
		[ -n "$_nml_found" ] || _nml_missing="$_nml_missing $_nml_lib"
	done
	printf '%s' "${_nml_missing# }"
}

# ---------------------------------------------------------------------------
# tar: the one tool uv's own installer needs, and the one BusyBox cannot be
# ---------------------------------------------------------------------------
# uv's standalone installer unpacks its release archive with
#
#     tar xf <archive> --no-same-owner --strip-components 1 -C <dir>
#
# and BusyBox tar — the only tar on a stock OpenWrt image — implements neither
# option. It prints its usage text, exits 1, and the installer's next line is
# "uv installation failed with exit code 1." That is where the whole runtime
# install stops: before uv, before Python, before any agent, a few seconds
# after the last question, with the reason only ever written to the installer
# transcript. Measured on a stock 24.10.4 rootfs: six seconds from the last
# answer to the failure.
#
# The probe tests the capability rather than naming an implementation: the
# requirement is the two options, and libarchive's tar has them as well as GNU
# tar does. OpenWrt's `tar` package provides GNU tar and is what the hint
# installs.
#
# It unpacks a real archive because that is the only question whose answer
# matters. A version string would say "GNU tar" and be wrong the day OpenWrt
# ships a BusyBox with the option, or the day someone puts a wrapper in PATH.
fcc_tar_can_extract_uv_archive() {
	_tar_dir="$(mktemp -d 2>/dev/null)" || return 1
	mkdir -p "$_tar_dir/src/uv-x" "$_tar_dir/out" 2>/dev/null
	: > "$_tar_dir/src/uv-x/probe" 2>/dev/null
	( cd "$_tar_dir/src" && tar -cf "$_tar_dir/probe.tar" uv-x ) >/dev/null 2>&1
	if tar -xf "$_tar_dir/probe.tar" --no-same-owner --strip-components 1 \
			-C "$_tar_dir/out" >/dev/null 2>&1 &&
		[ -f "$_tar_dir/out/probe" ]; then
		rm -rf "$_tar_dir" 2>/dev/null
		return 0
	fi
	rm -rf "$_tar_dir" 2>/dev/null
	return 1
}

fcc_pkg_install_hint() {
	# fcc_pkg_install_hint <package...> -> the command that installs them *here*.
	# 24.10 uses opkg and 25.12 uses apk; the hint is a command the user types,
	# so it has to name the one their image actually has.
	#
	# Several packages are one hint, not several: the C++ runtime the fetched
	# Node needs can be more than one package, and "apk add libstdcpp6" followed
	# by a second sentence is not the same instruction as "apk add libstdcpp6
	# libgcc1".
	if command -v apk >/dev/null 2>&1; then
		printf 'apk add %s' "$*"
	else
		printf 'opkg install %s' "$*"
	fi
}

fcc_pkg_install() {
	# fcc_pkg_install <package...> -> install them with the image's own package
	# manager, or fail.
	#
	# The hint above is what a person types; this is what the installer runs so
	# they do not have to. The packages are the ones doctor.sh named —
	# doctor.sh --packages prints them — so the two never disagree about what
	# the install needs.
	#
	# The retry after a failed attempt exists because a fresh image may have no
	# index yet, and apk without one refuses before writing anything. One
	# refresh, one retry; a failure after that is a real one and is left to the
	# caller, which reports it through the doctor's blocking output.
	[ $# -gt 0 ] || return 0
	if command -v apk >/dev/null 2>&1; then
		apk add "$@" && return 0
		apk update >/dev/null 2>&1 || true
		apk add "$@"
		return $?
	fi
	if command -v opkg >/dev/null 2>&1; then
		opkg install "$@" && return 0
		opkg update >/dev/null 2>&1 || true
		opkg install "$@"
		return $?
	fi
	fcc_die "no package manager found (apk or opkg)"
	return 1
}

# ---------------------------------------------------------------------------
# Version detection
#
# NEVER call an fcc-* launcher to read a version: those launchers START the
# agent. Only probe the underlying CLI recorded in the registry's `probe`
# column, and only when it actually resolves. Bounded by a hard timeout so a
# hanging CLI (e.g. `hermes --version`) cannot wedge a status refresh.
# ---------------------------------------------------------------------------
fcc_detect_version() {
	# fcc_detect_version <executable> [args...] -> version string, or fail
	_dv_exe="$1"; shift
	command -v "$_dv_exe" >/dev/null 2>&1 || return 1
	_dv_out="$(timeout 5 "$_dv_exe" "$@" 2>/dev/null | head -n 20)" || return 1
	_dv_v="$(printf '%s\n' "$_dv_out" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?([-+.][A-Za-z0-9.]+)?' | head -n1)"
	if [ -z "$_dv_v" ]; then
		_dv_v="$(printf '%s\n' "$_dv_out" | grep -v '^[[:space:]]*$' | head -n1 | cut -c1-40)"
	fi
	[ -n "$_dv_v" ] || return 1
	printf '%s' "$_dv_v"
	return 0
}

# ---------------------------------------------------------------------------
# Session id grammar:  fcc-<agent>-<NNN>
# ---------------------------------------------------------------------------
fcc_valid_session() {
	# Reject anything that is not exactly fcc-<known-agent>-<3 digits>.
	[ -n "$1" ] || return 1
	case "$1" in
		fcc-*-[0-9][0-9][0-9]) : ;;
		*) return 1 ;;
	esac
	_vs_agent="$(printf '%s' "$1" | sed -n 's/^fcc-\([a-z0-9]\{1,16\}\)-[0-9]\{3\}$/\1/p')"
	[ -n "$_vs_agent" ] || return 1
	fcc_valid_agent "$_vs_agent"
}

# ---------------------------------------------------------------------------
# Locks (update / install). A lock whose job is gone is reclaimed.
# ---------------------------------------------------------------------------
# How long a lock directory may sit there before it is treated as left over by
# a job that died rather than held by one that is running.
#
# This is the fallback, not the rule. The rule is the pid the lock carries: a
# job that is not running is not running, however recently its lock was made,
# and fcc_lock_stale() asks that first. The window below is what is left for a
# lock with no pid in it and for a pid that has since been handed to an
# unrelated process.
#
# FCC_LOCK_DIR / FCC_LOCK_FALLBACK_DIR / FCC_LOCK_STALE_SECS come from
# runtime.conf, shared with ucode/fcc/jobs.uc, so the API adds no second copy of
# the window below. tests/test_lua.sh asserts the two answers agree for a lock of
# a given age — a page that believed a different window than the backend would
# either offer to start a job the backend will refuse, or show a dead job as
# still running.

fcc_lock_dir() {
	if [ -d "$FCC_LOCK_DIR" ] && [ -w "$FCC_LOCK_DIR" ]; then
		printf '%s' "$FCC_LOCK_DIR"
	else
		printf '%s' "$FCC_LOCK_FALLBACK_DIR"
	fi
}

fcc_lock_age() {
	# fcc_lock_age <lockpath> -> seconds since it was taken, or nothing at all
	# when that cannot be worked out. Callers read "no answer" as "not stale":
	# refusing to start a second job is the safe direction, and
	# luci.fcc.util.job_running() reads an unreadable mtime the same way. On every
	# image this runs on, `date -r` on a directory answers, so this is a guard
	# rather than a path anyone walks.
	_lag_stamp="$(date -r "$1" +%s 2>/dev/null)" || return 1
	case "$_lag_stamp" in ''|*[!0-9]*) return 1 ;; esac
	printf '%s' "$(( $(date +%s) - _lag_stamp ))"
}

fcc_lock_pid() {
	# fcc_lock_pid <lockpath> -> the pid the lock names, or nothing at all
	#
	# fcc_lock_acquire() writes the acquiring shell's own pid into the lock, so
	# what this reads is the job itself and not a wrapper around it. Nothing at
	# all is an answer: it is what a lock caught in the moment between the mkdir
	# and the write looks like, and what a lock left by an older version of this
	# package looks like.
	_lp_pid="$(cat "$1/pid" 2>/dev/null)" || return 0
	case "$_lp_pid" in ''|*[!0-9]*) return 0 ;; esac
	printf '%s' "$_lp_pid"
}

fcc_lock_stale() {
	# fcc_lock_stale <lockpath> -> 0 when the job that made it is gone
	#
	# The pid decides it when the lock names one. Age alone is not good enough
	# to answer this question: a job that dies in its third second leaves a lock
	# that is three seconds old, and a rule that only counted seconds called
	# that job running until the window ran out. On 2026-10-16 an install died
	# at once and the page showed its progress bar climbing for the next 25
	# minutes, because the lock it left behind was not yet an hour old
	# (§104.30). Reclaiming on the pid also means the retry works immediately
	# rather than an hour later.
	#
	# The window still applies, to the two cases the pid cannot settle: a lock
	# with no pid in it, and a pid that has since been handed to some unrelated
	# process. It is an outer bound on how long a lock may be wrong in that
	# direction, not the rule.
	#
	# /proc is the whole of the liveness test — BusyBox has no `kill -0`, and
	# the rest of this package reads liveness out of /proc the same way
	# (fcc_server_pid).
	_las_pid="$(fcc_lock_pid "$1")"
	if [ -n "$_las_pid" ] && [ ! -d "/proc/$_las_pid" ]; then
		return 0
	fi
	_las_age="$(fcc_lock_age "$1")" || return 1
	[ "$_las_age" -gt "$FCC_LOCK_STALE_SECS" ]
}

fcc_lock_acquire() {
	# fcc_lock_acquire <name> -> 0 on success; prints the lock path
	_la_lock="$(fcc_lock_dir)/fcc-$1.lock"
	if [ -d "$_la_lock" ]; then
		# Reclaim a stale lock: the job that made it is gone, and without this
		# every later install would be refused until someone removed the
		# directory by hand.
		#
		# `rm -rf`, not `rmdir`. A lock is not an empty directory — this
		# function puts a pid file in it two lines below — and rmdir refuses a
		# directory with anything in it. So the reclaim removed nothing, the
		# mkdir under it failed, and the refusal that followed was permanent
		# rather than the hour it was meant to be. On 2026-10-16 an install
		# died three seconds in and left exactly such a lock; a retry would
		# have been refused for good (§104.30).
		fcc_lock_stale "$_la_lock" && rm -rf "$_la_lock" 2>/dev/null
	fi
	if mkdir "$_la_lock" 2>/dev/null; then
		printf '%s' "$$" > "$_la_lock/pid" 2>/dev/null
		printf '%s' "$_la_lock"
		return 0
	fi
	return 1
}

fcc_lock_release() {
	[ -n "$1" ] && rm -rf "$1" 2>/dev/null
	return 0
}

fcc_lock_held() {
	# Is a *live* job holding this lock?
	#
	# Not "is the directory there". A job that was killed — by a reboot, by the
	# OOM killer, by the user — leaves its lock behind, and the callers of this
	# ask in order to decide whether the *other* kind of job may run: install.sh
	# checks the update lock and update.sh checks the install one. Answering
	# "held" for a lock the acquirer would have reclaimed means one stale lock,
	# left by a router that rebooted mid-install, blocks the other operation for
	# up to an hour. That is the same bug fcc_lock_acquire() reclaims against, one
	# function over, and it is why the question is asked here rather than of the
	# filesystem.
	_lh_lock="$(fcc_lock_dir)/fcc-$1.lock"
	[ -d "$_lh_lock" ] || return 1
	fcc_lock_stale "$_lh_lock" && return 1
	return 0
}

# ---------------------------------------------------------------------------
# Version cache — "key<TAB>value" lines in one file under the runtime cache.
# Falls back to /tmp when the install path is not writable yet, so the UI still
# works (just uncached) before the runtime has been installed.
# ---------------------------------------------------------------------------
fcc_cache_dir() {
	_cd_d="$(fcc_dir_cache)"
	if ! mkdir -p "$_cd_d" 2>/dev/null || [ ! -w "$_cd_d" ]; then
		_cd_d="/tmp/fcc-cache"
		mkdir -p "$_cd_d" 2>/dev/null
	fi
	printf '%s' "$_cd_d"
}

fcc_cache_get() {
	_cg_c="$(fcc_cache_dir)/versions.cache"
	[ -r "$_cg_c" ] || return 1
	awk -F'\t' -v k="$1" '$1==k{print $2; exit}' "$_cg_c"
}

fcc_cache_set() {
	_cs_dir="$(fcc_cache_dir)"
	[ -w "$_cs_dir" ] || return 0
	_cs_c="$_cs_dir/versions.cache"
	_cs_tmp="$_cs_c.$$"
	{ [ -r "$_cs_c" ] && awk -F'\t' -v k="$1" '$1!=k' "$_cs_c"; } > "$_cs_tmp" 2>/dev/null
	printf '%s\t%s\n' "$1" "$2" >> "$_cs_tmp"
	mv "$_cs_tmp" "$_cs_c" 2>/dev/null
}

fcc_cache_fresh() {
	_cf_c="$(fcc_cache_dir)/versions.cache"
	[ -r "$_cf_c" ] || return 1
	_cf_now=$(date +%s)
	_cf_mt=$(date -r "$_cf_c" +%s 2>/dev/null || echo 0)
	[ $(( _cf_now - _cf_mt )) -lt "$FCC_VERSION_CACHE_TTL" ]
}

# ---------------------------------------------------------------------------
# /proc readers (single pass, no per-agent forks)
# ---------------------------------------------------------------------------
fcc_proc_rss_kb() {
	# fcc_proc_rss_kb <pid> -> VmRSS in kB, or empty.
	[ -n "$1" ] || return 1
	awk '/^VmRSS:/{print $2; exit}' "/proc/$1/status" 2>/dev/null
}

fcc_proc_starttime_ticks() {
	# fcc_proc_starttime_ticks <pid> -> field 22 of /proc/<pid>/stat.
	[ -n "$1" ] || return 1
	[ -r "/proc/$1/stat" ] || return 1
	# Strip everything up to and including the last ')' so a comm containing
	# spaces or parentheses cannot shift the field positions.
	_ps_rest="$(sed -e 's/^[^)]*) //' "/proc/$1/stat" 2>/dev/null)"
	# Field 3 of stat is the first token of _ps_rest, so field 22 is token 20.
	printf '%s' "$_ps_rest" | awk '{print $20}'
}

fcc_proc_uptime_secs() {
	# fcc_proc_uptime_secs <pid> -> seconds since process start, or empty.
	_pu_st="$(fcc_proc_starttime_ticks "$1")"
	case "$_pu_st" in ''|*[!0-9]*) return 1 ;; esac
	_pu_now="$(cut -d' ' -f1 /proc/uptime 2>/dev/null)"
	case "$_pu_now" in ''|*[!0-9.]*) return 1 ;; esac
	# uptime is seconds (float); starttime is ticks.
	awk -v up="$_pu_now" -v st="$_pu_st" -v hz="$FCC_HZ" \
		'BEGIN{v=up-(st/hz); if(v<0)v=0; printf "%d", v}'
}

fcc_proc_alive() {
	[ -n "$1" ] && [ -d "/proc/$1" ]
}

fcc_cpu_info() {
	# fcc_cpu_info [cpuinfo-file] -> three lines: model, MHz, cores.
	#
	# /proc/cpuinfo names the CPU differently on every architecture OpenWrt runs
	# on: x86 has "model name", 32-bit ARM has "Hardware", MIPS has "cpu model".
	# The first of those present wins. When none is present the model line comes
	# back empty — and that is the arm64 case rather than a broken board:
	# mainline prints "model name" only for a 32-bit ELF platform and has no
	# "Hardware" line at all, because that one is arm32 or a vendor tree. The
	# caller then asks the device tree, which is the only other place the answer
	# lives, and only when that has nothing either does the page show a dash
	# rather than a board name passed off as a CPU. The core count is empty too
	# when no "processor" line was seen — the caller reports null rather than
	# inventing a 1.
	#
	# BogoMIPS is deliberately not consulted. It is a calibration constant, not a
	# clock rate, and printing it as MHz would be a number that looks like an
	# answer and is not one. The MHz here is what x86 reports; a kernel with
	# cpufreq answers better, and the caller prefers that.
	#
	# The file is a parameter so this can be tested against the cpuinfo of every
	# architecture rather than the one the test machine happens to have.
	# FCC_PROC_CPUINFO does the same for the no-argument call, which is how
	# status.sh is run in the tests as a board whose cpuinfo names no CPU.
	#
	# The value is taken from $0 rather than $2 because a model name may itself
	# contain a colon and $2 would stop at it.
	_fc_file="${1:-${FCC_PROC_CPUINFO:-/proc/cpuinfo}}"
	awk -F: '
		{
			k = $1
			sub(/^[ \t]+/, "", k); sub(/[ \t]+$/, "", k)
			v = $0
			sub(/^[^:]*:[ \t]*/, "", v); sub(/[ \t]+$/, "", v)
		}
		k == "processor"  { cores++ }
		k == "model name" { if (model  == "") model  = v }
		k == "Hardware"   { if (hw     == "") hw     = v }
		k == "cpu model"  { if (cmodel == "") cmodel = v }
		k == "cpu MHz"    { if (mhz    == "") mhz    = v }
		END {
			if (model == "") model = cmodel
			if (model == "") model = hw
			printf "%s\n%s\n%s\n", model, mhz, cores
		}
	' "$_fc_file" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Where the kernel keeps its CPU facts
#
# Both are single directories that can be pointed elsewhere, for the same reason
# FCC_LIBDIR and FCC_DEFAULT_BASE can: the machine running the tests is not an
# ARM router. It has cpufreq of its own, which would answer every question here
# before the fallbacks were reached, and it has no device tree at all — so
# without these the code path that ARM routers depend on could not be run.
# ---------------------------------------------------------------------------
fcc_sys_cpu() {
	# fcc_sys_cpu -> the kernel's per-CPU sysfs root.
	printf '%s' "${FCC_SYS_CPU:-/sys/devices/system/cpu}"
}

fcc_dt_base() {
	# fcc_dt_base -> where the kernel exposes the device tree. A path that is
	# not there is not an error: every reader of it refuses a directory it
	# cannot read, and the caller ends up with no rate — which is what happens
	# on every x86 router.
	printf '%s' "${FCC_DT_BASE:-/sys/firmware/devicetree/base}"
}

fcc_openwrt_release() {
	# fcc_openwrt_release -> the release file that names the OpenWrt target.
	# Overridable for the same reason as the paths above: the platform reading
	# is the target in that file, and a machine that is not OpenWrt has no such
	# file to read.
	printf '%s' "${FCC_OPENWRT_RELEASE:-/etc/openwrt_release}"
}

fcc_sysinfo_dir() {
	# fcc_sysinfo_dir -> where the boot scripts leave the board's own name.
	# Written at boot, so it exists on a running device and not in an image that
	# has never been started.
	printf '%s' "${FCC_SYSINFO_DIR:-/tmp/sysinfo}"
}

fcc_hex_dump() {
	# fcc_hex_dump <file>... -> those files' bytes as lowercase hex, or empty.
	#
	# Reading a device tree property means reading bytes, and OpenWrt's busybox
	# has no od: hexdump is the applet it ships instead. Both are asked for the
	# same bare byte stream — od -An -tx1, hexdump -v -e '1/1 "%02x"' — and the
	# caller cannot tell which answered. Where neither exists the answer is
	# empty, which every caller here already treats as "the property is not
	# there".
	#
	# -v is load-bearing for hexdump: without it a run of repeated lines
	# collapses to `*`, and an OPP table is fifteen lines that differ in one or
	# two digits, so the table would be silently cut down to its first entries.
	#
	# Several files concatenate, with nothing between them, which is what lets a
	# whole OPP table be read in one process rather than one per OPP.
	[ -n "${1:-}" ] || return 1
	if command -v od >/dev/null 2>&1; then
		od -An -tx1 "$@" 2>/dev/null | tr -d ' \n'
		return 0
	fi
	if command -v hexdump >/dev/null 2>&1; then
		hexdump -v -e '1/1 "%02x"' "$@" 2>/dev/null | tr -d ' \n'
		return 0
	fi
	return 1
}

fcc_cpu_dt_hz() {
	# fcc_cpu_dt_hz <clock-frequency-file> -> the rate in Hz, or empty.
	#
	# The device tree's clock-frequency is a big-endian 32-bit count of Hz, so
	# it is read as bytes: `read` would hand back four unprintable characters
	# and any arithmetic on those would be nonsense.
	#
	# It lives here rather than inline in status.sh so it can be tested against
	# a fixture, for the same reason fcc_cpu_info does: the machine running the
	# tests is not an ARM router and has no device tree to read.
	#
	# The length is checked before the bytes reach the arithmetic, because
	# `$(( 0x ))` is a syntax error in ash and a short read — a truncated
	# property, a file that is not the one we thought it was — would otherwise
	# take the whole status script, and the page reading it, down with it.
	# There is no character check to go with it: fcc_hex_dump emits nothing but
	# hex digits, so one would never fire.
	[ -n "${1:-}" ] && [ -r "$1" ] || return 1

	_cd_hex="$(fcc_hex_dump "$1")" || return 1
	case "$_cd_hex" in
		????????*) ;;
		*) return 1 ;;
	esac
	# The first four bytes, whatever else the file holds.
	_cd_hex="${_cd_hex%"${_cd_hex#????????}"}"

	_cd_hz=$(( 0x$_cd_hex ))
	[ "$_cd_hz" -gt 0 ] || return 1
	printf '%s' "$_cd_hz"
}

fcc_cpu_dt_opp_hz() {
	# fcc_cpu_dt_opp_hz <devicetree-base-dir> -> the highest opp-hz, in Hz, or
	# empty.
	#
	# This is the other way a device tree states a CPU clock, and on arm64 it is
	# the usual one: the cpu nodes carry an operating-points-v2 table instead of
	# a clock-frequency. The Airoha EN7581 — the SoC in the AN7581 routers — is
	# exactly that shape, so on those boards the property fcc_cpu_dt_hz reads is
	# not there at all and this is the only clock figure the device tree holds.
	#
	# Why this matters at all, rather than being a second way to ask a question
	# sysfs already answers: OpenWrt 24.10 builds the EN7581 cpufreq driver
	# (CONFIG_ARM_AIROHA_SOC_CPUFREQ) but leaves CONFIG_CPUFREQ_DT off. That
	# driver's whole job is to register a cpufreq-dt platform device, so with the
	# generic driver absent nothing binds, no policy is created, and *neither*
	# /sys/devices/system/cpu/cpu0/cpufreq nor cpufreq/policy0 exists. The board
	# is running fine; sysfs simply has no rate to report, and the page shows a
	# dash on hardware that is working.
	#
	# The table is found by name rather than by following the phandle the cpu
	# node points at. Following it would mean reading a phandle out of every node
	# at the device tree root, which is a process per node on every status poll —
	# section 3.8 keeps this script to one process — and the walk is not needed
	# for the answer: what is wanted is the highest rate the CPU is specified at,
	# and the highest opp-hz in any CPU table is that rate whether the board has
	# one cluster or a big.LITTLE pair.
	#
	# Each value is 64-bit big-endian and lives on its own opp node, so the glob
	# ends in opp-*/opp-hz rather than opp-table*/opp-hz — the table node itself
	# carries only compatible and opp-shared. Every one of those files is exactly
	# one cell pair, which is what lets them all go to a single fcc_hex_dump:
	# their bytes concatenate into a string that divides evenly into
	# 16-hex-digit values, and the whole table costs one process rather than one
	# per OPP.
	_dt_base="${1:-}"
	[ -n "$_dt_base" ] && [ -d "$_dt_base" ] || return 1

	_dt_hex="$(fcc_hex_dump "$_dt_base"/opp-table*/opp-*/opp-hz)" || return 1
	[ -n "$_dt_hex" ] || return 1
	[ $(( ${#_dt_hex} % 16 )) -eq 0 ] || return 1

	_dt_best=""
	while [ ${#_dt_hex} -ge 16 ]; do
		_dt_one="${_dt_hex%"${_dt_hex#????????????????}"}"
		_dt_hex="${_dt_hex#????????????????}"
		# The high word of a CPU clock is zero. A rate that needs it is not one
		# this is being asked about, and the arithmetic for one would be wider
		# than a 32-bit router's shell is required to carry.
		case "$_dt_one" in
			00000000*) ;;
			*) continue ;;
		esac
		_dt_hz=$(( 0x${_dt_one#00000000} ))
		[ "$_dt_hz" -gt 0 ] || continue
		if [ -z "$_dt_best" ] || [ "$_dt_hz" -gt "$_dt_best" ]; then
			_dt_best="$_dt_hz"
		fi
	done
	[ -n "$_dt_best" ] || return 1
	printf '%s' "$_dt_best"
}

fcc_cpu_dt_model() {
	# fcc_cpu_dt_model <cpu-node-dir> -> the CPU model that node names, or
	# empty.
	#
	# The companion to fcc_cpu_dt_opp_hz: the same nodes, a different property.
	# The clock comes from the operating-points-v2 table and the name from
	# `compatible`, and on the boards that need either — arm64, whose cpuinfo
	# names no CPU at all — the device tree is the only place the name exists.
	#
	# `compatible` is a NUL-separated list of strings, most specific first, and
	# it is written without a trailing newline. Two consequences, both of them
	# about not reporting a name that is not there (section 44):
	#
	#   * `read` is asked for one line and told that end-of-file is not an
	#     error, because that is how every one of these files ends.
	#   * a shell variable cannot hold a NUL, so `read` drops it and carries on:
	#     a node naming two things comes back as one run-together word.
	#     Measured on the smoke rootfs, "a,b\0c,d\0" reads as "a,bc,d". The byte
	#     count is therefore compared with what was read — one string is exactly
	#     one byte longer than the string — and anything else is refused. A CPU
	#     node names one core, so this refuses nothing real; it is here so that a
	#     node that did name two cannot produce a name that is neither.
	#
	# What is left is written the way a person reads it: the vendor and the part
	# are separate words and each part is capitalised, so "arm,cortex-a53" is
	# "Arm Cortex-A53" rather than a device tree spelling on a web page.
	[ -r "$1/compatible" ] || return 1
	# stderr is redirected before the file is opened, not after: the shell
	# prints its own "cannot open" message when a redirection fails, and the
	# redirections are applied left to right, so the other order leaves that
	# message on the log. The -r test above is what keeps a board without the
	# node quiet at all.
	_fcm_v=""
	IFS= read -r _fcm_v 2>/dev/null < "$1/compatible" || :
	[ -n "$_fcm_v" ] || return 1
	_fcm_n="$(wc -c 2>/dev/null < "$1/compatible")" || return 1
	_fcm_n="${_fcm_n##* }"
	[ "$_fcm_n" = "$(( ${#_fcm_v} + 1 ))" ] || return 1
	awk '{
		out = ""
		up = 1
		for (i = 1; i <= length($0); i++) {
			c = substr($0, i, 1)
			if (c == ",") { out = out " "; up = 1; continue }
			if (up) { c = toupper(c); up = 0 }
			out = out c
			if (c == "-") up = 1
		}
		print out
	}' <<-EOF
	$_fcm_v
	EOF
}

# ---------------------------------------------------------------------------
# The core temperature (DESIGN_SPEC.md section 15's System list)
#
# Two places can hold the reading and OpenWrt boards use one or the other, so
# both are asked:
#
#   thermal zones  /sys/class/thermal/thermal_zone*/{type,temp}
#   hwmon          /sys/class/hwmon/hwmon*/{name,temp1_input}
#
# A board usually registers several zones and the CPU is not necessarily the
# first: a WiFi radio, a modem or a charger has one too, and the numbering
# follows probe order. So a sensor whose *name* says CPU or SoC wins, and the
# first one that reads at all is the fallback — a radio's temperature is still a
# better answer than a dash, as long as the page says which sensor it came from,
# which is why the name travels back with the value.
#
# Both roots are overridable for the same reason as FCC_SYS_CPU: the machine
# running the tests has thermal zones of its own, so without these the code path
# a router depends on could not be exercised at all.
# ---------------------------------------------------------------------------
fcc_thermal_dir() {
	# fcc_thermal_dir -> the kernel's thermal-zone root.
	printf '%s' "${FCC_THERMAL_DIR:-/sys/class/thermal}"
}

fcc_hwmon_dir() {
	# fcc_hwmon_dir -> the kernel's hwmon root. The second registration path for
	# the same silicon: coretemp and k10temp on x86, several SoC drivers on ARM,
	# and on some kernels the only one of the two that exists.
	printf '%s' "${FCC_HWMON_DIR:-/sys/class/hwmon}"
}

fcc_temp_name_is_cpu() {
	# fcc_temp_name_is_cpu <sensor name> -> true when the name says the sensor
	# belongs to the CPU.
	#
	# Folded to lower case because the kernel's spellings differ by driver:
	# "cpu-thermal" and "cpu_thermal" (the device-tree thermal driver),
	# "soc-thermal", "x86_pkg_temp" (Intel), "coretemp" and "k10temp" (the hwmon
	# names for the same sensor), "zenpower", and "cluster0" on some big.LITTLE
	# SoCs. The list is deliberately about names that *say* CPU: a name that says
	# nothing falls through to the first-that-reads fallback, which is the honest
	# answer for a board whose sensors are all anonymous.
	case "$(printf '%s' "$1" | tr 'A-Z' 'a-z')" in
		*cpu*|*soc*|*core*|*pkg*|*cluster*|*x86*|*zen*|*k10*) return 0 ;;
	esac
	return 1
}

fcc_temp_sensor_name() {
	# fcc_temp_sensor_name <file> -> the name in it, or nothing.
	#
	# `read` rather than `cat`: these files hold one line, and section 3.8 keeps
	# this script to a handful of processes on a poll that runs every two
	# seconds. The -r test comes first because the shell prints its own message
	# when a redirection fails, and that message would land in the runtime log —
	# the same trap fcc_cpu_dt_model documents.
	[ -r "$1" ] || return 1
	_tsn_v=""
	IFS= read -r _tsn_v 2>/dev/null < "$1" || :
	printf '%s' "$_tsn_v"
}

fcc_temp_read_mc() {
	# fcc_temp_read_mc <file> -> the millidegrees it holds, if that is a
	# temperature at all.
	#
	# sysfs prints one bare integer in thousandths of a degree Celsius, and that
	# is the unit kept here: it is what the kernel says, and a shell has no
	# business rounding it into a decimal string. The page is where it becomes
	# something a person reads.
	#
	# Section 44 is why this refuses rather than passes through. A sensor that
	# has failed does not go quiet — several drivers report 0, and the "invalid"
	# markers sit far outside any real range — and a page showing 0.0 °C for a
	# dead sensor is worse than one showing a dash, because it looks like a
	# reading. So: anything outside -100 °C .. 200 °C is not a core temperature,
	# and neither is exactly zero.
	#
	# Every step here is a shell builtin. That matters more than it looks: this
	# runs once per sensor per poll, and a process apiece would be the largest
	# thing this script does.
	[ -r "$1" ] || return 1
	_rmc_v=""
	IFS= read -r _rmc_v 2>/dev/null < "$1" || :
	case "$_rmc_v" in
		-*) _rmc_neg=1; _rmc_v="${_rmc_v#-}" ;;
		*)  _rmc_neg=0 ;;
	esac
	# One pattern covers both the empty file and the trailing whitespace a
	# non-sysfs file might carry: neither is a number, and the arithmetic below
	# would be a syntax error on either.
	case "$_rmc_v" in
		''|*[!0-9]*) return 1 ;;
	esac
	# Leading zeros are octal to the arithmetic below, so they are stripped
	# rather than fed to it: "048000" is a syntax error in ash, and it would take
	# the whole status script — and the page that reads it — down with it.
	while :; do
		case "$_rmc_v" in
			0?*) _rmc_v="${_rmc_v#0}" ;;
			*) break ;;
		esac
	done
	[ -n "$_rmc_v" ] || return 1
	# Seven digits is 1000 °C whatever the sign, so the length check spares the
	# arithmetic a value wider than a 32-bit router's shell has to carry.
	[ "${#_rmc_v}" -le 6 ] || return 1
	_rmc_n=$(( _rmc_v ))
	# Exactly zero is refused here, and the test is on the number rather than on
	# the text: "0", "00" and "-0" are the same reading and all three are the
	# driver saying it has nothing. A running core is never at 0 °C, so this is
	# the one in-range value that means "no data" rather than "cold".
	[ "$_rmc_n" -ne 0 ] || return 1
	if [ "$_rmc_neg" = 1 ]; then
		[ "$_rmc_n" -lt 100000 ] || return 1
		_rmc_n=$(( 0 - _rmc_n ))
	else
		[ "$_rmc_n" -lt 200000 ] || return 1
	fi
	printf '%s' "$_rmc_n"
}

fcc_cpu_temp_mc() {
	# fcc_cpu_temp_mc -> "<millidegrees>|<which sensor>", or nothing.
	#
	# The pair is one answer rather than two because the name is only meaningful
	# for the value it came with: the caller that shows a number has to be able
	# to say where it came from, and a board with two sensors would otherwise
	# report the first one's name beside the second one's reading.
	#
	# Zones first, hwmon second. Both are the kernel's own view of the same
	# silicon, but a thermal zone is the one with a cooling device attached to
	# it, so on a board that has both it is the one that reflects what the
	# governor is acting on.
	_tp_any=""
	_tp_anyname=""
	for _tp_z in "$(fcc_thermal_dir)"/thermal_zone*; do
		[ -d "$_tp_z" ] || continue
		_tp_v="$(fcc_temp_read_mc "$_tp_z/temp")" || continue
		_tp_n="$(fcc_temp_sensor_name "$_tp_z/type")"
		if fcc_temp_name_is_cpu "$_tp_n"; then
			printf '%s|%s' "$_tp_v" "${_tp_n:-thermal}"
			return 0
		fi
		if [ -z "$_tp_any" ]; then
			_tp_any="$_tp_v"
			_tp_anyname="$_tp_n"
		fi
	done
	if [ -n "$_tp_any" ]; then
		printf '%s|%s' "$_tp_any" "${_tp_anyname:-thermal}"
		return 0
	fi

	_tp_any=""
	_tp_anyname=""
	for _tp_h in "$(fcc_hwmon_dir)"/hwmon*; do
		[ -d "$_tp_h" ] || continue
		_tp_v="$(fcc_temp_read_mc "$_tp_h/temp1_input")" || continue
		_tp_n="$(fcc_temp_sensor_name "$_tp_h/name")"
		if fcc_temp_name_is_cpu "$_tp_n"; then
			printf '%s|%s' "$_tp_v" "${_tp_n:-hwmon}"
			return 0
		fi
		if [ -z "$_tp_any" ]; then
			_tp_any="$_tp_v"
			_tp_anyname="$_tp_n"
		fi
	done
	[ -n "$_tp_any" ] || return 1
	printf '%s|%s' "$_tp_any" "${_tp_anyname:-hwmon}"
}

# ---------------------------------------------------------------------------
# FCC server health (DESIGN_SPEC.md section 49)
#
# Section 49 asks for a post-update check on three levels: the process exists,
# the port is listening, and the admin endpoint answers. They are kept as three
# separate answers rather than one boolean because they fail differently — a
# process with no listener is a crash loop, a listener that never answers is a
# hung server — and an update that reports "unhealthy" without saying which of
# the three broke is not much better than no check at all.
# ---------------------------------------------------------------------------
fcc_agent_launcher_path() {
	# fcc_agent_launcher_path <id> -> absolute path of that agent's fcc-*
	# launcher, or empty.
	#
	# This is the *launcher*, which is a different question from "is the agent
	# installed?" (fcc_agent_installed above). The launcher is what a session
	# execs, so it is resolved to a path rather than through PATH: the callers
	# that need it run under rpcd, which has never applied the runtime
	# environment, and <root>/bin is not on its PATH. Ordered the same way as
	# fcc_find_server_exe below, and for the same reason — the runtime we manage
	# first, a PATH lookup only as a last resort.
	_fal_id="$1"
	fcc_valid_agent "$_fal_id" || return 1
	_fal_l="$(fcc_agent_command "$_fal_id")"
	[ -n "$_fal_l" ] || return 1
	for _fal_c in "$(fcc_dir_bin)/$_fal_l" \
	              "$(fcc_dir_runtime)/bin/$_fal_l"; do
		[ -x "$_fal_c" ] && { printf '%s' "$_fal_c"; return 0; }
	done
	_fal_c="$(command -v "$_fal_l" 2>/dev/null)"
	[ -n "$_fal_c" ] && { printf '%s' "$_fal_c"; return 0; }
	return 1
}

fcc_find_server_exe() {
	# fcc_find_server_exe -> absolute path of fcc-server, or empty.
	# Ordered most-specific first: the runtime we manage, then a PATH lookup.
	for _fx_c in "$(fcc_dir_bin)/fcc-server" \
	             "$(fcc_dir_runtime)/bin/fcc-server" \
	             "$(fcc_dir_runtime)/venv/bin/fcc-server" \
	             "$(fcc_root)/venv/bin/fcc-server"; do
		[ -x "$_fx_c" ] && { printf '%s' "$_fx_c"; return 0; }
	done
	_fx_c="$(command -v fcc-server 2>/dev/null)"
	[ -n "$_fx_c" ] && { printf '%s' "$_fx_c"; return 0; }
	return 1
}

fcc_server_pid() {
	# fcc_server_pid -> PID of the FCC server, or empty.
	#
	# procd is authoritative when it can answer, because it knows which process
	# it supervises. The /proc scan is the fallback for a server started outside
	# the init script (a manual run, or a runtime from before this package).
	_sp_pid=""
	if command -v ubus >/dev/null 2>&1; then
		_sp_pid="$(ubus call service list '{"name":"fcc"}' 2>/dev/null \
			| sed -n 's/.*"pid":[[:space:]]*\([0-9]\{1,\}\).*/\1/p' | head -n1)"
		if [ -n "$_sp_pid" ] && [ ! -d "/proc/$_sp_pid" ]; then _sp_pid=""; fi
	fi
	if [ -z "$_sp_pid" ]; then
		_sp_exe="$(fcc_find_server_exe 2>/dev/null || true)"
		[ -n "$_sp_exe" ] || return 1
		# The pattern is a path we resolved ourselves, never user input, so it
		# cannot be read as an option or a regex metacharacter.
		_sp_pid="$(grep -la -- "$_sp_exe" /proc/[0-9]*/cmdline 2>/dev/null \
			| sed -e 's#^/proc/##' -e 's#/cmdline$##' | head -n1)"
	fi
	[ -n "$_sp_pid" ] || return 1
	printf '%s' "$_sp_pid"
}

fcc_port_listening() {
	# fcc_port_listening <port> -> 0 when something holds the TCP port in LISTEN.
	#
	# /proc/net/tcp is read directly rather than shelling out to netstat or ss:
	# neither is guaranteed present on OpenWrt, and this is one file read instead
	# of a fork. Field 2 is "ADDR:PORT" with the port in uppercase hex; field 4
	# is the socket state, where 0A is TCP_LISTEN.
	_pl_p="$1"
	case "$_pl_p" in ''|*[!0-9]*) return 1 ;; esac
	_pl_hex="$(printf '%04X' "$_pl_p")"
	for _pl_f in /proc/net/tcp /proc/net/tcp6; do
		[ -r "$_pl_f" ] || continue
		awk -v want="$_pl_hex" '
			NR > 1 {
				n = split($2, a, ":")
				if (toupper(a[n]) == want && $4 == "0A") found = 1
			}
			END { exit !found }
		' "$_pl_f" && return 0
	done
	return 1
}

fcc_http_status() {
	# fcc_http_status <url> [timeout] -> the HTTP status code, or empty when
	# nothing answered. Any code at all proves the server is talking; which
	# codes count as healthy is the caller's decision, not this function's.
	#
	# The timeout is a parameter because the two callers want different things:
	# an update can afford to wait, a status page cannot.
	command -v curl >/dev/null 2>&1 || return 1
	_hs_t="${2:-5}"
	case "$_hs_t" in ''|*[!0-9]*) _hs_t=5 ;; esac
	_hs_code="$(curl --silent --output /dev/null --max-time "$_hs_t" --proto '=http' \
		--write-out '%{http_code}' "$1" 2>/dev/null)"
	case "$_hs_code" in
		''|000|*[!0-9]*) return 1 ;;
	esac
	printf '%s' "$_hs_code"
}

fcc_server_health() {
	# fcc_server_health -> JSON describing reachability.
	#
	# "healthy" is the documented minimum from section 49: the process exists,
	# the port is listening, and the admin endpoint answers. When curl is not
	# installed the HTTP leg cannot be tested at all, so the check degrades to
	# the process+port pair rather than failing the update on a missing tool.
	_sh_pid="$(fcc_server_pid 2>/dev/null || true)"
	_sh_proc=false
	[ -n "$_sh_pid" ] && _sh_proc=true

	_sh_port="$(fcc_uci_get main port 8082)"
	case "$_sh_port" in ''|*[!0-9]*) _sh_port=8082 ;; esac

	_sh_listen=false
	fcc_port_listening "$_sh_port" && _sh_listen=true

	# Probe loopback regardless of the configured bind address: a health check
	# run on the router should not depend on the server also being reachable
	# from the LAN.
	_sh_code="$(fcc_http_status "http://127.0.0.1:$_sh_port/admin" 2>/dev/null || true)"

	_sh_ok=false
	if [ "$_sh_proc" = true ] && [ "$_sh_listen" = true ]; then
		if [ -n "$_sh_code" ]; then
			_sh_ok=true
		elif ! command -v curl >/dev/null 2>&1; then
			_sh_ok=true
		fi
	fi

	printf '{"process": %s, "pid": %s, "port": %s, "listening": %s, "http_status": %s, "healthy": %s}' \
		"$_sh_proc" \
		"$(fcc_json_num_or_null "${_sh_pid:-}")" \
		"$_sh_port" \
		"$_sh_listen" \
		"$(fcc_json_num_or_null "${_sh_code:-}")" \
		"$_sh_ok"
}

# ---------------------------------------------------------------------------
# Process detection and termination
# ---------------------------------------------------------------------------
#
# The upstream installer refuses to start while any of these commands is alive
# (FCC_COMMANDS in scripts/install.sh):
#
#   error: Free Claude Code is still running (fcc-server (PID 17629)).
#          Stop those processes, then rerun the installer.
#
# For this package that check is the hard part of stopping, not starting. The
# installed fcc-server is also spawned by the agent launchers, which detach it
# with --auto-started (upstream cli/launchers/common.py), so the process holding
# the port is nobody's child: procd's own instance exits with EADDRINUSE and is
# respawned every few seconds, while /etc/init.d/fcc stop — which only knows
# procd's instance — leaves the detached one running. These helpers find such a
# process by the rules upstream uses and end it.
FCC_PROCESS_NAMES="fcc-desktop fcc-server fcc-claude fcc-codex fcc-pi fcc-opencode fcc-cline fcc-hermes fcc-dsh fcc-grok fcc-muse fcc-aider fcc-agy fcc-doctor fcc-update fcc-init free-claude-code"

fcc_process_ids() {
	# fcc_process_ids <name> [root] -> one PID per line.
	#
	# Both of upstream's probes: a process named <name> (its argv[0]), and a
	# command line that names it as a word after a path separator — which is
	# what catches the interpreter running a script called fcc-server.
	#
	# <root> narrows the answer to processes whose command line names a path
	# under that directory. On a router the names are unique, so it changes
	# nothing; anywhere else there may be a fcc-claude that belongs to someone
	# else, and a stop must not signal a stranger's process. The launchers and
	# the detached server all execute from <install root>/bin, so the root is
	# exactly the right scope. Without it, the scan is the whole box.
	#
	# /proc is read directly. pgrep exists in this test image but not in every
	# OpenWrt image, and the fallback upstream uses (`ps -A -o pid= -o args=`)
	# is not BusyBox ps, so neither can be relied on.
	_fpi_name="$1"
	_fpi_root="${2:-}"
	case "$_fpi_root" in */) _fpi_root="${_fpi_root%/}" ;; esac
	[ -n "$_fpi_name" ] || return 0
	for _fpi_d in /proc/[0-9]*; do
		_fpi_pid="${_fpi_d#/proc/}"
		[ "$_fpi_pid" = "$$" ] && continue
		# The command line is NUL-separated; tr turns the separators into
		# spaces so the words stay apart. An empty one is a zombie or a
		# kernel thread, neither of which can be stopped or is running.
		#
		# The redirection is inside the braced group because the file can be
		# gone by the time it is opened — a process exits between the /proc
		# glob and this line all the time on a busy box — and the shell reports
		# *that* failure itself. A 2>/dev/null attached to tr would leave the
		# report on stderr, where callers read it as output.
		_fpi_cmd="$( { tr '\0' ' ' < "$_fpi_d/cmdline"; } 2>/dev/null )" || continue
		[ -n "$_fpi_cmd" ] || continue
		if [ -n "$_fpi_root" ]; then
			case "$_fpi_cmd" in
				*"$_fpi_root"/*) : ;;
				*) continue ;;
			esac
		fi
		_fpi_arg0="${_fpi_cmd%% *}"
		_fpi_arg0="${_fpi_arg0##*/}"
		if [ "$_fpi_arg0" = "$_fpi_name" ]; then
			printf '%s\n' "$_fpi_pid"
			continue
		fi
		if printf '%s' "$_fpi_cmd" | grep -Eq "(^|/)${_fpi_name}([[:space:]]|$)"; then
			printf '%s\n' "$_fpi_pid"
		fi
	done
	return 0
}

fcc_stop_processes() {
	# fcc_stop_processes <seconds> <root> <name>... ->
	#   0 once none of them is left.
	#
	# <root> is the install directory, passed through to fcc_process_ids so
	# that only this tree's processes are signalled; "" scans the whole box,
	# which is what a caller that owns every one of the names wants.
	#
	# SIGTERM first and SIGKILL only after the timeout: the server closes its
	# listeners cleanly on TERM, and an agent that ignores it must not keep an
	# install from running. The names are rescanned rather than trusting the
	# first list, so a process that exited and was replaced is seen as it is.
	_fsp_timeout="$1"
	_fsp_root="$2"
	shift 2
	case "$_fsp_timeout" in ''|*[!0-9]*) _fsp_timeout=10 ;; esac
	[ "$#" -gt 0 ] || return 0

	_fsp_pids=""
	for _fsp_n in "$@"; do
		_fsp_one="$(fcc_process_ids "$_fsp_n" "$_fsp_root")"
		[ -n "$_fsp_one" ] && _fsp_pids="$_fsp_pids $_fsp_one"
	done
	[ -n "$_fsp_pids" ] || return 0

	# Unquoted on purpose: the variable holds a space-separated list of PIDs,
	# each of which kill takes as its own argument.
	kill -TERM $_fsp_pids 2>/dev/null

	_fsp_left=""
	_fsp_i=0
	while [ "$_fsp_i" -lt "$_fsp_timeout" ]; do
		_fsp_left=""
		for _fsp_n in "$@"; do
			_fsp_one="$(fcc_process_ids "$_fsp_n" "$_fsp_root")"
			[ -n "$_fsp_one" ] && _fsp_left="$_fsp_left $_fsp_one"
		done
		[ -z "$_fsp_left" ] && return 0
		sleep 1
		_fsp_i=$(( _fsp_i + 1 ))
	done

	kill -KILL $_fsp_left 2>/dev/null
	sleep 1
	for _fsp_n in "$@"; do
		_fsp_one="$(fcc_process_ids "$_fsp_n" "$_fsp_root")"
		[ -n "$_fsp_one" ] && return 1
	done
	return 0
}

# ---------------------------------------------------------------------------
# Preflight measurements (DESIGN_SPEC.md section 23 steps 3-4)
# ---------------------------------------------------------------------------
fcc_disk_free_kb() {
	# fcc_disk_free_kb <path> -> free kB on the filesystem holding <path>.
	# Walks up to the nearest existing ancestor so a not-yet-created install
	# path still reports the space that will hold it.
	_df_p="$1"
	[ -n "$_df_p" ] || _df_p=/
	while [ ! -d "$_df_p" ] && [ "$_df_p" != "/" ]; do
		_df_p="$(dirname "$_df_p")"
	done
	df -k -P "$_df_p" 2>/dev/null | awk 'NR==2 { print $4 }'
}

fcc_active_sessions() {
	# fcc_active_sessions -> count of live fcc-* tmux sessions.
	# An update restarts the server; sessions survive it, but the user should be
	# told they are there (section 23 step 5). Absent tmux means zero, not an
	# error — the console is the only thing that needs it.
	command -v tmux >/dev/null 2>&1 || { printf '0'; return 0; }
	tmux list-panes -a -F '#{session_name}' 2>/dev/null \
		| grep -c '^fcc-[a-z0-9]\{1,16\}-[0-9]\{3\}$' || true
}

# ---------------------------------------------------------------------------
# Misc
# ---------------------------------------------------------------------------
fcc_command_path() {
	# fcc_command_path <name> -> absolute path of the executable, or empty.
	command -v "$1" 2>/dev/null
}

fcc_which_fcc_env() {
	# Resolve the FCC launcher directory inside the runtime, if present.
	_we_bin="$(fcc_dir_bin)"
	if [ -d "$_we_bin" ]; then printf '%s' "$_we_bin"; fi
}

fcc_human_bytes() {
	# fcc_human_bytes <bytes> -> e.g. "1.2 GB" (used only for logs)
	awk -v b="$1" 'BEGIN{
		split("B KB MB GB TB",u," "); i=1;
		while (b>=1024 && i<5){b/=1024;i++}
		printf "%.2f %s", b, u[i]
	}'
}
