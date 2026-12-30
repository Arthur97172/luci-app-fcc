# luci-app-fcc

**简体中文** | [English](README.en.md)

在 OpenWrt / ImmortalWrt 的 LuCI 网页界面里管理
[FCC（Free Claude Code）](https://github.com/Alishahryar1/free-claude-code)
及其编程 Agent。

一个软件包，四个页面：

| 页面 | 作用 |
| --- | --- |
| **Web 控制台** | Claude Code、Codex、Pi、OpenCode、Cline、Hermes、DeepSeek Harness、Grok Build、Muse Code、Aider、Antigravity CLI 的交互式会话——每个 Agent 一个 tmux 会话，直接在浏览器里用（DeepSeek Harness 只有浏览器界面，见下文）。 |
| **配置管理** | FCC Server 控制（本机启动/停止/重启、FCC Admin 入口，以及通过 SSH 控制局域网内另一台机器），其后是本机设置（地址、端口、日志级别）与安装、备份路径。 |
| **基本信息** | 版本、状态、PID、运行时长、RSS 内存、CPU 与硬件平台、系统内存与存储。 |
| **安装部署** | Agent 选择、安装/卸载/彻底卸载、更新、诊断报告（运行时信息每 2 秒刷新，后台标签页暂停）。 |

`luci-app-fcc` **只是控制层**：只包含 JavaScript、ucode 和 POSIX shell，**不包含** Python、
Node.js、`uv`、FCC 运行时或任何编程 Agent——它们按需单独安装在 `/opt/fcc` 下。

![Web 控制台：在 LuCI 界面里运行的 Claude Code 会话](screenshot.png)

---

## 安装

OpenWrt 24.10：

```sh
opkg install luci-app-fcc_*.ipk
opkg install luci-i18n-fcc-zh-cn_*.ipk   # 中文界面需额外安装
```

OpenWrt 25.12：

```sh
apk add --allow-untrusted luci-app-fcc-*.apk
apk add --allow-untrusted luci-i18n-fcc-zh-cn-*.apk   # 中文界面需额外安装
```

`.ipk` 与 `.apk` 是两种不同的包格式，由 CI 用对应版本的 SDK 构建——把 `.ipk` 改名成
`.apk` 得到的不是安装包，装不上。

然后打开 `LuCI → 服务 → FCC智能体`。四个页面装完即可使用。

英文界面随 `luci-app-fcc` 一起安装；简体中文目录在单独的 `luci-i18n-fcc-zh-cn` 包里，
LuCI 界面语言为中文时会自动加载，无需配置、无需重启。语言包依赖主包，所以在
`LuCI → 系统 → 软件包` 里卸载 `luci-app-fcc` 时，`luci-i18n-fcc-zh-cn` 会作为依赖一起
卸掉，不会留下没人使用的残留。命令行卸载要带上同样的选项——opkg 用
`--force-removal-of-dependent-packages`，apk 用 `-r`——否则 opkg 会拒绝卸载，apk 会保留主包。
卸载会删除 `/etc/config/fcc`（升级不会，配置原样保留），并重启 rpcd 让当前 LuCI 会话失效，
浏览器退回登录页。

### 从源码编译

要把本包裁剪进固件或自行调整时，把它放进 OpenWrt 构建树，和其他包一起编译：

```sh
cd openwrt
./scripts/feeds update -a
./scripts/feeds install -a
git clone https://github.com/Arthur97172/luci-app-fcc.git package/luci-app-fcc
make menuconfig   # LuCI → Applications → luci-app-fcc
make package/luci-app-fcc/compile V=s
```

产物在 `bin/packages/<架构>/` 下。同一份源码在 24.10 的构建树里得到 `.ipk`，在 25.12
的构建树里得到 `.apk`；`VERSION` 与 `PKG_RELEASE` 决定包名中的版本号。

---

## 首次使用

**1. 安装 FCC 运行时。** 在*安装部署*页面选择 Agent，点 **安装**。页面通过 HTTPS 拉取官方
安装器、记录其 SHA-256 后执行；Python、`uv` 和运行时本身都装在配置的安装路径下（默认
`/opt/fcc`），不进入本软件包。

* 下拉框默认是 **全部智能体**（整个注册表）：下载极慢，约占 8 GB 存储。建议只选需要的
  Agent——只选一个时只装它（缺运行时就一并装好），其他已安装的 Agent 原样保留。运行时
  已存在而仍选 **全部智能体** 时，页面会先确认，再移除运行时并全部重装：上游不会重装
  已存在的 Agent，这是替换损坏安装的唯一方式。
* **安装路径所在的文件系统至少要有 2 GB 可用，推荐 4 GB。** 不够时本包在下载前就拒绝，
  并写明还差多少。运行时实测峰值约 741 MB；更新期间新旧两套并存、`uv` 缓存会增长，这些
  都要吃掉余量。回滚副本放在 **备份路径**（默认 `/tmp/fcc`，内存盘，不占闪存），运行
  结束即删除。
* 安装器只在 `/dev/tty` 上提问，没有任何开关可以绕过。本包把它放进 `tmux` 会话，按所选的
  Agent 逐条作答，并把整个画面写进 `<安装路径>/logs/installer.out`——安装失败时先看这里。
* **已经装好的 Agent 不会被再问一遍。** 安装器只对找不到的 Agent 打印
  `Install Antigravity CLI for fcc-agy? [Y/n]`；能找得到的只会被"验证"，因此日志里不会出现
  它的 `y`，只勾选这样一个 Agent 时会看到一串 `-> n` 而看不到自己选的那个。任务日志因此
  先按显示名写出本次请求的 Agent（`installer: requested agents: …`），运行成功后再把安装器
  对它每一个的结论原文抄进来（`installer: Antigravity CLI 1.4.10 already satisfies
  >=1.4.7; leaving it unchanged.`）。
* **进度条不是估计值**：运行期间逐渐趋近 95% 后停住，锁被释放（任务真正结束）才到 100%。
* **日志是追加写入的**，页面只显示最后一个 `===== fcc job start … =====` 之后的内容。
  更早的记录直接读 `<安装路径>/logs/fcc-runtime.log`（安装）或 `fcc-update.log`（更新）；
  安装路径不可写时退到 `/tmp/fcc-logs/`。
* 任务运行中再点安装或更新会被拒绝（`another install/update is already running`）；被强行
  打断留下的锁最长一小时后失效。

**2. 配置。** 设置地址和端口，点 **Open FCC Admin** 添加服务商凭据。API 密钥只在 FCC 自己
的管理界面里填写，从不写入 UCI。安装路径与备份路径随时可改；改安装路径不会移动已有运行时。

> 除非确需从其他设备访问 FCC Admin，请把地址保持为 `127.0.0.1`。本包会覆盖 FCC 默认的
> `0.0.0.0`，并且不接受非字面 IP 的绑定地址。

**3. 使用 Agent。** 在 *Web 终端* 页面选择 Agent 并按 **Start**，每个 Agent 的会话命名为
`fcc-<agent>-NNN`。

**4. 更新。** *安装部署* → **LuCI 更新** → **Check for updates** → **Install update**。检查只在
点按钮时执行，打开或切回标签页不会联网，并且只检查 `luci-app-fcc` 软件包是否有更新，不检查
FCC 运行时。检测完成后 **Install update** 可点击：Release 比已安装版本新时执行更新；版本相同
或更旧时重新安装该 Release，其中当前版本高于最新 Release 时会先确认是否降级。更新区域同时显示
可点击的**项目地址**链接。**Clear record**
同时清掉版本表和任务记录（进度条与日志），回到"尚未检查"并禁用 **Install update**。安装会从
GitHub Releases 下载最新的 `luci-app-fcc` 软件包（已安装中文语言包时一并下载），校验发布资产中
的 SHA-256 摘要，再交给路由器的包管理器（`ipk` 或 `apk`）安装或重装；成功后页面自动刷新以加载
新版本。此操作不会更改 `/opt/fcc` 下的 FCC 运行时。

---

## 局域网控制

*配置管理* → **FCC 服务器** 有一个 `[本机] [局域网]` 开关。切到 `[局域网]` 后，同一区域的
**启动**、**停止**、**重启**、**Open FCC Admin** 作用于另一台机器上的 FCC 服务器——一次
一台，Windows、Linux、macOS、OpenWrt 都可以。

1. 填好 **IP 地址** 和 **用户名**，点 **生成密钥**。路由器在 `/etc/fcc/ssh/` 下生成
   Ed25519 密钥并显示公钥，把它加进远程账号的 authorized_keys——页面会按所选平台写出具体
   路径：Linux 是 `/home/<账号>/.ssh/authorized_keys`（root 为 `/root/.ssh/authorized_keys`），
   macOS 是 `/Users/<账号>/.ssh/authorized_keys`（还需在“系统设置 → 通用 → 共享”里打开
   **远程登录**），OpenWrt 的 Dropbear 读 `/etc/dropbear/authorized_keys`，Windows 管理员账户用
   `C:\ProgramData\ssh\administrators_authorized_keys`、标准账户用
   `C:\Users\<账号>\.ssh\authorized_keys`。Windows 那台机器还必须先跑起
   **OpenSSH 服务器**——在「设置 → 系统 → 可选功能」里添加（或运行 OpenSSH 的 MSI 安装包），
   把 `sshd` 服务设为自动启动，并让防火墙放行 22 端口的入站连接——页面上这两个路径旁边
   就写着这句话。本包不保存也不询问密码：连接只提供这把密钥
   （`PreferredAuthentications=publickey`、`BatchMode=yes`、`IdentitiesOnly=yes`）。
   公钥要展开才看得到：点 **显示公钥**，按钮随即改名为 **隐藏公钥**，再点一次收起；
   **生成密钥** 成功时也会直接展开同一段内容。
2. 点 **测试连接**。第一次显示远程主机密钥指纹并要求确认，确认后写入 UCI，此后每次连接都
   要求完全一致；指纹变了就拒绝并报告实际读到的值。
3. 这时四个按钮才可用。发送的命令由 **远程平台** 决定（它在 *IP 地址* 上方），Linux 和 OpenWrt
   都是先问那台机器有没有服务，没有就用它自己的启动器：

   - **Linux**：`systemctl cat <服务名>.service` 能读到单元就 `systemctl <op>`；读不到
     ——上游 `uv tool install` 装出来的机器就是这样——就改用启动器：`fcc-server` 在后台
     启动，输出追加到 `~/.fcc/server.log`，停止时按进程列表找到它。
   - **OpenWrt**：有 `/etc/init.d/<服务名>` 就用它，没有就同样用启动器。
   - **macOS**：一律用启动器（上游安装不注册 launchd 任务）。
   - **Windows**：发送一行 PowerShell，先问那台机器有没有同名服务：有就跑
     `Start-Service`/`Stop-Service`/`Restart-Service`；没有服务——`install.ps1` 装完就是
     这样——就改用上游安装自带的服务器，按进程列表停止，因为那个安装脚本不注册 Windows
     服务。启动不能只靠 `Start-Process`：Windows 的 sshd 把一条连接里的命令放进作业对象，
     连接一断就连同它的子进程一起杀掉，服务器会在“启动成功”的那一刻消失（Windows 11 上
     实测如此）。所以启动改由 `Win32_Process.Create` 发起，进程不在那个作业里，连接断开
     后继续运行；`Start-Process` 只留给 WMI 被拒的机器当退路。两条路之后都要等那台机器的
     进程列表改口——启动最多 15 秒，停止最多 5 秒——没改口就报失败，而不是先报成功。服务
     那条路也要等：服务管理器在服务一“Running”就返回，那时被服务包着的 `fcc-server` 可能
     还没占住端口，也可能已经退出，所以只看服务状态不够。服务这条路已在真机上验证（在
     Windows 11 上把临时服务注册在 `fcc-server.exe` 外面，启动/停止/重启都按服务走，停止
     后包着的进程树确实消失，Admin 代理照常返回）。

   服务名只接受字母、数字和 `.` `-` `_`。

启动器那条路需要那台机器上有 `pgrep`（Linux、macOS、OpenWrt 默认都有），因为“起没起来”、
“停没停掉”要问进程列表。失败时页面说的是具体的那一种：那台机器上没装 FCC Server 就提示先
安装；启动了但没起来，就把 `~/.fcc/server.log` 的位置写出来；没有 `pgrep` 就直说，而不是
把按钮的行为说得比实际多。**网页控制台**不受影响：它的局域网模式直接询问那台机器自己的
shell——Linux 和 macOS 是 `sh`，Windows 是 PowerShell，都先把安装脚本写入的目录加进
`PATH`——能列出并可启动它的智能体；Windows 上这个窗格已在真机验证：PowerShell 拉起
`fcc-claude`，Claude Code 的全屏界面在浏览器窗格里正常绘制、可输入。运行状态先问服务管理器，没有对应单元或服务时改看
进程列表，所以手工启动的服务器不会被报成“已停止”。OpenWrt 上由 init 脚本启动时，脚本返回
之后还会最多再等 15 秒，确认 `fcc-server` 真的出现在那台机器的进程列表里；一直没出现就算
启动失败，并把安装路径下 `logs/fcc-server.log` 的末几行一起显示出来。那台机器上根本没有
装 FCC Server 时说法不同：页面直接说没安装、去那台机器装好再来，不去读一个还不存在的日志。
那台机器没有 `pgrep` 时跳过这一步，不会凭空判成功。

**运行目录**：局域网面板在 *用户名* 下方、*高级设置* 折叠之外有一行复选框 **自定义目录**。
勾选并在旁边的输入框里填一个绝对路径（例如 `/home/arthur/claude/`），网页控制台在那台机器上
新建的会话就从该目录启动；不勾选则从该账号的登录目录启动。目录只对**新会话**生效——已有的
会话保持启动时的目录——而且它必须是那台机器上存在的绝对路径：保存时校验一次，建立会话前再在
那台机器上确认一次，写错时控制台直接说明是哪一种问题，不会先启动再报错。路径只交给会话自己的
`cd`，不参与拼接命令，含空格的路径也按原样传递。网页控制台不在顶部重复运行位置：下拉框上方的
智能体标签已经写明这次操作的是本机还是局域网那台机器。

服务器在运行时，局域网面板显示和 `[本机]` 一样的六行：运行中、版本、进程 ID、已运行时长、
内存 (RSS)、监听于。装了本包的机器由它自己的 `status.sh` 回答；只装了上游运行时的机器
（Linux、macOS、OpenWrt、Windows 上都没有 `status.sh`）改问它自己的进程列表和启动器：
PID、内存和运行时长取自该进程，监听地址取自它的监听套接字——`ss`、`lsof` 或 `netstat`，
Windows 上用 `Get-NetTCPConnection`，没有这个 cmdlet 时退回 `netstat -ano`——版本来自
`fcc-server --version`（上游说明该用法安全）。哪一项读不到就显示 `—`，不会编造。
Windows 上这套查询走 PowerShell（已在 Windows 11 26200 上对着 free-claude-code 6.18.3
验证）：上游的 `fcc-server` 只是个外壳，真正占着监听端口的是它拉起的 Python 进程，所以先按
**Admin 端口**找出占用该端口的进程并描述它，找不到才退回按进程名找。服务器运行期间，这六行
每 30 秒自动重读一次；服务器停掉或页面离开局域网模式，刷新也就停下。

*基本信息* 的 **智能体版本** 区也跟着这个开关走：`[本机]` 时读本机，`[局域网]` 时读那台机器，
六列（智能体、版本、状态、PID、运行时长、内存 (RSS)）一列不少，表格上方写明数据来自哪台机器。
局域网模式下，进入页面、切换模式或点 **版本状态** 时完整读一次；此后每 30 秒重读一次状态、
PID、运行时长和内存，与配置管理页局域网面板同一个节奏。这 30 秒的读不重新探测版本：版本列沿用
上一次完整读取的结果，只有 **版本状态** 会在那台机器上重新探测，所以没装本包的机器不会被
要求每半分钟把每个智能体的 CLI 启动一遍。读不到就把原因写在表格的位置并停表，不会退回本机
的数据。

同一区域的 **FCC 服务器**、**健康状态**、**进程 ID** 和 **内存 (RSS)** 四张卡片也跟随这个开关：
`[局域网]` 时显示那台机器的服务器状态，取自上面同一次请求——装了本包的机器直接给状态文档，
裸机则由探测脚本在同一连接里一并回答——还没读到就显示破折号，不会把本机停着的服务器写成那台
机器的状态。**LuCI 应用** 和 **FCC 运行时** 两张卡片仍描述本机：它们是这次安装的版本，不是
另一台机器的。

**只接受私有 IPv4 地址**（`10/8`、`172.16/12`、`192.168/16`、`169.254/16`）；主机名一律
拒绝，因为一个名字可能解析成公网地址。

远程 FCC Admin 也只对回环地址开放，所以 **Open FCC Admin** 不会直接打开
`http://<远程IP>:8082`：LuCI 代理先建立 SSH 本地转发
`ssh -N -L 127.0.0.1:18082:127.0.0.1:<Admin 端口>`，再把请求交给隧道这一端——远程看到的是
回环对端，浏览器访问仍经过 LuCI 登录。隧道在第一次打开 Admin 时建立，离开局域网模式时关闭。
这要求那台机器的 sshd 允许**本地**转发（`AllowTcpForwarding`，默认 `yes`；只开本地用
`local`）。Linux 机器上这件事由按钮自己完成，而且多数机器上根本不用改配置：**启动** 先在没有
root 的情况下读出那台机器 sshd 真正生效的值——主配置和它 `Include` 进来的
`/etc/ssh/sshd_config.d/*.conf` 都是可读的，按 sshd 自己的顺序（先读到者为准）扫描；`sshd -T`
回答的是同一个问题，但它要读只有 root 能读的主机密钥，在普通账户下跑不了。值本来就是 `yes`、
`all` 或 `local`，或者压根没写（OpenSSH 默认就是 `yes`）时，隧道照样能通：不写任何文件，
不要任何特权，页面把这一步记作 `allowed`。

只有该机确实关掉了转发时 **启动** 才动手：先试已装好的 root helper
`/usr/local/sbin/fcc-local-forwarding on`（见下），没有就写
`/etc/ssh/sshd_config.d/00-fcc-local-forwarding.conf`（内容只有一行
`AllowTcpForwarding local`）；两种方式都先用 `sshd -t` 校验、通过后重载 sshd，然后才启动
服务器。**停止** 在服务器确实停掉之后才删掉这个文件并重载；**重启** 先删后写，再重启服务器。
文件名排在其它 `sshd_config.d/*.conf` 之前，而 sshd 采用它读到的**第一个**值，所以即便那里
早有一份 `AllowTcpForwarding no`，这个文件也能生效，那份文件本身保持原样。

写入 `/etc/ssh` 需要 root：账户是 root 就直接写；否则有 helper 就走 helper，没有就用
`sudo -n`（不需要整权的免密 sudo，`sudoers` 里只放行 `mkdir`、`tee`、`sshd -t` 和重载这几条
命令也够用）。都不行时按钮照常启停服务器，只把这一步的结果作为一句提醒显示出来——无权修改、
同名文件不是本包写的、`sshd -t` 拒绝了这份配置（已回滚）、重载失败，各有各的说法，都不算启动
或停止失败。macOS 和 OpenWrt 的 sshd 不读这个目录，这两类机器上不做任何改动。

那台机器确实关掉了转发、又不想把「用 `tee` 往 `/etc/ssh` 里写任意内容」的权限交给这个账户
时，**启动** 或 **停止** 会报告这个账户无权修改那台机器的配置，页面上这才在
**显示公钥** / **隐藏公钥** 之后出现 **一次性授权** 按钮——平时它不显示，因为大多数机器
根本不需要这段命令。按钮给出一段可粘贴的命令：以管理员身份执行一次
`sudo sh -s`（以 root 登录的机器上直接 `sh -s`），装上 helper 和一条只放行
`fcc-local-forwarding on` 与 `fcc-local-forwarding off` 的 sudoers 规则。这个程序只认这两个
词，也就只能改这一项设置，比放行一组命令安全得多；规则先写进 `sudoers.d` 里 sudo 不读取的
临时文件，用 `visudo` 校验通过后才移入正式位置，校验不过就什么都不改。重载 sshd 的具体写法
（systemd unit、SysV 脚本、`/etc/init.d`）都收在 helper 里，各发行版不同之处只在这里。口令由
那台机器的管理员自己输入，本包不保存也不索取。

转发被关成 `no` 又没法从这里改时，打开 Admin 会得到 502，页面直接说明是那台机器的 sshd
拒绝了转发并指出要改的设置，而不是只报一句 `Connection reset by peer`。

连接需要**路由器上**有 OpenSSH 客户端（远程机器上的不算）。Dropbear 也提供 `/usr/bin/ssh`，
但不支持这里用到的选项，页面会直接说明。缺少时按提示安装：

```sh
opkg install openssh-client-utils     # 24.10 及更早
apk add openssh-client-utils          # 25.12 及以后
```

*高级设置* 里可以改 SSH 端口、Admin 端口和服务名，查看每个按钮实际发送的命令，
以及查看或忘记已固定的主机指纹。它下面紧跟着状态行——连接失败、密钥被拒、指纹变了
都写在这里——SSH 密钥那一行（以及它展开的面板）则在这一段的最下方。
改 IP 或 SSH 端口会自动忘记指纹。

---

## 依赖

作为依赖自动安装：

```
luci-base  ucode  ucode-mod-fs  ucode-mod-uci  ucode-mod-ubus  ucode-mod-uloop  ucode-mod-socket  curl  ca-bundle  tmux
```

`tmux` 不是可选项：它是 Web 终端所驱动的终端后端。

* **`tar`** 刻意不在依赖里，但 busybox tar 不够用：`uv` 用
  `tar xf … --no-same-owner --strip-components 1` 解包，busybox 两个选项都不支持。诊断报告
  会**真的解一次归档**来判定。不能直接列成依赖，是因为 25.12 上的变体门控（`TAR_XZ` 开、
  `xz-utils` 关）会让本包无法被选中——改为在安装前自动补齐。
* **`bash`**：Claude Code、OpenCode、Hermes、Grok Build、Muse Code、Antigravity CLI 的
  安装脚本需要它。未被选中时诊断只给 WARN，选中时给 FAIL 并附安装命令；安装前预检会自动装上。
* **`cline`** 在 musl 上由本包自己装：Cline 只发布 glibc 构建，而 OpenWrt 是 musl，所以安装时
  改为从 [cline-build](https://github.com/Arthur97172/cline-build) 的 release 下载
  `cli-linux-<arch>-musl`，核对 manifest 里的 sha256 后才放进 `bin/`；缺 `libstdcpp6` 时先补上。
  更新时版本一致就只读一次 manifest，不重复下载 142 MB。仅 x86_64 / aarch64 有构建。
  上游发布官方 musl 包后（[cline/cline#15271](https://github.com/cline/cline/issues/15271)）
  本包会改回官方包。
* **`git`** 只有 Hermes 需要，而且必须是 `git-http`（HTTPS 传输在它里面，`git` 随它一起装）。
* **LuCI 与 ucode 运行时**：本包面向 OpenWrt 24.10 / 25.12 的 LuCI（ucode 调度器与模板引擎）。
  `ucode` 及 `ucode-mod-fs/uci/ubus/uloop/socket` 由依赖显式拉取；控制器、模板、API、
  Admin 代理和终端快速通道全部运行在 ucode 上，不再需要 `luci-compat` 或 `luci-lua-runtime`。
* FCC 运行时自己的要求（Python 3.14、FastAPI、Uvicorn）由它自己负责——安装本包不会把一个
  语言运行时拖到只想看看状态页的路由器上。

### 安装前自动补齐的包

*安装部署* → **诊断** → **运行检查** 列出每项检查的值、要求和结果。按下 **安装** 或 **更新**
时，如果所有未通过的检查都能由装包解决，安装程序会先补包、重新检查，全部通过后才下载
运行时；有装包解决不了的项（空间、DNS、HTTPS、没有可用的 Node 构建）则直接拒绝并给出
完整报告。

| 检查 | 包 | 什么时候需要 |
| --- | --- | --- |
| tar | `tar` | GNU tar，支持 `--strip-components` 和 `--no-same-owner` |
| tmux | `tmux` | 终端与安装器，始终需要 |
| bash | `bash` | Claude Code、OpenCode、Hermes、Grok Build、Muse Code、Antigravity CLI |
| fold | `coreutils-fold` | Codex 的安装脚本 |
| sleep | `coreutils-sleep` | Pi 的安装脚本（它的 sleep 要接受小数秒） |
| git | `git-http` | Hermes 安装器克隆代码仓库（含 `git`） |
| sha512sum | `coreutils-sha512sum` | Antigravity CLI 的安装脚本校验下载（BusyBox 没有这个 applet；有的镜像还会把 `/usr/bin/sha512sum` 做成指向 BusyBox 的空链接，命令存在但一跑就报 `applet not found`） |
| Node 的 C++ 运行库 | `libstdcpp6`，必要时 `libgcc1` | Pi、DeepSeek Harness 和 Hermes 取回的 musl Node |
| curl | `curl` | 下载安装器与运行时 |

包名在 24.10 与 25.12 上相同；命令按机器上的包管理器生成（`opkg install` / `apk add`），
第一次失败时先更新索引再重试一次。诊断面板旁的 **清空检查日志** 只清页面内容，不动磁盘；
*基本信息* 的 **清空日志** 同理。

---

## Web 终端

终端是真正的终端，不是日志查看器。每个会话是路由器上的一个 `tmux` 会话，浏览器通过 LuCI
后端与它通信。

**传输是 HTTP 字节流，不是 WebSocket**：WebSocket 需要常驻的 Node.js 或 Python 服务器，
而本包不得引入语言运行时、也不得在 FCC 服务器之外运行常驻守护进程；`uhttpd` 本身也没有
WebSocket 支持。所以后端以**绝对偏移量**暴露输出，浏览器长轮询，重连精确地从断点继续；
回滚缓冲从头部裁剪时基准偏移量同步前进，裁剪前后一个绝对偏移量的含义不变。按键以字节上传，
后端以十六进制交给 `tmux send-keys -H`——交给 tmux 的从不是攻击者可控的文本。

控制台的**热路径**走一个专用 CGI（`/cgi-bin/fcc-term`）：敲一个键是一次请求，承载回声的
长轮询也是一次请求。经 LuCI 调度器时，一次请求光调度就要约 130 ms（uhttpd、ucode、1300 行
的控制器、后端进程），再叠上输出轮询的等待，实测敲键回声 405–418 ms。这个 CGI 用同一个
LuCI 会话 Cookie 认证（经 ubus 核对会话与访问组；按键是 POST，浏览器必须用 `Origin`——
浏览器不发 `Origin` 时用 `Referer`——指明请求来自本机）。LuCI 把自己的 Cookie 限定在
`/cgi-bin/luci`，所以两个控制台页面把同一个会话 id 再发布一份 `fcc_term`，路径限定到这个
CGI 本身，仍是 `HttpOnly; SameSite=strict`；浏览器拿到的就是这一份。
直接与 `tmux` 和会话输出文件对话：等待节拍降到 10 ms（一跳只是一次 `stat` 加一次小读，
实测 0.05 ms；轮询在飞时约占一个核的 0.5%），长轮询上限仍是 25 秒。两处 ubus 会话检查
同时发出，tmux 的窗格查询与等待重叠，所以按键到达服务端后最多 10 ms 就能取到回声。
真实浏览器实测敲键回声 54–73 ms（r4 的 30 ms 节拍是 76–103 ms），同一台路由器走 LuCI
是 343–366 ms。
LuCI 的 `session_output` / `session_input` 动作原样保留：CGI 不存在或不工作时，页面在本次
加载内自动退回它们，行为与 r3 一致，只是节拍从 0.2 秒降到 0.1 秒。

旧路径的节拍限制是 BusyBox 的 `sleep` 只认整秒，所以快节拍借的是 coreutils 的 `timeout`；
没有它的机器退回一秒一跳。控制台现在不依赖它：CGI 存在时回声由 10 ms 的节拍决定。

会话也可以离开 LuCI：工具栏的 **在浏览器中打开** 把当前会话放进独立窗口，**关闭窗口就会
结束该会话**（刷新不会，重连会取消延迟关闭）；**结束全部会话** 只结束 `fcc-*` 命名空间；
**清理已结束的会话** 只回收进程已退出的会话及其遗留文件。

**DeepSeek Harness 是唯一的例外**：它没有字符界面，`fcc-dsh` 启动的是 `dsh web`，一个默认
只在那台机器回环地址上监听的浏览器界面。dsh 不接受通配地址，只能绑一个具体地址，所以面板
把 **浏览器正在使用的那个地址** 交给它：控制器从 uhttpd 的 `SERVER_ADDR`（这次请求在本机的
落点）或页面提交的 `location.hostname` 取候选，`fcc_pane_bind_host()` 再核对它确实是本机
地址、且不是回环，是才采用；否则退到 br-lan 的地址。于是用 `http://192.168.10.157` 打开
LuCI，会话就绑 192.168.10.157；用 `http://192.168.12.1` 打开，就绑 192.168.12.1；两者都取
不到时保持上游默认。

本机模式下窗格打印 `http://<该地址>:3080/?token=…`。局域网模式下 dsh 只听那台机器的回环
地址——这是所有版本都接受的绑定——浏览器访问的是本机的一个转发端口（13080–13099 里取
空闲者）：ssh `-L <地址>:<端口>:127.0.0.1:3080` 把浏览器引到那台机器的 3080。dsh 若是
0.2.1-alpha.1 或更新的版本，认识 `--public-url`/`--trusted-host`，会收到
`--public-url http://<地址>:<端口>/ --trusted-host <地址>:<端口>`，自己打印浏览器可打开的
地址。更旧的版本两个选项都不认识（给了会报 `error: unknown option '--public-url'`，窗格
随即退出），而且它的 `--host` 只接受 127.0.0.1 / 0.0.0.0 并拒绝通配地址——所以局域网地址
也绑不上。面板会先用 `dsh web --help` 问一声，没有 `--public-url` 就仍走同一个转发、只
补上它认识的 `--trusted-host`，并在启动 harness 之前先打印一行
`FCC_DSH_TUNNEL=http://<地址>:<端口>/`——控制台把 dsh 打印的回环地址换成本机这个地址，
所以“在浏览器中打开”依然能到达界面。Windows 目标不改启动参数，仍是上游默认行为。

绕这一圈的缘由：URL 里的 token 会换成 `SameSite=Strict` 的 cookie，从面板发起的跳转若落到
另一个站点，浏览器不会带上这个 cookie，窗口就停在 dsh 的
"dsh web authentication required"。把界面挪到浏览器自己的地址上，两边同站，跳转才带得上。
URL 就是访问凭据，不要外传。

对 dsh 会话点 **在浏览器中打开** 时，弹出的窗口会直接导航到那个地址，而不是再开一个终端
窗格：面板从该会话自己的输出里取出地址（每次启动 token 都不同，只有窗格知道）。这个窗口
**不拥有会话**——关掉它不会结束会话，dsh 界面背后的服务仍在运行；要结束它，用会话标签上的
× 或结束全部会话。万一浏览器仍拒绝这次跳转，地址就在会话窗格里，复制出来粘进地址栏回车即
可：手动输入没有来源站点，cookie 不会丢。

**Antigravity CLI 需要先连接一次。** 它是唯一一个不会自己启动的 Agent：上游的启动器先问
FCC 是否已经把它接上，没有就以退出码 1 结束，并打印 `Connect it on the Integrations page
first:`——后面跟的是服务器的回环地址，别的机器上的浏览器打不开。它要的是 FCC 自己的管理
界面（*配置管理* → **Open FCC Admin**）里的 Integrations 页面，在那里连接一次即可。本包让控制台
在创建会话时先检查：选中 Antigravity CLI 按 **新建会话**，未连接时面板说明原因，并询问是否
**现在就连接**——确认后控制台经同一个 LuCI 反向代理（见 §13）调用 FCC 管理接口里 Integrations
页面 **Connect** 按钮所用的那一个，写好后自动重新创建会话。因为这一步会改写 Antigravity
自己的设置（原提供方会被记下，可在 Integrations 页面断开还原），所以它是一次确认而不是自动
执行；旁边保留 **打开 Integrations 页面** 的链接，想手动操作时用它。已经连接的机器不会被拦。
局域网模式下这台路由器看不到那台机器的连接状态，所以会话照常创建，退出时横幅指明该去哪一页。

---

## 仓库结构

```
Makefile                 显式的 Package/ 定义（不用 luci.mk）
VERSION                  上游版本（发布号在 Makefile 的 PKG_RELEASE）
ucode/controller/fcc.uc  LuCI 调度器、路由与 JSON API
ucode/fcc/               api、validate、paths、agents、jobs、sessions、proxy、httpclient、term 等 ucode 模块
ucode/template/fcc/      四个页面与独立窗口模板
root/usr/share/luci/menu.d/luci-app-fcc.json  LuCI 菜单与路由
root/www/cgi-bin/fcc-term  终端快速通道 CGI
htdocs/luci-static/…/fcc/ 浏览器端 JavaScript 与 xterm.js
root/etc/init.d/fcc      FCC 服务器的 procd 服务
root/usr/libexec/fcc/    shell 后端
root/usr/share/luci-app-fcc/agents.conf   Agent 注册表
po/                      翻译目录
scripts/                 gen-po.sh、package-check.sh、smoke.sh、test.sh、version.sh
tests/                   检查套件
```

`ucode/fcc/*.uc` 安装到 `/usr/share/ucode/fcc/`（供 `import * as … from 'fcc.<name>'`），
`ucode/controller/fcc.uc` 与 `ucode/template/fcc/*.ut` 安装到 `/usr/share/ucode/luci/`；
Makefile 里的安装清单与之不一致时，`tests/test_packaging.sh` 会失败。

### 添加一个 Agent

在 `root/usr/share/luci-app-fcc/agents.conf` 里加一行：

```
id|友好名称|启动器|默认是否安装|约需空间MB|最低内存MB|探测命令
```

探测命令是读取版本的*底层* CLI，绝不能是 `fcc-*` 启动器（那些会启动 Agent）；底层 CLI
未知或运行不安全时留空（`hermes --version` 会挂起）。真实状态始终动态探测，这个文件只是
提示。

---

## 开发

一切都在普通 Linux 机器上运行，不需要 OpenWrt 源码树、交叉编译器或 root：

```sh
sh scripts/test.sh            # package-check + 全部套件
sh scripts/test.sh -q         # 只显示摘要
sh scripts/test.sh shell ucode # 指定套件
sh scripts/package-check.sh   # 单独跑静态包检查
sh scripts/gen-po.sh          # 重新生成 po/templates/fcc.pot
sh scripts/gen-po.sh --check  # 模板过期则失败
```

| 套件 | 覆盖内容 |
| --- | --- |
| `shell` | shebang、POSIX 可移植性、局部变量前缀约定 |
| `ucode` | ucode 模块、控制器 action、API 契约，以及共享规则的 ucode↔shell 一致性 |
| `proxy` | Admin 反向代理：请求体上限、头部改写与 SSE |
| `runtime` | 后端行为：路径规范化、id 文法、JSON、缓存、`/proc`、终端偏移量 |
| `packaging` | 安装清单与源码树、依赖、i18n 接线 |
| `i18n` | 模板 ↔ 目录一致性、po2lmo 的丢弃规则、LuCI 语言代码 |
| `security` | 无提交的凭据、无 WAN 绑定、变更类操作仅 POST、ACL 范围、无 WebSocket 服务器 |
| `term` | 控制台快速通道：Cookie/ACL/CSRF/Origin、会话名文法、输入编码、裁剪的 inode |

`scripts/smoke.sh` 刻意不在 `test.sh` 里：它需要 Docker 和发行版 rootfs，由 CI 作为独立任务
运行——解开官方 rootfs、在真正的 procd 下启动、用该发行版自己的包管理器（24.10 用 `opkg`，
25.12 用 `apk`）安装构建出的包，再执行 `/etc/init.d/fcc status`。

shell 后端在 `set -u` 下运行，而 POSIX `sh` 只有一个被所有函数共享的全局作用域，所以每个
局部变量都带按函数区分的前缀（`_ug_v`、`_ou_off`），由 `tests/test_shell.sh` 强制执行。

### 发布

`VERSION`（上游版本，也是 *基本信息* 显示的版本）与 Makefile 里的 `PKG_RELEASE`（发布号）
合成软件包的版本，这一个字符串同时用作文件名、tag 和 Release 名；`scripts/version.sh` 是
唯一合成它的地方，不需要手动打 tag。推送到 `main` 会跑静态检查，用 24.10 和 25.12 的
x86_64 SDK 各构建一次并各跑一次安装冒烟测试，全部通过才发布，tag 由 workflow 创建。要发
下一版，递增 `VERSION` 的最后一段就够了（2.0.1 → 2.0.2 … → 2.0.9 → 2.1.0），
`PKG_RELEASE` 保持为 1，因此不会出现 r2、r3 之类的发布号；同一个版本再次发布是替换而不是
新增，PR 永远不触发发布。

产物只有本软件包：`luci-app-fcc_<version>-r<release>_all.ipk`、
`luci-app-fcc-<version>-r<release>.apk` 和 `SHA256SUMS`。软件包是 `PKGARCH:=all`（纯 ucode、
JavaScript 和 shell），x86_64 SDK 产出的文件在 ARM、MIPS 和 x86 上同样可装。运行时按需
联网安装，所以 Release 里没有预构建的运行时压缩包。

---

## 已知限制

* **终端没有 WebSocket 传输**——见上文；这是"不引入额外运行时"和"不运行常驻守护进程"两条
  约束的结果。热路径已改走专用 CGI，敲键回声降到几十毫秒；全屏 TUI 重绘仍比走 socket 慢。
* **`hermes` 没有版本探测**：`hermes --version` 不会结束，界面把版本报告为未知，而不是让
  状态刷新卡住。
* **Agent 版本是探测得来的**：以 5 秒超时从底层 CLI 读取并缓存 60 秒；CLI 改了输出格式的
  Agent 会显示一个陌生的字符串。
* **终端和安装器都需要 `tmux`**：缺少时终端报告依赖缺失、安装在开始前就被拒绝。
* **六个 Agent 需要 `bash`**：安装前会自动补齐，只有补不上时安装才在下载前被拒绝。
* **Cline 在 OpenWrt 上来自非官方 musl 构建**：本包从 cline-build 的 release 下载并核对
  sha256；CPU 不是 x86_64 / aarch64 时仍然装不了，诊断标为 WARN，安装时跳过。
* **安装整个注册表是全有或全无**：一个 Agent 装不上就全部回滚；此时用下拉框逐个安装。
* **更新必须先写完新运行时才能丢弃旧的**：剩余空间预检按一份运行时计算，而不是零。

---

## 许可证

GPL-3.0。见 [LICENSE](LICENSE)。
