# Multipass 真实环境测试

`tests/multipass-smoke.sh` 用一次性 Ubuntu 22.04 和 24.04 实例验证统一 Ansible 实现。
报告 schema、单架构校验命令和可选双架构矩阵见
[跨平台 VM 与正式 Release 验收](PLATFORM_ACCEPTANCE.md)。

## 为什么必须使用临时实例

Multipass 的 `exec`、`mount` 和常规停止操作依赖虚拟机中的 SSH 22 端口。测试会将 SSH 切换到
`MANAGED_SSH_PORT`（默认 2222），因此切换后 Multipass 可能把仍可通过 2222 正常访问的实例显示为
`Starting` 或不可达。

脚本因此拒绝在非 `*-test-*` 实例上执行端口切换。端口切换后的验证改用目标用户 SSH，清理时只允许
只删除脚本生成的严格命名实例，并先强制停止这些临时实例；不运行全局 `multipass purge`。

## Ubuntu 24.04 的 SSH 端口由 ssh.socket 决定

Ubuntu 22.10 及以后（含 24.04 LTS）默认用 systemd socket 激活 OpenSSH：监听端口由 `ssh.socket`
的 `ListenStream=` 决定，`sshd_config` 里的 `Port` 会被忽略。因此 `ssh_security` 角色会检测 socket
激活，并写入 `/etc/systemd/system/ssh.socket.d/zz-devops-toolkit.conf` 来收敛端口。`zz-` 排序必须晚于
generator 的 `/run/systemd/generator/ssh.socket.d/addresses.conf`，否则 generator 会重置
`ListenStream=` 并重新引入不可用的 IPv6。升级时，只有首个非空行精确匹配
`# Managed by DevOpsToolkit` 的旧 `99-devops-toolkit.conf` 才会备份为 `.disabled` 后移除；未知
用户文件保留。22.04 等传统
`ssh.service` 系统不受影响。

若这一步缺失，24.04 上改端口不会生效，叠加 UFW 只放行新端口，会把主机锁死——这正是本测试覆盖
24.04 的原因。切端口后请始终用目标用户 SSH 到 `MANAGED_SSH_PORT` 验证，`multipass exec` 依赖 22 端口，
切换后会超时属预期。UFW 通过托管应用 profile 收敛，`ufw status` 只显示 profile 名，断言端口请用
`ufw app info DevOpsToolkit`。

## 运行

宿主机需要已经具备 Multipass、Python 3.12–3.14、隔离的 ansible-core 2.21.4、SSH，
以及仓库声明的 Ansible collections。
脚本不会安装这些宿主机依赖。

```bash
./tests/multipass-smoke.sh run
```

默认行为：

- 创建 `devops-toolkit-2204-test-*` 和 `devops-toolkit-2404-test-*`；
- 验证实例版本，并分别记录宿主 `uname -s` / `uname -m` 与两个 guest 的 `uname -m`；
  不假定宿主或 guest 固定为 Apple Silicon；联网和宿主项目标记文件传输也在同一轮验证；
- 生成一次性 SSH 密钥并配置 root bootstrap 入口；
- 创建 `devops_test`；prepare 保留 22/2222，随后从普通用户 2222 独立连接执行 finalize，
  最后验证 listener/UFW 已移除 22；
- 安装并检查 Docker 和 Nginx；
- 第二次执行必须满足 `changed=0`、`unreachable=0`、`failed=0`；
- 成功或失败都自动清理脚本创建的临时实例、SSH ControlPath、一次性私钥和工作目录；清理失败会让测试失败。

生成不含凭据的机器可读报告：

```bash
./tests/multipass-smoke.sh run --with-faults \
  --report /tmp/devops-toolkit-vm-smoke.txt
```

当前 schema 2 报告记录 source SHA、工作树状态、`host_system`、`host_arch`、Ubuntu 镜像、
`guest_architectures`、故障测试开关、结果和清理状态。观测值按实际机器写入，例如当前
macOS Apple Silicon 宿主可记录 `Darwin` / `arm64`，对应 ARM64 Ubuntu guest 记录
`aarch64`；libDev AMD64 宿主可记录 `Linux` / `x86_64`，AMD64 Docker guest 也记录
`x86_64`。Docker 观测只说明受限容器环境，不能被改写成 Multipass VM 证据。

schema 1 仅用于历史归档和人工审计：它缺少实际宿主/guest 架构字段，当前 `verify-report`
与 `verify-matrix` 会拒绝，不能通过手工补写未观测字段升级成 schema 2。默认即使测试失败也会写
报告；报告可保存，一次性私钥和详细临时日志不会被保留。

只有明确需要人工排障时才保留现场：

```bash
./tests/multipass-smoke.sh run --keep
```

`--keep` 会保留一次性私钥和工作目录，且报告中的 `cleanup_status` 为 `skipped-by-request`，不能作为
Release 证据。排障结束后应立即运行文末的严格命名清理命令并删除输出的工作目录。

额外验证 uv 固定产物下载、SHA256 校验和安装：

```bash
./tests/multipass-smoke.sh run --with-uv
```

验证受控 uv 镜像入口：

```bash
DEVOPS_TOOLKIT_UV_RELEASE_BASE_URL="https://可信镜像.example/astral-sh/uv/releases/download/0.13.7" \
  ./tests/multipass-smoke.sh run --with-uv
```

镜像目录必须包含仓库当前 `uv_artifacts` 对应的文件；下载后仍执行固定 SHA256 校验。
`v0.1.12` 已包含 uv `0.13.7` pin；该示例验证当前源码，完整发布 smoke 仍按门禁要求
对精确 tag 的来源 SHA 执行。

如果 Mac 使用仅监听本机的代理，且 Multipass VM 受到 Fake-IP DNS 影响，可以先通过临时 TCP 转发
向 VM 暴露一个无认证的 HTTP 代理，再执行：

```bash
MULTIPASS_TEST_PROXY="http://192.168.252.1:7898" \
  ./tests/multipass-smoke.sh run --with-uv
```

该变量只会在一次性 VM 中写入测试用 `/etc/environment` 和 apt 配置，不会修改宿主机代理配置。
脚本会把 Ansible SSH ControlPath 放在短路径的测试专用临时目录，避免 macOS Unix socket 路径超限。代理
只能使用不含凭据的 `http://host:port`；测试结束后实例会被删除。

若 VM 将官方源解析为 `198.18.0.0/15` Fake-IP，且 guest 无法路由到该地址，可先在宿主机从独立
公共 DNS 查询当天的真实 IPv4，并仅为一次性 VM 提供白名单映射：

```bash
dig +short @1.1.1.1 ports.ubuntu.com A
dig +short @1.1.1.1 download.docker.com A
MULTIPASS_TEST_HOSTS="ports.ubuntu.com=<查询到的 IPv4>,download.docker.com=<查询到的 IPv4>" \
  ./tests/multipass-smoke.sh run --with-faults --report /tmp/devops-toolkit-vm-smoke.txt
```

脚本只接受这两个官方域名和合法 IPv4，修改范围仅为本次临时 VM 的 `/etc/hosts`，并把映射写入报告。
地址可能变化，运行前必须重新查询；不能把这些地址写入生产配置或长期 VM。发布前手工
一次性 VM 验收如需此覆盖，仅为当次命令设置 `MULTIPASS_TEST_HOSTS`，并在报告中保留映射。

在一次性实例中额外执行系统故障注入：

```bash
./tests/multipass-smoke.sh run --with-faults
```

该模式验证无效 sshd 配置在重启前失败、新端口占用时 fail closed、陈旧 UFW profile 在启用默认拒绝前原地收敛、旧 Docker `.list`
源在任何 apt 操作前移除，以及账户创建完成后发生受控中断时，完整重跑和第二次执行仍能达到
`changed=0`。故障模式不会在非 `*-test-*` 实例上切换 SSH 端口；不要把这组测试手工复制到长期服务器。

`--with-uv` 依赖 VM 能稳定访问 GitHub Release assets；默认系统级测试不启用它，避免下载波动掩盖
SSH、UFW、Docker、Nginx 和幂等性结果。`--with-faults` 本身不启用 uv。

真实 Ubuntu 24.04 限定路径已验证：IPv6 内核能力被拒绝时只保留 v4 listener，恢复后可恢复双栈；
第二次运行 `changed=0`，迁移到新端口后严格主机校验的密钥登录成功，未知 socket 配置保留。该结果
只覆盖报告记录的精确源码和平台，不等于其它候选、架构或正式 Release 的全量验收。

只读检查未切换 SSH 端口的实例：

```bash
./tests/multipass-smoke.sh check devops-toolkit-2204 devops-toolkit-2404
```

安全清理脚本生成的临时实例：

```bash
multipass list
./tests/multipass-smoke.sh cleanup \
  devops-toolkit-2204-test-YYYYMMDDhhmmss-PID \
  devops-toolkit-2404-test-YYYYMMDDhhmmss-PID
```

`cleanup` 会拒绝任何不符合临时命名规则的实例。

## 一次性发布前 VM 验收

GitHub-hosted 容器不能可靠提供 Multipass 所需的硬件虚拟化，不能用容器、syntax check 或 mocked systemd
代替 SSH/UFW/Docker E2E。本仓库不再运行每周自托管 runner；每次发布前在隔离主机手工运行
Ubuntu 22.04/24.04、二次 `changed=0` 与故障恢复，保存不含凭据的原始报告及 SHA256。
`scripts/verify-vm-evidence.py` 检查报告的同 SHA、8 天内、通过、故障覆盖和清理结果；
`release` Environment 的审批人再核对原件、SHA256、tag SHA 和同 SHA CI 后批准。
这是一道人为门槛，GitHub 无法自动证明本地报告的真实性；审批缺席或证据不一致时必须拒绝发布。
完整命令见[发布流程](RELEASING.md)；跨平台字段、`--expected-arch` 和可选双报告矩阵见
[跨平台 VM 与正式 Release 验收](PLATFORM_ACCEPTANCE.md)。

2026-11-11 的发布前源码门禁已在精确来源提交
`9ef2afacadc60057d00df0be37ceb1cc72f530cb` 上通过一次性 Ubuntu 22.04/24.04 ARM64
验收，覆盖 `ansible-core 2.21.4`、故障恢复、uv 下载校验、二次幂等、新端口登录、
禁用 root 后普通用户管理和清理。机器可读报告为 `result=passed`、`source_dirty=false`，
SHA256 为 `cd8274b4660913fad500389690afae64daad02c7f2094431c31aa0bd1ef0393e`，
与 `v0.1.12` Release 审批回执一致。签名安装在 Ubuntu 24.04 ARM64 上另通过三种模式和
重复安装。2026-11-26 又在 Ubuntu 24.04 ARM64 Multipass 真实 VM 中完成 `v0.1.11`
普通用户安装到 `v0.1.12` 升级、重复安装、手工回滚/前滚、系统安装、launcher/doctor
检查和已安装包 Git + uv 子集。原生 x86_64 Ubuntu 24.04 Docker 严格隔离容器（不是 VM）
也验证了完整安装生命周期和同一 Git + uv 子集；容器结果不能替代完整的 amd64 Multipass
VM 验收。该组合仍没有覆盖完整 amd64 VM、真实 WSL2、macOS 系统模式，或由已安装签名包
执行完整交互 Playbook、全系统 bootstrap。
脱敏摘要见[2026-11-11 历史记录](../archive/progress/2026-11-11-v012-release-install.md)
、[2026-11-26 x86_64 容器记录](../archive/progress/2026-11-26-v012-amd64-container.md)
和[2026-11-26 ARM64 真实 VM 记录](../archive/progress/2026-11-26-v012-arm64-vm.md)。
