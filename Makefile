# luci-app-fcc — OpenWrt / ImmortalWrt package Makefile
#
# Compatible with both integration styles:
#   1. As a feed:      echo "src-git fcc https://github.com/Arthur97172/luci-app-fcc.git" >> feeds.conf.default
#   2. As a package:   git clone ... package/luci-app-fcc
#
# The Package/... definition is written out explicitly rather than delegating to
# luci.mk's implicit generation, so the package builds identically on the OpenWrt
# 24.10 and 25.12 feeds layouts and does not inherit buildroot-version-specific
# behaviour. This is what DESIGN_SPEC.md sections 36 and 57 require.
#
# This package is PKGARCH:=all: it is a pure LuCI control layer. The FCC Python
# runtime, Node.js, uv and the coding agents are NOT part of this package — they
# are managed at runtime under /opt/fcc. See DESIGN_SPEC.md sections 3 and 55.

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-fcc
PKG_VERSION:=$(strip $(shell cat $(CURDIR)/VERSION 2>/dev/null || echo 2.1.1))
# Section 62 names the release and its tag after the full version — the release
# carrying luci-app-fcc_2.0.1-r1_all.ipk is called 2.0.1-r1 — so a release
# number is never reused, and every push is a new release rather than the same
# name over different bytes.
#
# 版本约定：每次提交递增 VERSION 的最后一段（如 2.0.1 -> 2.0.2，
# 2.0.9 之后为 2.1.0），PKG_RELEASE 保持为 1。
# 包版本形如 2.0.1-r1、2.0.2-r1，不出现 r2、r3 之类的发布号。
#
# PKG_VERSION is the ./VERSION file. scripts/version.sh composes the two into
# the package name, the git tag and the release name at once, which is why the
# number may not be reused.
PKG_RELEASE:=1

PKG_MAINTAINER:=Arthur97172 <Arthur97172@users.noreply.github.com>
PKG_LICENSE:=GPL-3.0
PKG_LICENSE_FILES:=LICENSE

# po2lmo, from luci-base's host build, compiles po/zh_Hans/fcc.po into the .lmo
# the LuCI runtime loads. It is a host tool, so it costs the target nothing.
PKG_BUILD_DEPENDS:=luci-base/host

include $(INCLUDE_DIR)/package.mk

# There is no ./src to compile: everything shipped is interpreted (ucode, JS, ash).
define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
endef

define Package/luci-app-fcc
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=FCC AI Coding Agent Manager
  # No +tar, deliberately. Nothing in this package shells out to tar — the
  # runtime installer is fetched as a shell script and run, and backups are
  # directory renames — and the base image's busybox already provides /bin/tar.
  # It would also make the package unselectable on 25.12: upstream's tar now
  # carries DEPENDS:=+PACKAGE_TAR_XZ:xz, and the metadata generator copies that
  # variant gate onto every dependent as
  #   depends on !(PACKAGE_TAR_XZ) || PACKAGE_xz-utils
  # TAR_XZ defaults to y and xz-utils to n, so the gate is false and defconfig
  # silently drops the symbol. 24.10 expressed the same thing as EXTRA_DEPENDS,
  # which does not propagate to dependents, so only 25.12 is affected.
  # The controller, templates, API, proxy and fast console CGI all run on
  # ucode, so no Lua runtime, luci-compat bridge or Lua HTTP client is needed.
  # The socket and ubus/UCI modules are named explicitly instead of being
  # inherited implicitly.
  DEPENDS:=+luci-base +ucode +ucode-mod-fs +ucode-mod-uci +ucode-mod-ubus +ucode-mod-uloop +ucode-mod-socket +curl +ca-bundle +jsonfilter +tmux
  PKGARCH:=all
  URL:=https://github.com/Arthur97172/luci-app-fcc
endef

define Package/luci-app-fcc/description
  FCC (Free Claude Code) manager for OpenWrt / ImmortalWrt.

  Provides a Web Console (a real interactive terminal for Claude Code, Codex,
  Pi, OpenCode, Cline, Hermes, DeepSeek Harness, Grok Build, Muse Code, Aider
  and Antigravity CLI), an FCC Server Manager (start/stop/restart, link to FCC
  Admin) and a Runtime Monitor (versions, PID, uptime, RSS memory, system
  memory, storage, update status).

  The FCC runtime itself is installed separately, on demand, under /opt/fcc.
endef

define Package/luci-app-fcc/conffiles
/etc/config/fcc
endef

# Install manifest — keep in sync with scripts/package-check.sh and the local
# build helpers. tests/test_packaging.sh enforces parity between this list and
# the files that actually exist in the source tree.
define Package/luci-app-fcc/install
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./root/etc/config/fcc $(1)/etc/config/fcc
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) ./root/etc/uci-defaults/99-fcc $(1)/etc/uci-defaults/99-fcc
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./root/etc/init.d/fcc $(1)/etc/init.d/fcc

	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) ./root/usr/bin/fcc-env $(1)/usr/bin/fcc-env

	$(INSTALL_DIR) $(1)/usr/libexec/fcc
	$(INSTALL_BIN) ./root/usr/libexec/fcc/common.sh $(1)/usr/libexec/fcc/common.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/status.sh $(1)/usr/libexec/fcc/status.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/agent.sh $(1)/usr/libexec/fcc/agent.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/session.sh $(1)/usr/libexec/fcc/session.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/session-lib.sh $(1)/usr/libexec/fcc/session-lib.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/session-term.sh $(1)/usr/libexec/fcc/session-term.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/install.sh $(1)/usr/libexec/fcc/install.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/update.sh $(1)/usr/libexec/fcc/update.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/doctor.sh $(1)/usr/libexec/fcc/doctor.sh
	# Section 50: the LAN-only firewall rule for the FCC Admin port.
	$(INSTALL_BIN) ./root/usr/libexec/fcc/firewall.sh $(1)/usr/libexec/fcc/firewall.sh
	# One other machine on the LAN: SSH key, pinned host key, fixed command
	# presets and the Admin tunnel. Openssh-client is detected at runtime, not
	# depended on, so a router that only controls itself still installs.
	$(INSTALL_BIN) ./root/usr/libexec/fcc/remote.sh $(1)/usr/libexec/fcc/remote.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/ldd-shim $(1)/usr/libexec/fcc/ldd-shim
	# Section 39: procd cannot write a service's output to a file, so the
	# server is started through this wrapper, which redirects and execs.
	$(INSTALL_BIN) ./root/usr/libexec/fcc/server-run.sh $(1)/usr/libexec/fcc/server-run.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/server.sh $(1)/usr/libexec/fcc/server.sh
	$(INSTALL_BIN) ./root/usr/libexec/fcc/service.sh $(1)/usr/libexec/fcc/service.sh

	# ucode modules: fcc.* resolves from /usr/share/ucode/fcc/, the LuCI
	# controller from /usr/share/ucode/luci/controller/, and templates from
	# /usr/share/ucode/luci/template/.
	$(INSTALL_DIR) $(1)/usr/share/ucode/fcc
	$(INSTALL_DATA) ./ucode/fcc/api.uc $(1)/usr/share/ucode/fcc/api.uc
	$(INSTALL_DATA) ./ucode/fcc/agents.uc $(1)/usr/share/ucode/fcc/agents.uc
	$(INSTALL_DATA) ./ucode/fcc/codec.uc $(1)/usr/share/ucode/fcc/codec.uc
	$(INSTALL_DATA) ./ucode/fcc/config.uc $(1)/usr/share/ucode/fcc/config.uc
	$(INSTALL_DATA) ./ucode/fcc/exec.uc $(1)/usr/share/ucode/fcc/exec.uc
	$(INSTALL_DATA) ./ucode/fcc/httpclient.uc $(1)/usr/share/ucode/fcc/httpclient.uc
	$(INSTALL_DATA) ./ucode/fcc/jobs.uc $(1)/usr/share/ucode/fcc/jobs.uc
	$(INSTALL_DATA) ./ucode/fcc/paths.uc $(1)/usr/share/ucode/fcc/paths.uc
	$(INSTALL_DATA) ./ucode/fcc/paths_state.uc $(1)/usr/share/ucode/fcc/paths_state.uc
	$(INSTALL_DATA) ./ucode/fcc/proxy.uc $(1)/usr/share/ucode/fcc/proxy.uc
	$(INSTALL_DATA) ./ucode/fcc/server.uc $(1)/usr/share/ucode/fcc/server.uc
	$(INSTALL_DATA) ./ucode/fcc/sessions.uc $(1)/usr/share/ucode/fcc/sessions.uc
	$(INSTALL_DATA) ./ucode/fcc/term.uc $(1)/usr/share/ucode/fcc/term.uc
	$(INSTALL_DATA) ./ucode/fcc/validate.uc $(1)/usr/share/ucode/fcc/validate.uc
	$(INSTALL_DIR) $(1)/usr/share/ucode/luci/controller
	$(INSTALL_DATA) ./ucode/controller/fcc.uc $(1)/usr/share/ucode/luci/controller/fcc.uc
	$(INSTALL_DIR) $(1)/usr/share/ucode/luci/template/fcc
	$(INSTALL_DATA) ./ucode/template/fcc/console.ut $(1)/usr/share/ucode/luci/template/fcc/console.ut
	$(INSTALL_DATA) ./ucode/template/fcc/config.ut $(1)/usr/share/ucode/luci/template/fcc/config.ut
	$(INSTALL_DATA) ./ucode/template/fcc/info.ut $(1)/usr/share/ucode/luci/template/fcc/info.ut
	$(INSTALL_DATA) ./ucode/template/fcc/install.ut $(1)/usr/share/ucode/luci/template/fcc/install.ut
	$(INSTALL_DATA) ./ucode/template/fcc/popout.ut $(1)/usr/share/ucode/luci/template/fcc/popout.ut
	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_DATA) ./root/usr/share/luci/menu.d/luci-app-fcc.json $(1)/usr/share/luci/menu.d/luci-app-fcc.json

	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./root/usr/share/rpcd/acl.d/luci-app-fcc.json $(1)/usr/share/rpcd/acl.d/luci-app-fcc.json

	$(INSTALL_DIR) $(1)/usr/share/luci-app-fcc
	$(INSTALL_DATA) ./VERSION $(1)/usr/share/luci-app-fcc/VERSION
	# Full package version, release suffix included, used by the self-update
	# check to compare against the GitHub release tag (2.1.1-r1).
	printf '%s-r%s\n' "$(PKG_VERSION)" "$(PKG_RELEASE)" > $(1)/usr/share/luci-app-fcc/PACKAGE_VERSION
	$(INSTALL_DATA) ./root/usr/share/luci-app-fcc/agents.conf $(1)/usr/share/luci-app-fcc/agents.conf
	$(INSTALL_DATA) ./root/usr/share/luci-app-fcc/runtime.conf $(1)/usr/share/luci-app-fcc/runtime.conf

	$(INSTALL_DIR) $(1)/www/luci-static/resources/fcc
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/xterm.min.js $(1)/www/luci-static/resources/fcc/xterm.min.js
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/xterm.min.css $(1)/www/luci-static/resources/fcc/xterm.min.css
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/addon-fit.min.js $(1)/www/luci-static/resources/fcc/addon-fit.min.js
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/fcc-common.js $(1)/www/luci-static/resources/fcc/fcc-common.js
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/fcc-terminal.js $(1)/www/luci-static/resources/fcc/fcc-terminal.js
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/fcc-install.js $(1)/www/luci-static/resources/fcc/fcc-install.js
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/fcc-config.js $(1)/www/luci-static/resources/fcc/fcc-config.js
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/fcc-info.js $(1)/www/luci-static/resources/fcc/fcc-info.js
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/fcc-popout.js $(1)/www/luci-static/resources/fcc/fcc-popout.js
	$(INSTALL_DATA) ./htdocs/luci-static/resources/fcc/fcc.css $(1)/www/luci-static/resources/fcc/fcc.css

	# The Web Console's fast transport. fcc-common.js prefers it for keystrokes
	# and pane output and falls back to the LuCI actions when it is not served
	# (uhttpd has /cgi-bin enabled wherever LuCI's own dispatcher runs).
	$(INSTALL_DIR) $(1)/www/cgi-bin
	$(INSTALL_BIN) ./root/www/cgi-bin/fcc-term $(1)/www/cgi-bin/fcc-term

	# No .lmo here. The Simplified Chinese catalogue is built into
	# luci-i18n-fcc-zh-cn, below, so this package carries English only — English
	# is the source language the _("...") strings are written in and needs no
	# catalogue at all. The interface language still follows LuCI; what changed
	# is only which package the compiled zh-cn catalogue arrives in.
endef

# The uci-defaults script is deliberately NOT sourced here, and neither is
# /tmp/luci-indexcache removed.
#
# Neither package manager runs this text on its own. Both wrap it: the opkg
# build appends it to a generated `postinst`, and the apk build appends it to a
# generated `post-install`, and both wrappers call default_postinst() from
# /lib/functions.sh *before* this block. default_postinst() reads the package's
# own file list, runs every /etc/uci-defaults/ file the package ships — the
# whole point of shipping one — and deletes each one after it succeeds, then
# removes /tmp/luci-indexcache.*. So by the time the lines below run, there is
# no file left to source:
#
#   * /proc/self/fd/7: .: line 10: can't open /etc/uci-defaults/99-fcc: no such file
#
# That is the apk wrapper's line 10 — eight lines of wrapper (shebang, two
# guards, functions.sh, root, pkgname, add_group_and_user, default_postinst)
# then this block's first line. The opkg wrapper is four lines shorter, and the
# error is the same one under a different number. It is noise on a successful
# install, and on a failing one it is the last line a person sees.
define Package/luci-app-fcc/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	rm -rf /tmp/luci-modulecache 2>/dev/null
	# Best-effort: (re)load rpcd so the new ACL is picked up immediately.
	[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1
	exit 0
}
endef

# Removing the package is meant to leave nothing of it behind. /etc/config/fcc
# is still declared in conffiles above — that is what keeps an *upgrade* from
# overwriting the user's settings — but a removal is not an upgrade, and a
# config left on disk belongs to a controller and init script that no longer
# exist. A later reinstall would silently adopt stale values from it. OxiDNS
# reaches the same end by not declaring a conffile at all; here the upgrade
# protection is worth the explicit line.
#
# The rpcd restart is what logs the browser out. LuCI's session is an object
# inside the rpcd process: the package that served the pages is now gone, so
# the cookie held by the tab that clicked Remove has to stop resolving, and
# the next click lands on the login page rather than on a request the removed
# controller can no longer answer. The postinst uses `reload`, which keeps
# sessions; only `restart` drops them.
define Package/luci-app-fcc/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0

# opkg runs postrm on real removal, but also with "upgrade" (and the rollback
# verbs) while replacing the package; apk registers it as post-deinstall,
# which only runs on real removal. The restart below kills every LuCI session,
# so running it during a self-update logs the tab out mid-job: its progress
# poll then gets 403 forever and the page never learns the update finished.
# A replacement must also keep /etc/config/fcc — opkg preserves the conffile,
# but deleting it here wiped the user's settings on every reinstall.
[ "$${PKG_UPGRADE}" = "1" ] && exit 0
case "$${1:-}" in
	upgrade|abort-upgrade|abort-install|disappear)
		exit 0
		;;
esac

# Same-version reinstall (the "Install update" path when the release is already
# installed) is a remove+install to opkg: it runs postrm as "remove" with no
# PKG_UPGRADE. The self-update holds its own lock across the package-manager
# call, so that lock is the reliable sign that this is an update, not the user
# uninstalling the package.
for _fcc_lock in /var/lock/fcc-update.lock /tmp/fcc-update.lock; do
	[ -d "$$_fcc_lock" ] && exit 0
done

rm -f /etc/config/fcc
rm -f /tmp/luci-indexcache* 2>/dev/null
rm -rf /tmp/luci-modulecache 2>/dev/null
[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd restart >/dev/null 2>&1
# Intentionally do NOT remove /opt/fcc (runtime + user data).
# Removing the FCC runtime is an explicit user action (fcc-env uninstall).
exit 0
endef

# ---------------------------------------------------------------------------
# luci-i18n-fcc-zh-cn — the compiled Simplified Chinese catalogue
# ---------------------------------------------------------------------------
#
# Separate from the app package on purpose: the app ships English and nothing
# else, and the translation is something you add. This is the layout upstream
# LuCI uses for every application, and it is what keeps an English-only install
# from carrying 40 KB of catalogue it will never load.
#
# It DEPENDS on luci-app-fcc, which is what upstream's `define LuciTranslation`
# in luci.mk writes as DEPENDS:=$(PKG_NAME). The reason only shows up when the
# package is removed. LuCI's Software page never issues a bare removal: it
# passes --force-removal-of-dependent-packages, and /usr/libexec/package-manager-call
# turns that into `apk del -r` on 25.12. Both package managers read the flag as
# "and everything that depends on it" — `apk del -r luci-app-uhttpd` purges
# luci-i18n-uhttpd-zh-cn, and opkg's flag removes the dependent first, then the
# package named on the command line. Without this edge the catalogue is linked
# to the app by nothing at all, so uninstalling luci-app-fcc from that page left
# luci-i18n-fcc-zh-cn installed as an orphan; --autoremove does not help,
# because that flag only prunes dependencies the removed package had pulled in,
# not a package the user selected in its own right.
#
# The trade-off is that the catalogue can no longer be installed on its own —
# installing it pulls the app in. That is upstream's behaviour for every
# luci-i18n-* package, and it is the price of removing both in one step.
#
# The path is the whole of the wiring. LuCI looks for <name>.<lang>.lmo under
# /usr/lib/lua/luci/i18n when the interface language is zh-cn, where <name> is
# the view or controller module — fcc, here — and <lang> is the alias from
# LUCI_LC_ALIAS. That alias is zh-cn, which is not what the po directory is
# called: the catalogue is named after the language tag LuCI asks for, not after
# the gettext directory it was written in. Getting this wrong is silent — the
# file installs, and the interface stays English.
#
# po2lmo comes from luci-base's host build, which PKG_BUILD_DEPENDS already
# pulls in for the app package above; the variable is per-Makefile, so this
# package inherits it.
define Package/luci-i18n-fcc-zh-cn
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=Translations
  TITLE:=Chinese (Simplified) translation for luci-app-fcc
  DEPENDS:=+luci-base +luci-app-fcc
  PKGARCH:=all
  URL:=https://github.com/Arthur97172/luci-app-fcc
endef

define Package/luci-i18n-fcc-zh-cn/description
  Translation for luci-app-fcc - 简体中文 (Simplified Chinese)
endef

define Package/luci-i18n-fcc-zh-cn/install
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/i18n
	po2lmo ./po/zh_Hans/fcc.po $(1)/usr/lib/lua/luci/i18n/fcc.zh-cn.lmo
endef

$(eval $(call BuildPackage,luci-app-fcc))
$(eval $(call BuildPackage,luci-i18n-fcc-zh-cn))
