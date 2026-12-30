#!/bin/sh
# luci-app-fcc — self-update for luci-app-fcc and runtime upgrade.
#
# Two independent things can be out of date, and they are updated by different
# mechanisms, so this script never conflates them:
#
#   1. luci-app-fcc itself — a normal OpenWrt package, fetched from this
#      repository's latest GitHub release. `update.sh luci` downloads the
#      matching .apk (25.12) or .ipk (24.10), verifies the release asset's
#      SHA-256 digest and installs it with the router's package manager.
#
#   2. The FCC runtime under /opt/fcc — installed by our own adapter. Upgrading
#      it means re-running the installer, which `update.sh runtime` does.
#
# Usage:
#   update.sh check [--json]     Version report (JSON by default)
#   update.sh runtime [--agents a,b]
#   update.sh luci               Install the latest luci-app-fcc release
#
# Nothing here is fabricated: a check that cannot reach the network reports
# "checked": false and a null version rather than guessing.
#
# Locals are per-function prefixed — see the note at the top of common.sh.

set -u
. "${FCC_LIBDIR:-/usr/libexec/fcc}/common.sh"

ROOT="$(fcc_root)"
LOG="fcc-update.log"

RELEASES_API_URL="${FCC_LUCI_RELEASES_URL:-https://api.github.com/repos/Arthur97172/luci-app-fcc/releases/latest}"
PYPI_JSON_URL="${FCC_PYPI_JSON_URL:-https://pypi.org/pypi/free-claude-code/json}"
PKG_NAME="luci-app-fcc"
PKG_REPO="Arthur97172/luci-app-fcc"
I18N_PKG_NAME="luci-i18n-fcc-zh-cn"
PACKAGE_VERSION_FILE="${FCC_PACKAGE_VERSION_FILE:-/usr/share/luci-app-fcc/PACKAGE_VERSION}"
TMP_ROOT="${FCC_TMP_ROOT:-/tmp}"
WEB_ROOT="${FCC_WEB_ROOT:-/www}"

CURL_OPTS="--fail --silent --show-error --location --proto =https --tlsv1.2 --max-time 30 --retry 2 --retry-delay 2"
UPDATE_USER_AGENT="luci-app-fcc-update"

have_curl() { command -v curl >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Package manager (opkg on 24.10, apk on 25.12)
# ---------------------------------------------------------------------------
package_manager() {
	if command -v apk >/dev/null 2>&1; then printf 'apk'
	elif command -v opkg >/dev/null 2>&1; then printf 'opkg'
	else printf 'unknown'; fi
}

upgrade_command() {
	case "$(package_manager)" in
		apk)  printf 'apk update && apk add --upgrade %s' "$PKG_NAME" ;;
		opkg) printf 'opkg update && opkg install %s' "$PKG_NAME" ;;
		*)    printf 'Install the %s package with your package manager.' "$PKG_NAME" ;;
	esac
}

# ---------------------------------------------------------------------------
# luci-app-fcc package version and GitHub release helpers
# ---------------------------------------------------------------------------
luci_version_valid() {
	case "$1" in
		''|*[!0-9A-Za-z.-]*) return 1 ;;
	esac
	printf '%s\n' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-r[0-9]+)?$'
}

luci_parse_version() {
	_lpv_v="${1#v}"
	case "$_lpv_v" in
		*-r*) _lpv_base="${_lpv_v%-r*}"; _lpv_rev="${_lpv_v##*-r}" ;;
		*)    _lpv_base="$_lpv_v";       _lpv_rev=0 ;;
	esac
	_lpv_maj="${_lpv_base%%.*}"
	_lpv_rest="${_lpv_base#*.}"
	_lpv_min="${_lpv_rest%%.*}"
	_lpv_pat="${_lpv_rest#*.}"
}

# Return 0 when version $1 is higher than version $2.
luci_ver_gt() {
	luci_parse_version "$1"
	_lvg_a1="$_lpv_maj"; _lvg_a2="$_lpv_min"; _lvg_a3="$_lpv_pat"; _lvg_a4="$_lpv_rev"
	luci_parse_version "$2"
	_lvg_b1="$_lpv_maj"; _lvg_b2="$_lpv_min"; _lvg_b3="$_lpv_pat"; _lvg_b4="$_lpv_rev"
	[ "$_lvg_a1" -gt "$_lvg_b1" ] && return 0
	[ "$_lvg_a1" -lt "$_lvg_b1" ] && return 1
	[ "$_lvg_a2" -gt "$_lvg_b2" ] && return 0
	[ "$_lvg_a2" -lt "$_lvg_b2" ] && return 1
	[ "$_lvg_a3" -gt "$_lvg_b3" ] && return 0
	[ "$_lvg_a3" -lt "$_lvg_b3" ] && return 1
	[ "$_lvg_a4" -gt "$_lvg_b4" ] && return 0
	return 1
}

installed_luci_package_version() {
	_ilv_v=""
	if [ -r "$PACKAGE_VERSION_FILE" ]; then
		_ilv_v="$(tr -d ' \t\r\n' < "$PACKAGE_VERSION_FILE" 2>/dev/null || true)"
	fi
	if [ -z "$_ilv_v" ]; then
		_ilv_v="$(fcc_luci_version 2>/dev/null || true)"
		# Older packages shipped only the base VERSION (2.0.1, without the
		# release suffix). PKG_RELEASE is fixed at 1, so that is the same
		# package as 2.0.1-r1 for comparison against release tags.
		case "$_ilv_v" in
			*-r[0-9]*) : ;;
			'') : ;;
			*) _ilv_v="${_ilv_v}-r1" ;;
		esac
	fi
	[ -n "$_ilv_v" ] || return 1
	printf '%s' "$_ilv_v"
}

# Extract one top-level quoted field from the pretty-printed GitHub JSON.
release_tag_from_json() {
	printf '%s\n' "$1" \
		| sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
		| head -n1
}

# Extract a field from the asset object whose "name" is $2.
release_asset_field() {
	# release_asset_field <json> <asset-name> <field>
	# The release JSON is pretty-printed (one member per line); a small state
	# machine remembers the current asset's "name" and picks the wanted member.
	printf '%s\n' "$1" | awk -v want="$2" -v field="$3" '
		{
			if (match($0, /^[ \t]*"name"[ \t]*:/)) {
				line = $0
				sub(/^[^:]*:[ \t]*"/, "", line)
				sub(/".*$/, "", line)
				cur = line
			}
			if (cur == want && index($0, "\"" field "\"") > 0) {
				line = $0
				sub(/^[^:]*:[ \t]*"/, "", line)
				sub(/".*$/, "", line)
				print line
				exit
			}
		}'
}

fetch_release_json() {
	have_curl || return 1
	_frj_json="$(curl $CURL_OPTS \
		-H 'Accept: application/vnd.github+json' \
		-H "User-Agent: $UPDATE_USER_AGENT" \
		"$RELEASES_API_URL" 2>/dev/null)" || return 1
	[ -n "$_frj_json" ] || return 1
	printf '%s' "$_frj_json"
}

latest_luci_version() {
	_llv_json="$(fetch_release_json 2>/dev/null)" || return 1
	_llv_tag="$(release_tag_from_json "$_llv_json")"
	luci_version_valid "$_llv_tag" || return 1
	printf '%s' "$_llv_tag"
}

detect_i18n_installed() {
	_dii_pm="$1"
	case "$_dii_pm" in
		apk)
			command -v apk >/dev/null 2>&1 \
				&& apk info -e "$I18N_PKG_NAME" >/dev/null 2>&1
			;;
		opkg)
			opkg list-installed 2>/dev/null | grep -q "^${I18N_PKG_NAME} "
			;;
		*) return 1 ;;
	esac
}

# ---------------------------------------------------------------------------
# Latest FCC runtime version (PyPI JSON API — the same source uv installs from)
# ---------------------------------------------------------------------------
latest_fcc_version() {
	have_curl || return 1
	_lfv_v="$(curl $CURL_OPTS "$PYPI_JSON_URL" 2>/dev/null \
		| sed -n 's/.*"info"[^{]*{[^}]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
		| head -n1)"
	# sed over a single-line JSON blob: fall back to a targeted grep if the
	# "info" object is not the first thing in the document.
	if [ -z "$_lfv_v" ]; then
		_lfv_v="$(curl $CURL_OPTS "$PYPI_JSON_URL" 2>/dev/null \
			| tr ',' '\n' | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
	fi
	case "$_lfv_v" in
		''|*[!0-9A-Za-z.+-]*) return 1 ;;
	esac
	printf '%s' "$_lfv_v"
}

installed_fcc_version() {
	_ifv_v="$(fcc_cache_get fcc_version 2>/dev/null || true)"
	if [ -z "$_ifv_v" ]; then
		_ifv_v="$(fcc_detect_version "$ROOT/bin/fcc-server" --version 2>/dev/null || true)"
	fi
	[ -n "$_ifv_v" ] || return 1
	printf '%s' "$_ifv_v"
}

runtime_installed_at() {
	[ -r "$ROOT/runtime.json" ] || return 1
	_ria_d="$(sed -n 's/.*"installed_at"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/runtime.json" | head -n1)"
	[ -n "$_ria_d" ] || return 1
	printf '%s' "$_ria_d"
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_check() {
	_luci_installed="$(installed_luci_package_version 2>/dev/null || true)"
	_luci_latest="$(latest_luci_version 2>/dev/null || true)"
	_fcc_installed="$(installed_fcc_version 2>/dev/null || true)"
	_fcc_latest="$(latest_fcc_version 2>/dev/null || true)"
	_fcc_at="$(runtime_installed_at 2>/dev/null || true)"

	_luci_checked=false; _luci_update=null
	if [ -n "$_luci_latest" ]; then
		_luci_checked=true
		if luci_version_valid "$_luci_latest" && luci_version_valid "$_luci_installed"; then
			if luci_ver_gt "$_luci_latest" "$_luci_installed"; then _luci_update=true; else _luci_update=false; fi
		elif [ "$_luci_latest" = "$_luci_installed" ]; then
			_luci_update=false
		else
			_luci_update=true
		fi
	fi
	_fcc_checked=false; _fcc_update=null
	if [ -n "$_fcc_latest" ] && [ -n "$_fcc_installed" ]; then
		_fcc_checked=true
		if [ "$_fcc_latest" = "$_fcc_installed" ]; then _fcc_update=false; else _fcc_update=true; fi
	fi

	printf '{\n'
	printf '  "luci_fcc": {"installed": %s, "latest": %s, "checked": %s, "update_available": %s, "source": %s},\n' \
		"$(fcc_json_str "$_luci_installed")" \
		"$(fcc_json_str_or_null "${_luci_latest:-}")" \
		"$_luci_checked" "$_luci_update" \
		"$(fcc_json_str "$RELEASES_API_URL")"
	printf '  "fcc_runtime": {"installed": %s, "latest": %s, "checked": %s, "update_available": %s, "installed_at": %s, "source": %s},\n' \
		"$(fcc_json_str_or_null "${_fcc_installed:-}")" \
		"$(fcc_json_str_or_null "${_fcc_latest:-}")" \
		"$_fcc_checked" "$_fcc_update" \
		"$(fcc_json_str_or_null "${_fcc_at:-}")" \
		"$(fcc_json_str "$PYPI_JSON_URL")"
	printf '  "package_manager": %s,\n' "$(fcc_json_str "$(package_manager)")"
	printf '  "upgrade_command": %s\n' "$(fcc_json_str "$(upgrade_command)")"
	printf '}\n'
}

cmd_runtime() {
	# DESIGN_SPEC.md section 23 describes an update as a sequence — preflight,
	# back up, stop, install, verify, start, health check, recover. That
	# sequence lives in install.sh, which is also the install path, so both
	# entry points get it and there is one copy to keep correct.
	#
	# What belongs here is the part specific to *updating*: recording what is
	# being replaced, and preserving the agent set the user actually has so an
	# upgrade does not silently drop agents they added.
	# Section 47: an update takes its own lock, so two browsers both clicking
	# Update cannot start two updates. The UI polls this same name to know the
	# job is still running. install.sh takes the install lock on top, and the
	# two refuse each other, so neither operation can overlap the other.
	_cru_lock="$(fcc_lock_acquire update)" || { fcc_die "another update is already running"; return 1; }
	if fcc_lock_held install; then
		fcc_lock_release "$_cru_lock"
		fcc_die "an install is already running"
		return 1
	fi
	# Release on every exit, including a signal, so a killed update does not
	# block the next one for the full stale-lock hour.
	trap 'fcc_lock_release "$_cru_lock"' EXIT INT TERM HUP

	_cru_before="$(installed_fcc_version 2>/dev/null || true)"
	_cru_set="$(installed_agents | tr ' ' '\n' | awk 'NF && !seen[$0]++' | tr '\n' ',' | sed 's/,$//')"
	fcc_log "$LOG" "runtime update requested (installed=${_cru_before:-unknown}, agents='${_cru_set:-<defaults>}')"

	# --from-update tells install.sh that the update lock it will find is this
	# process's own, so its "an update is already running" guard does not stop
	# the child of the update it is meant to protect against.
	if [ -n "$_cru_set" ]; then
		"${FCC_LIBDIR:-/usr/libexec/fcc}/install.sh" runtime --agents "$_cru_set" --from-update
	else
		"${FCC_LIBDIR:-/usr/libexec/fcc}/install.sh" runtime --from-update
	fi
	_cru_rc=$?
	fcc_lock_release "$_cru_lock"
	trap - EXIT INT TERM HUP

	# Read the version straight from the binary rather than through
	# installed_fcc_version(), whose cache entry was invalidated by the install
	# and would otherwise report the pre-update value.
	_cru_after="$(fcc_detect_version "$ROOT/bin/fcc-server" --version 2>/dev/null || true)"
	fcc_log "$LOG" "runtime update finished rc=$_cru_rc (${_cru_before:-unknown} -> ${_cru_after:-unknown})"
	return "$_cru_rc"
}

installed_agents() {
	_ia_out=""
	while IFS='|' read -r _ia_id _ia_rest; do
		case "$_ia_id" in ''|\#*) continue ;; esac
		# fcc_agent_installed, not a bare `command -v`: this set is handed to
		# install.sh as --agents, and an empty set there does not merely mislabel
		# a row — install.sh reads it as "no selection" and installs upstream's
		# nine default agents onto a device that had one. The launchers are in
		# <root>/bin, which is not on PATH here.
		fcc_agent_installed "$_ia_id" "$ROOT" && _ia_out="$_ia_out $_ia_id"
	done <<-EOF
	$(fcc_agents_each)
	EOF
	printf '%s' "$_ia_out"
}

luci_fail() {
	printf 'ERROR=%s\n' "$1"
	if [ $# -ge 2 ] && [ -n "$2" ]; then
		_lf_d="$(printf '%s' "$2" | tr '\n\r\t' '   ' | cut -c1-300 2>/dev/null)"
		printf 'DETAIL=%s\n' "$_lf_d"
	fi
	return 1
}

luci_cleanup() {
	if [ -n "${_clu_tmp:-}" ]; then
		rm -rf "$_clu_tmp" 2>/dev/null || true
		_clu_tmp=""
	fi
	if [ -n "${_clu_lock:-}" ]; then
		fcc_lock_release "$_clu_lock"
		_clu_lock=""
	fi
}

download_luci_asset() {
	# download_luci_asset <url> <dest> <name> <digest>
	_dla_url="$1"; _dla_dest="$2"; _dla_name="$3"; _dla_digest="$4"
	if ! curl -fsSL --proto =https --tlsv1.2 --retry 2 --retry-delay 2 \
		--connect-timeout 10 --max-time 120 \
		-H "User-Agent: $UPDATE_USER_AGENT" \
		-o "$_dla_dest" "$_dla_url" 2>/dev/null; then
		luci_fail download_failed "$_dla_name"
		return 1
	fi
	[ -s "$_dla_dest" ] || { luci_fail download_failed "$_dla_name"; return 1; }
	_dla_hex=""
	case "$_dla_digest" in
		sha256:*) _dla_hex="${_dla_digest#sha256:}" ;;
		*)        _dla_hex="" ;;
	esac
	printf '%s\n' "$_dla_hex" | grep -Eq '^[0-9A-Fa-f]{64}$' \
		|| { luci_fail checksum_failed "$_dla_name"; return 1; }
	_dla_want="$(printf '%s' "$_dla_hex" | tr 'A-F' 'a-f')"
	_dla_got="$(sha256sum "$_dla_dest" 2>/dev/null | awk '{print $1}')"
	[ -n "$_dla_got" ] && [ "$_dla_got" = "$_dla_want" ] \
		|| { luci_fail checksum_failed "$_dla_name"; return 1; }
}

cmd_luci() {
	_clu_tmp=""
	_clu_lock=""
	_clu_installed="$(installed_luci_package_version 2>/dev/null || true)"
	if ! luci_version_valid "$_clu_installed"; then
		luci_fail invalid_version "$_clu_installed"
		return 1
	fi
	_clu_pm="$(package_manager)"
	case "$_clu_pm" in
		apk|opkg) : ;;
		*) luci_fail unsupported_pm "$_clu_pm"; return 1 ;;
	esac

	_clu_lock="$(fcc_lock_acquire update)" || {
		luci_fail busy "another update is already running"
		return 1
	}
	trap 'luci_cleanup' EXIT INT TERM HUP
	if fcc_lock_held install; then
		luci_cleanup
		trap - EXIT INT TERM HUP
		luci_fail busy "an install is already running"
		return 1
	fi

	_clu_i18n=0
	if detect_i18n_installed "$_clu_pm"; then _clu_i18n=1; fi

	_clu_json="$(fetch_release_json 2>/dev/null || true)"
	if [ -z "$_clu_json" ]; then
		luci_cleanup
		trap - EXIT INT TERM HUP
		luci_fail network "GitHub release lookup failed"
		return 1
	fi
	_clu_tag="$(release_tag_from_json "$_clu_json")"
	if ! luci_version_valid "$_clu_tag"; then
		luci_cleanup
		trap - EXIT INT TERM HUP
		luci_fail invalid_release "$_clu_tag"
		return 1
	fi

	printf 'luci-app-fcc: installed %s, latest %s (%s)\n' \
		"$_clu_installed" "$_clu_tag" "$_clu_pm"
	if ! luci_ver_gt "$_clu_tag" "$_clu_installed"; then
		printf 'Already up to date.\n'
		luci_cleanup
		trap - EXIT INT TERM HUP
		return 0
	fi

	if [ "$_clu_pm" = "apk" ]; then
		_clu_main_name="luci-app-fcc-${_clu_tag}.apk"
		_clu_i18n_name="${I18N_PKG_NAME}-${_clu_tag}.apk"
	else
		_clu_main_name="luci-app-fcc_${_clu_tag}_all.ipk"
		_clu_i18n_name="${I18N_PKG_NAME}_${_clu_tag}_all.ipk"
	fi
	_clu_main_url="$(release_asset_field "$_clu_json" "$_clu_main_name" browser_download_url)"
	_clu_main_digest="$(release_asset_field "$_clu_json" "$_clu_main_name" digest)"
	_clu_expected="https://github.com/${PKG_REPO}/releases/download/${_clu_tag}/${_clu_main_name}"
	if [ "$_clu_main_url" != "$_clu_expected" ]; then
		luci_cleanup
		trap - EXIT INT TERM HUP
		luci_fail asset_missing "$_clu_main_name"
		return 1
	fi
	_clu_i18n_url=""
	_clu_i18n_digest=""
	if [ "$_clu_i18n" -eq 1 ]; then
		_clu_i18n_url="$(release_asset_field "$_clu_json" "$_clu_i18n_name" browser_download_url)"
		_clu_i18n_digest="$(release_asset_field "$_clu_json" "$_clu_i18n_name" digest)"
		_clu_expected="https://github.com/${PKG_REPO}/releases/download/${_clu_tag}/${_clu_i18n_name}"
		if [ "$_clu_i18n_url" != "$_clu_expected" ]; then
			luci_cleanup
			trap - EXIT INT TERM HUP
			luci_fail asset_missing "$_clu_i18n_name"
			return 1
		fi
	fi

	_clu_tmp="$(mktemp -d "$TMP_ROOT/fcc-luci-update.XXXXXX" 2>/dev/null)" || _clu_tmp=""
	if [ -z "$_clu_tmp" ] || [ ! -d "$_clu_tmp" ]; then
		luci_cleanup
		trap - EXIT INT TERM HUP
		luci_fail tmp_failed
		return 1
	fi
	chmod 700 "$_clu_tmp" 2>/dev/null || true

	_clu_main_file="$_clu_tmp/$_clu_main_name"
	if ! download_luci_asset "$_clu_main_url" "$_clu_main_file" "$_clu_main_name" "$_clu_main_digest"; then
		luci_cleanup
		trap - EXIT INT TERM HUP
		return 1
	fi
	_clu_i18n_file=""
	if [ "$_clu_i18n" -eq 1 ]; then
		_clu_i18n_file="$_clu_tmp/$_clu_i18n_name"
		if ! download_luci_asset "$_clu_i18n_url" "$_clu_i18n_file" "$_clu_i18n_name" "$_clu_i18n_digest"; then
			luci_cleanup
			trap - EXIT INT TERM HUP
			return 1
		fi
	fi

	set -- "$_clu_main_file"
	if [ -n "$_clu_i18n_file" ]; then set -- "$@" "$_clu_i18n_file"; fi
	if [ "$_clu_pm" = "apk" ]; then
		_clu_out="$(apk add --allow-untrusted "$@" 2>&1)"
		_clu_rc=$?
	else
		_clu_out="$(opkg install "$@" 2>&1)"
		_clu_rc=$?
	fi
	[ -n "$_clu_out" ] && printf '%s\n' "$_clu_out"
	if [ "$_clu_rc" -ne 0 ]; then
		luci_cleanup
		trap - EXIT INT TERM HUP
		luci_fail install_failed "$_clu_out"
		return 1
	fi

	rm -f "$TMP_ROOT"/luci-indexcache* 2>/dev/null || true
	rm -rf "$TMP_ROOT"/luci-modulecache/* 2>/dev/null || true
	if [ -f "$WEB_ROOT/luci-static/resources/fcc/fcc-install.js" ]; then
		touch "$WEB_ROOT/luci-static/resources/fcc/fcc-install.js" 2>/dev/null || true
	fi

	_chu_after="$(installed_luci_package_version 2>/dev/null || true)"
	printf 'OK\nPM=%s\nLATEST=%s\n' "$_clu_pm" "$_clu_tag"
	printf 'luci-app-fcc updated: %s -> %s\n' "$_clu_installed" "${_chu_after:-$_clu_tag}"
	luci_cleanup
	trap - EXIT INT TERM HUP
	return 0
}

case "${1:-}" in
	check)   shift; cmd_check "$@" ;;
	runtime) shift; cmd_runtime "$@" ;;
	luci)    cmd_luci ;;
	*) echo "usage: update.sh {check [--json] | runtime [--agents a,b] | luci}" >&2; exit 2 ;;
esac
