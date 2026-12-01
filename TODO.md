# DevOpsToolkit TODO

> 更新日期：2026-11-26
>
> 本文件只记录尚未完成、可以独立验收的事项，以及每次发布必须重跑的清单。完成项和完整证据
> 保留在 [`archive/progress/`](archive/progress/)；静态检查、真实 VM、发布、安装/回滚和生产使用
> 是不同门槛，不能互相替代。

## 当前基线

- 最新正式 Release 为 `v0.1.12`，来源提交是
  `9ef2afacadc60057d00df0be37ceb1cc72f530cb`；截至 2026-11-26，远端 `main`
  也指向该提交。`v0.1.8` 的 Release 曾取消但标签已占用；`v0.1.2`–`v0.1.12`
  均已占用且不得复用。
- `v0.1.11` 仍是保留的不可变签名版本：普通用户安装通过，Linux `--system`
  在切换 `current` 前安全中止。`v0.1.12` 修复可信 venv 链接判断并重新发布，
  没有覆盖 `v0.1.11`。
- Python 3.12–3.14、隔离 `ansible-core 2.21.4` runtime 及包内锁定 collections 的安装控制端迁移
  已正式发布；`v0.1.10` 补齐 `current/bin/*` 包装入口，`v0.1.12` 又补齐 Linux
  系统安装对可信 venv 链接的处理。
- 唯一受支持的环境配置实现仍是 `ansible/`，受支持入口是 `bin/` 与 `install.sh`。
  `AcmeConfig/` 是实验组件，不进入主线 Release。
- `v0.1.12` 已带入 uv `0.13.7`、NVM `v0.41.0`
  （commit `4e8758a801eea9479b32a904f31093e410ddaba4`）、Node `24.22.2` 和
  Go `1.27.3`。2026-11-11 的依赖审计在声明覆盖的 17 个目标中完成全部查询，结果为
  0 匹配、0 未完成；范围不包含 collections、预编译二进制、apt/Homebrew、二进制 SBOM
  和未登记的传递依赖，不能外推为全面安全。
  检查与产物口径见[依赖审计与 runtime 物料清单](docs/DEPENDENCY_AUDIT.md)。
- 2026-11-26 对已安装 `v0.1.12` 的一个 Linux ARM64 CPython 3.12 runtime 补做真实
  物料审计：26 个目标、2 个受影响、0 个未完成；受影响项为 Go 标准库 `1.27.3` 与
  runtime pip `24.0`。初次错误标签展示已在复核时纠正，不改变该计数和坐标。
- 当前未发布候选的默认 Go 已是 `1.27.4`，安装器已固定 pip `26.3` universal wheel
  和 SHA256；两个精确坐标的当前 OSV 查询均为 0 匹配。候选尚未发布，不能视为
  `v0.1.12` 已完成的修复。
- 发布前在精确来源提交 `9ef2afacadc60057d00df0be37ceb1cc72f530cb` 上通过 Ubuntu
  22.04/24.04 ARM64 源码 VM 门禁；报告 SHA256 为
  `cd8274b4660913fad500389690afae64daad02c7f2094431c31aa0bd1ef0393e`。
- `v0.1.12` 已在 Ubuntu 24.04 ARM64 上完成普通用户升级、全新普通用户安装、系统安装及
  三种场景的重复安装；三者均核对为 3,728 个文件，系统 launcher 可由普通用户执行，
  `doctor --no-network` 的非网络项通过。
- 2026-11-26 又在 Ubuntu 24.04 ARM64 Multipass 真实 VM 上，使用固定 `v0.1.12`
  安装器和官方签名资产完成普通用户 `v0.1.11` 安装到 `v0.1.12` 升级、重复安装、
  手工回滚/前滚、全新系统安装及普通用户系统 launcher/`doctor --no-network` 检查；
  重复安装保持 release/runtime 的 inode 和 mtime 不变。已安装包的 user-only Git + uv
  子集首次 `changed=11`，第二次 `changed=0`、`unreachable=0`、`failed=0`，
  uv 为 `0.13.7` aarch64。该证据关闭本轮 `v0.1.12` 普通用户链路的回滚/前滚缺口。
- 2026-11-26 在原生 x86_64 Ubuntu 24.04 Docker 严格隔离容器（不是 VM）中，使用
  `v0.1.12` 精确来源 SHA 的安装器和官方签名资产完成普通用户升级、重复安装、手工
  回滚/前滚、全新系统安装及本地 launcher/doctor 检查；已安装包的 user-only Git + uv
  子集首次 `changed=11`，第二次 `changed=0`、`unreachable=0`、`failed=0`。

## 未完成事项

### 未发布候选安全修复

- [ ] 将默认 Go `1.27.4`、安装器 pip `26.3` 及对应摘要纳入后续经过授权和签名的正式发布；
      发布前核对实际进入产物的固定值，不能只用源码更新或单次 OSV 零匹配作为发布证据。
- [ ] 对该精确候选 SHA 重跑完整门禁和必要平台验收；当前 ARM64 结果仅是已安装
      `v0.1.12` 包通过版本 override 的 Go `1.27.3`→`1.27.4` patch 测试，不能授予
      候选发布资格。
- [ ] 完成真实复杂的 goenv v2 迁移验收。现有 patch 测试只证明版本切换、二次
      `changed=0`、旧 `1.27.3`、用户“禁用工具”策略和旧目录 sentinel 保留。

### 真实环境验收

Ubuntu 22.04/24.04 ARM64 一次性真实 VM 已覆盖“APT 报告成功但命令缺失”这一限定失败路径：
两者均得到退出码 2，并确认 APT 报告成功、命令缺失守卫命中、未进入 `user_profile`、HOME 普通
文件哈希不变，测试后已恢复 zsh。该证据不覆盖其他 APT 故障。

- [ ] 补齐完整的 amd64 虚拟机/平台验收；现有 x86_64 Docker 容器只证明其严格隔离环境中的
      签名安装生命周期，不能替代真实 VM。
- [ ] 在 x86_64 真实环境补齐其余用户组件组合及 Node/Go 复杂旧配置迁移验证。当前容器证据
      只覆盖已安装包的 Git + uv 子集；aarch64 历史组件证据不能替代 x86_64。
- [ ] 记录 macOS `sudo --system` 安装后普通用户解析 launcher 链接的真实结果。
- [ ] 在真实 WSL2 Ubuntu 24.04 上验收安装器与 Playbook 的平台预检、首次及重复运行；
      模拟内核标记不能替代真实启动证据。
- [ ] 从 `v0.1.12` 已安装签名包执行完整交互 Playbook 和全系统 bootstrap，而不是只运行
      版本、capabilities、launcher、`doctor` 检查及 Git + uv 子集；不得用签名安装成功
      或该子集替代完整目标环境配置验收。

### GitHub 发布保护负例

- [ ] 在隔离测试目标和另行取得的操作授权下，验证 `v*` 标签更新/删除被拒绝、
      Release 资产不可替换、非 `v*` 来源不能进入 `release` Environment，以及管理员不能绕过审批。
      禁止用真实 `v0.1.12` 资产做破坏性测试。

### ACME（暂缓）

- [ ] 恢复推进时，以受控域名完成真实 CA 首次签发、DNS/webroot 挑战、模拟续期、真实
      DNS provider 日志审计、Ubuntu 22.04 回归和真实消费者恢复。自签或离线测试不能替代。
- [ ] 上述真实环境门槛完成后，再评估将 `AcmeConfig/` 迁入受保护的独立仓库与签名 Release。

真实 CA 签发和独立仓库迁移按现决定暂缓，不阻塞主线开发与发布；迁移未执行，
组件仍不得宣称生产就绪。边界与未来执行顺序见 [ACME 维护边界](docs/ACME_BOUNDARY.md)。

## 每次发布清单

- [ ] 候选代码已合并；工作树干净，tag 将指向待发布的精确 `main` 来源 SHA，并已取得明确发布授权。
- [ ] 同一 tag SHA 的 quality、Python 3.12、Python 3.14 及完整静态门禁通过；其他 push/PR
      运行不能替代 Release workflow 内的同 SHA 门禁。
- [ ] 针对该精确 SHA 在隔离主机运行 Ubuntu 22.04/24.04 一次性 VM 验收，覆盖首次收敛、
      二次 `changed=0`、SSH/UFW/Docker/Nginx、故障恢复和清理；报告在 8 天内，原件与 SHA256 可核对。
      本轮 SSH 双栈候选还必须单独覆盖 IPv4、IPv6 的监听与登录、端口迁移和失败恢复，未通过时
      禁止进入 tag 和 Release 审批。
- [ ] collections 中间产物 `retention-days` 为 `8`，审批时仍未过期；过期后不得绕过审批窗口继续发布。
- [ ] 核对目标 SHA 中实际进入产物的依赖 pin 和本次依赖安全结论，确认不是仅有源码更新；
      运行 `python3 scripts/dependency-audit.py --check-security --output dependency-audit.md`，
      并保留报告。退出码非零可能表示发现漏洞、固定值不一致或任一 OSV 查询未完成；退出 0
      也只表示当前声明覆盖范围完成且未匹配，不代表全面安全。
- [ ] 执行 `git fetch --tags origin` 并检查目标版本不存在；使用新授权且未占用的版本号，
      禁止复用 `v0.1.2`–`v0.1.12` 或任何历史 tag。
- [ ] 受保护的 `release` Environment 审批人核对 tag SHA、来源 SHA、当次 VM 报告原件及摘要；
      缺证据、证据过期或失败时拒绝发布，不能强制绕过。
- [ ] 发布后核对三个资产、Sigstore 身份、source commit 说明和包内 `VERSION`，并逐项完成
      当次安装、同版本重复安装、从上一支持版本升级、回滚后再前滚，以及本次支持的每个
      必要平台/架构验收；这些结果不能替代发布前的精确 SHA VM 门禁，也不能用其它版本
      或笼统的“安装矩阵”证据替代。

完整命令和审批操作见 [发布流程](docs/RELEASING.md)，供应链边界见
[发布供应链安全](docs/SUPPLY_CHAIN_SECURITY.md)，跨平台单报告门禁与可选双架构矩阵边界见
[跨平台 VM 与正式 Release 验收](docs/PLATFORM_ACCEPTANCE.md)。

## 已归档的关键证据

以下证据只证明其记录的精确范围，不关闭上面仍未执行的平台、保护负例或真实 CA 门槛：

- `v0.1.12` 精确来源 SHA
  `9ef2afacadc60057d00df0be37ceb1cc72f530cb` 的签名发布、双 Ubuntu ARM64 源码 VM
  门禁（报告摘要 `cd8274b4660913fad500389690afae64daad02c7f2094431c31aa0bd1ef0393e`）、
  三种 ARM64 安装/重复安装和 `v0.1.11` 安全中止记录见
  [`archive/progress/2026-11-11-v012-release-install.md`](archive/progress/2026-11-11-v012-release-install.md)。
- 2026-11-26 x86_64 Ubuntu 24.04 Docker 严格隔离容器中的精确 SHA 安装生命周期、回滚/前滚
  及 Git + uv 子集见
  [`archive/progress/2026-11-26-v012-amd64-container.md`](archive/progress/2026-11-26-v012-amd64-container.md)。
- 2026-11-26 Ubuntu 24.04 ARM64 Multipass 真实 VM 中的正式签名安装生命周期、普通用户
  回滚/前滚及 Git + uv 子集见
  [`archive/progress/2026-11-26-v012-arm64-vm.md`](archive/progress/2026-11-26-v012-arm64-vm.md)。
- `v0.1.12` ARM64 runtime 的 26/2/0 审计、当前未发布 Go/pip 修复坐标及 ARM64
  Go patch 限定测试见
  [`archive/progress/2026-11-26-v012-runtime-security-and-go-patch.md`](archive/progress/2026-11-26-v012-runtime-security-and-go-patch.md)。
- `v0.1.10` 正式资产的安装、升级、回滚/前滚、runtime 缺失负例及清理见
  [`archive/progress/2026-09-27-v010-release-install.md`](archive/progress/2026-09-27-v010-release-install.md)。
- 已安装 runtime 的断网复用见
  [`archive/progress/2026-09-27-v010-offline-runtime.md`](archive/progress/2026-09-27-v010-offline-runtime.md)。
- GitHub 控制面的首次只读审计和正向发布门禁见
  [`archive/progress/2026-09-24-release-gate-manual-vm.md`](archive/progress/2026-09-24-release-gate-manual-vm.md)。
- ACME 的本地实现、权限检查及自签/离线 VM 证据见
  [`archive/progress/2026-09-24-acme-p0-1-log-mode-vm.md`](archive/progress/2026-09-24-acme-p0-1-log-mode-vm.md)。
- `v0.1.9` 的原始日志缺口及其边界见
  [`archive/progress/2026-09-27-v019-release-install.md`](archive/progress/2026-09-27-v019-release-install.md)；
  `v0.1.10` 的完整原件已补足该次安装/回滚交付缺口，但不替代未来候选的验收。

## 完成规则

- 每个事项必须有可重复命令、精确 Git SHA、测试环境和结果证据。
- 安全门槛失败必须 fail closed；不得为了发布而放宽 host key、签名、checksum、权限或 root/user 边界。
- 完成项从本文件移出，必要历史证据保留在 `archive/progress/`。
