# 跨平台 VM 与正式 Release 验收

本文定义 `amd64` 与 `arm64`、Ubuntu 22.04 与 24.04 的一次性 VM 验收入口。它补充
[Multipass 真实环境测试](MULTIPASS_TESTING.md)和[发布流程](RELEASING.md)，并规定机器可读报告的
当前门禁规则。

现有正式发布门禁仍接受一份通过的单架构 schema 2 报告。`verify-matrix` 是可选的同 SHA
双架构收证入口，只在本次任务明确要求两种架构时使用；本次文档迁移没有把既有单架构门禁升级为
双架构必需。
`v0.1.12` 的发布前 `main-vm.report` 是当时合同下的 schema 1 原件，保留作历史审计；当前
schema 2 校验器不会追溯接受它，也不会把旧报告补写成当时未观测的宿主/guest 字段。

真实验收必须在与目标架构相同的宿主上运行。脚本不调用 `multipass launch --arch`，也不从宿主
参数推断 guest 架构；宿主的 `uname -m`、每个 guest 的 `uname -m` 和 Release 验收中的
`dpkg --print-architecture` 都会进入报告。当前门禁要求宿主与 Ubuntu 22.04/24.04 两个 guest
归一化后的架构一致，因此不能在 amd64 宿主上生成报告后声称已经覆盖 arm64，反之亦然。

## Smoke 单架构校验与可选双架构矩阵

先在一个原生 amd64 宿主运行；另一台原生 arm64 宿主使用相同源码 SHA 再运行一次：

```bash
RELEASE_SHA="$(git rev-parse HEAD)"
test -z "$(git status --porcelain)" || exit 1

./tests/multipass-smoke.sh run --with-faults \
  --report "/tmp/devops-toolkit-smoke-amd64-${RELEASE_SHA}.txt"

python3 scripts/verify-vm-evidence.py verify-report \
  --report "/tmp/devops-toolkit-smoke-amd64-${RELEASE_SHA}.txt" \
  --sha "${RELEASE_SHA}" \
  --expected-arch amd64
```

arm64 宿主执行：

```bash
RELEASE_SHA="$(git rev-parse HEAD)"
test -z "$(git status --porcelain)" || exit 1

./tests/multipass-smoke.sh run --with-faults \
  --report "/tmp/devops-toolkit-smoke-arm64-${RELEASE_SHA}.txt"

python3 scripts/verify-vm-evidence.py verify-report \
  --report "/tmp/devops-toolkit-smoke-arm64-${RELEASE_SHA}.txt" \
  --sha "${RELEASE_SHA}" \
  --expected-arch arm64
```

两台宿主上的 SHA 必须相同。将两份原始报告收回同一受控位置后，仅在需要双架构收证时执行可选
组合校验：

```bash
python3 scripts/verify-vm-evidence.py verify-matrix \
  --amd64-report "/tmp/devops-toolkit-smoke-amd64-${RELEASE_SHA}.txt" \
  --arm64-report "/tmp/devops-toolkit-smoke-arm64-${RELEASE_SHA}.txt" \
  --sha "${RELEASE_SHA}"
```

`verify-matrix` 不会启动 VM，也不会合成缺失的平台证据。它分别要求每份报告满足同 SHA、
8 天内、`source_dirty=false`、Ansible `2.21.4`、Ubuntu `22.04,24.04`、故障注入、
实际清理和架构一致，然后才整体返回成功。

schema 2 报告至少包含：

```text
schema=2
host_system=Darwin|Linux
host_arch=arm64|aarch64|x86_64|amd64
ubuntu_images=22.04,24.04
instances=devops-toolkit-2204-test-...,devops-toolkit-2404-test-...
guest_architectures=devops-toolkit-2204-test-...=<guest uname -m>,devops-toolkit-2404-test-...=<guest uname -m>
test_faults=1
cleanup_status=passed
```

宿主和 guest 的架构别名会归一化：`x86_64` 与 `amd64` 等价，`aarch64` 与 `arm64`
等价。报告仍保留原始 `uname -m`，便于审计。`--max-age-days` 只能用 1–8 天，不能通过扩大
有效期绕过当前 8 天门禁。

### 当前入口契约

- 单架构证据必须调用 `verify-report --expected-arch amd64|arm64`。`--expected-arch`
  现在是必填参数，不再从宿主、文件名或报告内容猜测目标架构。
- 双架构证据使用 `verify-matrix --amd64-report ... --arm64-report ...`。矩阵命令从槽位推导
  期望架构，不接受额外的 `--expected-arch`，并验证两份报告使用同一个源码 SHA。
- `verify-report` 只校验一份报告；`verify-matrix` 只校验两份已经完成、可归属到不同原生宿主的
  报告，不会自行启动 VM 或生成缺失的一半证据。
- `--max-age-days` 的上限固定为 8。单报告和矩阵都执行相同的 origin、清理、故障覆盖、
  schema 2 架构证据和时效检查。

### schema 1 兼容边界

schema 1 报告仅用于归档和历史审计。报告读取函数仍可按 `key=value` 格式解析，便于人工查看，但
`verify-report`、`verify-matrix` 会明确拒绝它。原因是旧报告没有实际宿主/guest 架构字段，无法证明
对应平台。当前门禁不提供“忽略架构”或自动假定 `amd64` 的开关；需要当前发布证据时必须在对应宿主
重新运行 smoke，不能把历史报告升级成 schema 2 或手工补写未观测的字段。

## 文档迁移完成状态与剩余边界

`--expected-arch` 和 schema 2 的跨文档迁移已完成：

- [发布流程](RELEASING.md)的现行单架构示例已显式使用 `--expected-arch arm64`，并说明 AMD64
  宿主改为 `amd64`；同时给出可选的 `verify-matrix` 双报告示例，原有正式门禁没有升级为双架构必需。
- [Multipass 真实环境测试](MULTIPASS_TESTING.md)已删除固定的 Apple Silicon 假设，记录
  `host_system`、`host_arch` 和两个 guest 的实际 `uname -m`，并说明 schema 1 仅供历史归档。
- `README.md`、`TODO.md`、安装与供应链文档已链接本文和
  [依赖审计与 runtime 物料清单](DEPENDENCY_AUDIT.md)，发布清单仍保留安装、重复安装、升级、
  回滚/前滚、必要平台和签名审批门禁。
- `archive/progress/*.md` 中未带 `--expected-arch` 的命令仍按当时操作保存，是 schema 1 时代的
  不可执行归档；当前可执行命令以更新后的活跃发布文档和本文为准。
- `AGENTS.md` 与 `CLAUDE.md` 中的基本 smoke 命令不变；新增架构和报告规则集中链接到本文，避免
  复制出第二套规则。`.github/workflows/` 不加入重型 VM，发布验收仍由有权执行人手工运行。

`tests/test-vm-evidence.py` 和 `tests/test-multipass-report.sh` 已纳入现有静态验证入口。
`tests/multipass-release-acceptance.py` 及其测试属于尚未发布的候选源码，不属于 `v0.1.12`
签名包内容，也没有因本轮文档迁移自动成为正式发布门禁。

## 正式签名 Release 安装验收

`tests/multipass-release-acceptance.py` 只接受代码中固定的现有正式 tag：

- `v0.1.11`
- `v0.1.12`

每个 tag 同时固定 commit SHA 和 `install.sh` SHA256。安装器只从对应 tag 的官方
`raw.githubusercontent.com` 下载，下载后先核对 SHA256；安装 Release 包时仍由正式 `install.sh`
执行其内建的 SHA256 和 Sigstore/Cosign 身份校验。工具没有镜像基址、关闭签名或跳过校验参数，并在
guest 中清除可能覆盖官方下载基址的环境变量。

在干净、对应架构的原生宿主上执行：

```bash
RELEASE_SHA="9ef2afacadc60057d00df0be37ceb1cc72f530cb"
test "$(git rev-parse HEAD)" = "${RELEASE_SHA}" || exit 1
test -z "$(git status --porcelain)" || exit 1

python3 tests/multipass-release-acceptance.py run \
  --older-tag v0.1.11 \
  --newer-tag v0.1.12 \
  --progress \
  --report "/tmp/devops-toolkit-release-ubuntu-24.04-$(uname -m).txt"
```

如果 VM 需要访问宿主上的无认证 HTTP 代理，可追加 `--proxy`：

```bash
python3 tests/multipass-release-acceptance.py run \
  --older-tag v0.1.11 \
  --newer-tag v0.1.12 \
  --proxy http://192.168.252.1:7897 \
  --progress \
  --report "/tmp/devops-toolkit-release-ubuntu-24.04-$(uname -m).txt"
```

代理只写入本次专用 guest 的进程环境和 Ubuntu apt 配置，不修改宿主机或长期实例。工具只接受形如
`http://host[:port]` 的无认证地址，拒绝用户名、密码、路径、查询参数和非 HTTP 协议；报告只记录
`proxy_used=true|false`，不记录代理地址或任何认证信息。

工具只操作严格匹配
`devops-toolkit-release-2404-test-<14位时间>-<PID>` 的实例，结束时停止、删除、purge 并重新列出
Multipass 实例确认目标消失。默认失败也执行同一清理路径；清理失败会让报告变为不合格。

一次运行在 Ubuntu 24.04 一次性 guest 中覆盖：

- 创建新的非 root、不可 sudo 测试用户；
- `v0.1.11` 用户级 fresh 安装、同版本 repeat 安装、升级到 `v0.1.12`；
- 通过保留的不可变 release 目录原子切换回 `v0.1.11`，再经过重新验签的安装器前滚到 `v0.1.12`；
- 所有用户级安装后的 launcher、release 目录和 archive 状态断言都以测试用户身份执行。工具先以
  `sudo -H -u devops_accept` 降权，再由 `env` 明确设置该用户的 `HOME/USER/LOGNAME`，最后在已
  降权的 `sh -eu -c` 内首先执行 `cd "$HOME"`。命令不传 `sudo --chdir`/`-D`，避免与 Ubuntu
  guest 的 sudo 策略冲突，也不修改 sudoers；
- `v0.1.12` 系统级 fresh 安装与同版本 repeat 安装，检查 `/opt` 和 `/usr/local/bin` 的 root
  所有权后，以普通测试用户执行系统 launcher 和 `doctor --no-network --json`；报告中
  `controller_network` 必须明确为 `skipped by --no-network`，不能把跳过项视为网络通过；
- 实际执行签名包内的 `bin/user-only`，并分别记录首次和再次 recap 的
  `changed/unreachable/failed/skipped`；再次必须 `changed=0`、`unreachable=0`、`failed=0`；
- user-only 前后对固定观察范围 `/etc`、`/opt/devops-toolkit`、`/usr/local/bin`、`/root`、
  `/home/ubuntu` 生成包含类型、权限、所有者和普通文件内容的树摘要，并记录摘要前后值。报告使用
  `selected-persistent-outside-home` 和 `no-change-detected-in-selected-outside-home-paths`
  精确描述证据，不声称已经证明整个文件系统只有 HOME 写入；
- 记录两个正式 tag 的 commit、安装器 SHA256、Release archive 的 `.release-sha256`、宿主/guest
  架构、软件栈来源、各阶段结果和清理状态。`--progress` 只输出精简阶段与脱敏摘要，不记录代理地址。

2026-11-26 的限定验收使用独立受控验收脚本，而不是把候选
`tests/multipass-release-acceptance.py` 声称为 `v0.1.12` 自带工具：

- Ubuntu 24.04 ARM64 Multipass 真实 VM 使用 `v0.1.12` 精确来源 SHA 的固定安装器和官方签名
  资产，完成 `v0.1.11` 普通用户安装到 `v0.1.12` 升级、重复安装、手工回滚/前滚、全新系统
  安装、普通用户系统 launcher 与 `doctor --no-network` 检查；已安装包执行的 user-only
  Git + uv 子集首次 `changed=11`，第二次 `changed=0`、`unreachable=0`、`failed=0`；
  原件结果为 `passed-native-arm64-VM`。
- Ubuntu 24.04 x86_64 Docker 严格隔离容器（不是 VM）使用同一精确 SHA 和官方签名资产完成相同
  安装生命周期与限定 Git + uv 子集；原件结果为 `passed-native-amd64-container`。该结果不能
  替代完整 amd64 VM。

两份结果都只证明各自原件记录的范围。ARM64 真实 VM 证据关闭普通用户回滚/前滚旧缺口；它们不
证明候选工具已成为 `v0.1.12` 包内内容，不构成完整 smoke、完整交互 Playbook、全系统
bootstrap 或 Node/Go 复杂迁移，也不意味着双架构已经成为发布门禁的必需条件。只有由有权执行人
在干净工作树中按当次候选源码重新运行命令、生成对应架构的 schema 2 报告并完成清理，才能作为
该候选的发布证据；静态测试或已发布版本的事实不能替代下一次候选验收。

`v0.1.11` 的 Linux `--system` 安装存在已知的 root-owned venv 符号链接检查缺陷，会安全中止且
不切换 `current`，所以不能当作系统安装成功基线。本工具把它保留在用户级升级/回滚链中，系统
fresh/repeat 验收使用修复后的 `v0.1.12`；报告中的 `system_baseline` 和
`historical_system_baseline` 会明确记录这个边界。

报告中的 `gate_eligible=true` 只表示当前 runner 源码干净、所有阶段通过且清理确认成功。使用
`--allow-dirty` 可以运行诊断，但报告固定为 `diagnostic_only=true`、`gate_eligible=false`，命令
返回非零，不能用于发布门禁。

## 写集与安全边界

smoke 和 Release 验收都只把 Ubuntu guest 视为一次性测试环境。smoke 会临时安装系统包、配置
SSH/UFW/Docker/Nginx 并注入受控故障；Release 验收会在 guest 内安装 apt 前置依赖、创建测试用户，
在用户级模式下写测试用户 HOME，在系统级模式下写 `/opt/devops-toolkit` 和
`/usr/local/bin/devops-toolkit`。这些操作不能转换到宿主机、实际服务器、长期 VM 或其他
Multipass 实例上执行。

以下限制必须在审批时保留：

- 任一宿主上的 smoke 报告只能证明该报告记录的 SHA、架构、时间和清理结果；
- Release 安装工具本身使用 Ubuntu 24.04；Ubuntu 22.04 覆盖来自同架构 smoke，不能把两者混写为
  同一个测试；
- GitHub-hosted 容器不能替代 Multipass 的真实 systemd、SSH、UFW 和 Docker 验收；
- 没有对应原生架构宿主时，该项结论必须是“未验证”，不能依据源码、模拟器、容器或另一架构的报告
  推断通过。

定向测试只校验报告门禁和工具安全边界，不启动 VM：

```bash
python3 tests/test-vm-evidence.py
/bin/bash tests/test-multipass-report.sh
python3 tests/test-multipass-release-acceptance.py
```

smoke 的报告测试以 macOS 自带的 Bash 3.2.57 为兼容下限；空实例/空架构数组在
`set -u` 下写早期失败报告时应输出 `unknown`，不能因数组展开触发 `unbound variable`。

真实 smoke、真实签名安装和清理结论必须来自上述一次性 VM 命令生成的原始报告；不要把本文或静态
测试当作平台验收已经完成。
