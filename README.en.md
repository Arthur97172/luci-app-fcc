# luci-app-fcc

[简体中文](README.md) | **English**

Manage [FCC (Free Claude Code)](https://github.com/Alishahryar1/free-claude-code)
and its coding agents from the LuCI web interface on OpenWrt / ImmortalWrt.

Four pages, one package:

| Page | What it does |
| --- | --- |
| **Web Console** | An interactive session for Claude Code, Codex, Pi, OpenCode, Cline, Hermes, DeepSeek Harness, Grok Build, Muse Code, Aider and Antigravity CLI — one tmux session per agent, in the browser (DeepSeek Harness has a browser UI of its own; see below). |
| **Configuration Management** | The FCC Server controls (start/stop/restart on this router, the FCC Admin link, and control of the FCC server on one other machine over SSH), followed by this router's settings (address, port, log level) and the install and backup paths. |
| **Basic Information** | Version, status, PID, uptime, RSS memory, CPU and hardware platform, system memory and storage. |
| **Install** | The agent picker, install/uninstall/complete uninstall, updates, and the diagnostics report (the runtime panel refreshes every two seconds and pauses while the tab is hidden). |

`luci-app-fcc` is a **control layer only**. It ships JavaScript, ucode and POSIX
shell. It does **not** contain Python, Node.js, `uv`, the FCC runtime or any
coding agent — those are installed separately, on demand, under `/opt/fcc`.

![The Web Console: a Claude Code session running inside LuCI](screenshot.png)

---

## Install

OpenWrt 24.10:

```sh
opkg install luci-app-fcc_*.ipk
opkg install luci-i18n-fcc-zh-cn_*.ipk   # Chinese interface
```

OpenWrt 25.12:

```sh
apk add --allow-untrusted luci-app-fcc-*.apk
apk add --allow-untrusted luci-i18n-fcc-zh-cn-*.apk   # Chinese interface
```

The `.ipk` and the `.apk` are produced by CI from the corresponding OpenWrt SDK.
They are genuinely different package formats — an `.ipk` renamed to `.apk` is
not a package and will not install.

Then open `LuCI → Services → FCC`. All four pages work immediately, before
anything else is installed.

English is the source language and ships in `luci-app-fcc`; the compiled
Simplified Chinese catalogue is a **separate package, `luci-i18n-fcc-zh-cn`**,
which LuCI loads by itself whenever the interface language is Chinese — no
configuration, no service restart. The catalogue depends on the application, so
removing `luci-app-fcc` from `LuCI → System → Software` removes
`luci-i18n-fcc-zh-cn` along with it instead of leaving an unused package behind.
On the command line, pass the same option the page uses —
`--force-removal-of-dependent-packages` for opkg, `-r` for apk — or opkg will
refuse the removal and apk will keep the application installed. The removal also
deletes `/etc/config/fcc` (an upgrade keeps it) and restarts rpcd, which ends
the current LuCI session and sends the browser back to the login page.

### Build from source

To trim the package into a firmware or change it locally, put the source in the
OpenWrt build tree and compile it with the rest:

```sh
cd openwrt
./scripts/feeds update -a
./scripts/feeds install -a
git clone https://github.com/Arthur97172/luci-app-fcc.git package/luci-app-fcc
make menuconfig   # LuCI → Applications → luci-app-fcc
make package/luci-app-fcc/compile V=s
```

The package lands under `bin/packages/<arch>/`. The same source produces an
`.ipk` in a 24.10 tree and an `.apk` in a 25.12 one; `VERSION` and
`PKG_RELEASE` give the version in the file name.

---

## First run

**1. Install the FCC runtime.** On the *Install* page, choose an agent and
press **Install**. The page fetches the official installer over HTTPS, records
its SHA-256, and runs it. Python, `uv` and the runtime itself go under the
configured install path (`/opt` by default, so the runtime lands in `/opt/fcc`),
never into this package.

* The agent picker defaults to **All agents** — the whole registry: an extremely
  slow download that takes about 8 GB of storage. Choose only the agents you
  need. Choosing one agent installs just that agent (plus the runtime if it is
  missing) and leaves the other installed agents alone. If a runtime is already
  installed and **All agents** is selected, the page asks first, then removes
  the runtime and installs every agent again — upstream never reinstalls an
  existing agent, so removing the runtime is the only way to replace a damaged
  one.
* **Check the free space first: the filesystem holding the install path needs at
  least 2 GB available, and 4 GB is recommended.** When there is less, this
  package refuses the install before downloading anything and says how much is
  missing. The runtime peaks at around 741 MB measured; an update keeps the new
  runtime beside the old one, and `uv`'s cache grows with the Python it builds.
  The rollback copy goes to the **Backup path**, `/tmp/fcc` by default — `/tmp`
  is tmpfs on OpenWrt, which keeps it off the flash the runtime lives on — and
  is removed when the run ends.
* The installer only reads `/dev/tty`, with no flag or environment variable that
  skips it. This package runs it inside a `tmux` session, answers its questions
  according to the agent selected on the *Install* page, and writes the
  whole terminal to `<install_path>/logs/installer.out` — the first place to
  look when an install fails.
* **An agent that is already installed is never asked about.** The installer
  prints `Install Antigravity CLI for fcc-agy? [Y/n]` only for an agent it
  cannot find; one it can find is verified instead, so the log carries no `y`
  for it — and selecting only such an agent showed a row of `-> n` answers and
  never the agent that was asked for. The job log now names the requested
  agents first (`installer: requested agents: …`), and after a run quotes what
  the installer concluded about each of them (`installer: Antigravity CLI
  1.4.10 already satisfies >=1.4.7; leaving it unchanged.`).
* **The progress bar is not an estimate — it means "still running".** It eases
  toward 95% and stops there, reaching 100% only when the job ends and its lock
  is released.
* **The log is append-only, and the page shows the current run.** Each run starts
  with a `===== fcc job start <time>: <command> =====` line. For earlier runs,
  read `<install_path>/logs/fcc-runtime.log` (install) or `fcc-update.log`
  (update) on the router; when the install path is not writable they fall back
  to `/tmp/fcc-logs/`.
* Clicking install or update again while a job is running is refused with
  `another install/update is already running`. A lock left behind by a killed
  job goes stale after at most an hour.

**2. Configure.** Set the address and port, then **Open FCC Admin** to add
provider credentials. API keys are entered in FCC's own admin UI and are never
stored in UCI. The **Install path** and **Backup path** fields can be changed at
any time; changing the install path does not move an existing runtime.

> **Keep the address at `127.0.0.1`** unless you deliberately need to reach the
> FCC Admin page from another device. The FCC server's own default is `0.0.0.0`;
> this package overrides it and will not accept a bind address that is not a
> literal IP.

**3. Use an agent.** On the *Web Console* page, pick an agent and press
**Start**. Each agent gets its own session, named `fcc-<agent>-NNN`.

**4. Update.** *Install* → **Check for updates** → **Install update**.
The check runs only when that button is pressed; opening or returning to the
tab does not reach the network, and it checks only whether the `luci-app-fcc`
package has an update — the FCC runtime is not checked. Once the check
finishes, **Install update** is enabled: it installs the release when the
release is newer than the installed version, and reinstalls it when the
version is the same or older (a downgrade asks for confirmation first). The
**LuCI Update** block also shows the **Project URL** as a clickable link.
**Clear record** removes both the version table and the job record — progress
bar and log — and disables **Install update**. Installing downloads the latest
`luci-app-fcc` package from GitHub Releases (plus the Chinese language pack
when it is installed), verifies the asset's SHA-256 digest from the release
metadata, and installs or reinstalls it with the router's package manager
(`ipk` or `apk`); the page reloads afterwards to load the new version. The FCC
runtime under `/opt/fcc` is not changed.

---

## LAN control

The **FCC Server** section of the *Configuration Management* page carries a
`[This router] [LAN]` switch. On `[LAN]` the same four buttons — **Start**,
**Stop**, **Restart** and **Open FCC Admin** — drive the FCC server on one other
machine: Windows, Linux, macOS or OpenWrt, one at a time.

1. With **IP address** and **Username** filled in, press **Generate key**. The
   router creates an Ed25519 key pair under `/etc/fcc/ssh/` and shows the public
   half; add it to the remote account's authorized_keys file — the page names
   the exact path for the platform you chose:
   `/home/<account>/.ssh/authorized_keys` on Linux (`/root/.ssh/authorized_keys`
   for root), `/Users/<account>/.ssh/authorized_keys` on macOS (where Remote
   Login also has to be switched on in System Settings → General → Sharing),
   `/etc/dropbear/authorized_keys` for OpenWrt's Dropbear, and on Windows
   `C:\ProgramData\ssh\administrators_authorized_keys` for an administrator or
   `C:\Users\<account>\.ssh\authorized_keys` for a standard account. A Windows
   machine has to be running **OpenSSH Server** first — add it under Settings →
   System → Optional features (or run the OpenSSH MSI), set the `sshd` service
   to start automatically, and let inbound TCP 22 through the firewall — and the
   page says so next to the two paths. The public half is shown on demand:
   **Show public key** opens it and the button then reads **Hide public key**;
   a successful **Generate key** opens the same panel by itself. No password
   is stored or asked for: the connection offers this key and nothing else
   (`PreferredAuthentications=publickey`, `BatchMode=yes`,
   `IdentitiesOnly=yes`).
2. Press **Test connection**. The first time, the remote host key's fingerprint
   is shown and has to be confirmed; once confirmed it is stored in UCI and
   every later connection must match it exactly. A changed fingerprint refuses
   the connection and reports the value it actually found.
3. Only then do the four buttons become usable. The command a click sends is
   chosen by **Remote platform** (above the address); on Linux and OpenWrt it
   first asks whether that machine has a service, and uses its own launcher when
   it does not:

   - **Linux**: `systemctl cat <service>.service` — when the unit is there,
     `systemctl <op>`; when it is not, which is what an upstream
     `uv tool install` leaves behind, the launcher: `fcc-server` is started in
     the background with its output appended to `~/.fcc/server.log`, and stopped
     by finding it in the process list.
   - **OpenWrt**: `/etc/init.d/<service>` when it is there, the launcher when it
     is not.
   - **macOS**: always the launcher (the upstream install registers no launchd
     job).
   - **Windows**: one PowerShell line that asks the machine whether it has a
     service of that name: if it does, `Start-Service` / `Stop-Service` /
     `Restart-Service`; if it does not — which is what install.ps1 leaves — the
     upstream install's own server, stopped through its process list, because
     the installer registers no Windows service. A start cannot be left to
     `Start-Process` alone: Windows' sshd runs a connection's commands in a job
     object and kills the job when the connection closes, which took the server
     down at the moment `start` reported success (seen on Windows 11). The start
     therefore goes through `Win32_Process.Create`, which is outside that job, so
     it outlives the connection; `Start-Process` stays only as the fallback for
     a machine where WMI refuses. Both branches then wait for the process list
     to agree — up to fifteen seconds for a start, five for a stop — and report
     a failure if it never does, rather than reporting success first. The
     service branch waits too: the service manager returns as soon as the
     service reads Running, which can be before the `fcc-server` a service wraps
     has bound its port, and it goes on saying Running after that program has
     died. That branch was checked on a real Windows 11 machine with a temporary
     service registered around `fcc-server.exe`: start, stop and restart went
     through the service manager, the wrapped process tree disappeared on stop,
     and the Admin proxy kept answering.

   A service name may contain only letters, digits and `.` `-` `_`.

The launcher route needs `pgrep` on that machine (Linux, macOS and OpenWrt have
it by default), because "did it come up" and "did it stop" are questions for the
process list. A failure names the one that happened: no FCC Server installed on
that machine is reported as "install it first"; a server that was started but
did not come up has the location of `~/.fcc/server.log` written out; no `pgrep`
is said plainly, rather than the buttons promising more than they do. The
**Web Console** is unaffected: in LAN mode it asks that machine's own shell —
`sh` on Linux and macOS, PowerShell on Windows, with the directories the
installer wrote added to PATH first — lists its agents and can start them there;
on Windows that pane has been checked on a real machine: PowerShell starts
`fcc-claude` and Claude Code's full-screen interface draws and takes input in
the browser's terminal.
The server state is asked of the service manager first and, when there is no
such unit or service, read from the process list, so a hand-started server is
not reported as stopped. On OpenWrt a start run through the init script is then
watched for up to fifteen seconds: a start that never puts `fcc-server` in that
machine's process list counts as failed, and the last lines of
`logs/fcc-server.log` under the install path are shown with it. A machine with
no FCC Server installed at all is told apart from one whose server died: the
page says it is not installed and to install it there, rather than pointing at
a log that has never been written. A machine without `pgrep` skips that check
rather than passing on a guess.

**Working directory.** Directly under *Username*, outside the *Advanced
settings* fold, the LAN panel has a **Custom directory** checkbox. Ticked, with an absolute
path beside it (for example `/home/arthur/claude/`), new sessions the Web
Console starts on that machine begin there; unticked, they begin in that
account's login directory. The setting applies to **new sessions only** — an
existing session keeps the directory it started in — and the path must exist on
that machine: it is checked when saved and again on that machine before a
session is created, so a mistake is named rather than surfacing as an agent that
will not start. The path is used only for the session's own `cd`, never
concatenated into a command, so a path containing spaces is passed as it is.
The Web Console does not repeat where the agent runs: the agent label above
the dropdown already says whether the controls act on this router or on the LAN
machine.

While the server is running the LAN panel shows the same six lines as
`[This router]`: running, version, process ID, uptime, memory (RSS) and
listening on. A machine carrying this package answers with its own `status.sh`;
a machine carrying only the upstream runtime — Linux, macOS, OpenWrt and Windows
have no `status.sh` — is asked the same questions of its own process list and
launcher instead: the PID, memory and uptime come from the process, the
listening address from its listening socket in `ss`, `lsof` or `netstat` — on
Windows from `Get-NetTCPConnection`, falling back to `netstat -ano` where that
cmdlet does not exist — and the version from `fcc-server --version` (upstream
documents running it as safe). Whatever cannot be read shows `—` rather than a
guess. On Windows the questions are asked through PowerShell, and were checked on
a real machine running Windows 11 26200 with free-claude-code 6.18.3: the
upstream `fcc-server` is only a shim, and the process that holds the listening
socket is the Python one it starts, so the process owning the **Admin port** is
described first and the name is the fallback. While the server is running those
six lines are re-read every 30 seconds; once it is not running, or the page
leaves LAN mode, the refresh stops.

The **Agent versions** section of *Basic Information* follows the same switch:
`[This router]` reads this machine, `[LAN]` reads the other one, with all six
columns (agent, version, state, PID, uptime, memory (RSS)), and a line above the
table says which machine the numbers describe. In LAN mode the table is read in
full when the page opens, when the mode changes, or when **Version status** is
pressed; after that it is re-read every 30 seconds for state, PID, uptime and
memory — the same clock Configuration Management's LAN panel uses. Those re-reads do not
probe versions: the version column keeps the last full read's answer, and only
**Version status** re-detects over there, so a machine without this package is
not made to start every agent's CLI twice a minute. A failure writes its reason
in the table's place and stops the clock instead of falling back to this
router's data.

The **FCC Server**, **Health**, **PID** and **Memory (RSS)** cards in the same
section follow that switch too: in `[LAN]` mode they show the other machine's
server, taken from the same request as the table — a machine carrying this
package answers with its status document, and a bare one folds its probe's
lines into the same connection. Until that answer arrives they show dashes
rather than this router's stopped server under the other machine's name. The
**LuCI App** and **FCC Runtime** cards stay local: they describe this
installation's versions, not the other machine's.

**Only private IPv4 addresses are accepted** (`10/8`, `172.16/12`, `192.168/16`,
`169.254/16`). Hostnames are refused: a name can resolve to a public address.

The remote FCC Admin is loopback-only too, so **Open FCC Admin** does not open
`http://<remote-ip>:8082` directly. LuCI's proxy first opens an SSH local
forward, `ssh -N -L 127.0.0.1:18082:127.0.0.1:<admin-port>`, and hands the
request to this end of it: the remote server sees a loopback peer, while the
browser's access still goes through LuCI's own login. The tunnel is opened when
Admin is first reached and closed when LAN mode is left. It needs that machine's
sshd to allow **local** forwarding (`AllowTcpForwarding`, `yes` by default;
`local` for local only). On a **Linux** machine the buttons arrange that
themselves, and on most machines no configuration has to change at all:
**Start** first works out, without root, the value that machine's sshd really
applies — the main configuration and the `/etc/ssh/sshd_config.d/*.conf` files
its `Include` lines splice in are readable by anyone, and they are scanned in
sshd's own order, first match wins (`sshd -T` answers the same question but
reads root-only host keys, so an ordinary account cannot run it). When the value
is already `yes`, `all` or `local` — or nothing is written at all, since
OpenSSH's default is `yes` — the tunnel opens as it is: no file is written, no
privilege is asked for, and the page reports `allowed`.

Only a machine that really blocks forwarding is changed: **Start** tries an
installed root helper, `/usr/local/sbin/fcc-local-forwarding on`, first, and
otherwise writes `/etc/ssh/sshd_config.d/00-fcc-local-forwarding.conf` (a single
line, `AllowTcpForwarding local`); both paths validate with `sshd -t`, reload
sshd, and only then start the server. **Stop** removes the file and reloads only
after the server has really stopped; **Restart** deletes it, writes it again and
then restarts the server. The file's name sorts before the other
`sshd_config.d/*.conf`, and sshd keeps the **first** value it meets, so the file
takes effect even when an `AllowTcpForwarding no` was already there — that file
itself is left untouched.

Writing to `/etc/ssh` needs root: an account that is root writes directly, any
other account goes through the helper when it is installed and `sudo -n`
otherwise (no blanket passwordless sudo is needed — a `sudoers` rule allowing
just `mkdir`, `tee`, `sshd -t` and the reload is enough). When none of that
works the buttons still start and stop the server and show the outcome of this
step as one sentence — permission denied, a file of that name this package did
not write, a configuration `sshd -t` rejected (rolled back), and a failed reload
each have their own wording, and none of them counts as a failed start or stop.
macOS and OpenWrt do not read that directory, so nothing is changed on those
machines.

For a machine that does block forwarding and whose administrator does not want
to hand that account `tee` into `/etc/ssh`, **Start** or **Stop** reports that
this account may not change the machine's configuration, and only then does a
**One-time authorization** button appear, after **Show public key** /
**Hide public key** — most machines never need it, so it is not on the page
before that answer arrives. The button gives a block to paste once:
`sudo sh -s` as an administrator
(`sh -s` where that machine logs in as root), which installs the helper and a
`sudoers` rule allowing only `fcc-local-forwarding on` and
`fcc-local-forwarding off`. The program accepts those two words and nothing
else, so it can change this one setting and nothing more — a far smaller grant
than a list of commands. The rule is written to a temporary file that sudo's
includedir skips, checked with `visudo`, and moved into place only if that
check passes. How sshd is reloaded here (systemd unit, SysV script,
`/etc/init.d`) lives in the helper, which is the only part that differs between
distributions. The password is typed by that machine's administrator and is
never stored or asked for by this package.

When forwarding is switched off and cannot be changed from here, Open FCC Admin
returns a 502 and the page says that machine's sshd refused the forward and
which setting to change, rather than only `Connection reset by peer`.

The connection needs an OpenSSH client **on the router**; the client on the
remote machine is not used. Dropbear also answers as `/usr/bin/ssh` but does not
support the options this feature passes, and the page says exactly that. Install
the missing helpers with:

```sh
opkg install openssh-client-utils     # 24.10 and earlier
apk add openssh-client-utils          # 25.12 and later
```

*Advanced settings* holds the SSH port, the Admin port and the service name,
shows the exact command each button sends, and shows the pinned fingerprint
with a **Forget** button. The status line follows it directly — a failed
connection, a refused key, a changed fingerprint are all written there — and
the SSH key row, with the panels it opens underneath, closes the section.
Changing the address or the SSH port forgets the fingerprint on its own.

---

## Requirements

Installed automatically as dependencies:

```
luci-base  ucode  ucode-mod-fs  ucode-mod-uci  ucode-mod-ubus  ucode-mod-uloop  ucode-mod-socket  curl  ca-bundle  tmux
```

`tmux` is not optional: it is the terminal backend the Web Console drives.

* **`tar`** is deliberately not a dependency, but busybox tar is not good
  enough: `uv` unpacks its own release with
  `tar xf … --no-same-owner --strip-components 1`, which busybox does not
  implement. The diagnostics decide by **actually unpacking an archive**. It is
  not a dependency because on 25.12 upstream's tar carries a variant gate
  (`TAR_XZ` on, `xz-utils` off by default) that makes this package
  unselectable; the preflight installs it instead.
* **`bash`** is needed by the installers of Claude Code, OpenCode, Hermes, Grok
  Build, Muse Code and Antigravity CLI. When the selected set needs it the
  diagnostics report a FAIL with the install command, otherwise a WARN; the
  preflight installs it.
* **`cline`** is installed by this package on musl: Cline publishes glibc Linux
  builds only and OpenWrt is musl, so the install downloads
  `cli-linux-<arch>-musl` from the
  [cline-build](https://github.com/Arthur97172/cline-build) releases, checks its
  sha256 against the release manifest and only then puts it in `bin/`; a missing
  `libstdcpp6` is added first. When the installed version already matches, an
  update reads the manifest once instead of fetching 142 MB again. Builds exist
  for x86_64 and aarch64 only. Once upstream ships an official musl package
  ([cline/cline#15271](https://github.com/cline/cline/issues/15271)) this package
  will switch back to it.
* **`git`** is needed for one agent only: the Hermes installer clones its
  sources over HTTPS, which OpenWrt ships in `git-http` (which pulls `git` in).
* **LuCI and the ucode runtime**: this package targets the ucode dispatcher and
  template engine in OpenWrt 24.10 / 25.12 LuCI. `ucode` and
  `ucode-mod-fs/uci/ubus/uloop/socket` are pulled in explicitly by DEPENDS; the
  controller, templates, API, Admin proxy and terminal fast transport all run
  on ucode, so `luci-compat` and `luci-lua-runtime` are no longer needed.
* The FCC runtime has its own requirements — Python 3.14, FastAPI and Uvicorn.
  Those are the runtime's business: installing `luci-app-fcc` must not pull a
  language runtime onto a router that only wanted the status page.

### Packages the preflight installs

*Install* → **Diagnostics** → **Run checks** lists every check with its
value, requirement and result. When **Install** or **Update** is pressed and
*every* failing check is one a package can clear, the installer adds those
packages, asks the diagnostics again, and only downloads the runtime once the
report passes. A failure no package remedies — free space, DNS, unreachable
HTTPS, no Node build for the CPU — refuses the install with the full report.

| Check | Package | Needed when |
| --- | --- | --- |
| tar | `tar` | GNU tar, for `--strip-components` and `--no-same-owner` |
| tmux | `tmux` | The console and the installer, always |
| bash | `bash` | Claude Code, OpenCode, Hermes, Grok Build, Muse Code, Antigravity CLI |
| fold | `coreutils-fold` | Codex's installer |
| sleep | `coreutils-sleep` | Pi's installer, whose sleep must take fractions |
| git | `git-http` | The Hermes installer clones its repository (includes `git`) |
| sha512sum | `coreutils-sha512sum` | The Antigravity CLI installer verifies its download (BusyBox has no such applet; some images also ship `/usr/bin/sha512sum` as a link to BusyBox, so the command exists and answers `applet not found`) |
| Node's C++ runtime | `libstdcpp6`, plus `libgcc1` if needed | The musl Node fetched by Pi, DeepSeek Harness and Hermes |
| curl | `curl` | Downloading the installer and the runtime |

The names are the same on 24.10 (opkg) and 25.12 (apk); the command follows the
image (`opkg install` / `apk add`), with one repository-index update and a retry
when the first attempt fails. **Clear check log**, beside **Run checks**, empties
the panel and nothing on disk; the log viewer on *Basic Information* has its own
**Clear log** with the same behaviour.

---

## How the Web Console works

The console is a genuine terminal, not a log viewer. Each session is a `tmux`
session on the router; the browser talks to it through the LuCI backend.

**The transport is an HTTP byte stream, not a WebSocket.** A WebSocket would
need a long-running Node.js or Python server — forbidden here, since the package
must not add a language runtime or run a persistent daemon beyond the FCC server
itself — and `uhttpd` has no WebSocket support. So the backend exposes the
session's output as a byte stream with **absolute offsets**, and the browser
long-polls it: a reconnect resumes exactly where it stopped. Scrollback is capped
and trimmed from the front, with the base offset advancing by exactly the number
of bytes dropped. Keystrokes travel as bytes and are re-encoded as hex for
`tmux send-keys -H` — the value handed to tmux is never attacker-controlled text.

The console's **hot path** goes through a dedicated CGI (`/cgi-bin/fcc-term`):
one request per keystroke, and one for the long poll that carries the echo.
Through the LuCI dispatcher a single request cost about 130 ms before the shell
backend had even started (uhttpd, ucode, the 1300-line controller, the backend
process), and the output poll added its own wait on top: measured key-to-echo was
405–418 ms on a real router. The CGI authenticates with the same LuCI session
cookie (checked against ubus for the session and its access group; a typed
keystroke is a POST and must also state the host it came from in `Origin`, or
`Referer` when the browser sends no `Origin`). LuCI scopes its own cookie to
`/cgi-bin/luci`, so both console pages publish the same id once more as
`fcc_term`, scoped to the CGI's exact path and still `HttpOnly; SameSite=strict`
— that copy is what the browser offers the endpoint. It talks to `tmux` and the
session's output file directly and waits in 10 ms steps — one `stat` plus one
small read, measured at 0.05 ms, under half a percent of a core while a poll is
in flight. Its two ubus session checks run at the same time, and the tmux pane
query overlaps the wait, so a keystroke that has reached the server has its echo
within 10 ms. Measured in a browser on a real router, key-to-echo is 54–73 ms
(76–103 ms in r4, when the step was 30 ms) against 343–366 ms through LuCI. The
LuCI `session_output` / `session_input` actions remain exactly as they were: if
the CGI is absent or failing, the page falls back to them for the rest of its
life, which is the r3 behaviour, except that the server now looks at the output
file every 0.1 seconds instead of every 0.2.

That fallback is what the old tick note was about: BusyBox's `sleep` takes whole
seconds, so the fast tick borrows coreutils' `timeout`, and a machine without it
falls back to one second. The console no longer depends on it — with the CGI
present the echo is paced by the 10 ms step, and the long poll is still capped at
25 seconds server-side.

**Open in browser** on the toolbar puts the current session in a window of its
own. **Closing that window ends the session**; reloading it does not, because the
reattach cancels the delayed close. **End all sessions** ends every session this
console created after a confirmation — only the `fcc-*` namespace. **Clean up
finished sessions** reaps only sessions whose process has already exited, and
their leftover files.

**DeepSeek Harness is the one exception**: it has no character interface.
`fcc-dsh` boots `dsh web`, a browser UI that by default listens only on that
machine's loopback. dsh refuses a wildcard and binds one concrete address, so
the panel hands it **the address the browser is already using**: the controller
takes its candidate from uhttpd's `SERVER_ADDR` (where this request landed on
this machine) or from the `location.hostname` the page submits, and
`fcc_pane_bind_host()` accepts it only if it really is one of this machine's
addresses and is not loopback; otherwise the br-lan address is used. So opening
LuCI at `http://192.168.10.157` binds 192.168.10.157, opening it at
`http://192.168.12.1` binds 192.168.12.1, and when neither is available the
upstream default stands.

Local mode then prints `http://<that address>:3080/?token=…`. In LAN mode the
harness listens only on that machine's loopback — the bind every dsh accepts —
and the browser opens a forwarded port on this machine instead (the first free
one in 13080–13099): ssh `-L <address>:<port>:127.0.0.1:3080` brings the browser
to that machine's 3080. A dsh at 0.2.1-alpha.1 or later knows
`--public-url`/`--trusted-host` and is told `--public-url
http://<address>:<port>/ --trusted-host <address>:<port>`, so it prints that
address itself. An older one knows neither (given them it answers `error:
unknown option '--public-url'` and the pane exits), and its `--host` accepts
only 127.0.0.1 / 0.0.0.0 while the CLI refuses the wildcard, so a LAN address
cannot be bound either. The panel asks `dsh web --help` first: without
`--public-url` it keeps the same forward, adds only the `--trusted-host` the far
side does know, and prints a `FCC_DSH_TUNNEL=http://<address>:<port>/` line
before starting the harness — the console swaps the loopback address dsh prints
for it, so Open in Browser still reaches the UI. Windows targets keep the bare
launcher and upstream's default.

The reason for the detour: the token in the URL is exchanged for a
`SameSite=Strict` cookie, and a navigation started from the panel to a different
site does not carry it, so the window stops at dsh's "dsh web authentication
required". Moving the UI onto the browser's own address makes the two
same-site. The URL is the credential — keep it to yourself.

For a dsh session, **Open in browser** navigates its window straight to that
address instead of opening another terminal pane: the panel reads the address
from the session's own output, because the token differs on every launch and
only the pane knows it. That window **does not own the session** — closing it
leaves the session running, since it is what serves the UI; end it with the ×
on the session's tab or with End all sessions. If the browser still refuses the
navigation, the address is on the pane itself: copy it from there and paste it
into the address bar, since a typed navigation has no originating site and the
cookie is not withheld.

**Antigravity CLI has to be connected once.** It is the one agent that will not
start on its own: upstream's launcher first asks whether FCC has connected it,
and exits 1 when the answer is no, printing `Connect it on the Integrations
page first:` followed by the server's loopback address — nothing a browser on
another machine can open. What it needs is the Integrations page of FCC's own
admin UI (*Configuration Management* → **Open FCC Admin**), connected once. The console
therefore checks first: pick Antigravity CLI, press **New session**, and when
the answer is no the panel says why and asks whether to **connect now**. On a
yes it calls the same FCC admin endpoint the Integrations page's **Connect**
button uses, through the same LuCI reverse proxy (§13), and then creates the
session that was asked for. Because that writes into Antigravity's own settings
— the previous provider is recorded, and Integrations can disconnect it again —
it is one confirmation rather than something the click does on its own. The
**Open the Integrations page** link stays beside the sentence for doing it by
hand. A connected machine is never refused. In LAN mode this router cannot see
the other machine's connection state, so the session is created as usual and
the banner names the page when it exits.

---

## Repository layout

```
Makefile                 explicit Package/ definitions (no luci.mk)
VERSION                  the upstream version (the release number is PKG_RELEASE)
ucode/controller/fcc.uc  the LuCI dispatcher, routes and JSON API
ucode/fcc/               ucode modules: api, validate, paths, agents, jobs, sessions, proxy, httpclient, term
ucode/template/fcc/      the four pages and the popout templates
root/usr/share/luci/menu.d/luci-app-fcc.json  LuCI menu and routes
root/www/cgi-bin/fcc-term  terminal fast-transport CGI
htdocs/luci-static/…/fcc/ browser JavaScript and xterm.js
root/etc/init.d/fcc      procd service for the FCC server
root/usr/libexec/fcc/    the shell backend
root/usr/share/luci-app-fcc/agents.conf   the agent registry
po/                      translation catalogues
scripts/                 gen-po.sh, package-check.sh, smoke.sh, test.sh, version.sh
tests/                   the check suite
```

`ucode/fcc/*.uc` installs to `/usr/share/ucode/fcc/` (for
`import * as … from 'fcc.<name>'`), and `ucode/controller/fcc.uc` plus
`ucode/template/fcc/*.ut` install under `/usr/share/ucode/luci/`. The install
manifest in the Makefile mirrors that, and `tests/test_packaging.sh` fails if
the two ever disagree.

### Adding an agent

Add one line to `root/usr/share/luci-app-fcc/agents.conf`:

```
id|Friendly Name|launcher|default_install|approx_size_mb|min_ram_mb|probe
```

The `probe` column is the *underlying* CLI used to read a version, and must
never be an `fcc-*` launcher — those start the agent. Leave it empty when the
underlying CLI is unknown or unsafe to run (`hermes --version` hangs). Real
state is always detected dynamically; the file is a hint.

---

## Development

Everything runs on a normal Linux machine. No OpenWrt tree, no cross-compiler,
no root:

```sh
sh scripts/test.sh            # package-check + every suite
sh scripts/test.sh -q         # summaries only
sh scripts/test.sh shell ucode # named suites
sh scripts/package-check.sh   # the static package check on its own
sh scripts/gen-po.sh          # regenerate po/templates/fcc.pot
sh scripts/gen-po.sh --check  # fail if the template is stale
```

| Suite | Covers |
| --- | --- |
| `shell` | shebangs, POSIX portability, the prefixed-local contract |
| `ucode` | ucode modules, controller actions, the API contract, plus ucode↔shell parity for shared rules |
| `proxy` | the Admin reverse proxy: body cap, header rewriting and SSE |
| `runtime` | the backend's behaviour: path canonicalisation, id grammars, JSON, cache, `/proc`, terminal offsets |
| `packaging` | the install manifest against the tree, dependencies, the i18n wiring |
| `i18n` | template ↔ catalogue parity, po2lmo's drop rule, LuCI language codes |
| `security` | no committed credentials, no WAN bind, POST-only mutations, ACL scope, no WebSocket server |
| `term` | the console's fast transport: cookie/ACL/CSRF/Origin, session grammar, input encoding, trim inode |

`scripts/smoke.sh` is deliberately not part of `test.sh`: it needs Docker and a
release root filesystem, so CI runs it as its own job. It unpacks the official
rootfs, boots it under a real procd, installs the built package with that
release's own package manager (`opkg` on 24.10, `apk` on 25.12), and runs
`/etc/init.d/fcc status` inside it.

The shell backend runs under `set -u`, and POSIX `sh` has a single global scope
shared by every function, so every local is prefixed with a per-function tag
(`_ug_v`, `_ou_off`), enforced by `tests/test_shell.sh`.

### Releases

`VERSION` (the upstream version, also shown on *Basic Information*) and
`PKG_RELEASE` in the Makefile (the release number) compose the package's
version, and that one string is used three times: the file name, the tag and the
release name. `scripts/version.sh` is the one place that composes it, and there
is no tag to push. A push to `main` runs the static checks, builds once against
the 24.10 SDK and once against the 25.12 SDK, install-smoke-tests each in its
own release rootfs, and publishes only if all of it passes; the workflow creates
the tag itself. Bumping the last part of `VERSION` is what cuts the next release
(2.0.1 → 2.0.2 … → 2.0.9 → 2.1.0), while `PKG_RELEASE` stays at 1, so releases
such as r2 or r3 never appear. Publishing under a version that already has a
release replaces it, so re-running is idempotent; a pull request never
publishes.

The assets are this package alone — `luci-app-fcc_<version>-r<release>_all.ipk`,
`luci-app-fcc-<version>-r<release>.apk` and `SHA256SUMS`. The package is
`PKGARCH:=all` (pure ucode, JavaScript and shell), so the file an x86_64 SDK
produces installs on ARM, MIPS and x86 alike. The FCC runtime is installed on
demand over the network, so there is no prebuilt runtime tarball in the release.

---

## Known limitations

* **No WebSocket transport for the console.** A consequence of the
  no-extra-runtime and no-persistent-daemon constraints. The hot path now goes
  through a dedicated CGI, so keypress echo is tens of milliseconds; a
  full-screen TUI redraw is still slower than it would be over a socket.
* **`hermes` has no version probe.** `hermes --version` does not terminate, so
  the UI reports the version as unknown rather than hanging the status refresh.
* **Agent versions are probed, not guaranteed.** A version is read from the
  underlying CLI with a 5-second timeout and cached for 60 seconds.
* **The console and the runtime installer both need `tmux`.** Without it the
  console reports the missing dependency and an install is refused before it
  starts.
* **Six agents need `bash`.** See *Requirements*; the preflight installs it.
* **Cline on OpenWrt comes from an unofficial musl build.** This package
  downloads it from the cline-build releases and verifies its sha256; a CPU other
  than x86_64 or aarch64 still has none, so the diagnostics report a WARN and an
  install skips it.
* **A whole-registry install is all-or-nothing.** Upstream stops at the first
  agent it cannot install and rolls the entire run back; pick that agent on its
  own from the dropdown to get the rest.
* **An update needs room for the new runtime before the old one is discarded.**
  Rollback moves the previous runtime aside, so the free-space preflight has to
  cover one runtime, not zero.

---

## License

GPL-3.0. See [LICENSE](LICENSE).
