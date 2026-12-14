# Paseo 从 0.15.4 升级到 0.21.3

## 升级说明

2026-12-14 检查上游 [`getpaseo/paseo`](https://github.com/getpaseo/paseo/releases/tag/v0.21.3)，最新稳定版为 `0.21.3`。官方 `Paseo-0.21.3-amd64.deb` 的 SHA-256 为 `df02c847b02933def1ab1d8154256cad0865a3a505bbabfe7b26ee5916530ae8`（Guix base32 `1s0aacb5kvi6ggzapfq5lnina25ddhjm908xmgqxwcr9n13wh0nz`），与 GitHub Release asset digest 一致。`.deb` 内部布局、Electron 启动脚本（`unshare`/`findmnt`）、CLI 与原生插件（`node-pty`、`msgpackr-extract`、`sherpa-onnx`）路径与既有 Guix 打包逻辑一致，无需修改构建阶段。

相对 `0.15.4` 的主要上游变化与本仓库适配：

- **Antigravity 切到 ACP（`v0.16.2+`）**：内置 `antigravity-provider` 改走 `agy acp`，并在配置覆盖 `command` 时要求保留 `acp` 参数；同时支持手动刷新配额（`agy -p /usage --output-format json`）以及 **Full access**（默认）、**Default**、**Accept edits**、**Auto**、**Plan** 权限模式。本仓库同步调整：
  - `src/python/uraj/paseo/service.py` 生成的 `agents.providers.antigravity.command` 改为 `[~/.guix-home/profile/bin/paseo-antigravity-host, "acp"]`。
  - `src/python/uraj/paseo/broker.py` 将 `antigravity` 的 `["-p", "/usage", "--output-format", "json"]` 纳入可并发 probe（保留既有 `["models"]`）。
  - 更新 [daemon-guide](daemon-guide.md) 与 [broker-guide](broker-guide.md)。
- **Relay 与本地凭据安全收紧（`v0.19.0` / `v0.21.0`）**：`v0.19.0` 起 relay 默认要求 protected E2EE（低于 `0.13.0` 的旧客户端无法经 relay 连接）；`v0.21.0` 限制本地凭据认证仅用于直连 loopback 和本地 IPC。
- **既有兼容保持不变**：`codex`/`claude`/`pi`/`opencode` 的 `command` 覆盖、`extends`、`PASEO_AGENT_ID`/`PASEO_AGENT_CWD`、`paseo daemon run` 以及 `~/.paseo/projects/workspaces.json`（供 branch GC 使用）均保持兼容。

部署前先结束活跃会话、停止 `paseo` 与桌面应用，备份 `~/.paseo` 与 `~/.config/Paseo/desktop-settings.json`；更新 Home 与系统服务（如需）后重启 `paseo-broker` 与 `paseo`。

## 验证记录

基于锁定 channel（`env/guix/channels-lock.scm`）：

- 独立包构建：`guix time-machine -C env/guix/channels-lock.scm -- build -L src/guix -L src/guile -e '(@ (uraj packages llm) paseo)'` 通过，产物 `/gnu/store/wdn37dbpagdiabxjbkdn816ccma5ify7-paseo-0.21.3`。
- 服务与 profile 构建：`guix time-machine -C env/guix/channels-lock.scm -- build -L src/guix -L src/guile -f test/guix/uraj/services/paseo-sandbox.scm` 通过（包含 `paseo-daemon-profile`、`paseo-service`、`supervisor`、`paseo-sandbox`）。
- Guile 服务测试：`test/guix/uraj/services/paseo.scm` 25/25 通过。
- Python 单元测试：`paseo-service.py`（24/24）、`paseo-broker.py`（32/32）、`paseo-branch-gc.py`（20/20）、`paseo-broker-askpass.py`（3/3）全部通过。
- 真实容器集成测试：`paseo-container.py` 全部通过（容器内 broker 客户端连通且隐藏私有文件、真实 Paseo `0.21.3` daemon 健康检查、terminal worker 使用复制的 `node-pty` 执行 shell 命令、独立 SSH agent 连通）。
- Antigravity ACP 联调（临时 HOME + 真实 broker + 真实 Paseo `0.21.3` daemon + 模拟 `agy`）：`paseo provider diagnostic antigravity --json` 正确读取覆盖命令 `paseo-antigravity-host acp`，经 broker 执行 `--version` 返回 `1.5.30` 并尝试建立 ACP 连接。

未覆盖项：真实登录后的各 provider 对话轮次（含真实 `agy acp` 模型列举与 `/usage` 刷新）、桌面 GUI 渲染、手机端 relay 配对及主机部署切换。
