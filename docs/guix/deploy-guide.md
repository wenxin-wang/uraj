# 用 guix deploy 远程更新

共享的 `base-os` 创建 `guix-deploy` 用户，桌面和服务器都继承它。
该账户没有密码登录、没有 wheel 附加组，SSH 复用 wenxin 的公钥，
并通过 authorized_keys 的 `restrict` 禁用 PTY、转发和用户 rc。
它仍需要正常 shell，以运行 SSH 远程命令。

sudoers 仅允许 root 执行系统 profile 的 `guix repl -t machine`，
以及路径匹配 store 内 Guile 的 `guile --no-auto-compile ...`。
这些是锁定 Guix 的部署协议所需入口，不能只允许 `system reconfigure`。
这只是命令入口白名单：解释器能执行任意 root 代码，部署者仍是等同
root 的可信管理员。它不是“只能部署”的安全隔离；不要把这个密钥
交给不可信用户。升级 Guix 后如调用形式改变，应重新审阅规则。

## 命令速查

部署命令以这里为准，其他文档直接链到本节。`uraj-*` 由 Home 安装，经 maak
调用 `guix time-machine -C env/guix/channels-lock.scm -- ...`，即始终使用
锁定的 Guix。

| 场景 | 命令 |
|---|---|
| 从开发机远程部署 storie 或 hypie（不加 sudo） | `uraj-deploy storie`、`uraj-deploy hypie`；目标后的参数传给 `guix deploy`，例如 `uraj-deploy storie --dry-run` |
| 部署某个工作树里的声明 | `uraj-deploy /path/to/worktree/env/guix/os/deploy/<主机>.scm` |
| 在本机重配 System（sudo 由脚本调用） | `uraj-system-reconfigure [配置文件] [guix 参数]`，缺省配置是 `env/guix/os/$(hostname).scm` |
| 在本机重配 Home（不加 sudo） | `uraj-home-reconfigure [配置文件] [guix 参数]`，见 [Home-only deployment](home-only-deploy-guide.md) |
| 回滚远程部署 | `uraj-deploy <主机> --roll-back` |

没有安装 `uraj-*`（例如首次启用，或 Home 尚未部署）时，在仓库根目录用
下面的完整形式；`<主机>` 是 `env/guix/os/<主机>.scm`，`TO_ISO` 必须未设置：

```sh
# System，在目标机本机，需要 sudo
umask 022
unset TO_ISO
sudo -E guix time-machine -C env/guix/channels-lock.scm -- \
  system reconfigure -L src/guix -L src/guile env/guix/os/<主机>.scm

# 远程部署，在开发机，不加 sudo（先预演再部署）
guix time-machine -C env/guix/channels-lock.scm -- \
  deploy -L src/guix -L src/guile --dry-run env/guix/os/deploy/<主机>.scm
guix time-machine -C env/guix/channels-lock.scm -- \
  deploy -L src/guix -L src/guile env/guix/os/deploy/<主机>.scm

# Home，在目标机本机，不加 sudo
OS_DEPLOY_TARGET=home guix time-machine -C env/guix/channels-lock.scm -- \
  home reconfigure -L src/guix -L src/guile env/guix/os/<主机>.scm
```

root 执行 System 激活时使用 `umask 022`。私有部署日志可另用 `0700` 目录和
`0600` 文件保护；不能让 `077` 继承到系统激活，否则复制出来的 `/etc/hosts` 和
系统 SSH 公钥文件会失去普通用户的读取权限，公钥认证也会失败。应用服务以普通
用户运行时使用 `077` 则是另一回事。

`OS_DEPLOY_TARGET=home` 只写在这条命令前，不要在 shell 里 export：之后的
System 部署必须按默认的 `system` 目标求值。在项目的 direnv 环境里
`GUILE_LOAD_PATH` 已含 `src/guix` 和 `src/guile`，`-L` 可省略，`uraj-*`
即如此。`maak -f env/guix/os/maak.scm -- system-reconfigure -- <配置> ...`
是 `uraj-system-reconfigure` 的底层形式，用 `--` 分隔任务参数，避免选项被
maak 解析。

### storie

`uraj-deploy storie`。求值或远程部署前，先在所用的 uraj worktree 根目录同步 pylon 子模块（`git submodule update --init -- env/guix/channels/pylon`），因为 `storie.scm` 通过 `src/guix/pylon/services/` 引用子模块锁定的微信服务定义。部署声明 `env/guix/os/deploy/storie.scm` 固定 storie 的
Ed25519 主机公钥，使用端口 23333、`guix-deploy` 账户和开发机
`$HOME/.ssh/simple` 私钥；`build-locally? #t`，系统在开发机构建，SSH 传输并
激活，不需要在 storie 上 reconfigure；`authorize? #t` 允许远端导入开发机
签名的 store 产物。

storie 还声明普通用户 `yy`，主目录为 `/home/yy`，属于 `users` 组，并配置
rootless Podman 所需的 `subuid`/`subgid` 范围。首次使用前由管理员执行
`sudo passwd yy` 设置密码；SSH 公钥由用户放在 `~/.ssh/authorized_keys`。
`yy` 的 Guix Home 由用户自行管理，以 `yy` 登录后执行
`guix home reconfigure /path/to/home.scm`。系统内嵌的 Home 仍属于
`wenxin`，因此 `yy` 应使用自己的 Home 配置文件。

除 `wenxin` 的 v1 `paseo`（`0.0.0.0:6767`）外，storie 由系统 Shepherd 以
`yy:users`（无附加组）运行 pylon 的 v2 入口（见 `(uraj services pylon)`，
Live ISO 不包含这些服务），替代旧的 `paseo-yy`：

- `paseo-host-v2`（常驻）：准备 `0700` 的 `/run/pylon/<uid>`，调用
  `/home/yy/.local/state/pylon/profiles/box-host/bin/pylon paseo-host --listen 127.0.0.1:6768 run`
  （固定监听回环 `127.0.0.1:6768` 以避开 `wenxin` 的 `0.0.0.0:6767`，`/home/yy/.config/pylon/host.toml`
  的 `[paseo].host` 须指向同一地址）；日志写往 `/var/log/pylon/paseo-host-v2.log`
  （由 `log-readers` 组读取，`yy` 不在该组，排查时由管理员查看）。
- `pylon-boxes-autostart`（一次性）：准备 `/run/pylon/<uid>`，等待 `paseo-host-v2` 与
  `cgroups2-fs-owner` 就绪，执行 `pylon box autostart`，按 `/home/yy/.config/pylon/host.toml`
  的 `[boxes].autostart` 开机恢复盒子；日志写往 `/var/log/pylon/boxes-autostart.log`。
- `pylon-agent-connect`（常驻）：独立准备 `/run/pylon/2011`，启动时核对 `yy` 的
  UID 为 `2011`、主组为 `users`、主目录为 `/home/yy`，只为 `daily` 监听微信收发。
  绑定文件留在 `/home/yy/.config/pylon/agent-connect/`。盒子自启不等它就绪。

storie 当前不启用 `pylon-host-ssh` 和 `pylon-auto-update`。部署前先用 `id yy`
核对 UID 为 `2011`、主组为 `users`，准备好 `/home/yy/.local/state/pylon/profiles/box-host`
（及盒内 `box-guest`）、`/home/yy/.local/state/pylon/paseo-host/config.json` 与
`/home/yy/.config/pylon/host.toml`。同一微信账号只留一个收件进程，部署前完成扫码绑定；
缺少绑定导致服务连续失败停用后，补齐绑定并执行 `sudo herd enable pylon-agent-connect`
和 `sudo herd start pylon-agent-connect`。管理员通过
`sudo herd status/stop/start paseo-host-v2`、`sudo herd status/stop/start pylon-agent-connect`
管理常驻服务；日常启停盒子直接以 `yy` 执行 `pylon box start/stop daily`。storie 与下文
lappie 的 v2 服务均按
[pylon 环境组合约定](https://github.com/wenxin-wang/pylon/blob/main/docs/resources/guix-environment-composition.md#跨主机的服务归属)
由系统 Shepherd 以目标普通用户托管；随桌面会话起停的服务留在 Home Shepherd。

### hypie

`uraj-deploy hypie`。部署声明 `env/guix/os/deploy/hypie.scm` 同样固定主机
公钥、端口 23333、`guix-deploy` 账户，`build-locally? #t`。与 storie 的差别：
没有 `identity`，使用 SSH agent 里已在 hypie 授权的密钥；`authorize? #f`，
不向 hypie 导入开发机的签名公钥，所以执行部署的机器的签名公钥必须事先被
hypie 信任。hypie 的系统配置已信任 lappie 和 storie 的签名公钥；换别的机器
部署前，先把它的公钥加进 hypie 的配置。首次部署在 hypie 本机协调，用它自己的
daemon 和 store。

### lappie

lappie 没有远程部署声明。在本机重配 System 或从 `lappie.scm` 重配 Home 前，
先在所用的 uraj 工作树根目录同步 pylon 子模块。首次检出和子模块版本变化后都要执行。

```sh
git submodule update --init -- env/guix/channels/pylon
```

系统配置通过 `src/guix/pylon/services/` 下的符号链接加载子模块中锁定的
SSH 和微信服务定义。先用 `id wenxin` 核对 UID 为 `1000`、主组为 `users`，再按下文准备
profile，最后在该工作树根目录执行 `uraj-system-reconfigure env/guix/os/lappie.scm`。

除内嵌桌面 Home 管理的 v1 `paseo`（`127.0.0.1:6767`）外，lappie 还由系统 Shepherd
以 `wenxin:users` 运行 pylon 的 v2 入口（见 `(uraj services pylon)`，Live ISO
不包含这五项服务）：

- `paseo-host-v2`（常驻）：准备 `0700` 的 `/run/pylon/<uid>`，再调用
  `~/.local/state/pylon/profiles/box-host/bin/pylon paseo-host --listen 127.0.0.1:6768 run`
  （固定监听 `127.0.0.1:6768` 以与桌面 v1 并存，`~/.config/pylon/host.toml` 的
  `[paseo].host` 须指向同一地址）；日志写往 `/var/log/pylon/paseo-host-v2.log`
  （`log-readers` 组可直接读取）。
- `pylon-host-ssh`（常驻）：系统 Shepherd 监听 `/run/pylon-host-ssh-1000/host.sock`，
  每次连接以 `wenxin:users` 和该账号的附加组执行 `pylon box ssh-session`。
  服务不开放 TCP 端口。用 `sudo herd status pylon-host-ssh` 核对监听状态，
  用 `stat -c '%U %a' /run/pylon-host-ssh-1000/host.sock` 核对输出为 `wenxin 600`。
  服务启动时读取附加组。组成员变化后，先安排好现有连接的中断，再执行
  `sudo herd restart pylon-host-ssh`，否则新连接仍会沿用旧组。获准登录后在盒内用
  `ssh pylon-host id` 对照宿主的 `id wenxin`。
  特权盒子仍须人在盒外单独授权，授权后可读写该账号的文件并管理其他盒子。
  授权、登录验证和撤权见 [pylon 登录手册](https://github.com/wenxin-wang/pylon/blob/main/docs/boxes/host-ssh-guide.md)。
- `pylon-agent-connect`（常驻）：独立准备 `/run/pylon/1000`，只为 `dev` 监听微信收发。
  盒子自启不等它就绪。绑定文件留在宿主的 `~/.config/pylon/agent-connect/`。
  系统切换后用 `sudo herd status pylon-agent-connect` 核对服务正在运行且只列出
  `--box=dev`。修改监听清单或切换 `box-host` 后，须用
  `sudo herd restart pylon-agent-connect` 加载新配置。只改监听清单不会授予盒子权限。
- `pylon-boxes-autostart`（一次性）：等待 `paseo-host-v2`、`cgroups2-fs-owner` 和
  `pylon-host-ssh` 就绪，确保开盒时已有登录 socket。
  `pylon-host-ssh` 启动失败会阻止所有盒子自启。
  启动时带 `cgroup`、`video`、`log-readers` 附加组，且 `PATH` 将 `/run/privileged/bin`
  置于 `/run/current-system/profile/bin` 之前，执行 `pylon box autostart`，按
  `~/.config/pylon/host.toml` 的 `[boxes].autostart` 开机恢复盒子；日志写往
  `/var/log/pylon/boxes-autostart.log`。
- `pylon-auto-update`（常驻，依赖 `user-processes`、`networking` 和
  `guix-home-wenxin`）：执行
  `~/.local/state/pylon/profiles/box-host/bin/pylon auto-update run`，每 5 分钟更新
  `~/.local/share/pylon/main` 受管检出并同步 agent-policy；不读写 `~/src/pylon`，不重建
  或切换 profile，也不重启服务。启动后先等待 `pylon-boxes-autostart` 尝试结束（最长
  5 分钟），避免与开机盒子启动争锁，自启失败也会继续更新；停机时给受保护的 Git 写入
  留出 540 秒宽限，避免 SIGKILL 留下 Git 锁。定时同步策略需要在
  `~/.config/pylon/host.toml` 配置 `[github_app]`，让 `wenxin` 能读取 App 私钥，
  并确保 App 可读策略仓库。缺少配置时，公开的 pylon 检出仍可更新，策略保留旧版。
  见 [pylon 更新策略用的 GitHub 身份](https://github.com/wenxin-wang/pylon/blob/main/docs/skills.md#更新策略用的-github-身份)。
  日志写往 `/var/log/pylon/auto-update.log`。

系统构建不打包 pylon 的宿/盒双 profile；部署前须按
[pylon boxes 文档](https://github.com/wenxin-wang/pylon/blob/main/docs/boxes.md#无桌面登录时启动)
安装 `~/.local/state/pylon/profiles/box-host`（及盒内 `box-guest`）并准备
`~/.local/state/pylon/paseo-host/config.json`。按 pylon 的 `env/guix/manifests/box-host.scm`
构建完整 profile，确保包含 OpenSSH 服务端和密钥工具，再核对以下子命令。

```sh
~/.local/state/pylon/profiles/box-host/bin/pylon auto-update --help
~/.local/state/pylon/profiles/box-host/bin/pylon box ssh-session --help
~/.local/state/pylon/profiles/box-host/bin/pylon agent-connect serve --help
```

首次启用微信前，按 [pylon 接入手册](https://github.com/wenxin-wang/pylon/blob/main/docs/boxes/agent-connect-guide.md)
先更新共用策略的宿主和相关常驻进程，再单独授权 `dev`。系统切换前在宿主完成扫码绑定，
同一账号只留一个收件进程。缺少绑定时，服务会在连续失败后停用。补齐绑定后执行
`sudo herd enable pylon-agent-connect` 和 `sudo herd start pylon-agent-connect`。
等已有的 `dev` 空闲后按新策略重建，再用手机核对通知和引用追问。

切换 `box-host` 前先正常停盒。升级或重建该 profile 后须手动
`sudo herd restart pylon-auto-update`，让常驻进程加载新代码，
并用 `sudo herd status pylon-auto-update` 和日志确认。日常启停单个盒子直接以
`wenxin` 执行 `pylon box start/stop <盒子名>`，无须重跑系统服务；维护主机 daemon、
SSH 监听、微信收发和自动更新分别用 `sudo herd status/stop/start paseo-host-v2`、
`sudo herd status/stop/start pylon-host-ssh`、
`sudo herd status/stop/start pylon-agent-connect`、
`sudo herd status/stop/start pylon-auto-update`。

## 首次启用

将更新后的仓库同步到目标机，在目标机仓库根目录以 wenxin 执行一次
[命令速查](#命令速查)里的 System 完整形式，配置文件用该主机自己的
`env/guix/os/<主机>.scm`。这一步需要现有 sudo 密码；尚未创建的
guix-deploy 不能自举自己。

## 日常部署

在开发机仓库根目录执行，不加 sudo。`uraj-deploy` 经 maak 直接部署，不预演；
要预演就在目标后加 `--dry-run`。

传入配置文件路径时，从文件的真实路径向上查找最近的 `.envrc`，加载该目录的
direnv 环境，并使用其中的 `env/guix/os/maak.scm`。`uraj-system-reconfigure`
和 `uraj-home-reconfigure` 也支持这种方式；未传入配置文件时仍使用
`~/src/uraj`。环境须已通过 `direnv allow` 授权；找不到环境或加载失败时停止。

部署尚未合并的工作树时，在该工作树根目录执行以下命令。直接使用仓库
中的入口，无需先更新本机 Home；显式路径确保使用当前工作树的配置，
而不是 `uraj-deploy storie` 默认选择的 `~/src/uraj`：

```sh
direnv allow
./env/dotfiles/common/shell/.local/bin/uraj-deploy env/guix/os/deploy/storie.scm --dry-run
./env/dotfiles/common/shell/.local/bin/uraj-deploy env/guix/os/deploy/storie.scm
```

`uraj-home-reconfigure` 未传入配置文件时，若存在 `env/guix/os/$(hostname).scm`
则部署该机器配置中嵌入的 Home（见 [Home-only deployment](home-only-deploy-guide.md)），否则使用
`env/guix/os/home.scm`。

`uraj-system-reconfigure` 和 `uraj-home-reconfigure` 会将配置路径后的
额外参数原样传给 Guix，例如临时指定 substitute 源：

```sh
uraj-system-reconfigure env/guix/os/lappie.scm \
  --substitute-urls="https://mirror.sjtu.edu.cn/guix https://mirror.sjtu.edu.cn/guix-bordeaux https://bordeaux.guix.gnu.org https://substitutes.nonguix.org"
```

预演可能连接远端，不代表服务启动或重启验证已通过。

部署后用 wenxin 登录检查 `sudo herd status`；各服务的检查命令见各自的手册
（例如 [immich-guide](immich-guide.md)）。内核及 ZFS/it87 模块更新后安排重启。

## 回滚

```sh
uraj-deploy <主机> --roll-back
```

系统代回滚不恢复数据库、照片或 ZFS 数据。
