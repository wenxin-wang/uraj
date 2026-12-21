# sudo-tiers 进度

当前：第 1 步（讨论设计）。下一步要人定：回退到口令的 PAM 做法、`guix-deploy` 旁路、
特权执行器的形态，见 [README](README.md) 的待定项；第 2 步（盘点 sudo 用法）已完成。

1. 讨论设计：分级、审批通道、回退、特权执行器。进行中，见
   [step-1-handoff](step-1-handoff.md)。已定：两级；passkey + `arbiter` 静态页 +
   ntfy.sh；批准和拒绝都要签名。
2. ~~盘点 sudo 用法~~ 已完成（11/17），见
   [sudo-inventory-review](sudo-inventory-review-20261117.md)。结论：日常 sudo 约一半
   （`herd` 状态和启停）进免口令一级；签名一级最多的是 System 部署，其次是 agent
   某段任务里反复要的同一条命令，“一次批准管一段时间”值得做；读日志和 traj 记录
   改权限免 sudo。
3. ~~审批通道原型：passkey + Pages 静态页 + ntfy.sh~~ 11/17 在手机 Firefox 上
   验过登记、签名批准后执行和免签拒绝。签名拒绝已和 [Arbiter #6](https://github.com/wenxin-wang/arbiter/pull/6)
   在桌面 Firefox 上用虚拟通行密钥、本地模拟 ntfy 联调通过，仍待安卓真机验证。
   11/17 的其他结论是页面要传 `allowCredentials`，
   国内手机直连 ntfy.sh 和审批页可用，但 ntfy 在后台收不到消息，搁置。产物：
   `exp/sudo-tiers-approval_20261116/`（`approve.py`、`selftest.py`）；静态页在仓库
   `wenxin-wang/arbiter`（`https://arbiter.wenxinwang.me/`）；通知 topic 在
   `secrets/shared/sudo-tiers.yaml`；PR #109。
4. 分级落地：sudoers 和 PAM 配置进主机配置。
5. 和 contained-agent-v2 的特权执行器接上。
