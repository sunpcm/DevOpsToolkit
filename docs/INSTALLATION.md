# 安装、升级与回滚

推荐通过 GitHub Release 安装固定构建产物。安装器会校验 SHA256、Sigstore 签名身份、包内路径与版本，再切换统一命令 `devops-toolkit`。

包含 lifecycle 的新安装支持只读 `devops-toolkit versions`、`devops-toolkit verify`，
以及安全 `update`、`rollback VERSION`。旧 system 元数据权限、完整检查范围、锁恢复和
runtime pip 升级边界见 [安装器生命周期、验证与恢复](INSTALLER_LIFECYCLE.md)。

历史验收记录：2026-11-26 的正式 Release `v0.1.12` 来源提交为
`9ef2afacadc60057d00df0be37ceb1cc72f530cb`；当时远端 `main` 也指向该提交。
安装 `v0.1.12` 得到的是不可变签名资产，不能把后续 `main` 源码自动等同于该资产。

`v0.1.11` 也是保留的不可变签名版本，但它的普通用户安装通过，Linux `--system`
在切换 `current` 前因误判可信 venv 的 `lib64 -> lib` 链接而安全中止。`v0.1.12`
修复该系统安装问题后重新发布，没有覆盖 `v0.1.11` 的标签或资产。

`v0.1.10` 仍固定 uv `0.9.18` 和旧 NVM commit；独立审计确认它们命中已知漏洞记录。
因此 `v0.1.10` 只是历史签名资产，不能作为当前生产安全基线，也不推荐用于新安装。

`v0.1.12` 已固定 uv `0.13.7`、NVM `v0.41.0`
（commit `4e8758a801eea9479b32a904f31093e410ddaba4`）、Node `24.22.2` 和
Go `1.27.3`。2026-11-11 的依赖审计在脚本声明的 17 个目标中完成全部查询，结果为
0 匹配、0 未完成；该范围不包含 collections、预编译二进制、apt/Homebrew、二进制 SBOM
和未登记的传递依赖，不能外推为全面无漏洞。

2026-11-26 对已安装 `v0.1.12` 的一个 Linux ARM64 CPython 3.12 runtime 执行物料审计：
26 个目标中 2 个受影响、0 个未完成。受影响项为 Go 标准库 `1.27.3` 与 runtime pip
`24.0`；初次错误标签展示已经复核纠正。Go 是历史 pin，pip 版本是该 runtime 安装样本的
观测值，不是 `v0.1.12` 签名资产固定的 pip 版本。

官方修复版本已核对为 Go `1.27.4` 与 pip `26.3`。当前未发布候选源码已固定这两个版本，
其中 pip 使用官方 universal wheel 并校验 SHA256；
这两个精确坐标截至 2026-11-26 的 OSV 查询均为 0 匹配。该修复尚未签名发布，不会追溯
修改 `v0.1.12`。ARM64 上另以已安装 `v0.1.12` 包做了一次 Go 版本 override 测试，
二次运行 `changed=0`，旧版本、用户“禁用工具”策略和旧目录 sentinel 保留；这不等同于
完整候选、复杂 goenv v2 迁移或新 Release 验收。

发布前还以精确来源提交 `9ef2afacadc60057d00df0be37ceb1cc72f530cb` 在一次性
Ubuntu 22.04/24.04 ARM64 上通过源码 VM 门禁；报告 SHA256 为
`cd8274b4660913fad500389690afae64daad02c7f2094431c31aa0bd1ef0393e`。
同一发布在 Ubuntu 24.04 ARM64 上验证了从 `v0.1.11` 升级、全新普通用户安装、系统安装，
以及三种场景的重复安装；三者均核对为 3,728 个文件。系统 launcher 可由普通用户执行，
`doctor --no-network` 的非网络项通过。

2026-11-26 又在 Ubuntu 24.04 ARM64 Multipass 真实 VM 中使用固定 `v0.1.12` 安装器和
官方签名资产，完成普通用户 `v0.1.11` 安装到 `v0.1.12` 升级、重复安装、手工回滚/前滚、
全新系统安装，以及普通用户系统 launcher/`doctor --no-network` 检查。重复安装保持
release/runtime 的 inode 和 mtime 不变。由已安装包执行的 user-only Playbook 只覆盖
Git + uv：首次 `changed=11`，第二次 `changed=0`、`unreachable=0`、`failed=0`，
uv 为 `0.13.7` aarch64。该证据关闭本轮 `v0.1.12` 普通用户链路的回滚/前滚缺口。

2026-11-26 另在原生 x86_64 Ubuntu 24.04 Docker 严格隔离容器中完成限定验收。该环境明确
不是 VM；容器未启用特权模式或提权，也未挂载宿主目录。使用 `v0.1.12` 精确来源 SHA 的
签名安装器和 Release 资产后，从 `v0.1.11` 普通用户安装升级到 `v0.1.12`，重复安装保持
release/runtime 的 inode 和 mtime 不变，并完成手工回滚到 `v0.1.11`、再次前滚到
`v0.1.12` 及全新系统安装。普通用户可从系统 launcher 执行版本检查，本地
`doctor --no-network` 无失败项。由签名包执行的 user-only Playbook 只验证 Git + uv 子集：
首次 `changed=11`，第二次 `changed=0`、`unreachable=0`、`failed=0`，uv 为
`0.13.7` x86_64。

该容器结果不替代完整 amd64 VM/平台验收，也不覆盖 Node/Go 复杂迁移、全部交互配置、真实
WSL2 或 macOS 系统模式。ARM64 真实 VM 结果也只覆盖上述安装生命周期和 Git + uv 子集，
由已安装签名包执行完整交互 Playbook 或全系统 bootstrap 仍待验收。
跨平台报告字段和正式 Release 验收边界见
[跨平台 VM 与正式 Release 验收](PLATFORM_ACCEPTANCE.md)。

## 快速安装

新 Ubuntu 或 WSL 已经以 root 登录时：

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)"
```

root 模式会在 Ubuntu/WSL 上通过 apt 补齐白名单依赖，然后安装到：

- 版本：`/opt/devops-toolkit/releases/<version>`
- 隔离 Ansible：`/opt/devops-toolkit/runtime/ansible-core-2.21.4`
- 当前版本：`/opt/devops-toolkit/current`
- 命令：`/usr/local/bin/devops-toolkit`

在交互终端执行上述命令时，安装完成后会直接启动向导。新服务器选择 `Ubuntu` → `当前服务器本地执行`。

普通用户执行同一命令时不会使用 sudo，安装位置为：

- 版本：`~/.local/share/devops-toolkit/releases/<version>`
- 隔离 Ansible：`~/.local/share/devops-toolkit/runtime/ansible-core-2.21.4`
- 当前版本：`~/.local/share/devops-toolkit/current`
- 命令：`~/.local/bin/devops-toolkit`

如果 `~/.local/bin` 不在 PATH：

```bash
printf '\nexport PATH="$HOME/.local/bin:$PATH"\n' >>"$HOME/.profile"
export PATH="$HOME/.local/bin:$PATH"
```

普通用户安装绝不提权。控制端需要 Python 3.12–3.14（含 `venv`）、Git、curl 和 OpenSSL。
安装器在自有目录创建 `ansible-core==2.21.4` 隔离 runtime，不修改系统 Python；重复安装复用已经自检的 runtime。
`--system` 模式忽略继承的 `PATH`，默认仅使用 `/usr/bin/python3`，并在执行前检查它、其链接目标和所有父目录均由 root 持有且不可由组/其他用户写入；已有 runtime 也遵守同样的路径信任边界。
如系统 Python 版本不符合要求，可设置 `DEVOPS_TOOLKIT_SYSTEM_PYTHON` 为管理员提供的可信绝对路径。
普通用户可修改的 Homebrew Python 不能供 root 模式使用；这种 macOS 安装请改用 `--user`，不要为通过检查而放宽目录权限。
Ubuntu 22.04 / Python 3.10 可作为远程受管目标，但不支持本机或 WSL 控制端模式。Linux 控制端
只支持 x86_64/aarch64 的 Ubuntu 24.04；macOS 控制端支持 x86_64/arm64。WSL 初始化只支持
Ubuntu 24.04 + WSL2，WSL1 会在任何 apt 或系统配置前被拒绝。user-only 的可选系统依赖安装
只允许 x86_64/aarch64 的 Ubuntu 22.04/24.04；纯 HOME 模式不需要该 apt 边界。
受支持的 Ansible 控制端迁移已随 `v0.1.9`、`v0.1.10`、`v0.1.11`、`v0.1.12`
正式发布：`v0.1.9` 已提供 Python 3.12–3.14、隔离 `ansible-core 2.21.4` runtime
和能力输出；`v0.1.10` 补齐 `current/bin/*` 物理路径解析；`v0.1.12` 补齐 Linux
系统安装对可信 venv 链接的处理。上述边界适用于 `v0.1.12`，不适用于仍要求旧控制端基线的历史版本。

## 安装器验证顺序

安装器不会下载完成后立即解压到正式目录，而是按以下顺序处理：

1. 下载压缩包、SHA256 文件和 Sigstore bundle；单个下载文件上限为 512 MiB。
2. 验证压缩包 SHA256，仅流式读取归档内的 `VERSION`，核对请求版本，不解包。
3. 下载或复用固定版本 Cosign，并用安装器内置 SHA256 校验 Cosign 本身。
4. 验证 Release 的 OIDC issuer、仓库、workflow、tag ref 和触发事件。
5. 验签成功后，才在权限为 `0700` 的临时目录中检查 tar 路径并解包；归档最多 20,000 个条目、解压后常规文件总大小最多 1 GiB，并再次核对 `VERSION`。
6. 创建或复用隔离 Ansible runtime，校验并启用签名包内的固定版本 Ansible collections；全部成功后才原子切换 `current`。历史 Release
   不含内置 collections 时才显式回退到 Ansible Galaxy 兼容安装。

任何一步失败，当前已安装版本都不会切换。Cosign 验证需要访问 Sigstore 信任根和透明日志服务；受限网络应显式放行，不要通过删除验证逻辑绕过。

## 固定版本和安装选项

从 [GitHub Releases](https://github.com/sunpcm/DevOpsToolkit/releases) 确认已发布的签名目标版本，
先设置 `VERSION`，再固定安装：

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)" -- --version "${VERSION:?请先设置目标签名版本}"
```

也可以通过环境变量指定：

```bash
DEVOPS_TOOLKIT_VERSION="${VERSION:?请先设置目标签名版本}" \
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)"
```

`v0.1.11` 只应作为已有历史资产的迁移来源。若在该版本上使用 `--system`，安装器会安全中止；
应使用包含该修复的已签名新版本（修复首次发布于 `v0.1.12`），不要放宽权限或绕过检查。

只安装、不启动向导：

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)" -- --no-run
```

显式选择安装范围：

```bash
# root 也安装到自己的 ~/.local；不修改 /opt 和 /usr/local/bin
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)" -- --user

# 必须以 root 执行
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)" -- --system
```

`curl | bash` 的标准输入是管道，不会自动启动交互向导；因此文档统一使用 `bash -c "$(curl ...)"`。CI 中建议追加 `--no-run`。

## 升级

新版安装器省略版本时解析当时的 latest，具体版本以官方签名 Release 为准。
从 `v0.1.12` 等旧版首次迁移时，先独立取得并验证可信新版 installer，
在原安装范围使用它安装明确支持 lifecycle 的已签名新版本，例如：

```bash
bash /path/to/verified-new/install.sh --no-run --version "${VERSION:?请先设置目标签名版本}"
```

请按原安装范围明确追加 `--user` 或 `--system`；system 操作需要 root。
迁移完成后优先使用 `devops-toolkit update [VERSION]`（方括号表示可选），
不要依赖旧版 installer 获取新锁协议。

历史普通用户升级已在 Ubuntu 24.04 ARM64
和 x86_64 Docker 严格隔离容器上从 `v0.1.11` 验证；重复安装 `v0.1.12` 时仍会重新执行
签名校验，并复用已有 release 目录和自检通过的 runtime。ARM64 VM 和 x86_64 容器内的
重复安装都核对 release/runtime 的 inode 和 mtime 不变。安装器会保留旧版本目录；重复安装相同版本会确保
该版本的 Ansible collections 已就绪。

安装或升级到指定版本：

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)" -- --version "${VERSION:?请先设置目标签名版本}" --no-run
devops-toolkit --version
```

同一版本号对应的 Release 资产被替换时，安装器会因 SHA256 变化而拒绝覆盖。这是有意的：发布后的版本应视为不可变。

安装器会缓存经过内置 SHA256 校验的 Cosign 二进制，升级时重新核对后复用：

- root：`/opt/devops-toolkit/tools/`
- 普通用户：`~/.local/share/devops-toolkit/tools/`

## 回滚

包含 lifecycle 的安装优先使用受安装根锁保护的回滚命令（system 安装须由 root 执行）：

```bash
devops-toolkit versions
devops-toolkit rollback "${PREVIOUS_VERSION:?请先设置已安装的目标版本}"
```

下列手工步骤仅适用于不支持 lifecycle 的历史安装，且必须先确认没有其他安装或版本切换操作正在运行，
不适用于新版的日常回滚。先确认旧版本可执行，再原子替换 `current`。root 历史示例：

```bash
: "${PREVIOUS_VERSION:?请先设置已安装的目标版本}"
export PREVIOUS_VERSION
test -x "/opt/devops-toolkit/releases/${PREVIOUS_VERSION}/bin/devops-toolkit"
python3 - <<'PY'
import os
from pathlib import Path

base = Path("/opt/devops-toolkit")
temporary = base / ".current.rollback"
temporary.unlink(missing_ok=True)
temporary.symlink_to(f"releases/{os.environ['PREVIOUS_VERSION']}")
os.replace(temporary, base / "current")
PY
devops-toolkit --version
```

普通用户把 `base` 改为 `Path.home() / ".local/share/devops-toolkit"`。回滚只切换链接，不删除任何版本。
隔离 runtime 按 core 补丁版本共存，切回旧 Release 不会删除新 runtime；旧 Release 的运行时要求以该版本签名包内代码为准。
若新 runtime 安装中断且目录缺少 `.ready`，安装器会拒绝覆盖并保持 `current` 不变；先检查目录与日志，确认无需保留后再移走该特定目录重试。

以上是手工操作说明。历史上 `v0.1.10` 已完成真实环境中的安装、回滚和再次前滚。
2026-11-26，`v0.1.12` 在 Ubuntu 24.04 ARM64 Multipass 真实 VM 和 x86_64 Docker
严格隔离容器中都完成了普通用户手工回滚到 `v0.1.11` 及再次前滚。ARM64 VM 结果关闭了
该普通用户链路的缺口；x86_64 容器结果仍不替代完整 amd64 VM。

## 从源码运行

CI、批量配置或需要审查 inventory 时仍推荐 clone：

```bash
git clone https://github.com/sunpcm/DevOpsToolkit.git
cd DevOpsToolkit
python3 -m venv .venv
.venv/bin/python -m pip install 'ansible-core==2.21.4'
.venv/bin/ansible-galaxy collection install -r ansible/requirements.yml
export PATH="${PWD}/.venv/bin:${PATH}"
./bin/devops-toolkit
```

源码入口的 `devops-toolkit --version` 显示 `development`；Release 安装显示对应 tag。

## 批量审计的机器可读输出

以下命令只读取脚本及包内元数据，不下载、不连接目标机、不执行 Playbook：

```bash
bash install.sh --capabilities-json
./bin/devops-toolkit --capabilities-json
./bin/ubuntu-bootstrap --capabilities-json
./bin/wsl-bootstrap --capabilities-json
./bin/user-only --capabilities-json
```

输出为单行 JSON，`schema=1`。安装器是可单独下载的脚本，不知道当前已安装的 Release，
所以 `component=installer` 时 `version=null`；安装后的向导和 Playbook 包装入口从签名包内
`VERSION` 读取具体 tag，源码 checkout 显示 `development`。包装入口的 `entrypoint` 指出
具体 Playbook；`collections` 从包内 lock 文件读取。该输出描述**支持能力**，不表示本机
runtime、collections、SSH 或目标 OS 现状已经通过检查；运行状态须由只读 doctor
和真实环境验收证明。`--version` 在安装器中仍表示选择要安装的 Release，不是查询命令。
`schema=1` 的字段名与类型保持兼容；如需不兼容变更，必须升级 schema 并同步批量审计脚本。

## 只读 doctor / preflight

只读 doctor 已包含在 `v0.1.9` 及之后的正式版本中；`v0.1.12` 已由普通用户从系统
launcher 执行并通过非网络检查。
安装后运行 `devops-toolkit doctor`；源码 checkout 用 `./bin/devops-toolkit doctor`。
默认只检查当前控制端的受支持平台、Python、Ansible runtime、锁定 collection 元数据、
`ansible.cfg` 的 host-key/全局提权设置、可用磁盘和到 GitHub/Docker 官方端点的 TCP/443。
它不调用 Ansible Playbook，也不安装软件；`--json` 输出 `schema=1` 报告。

```bash
devops-toolkit doctor --json
# 离线场景仍检查其余项目，网络项显示 warn，不会伪装成通过
devops-toolkit doctor --no-network --json
```

仅在显式指定目标时执行远程只读检查：

```bash
devops-toolkit doctor --host server.example.com --user operator \
  --port 2222 --identity "$HOME/.ssh/id_ed25519" \
  --known-hosts "$HOME/.ssh/known_hosts" --mode ubuntu --json
```

先通过可信渠道独立核对并写入目标 SSH 主机指纹；doctor 不用 `ssh-keyscan` 自动信任，
拒绝缺失或组/其他用户可写的 `known_hosts`。它强制严格 host-key 检查、禁用 SSH 连接复用、
密码交互及主机密钥自动更新，只在目标运行 Python 标准库的读取探针，并用 `sshd -t`
验证配置；普通用户仅在非交互 sudo 可用时做该项验证。目标探针检查 Ubuntu 版本/架构、
连接权限、磁盘和官方端点 TCP/443。`--mode user-only` 检查普通用户身份；其他 Linux 的纯
HOME 模式只给 warning，可选 apt 安装仍限 Ubuntu 22.04/24.04。
普通用户的 `sudo -n true` 只能证明无需交互密码，不证明拥有完成整套 bootstrap 的 sudo
范围，因此 Ubuntu 模式在此情形报告 warning；root 登录才直接通过权限项。

`pass` 表示本项检查通过，`warn` 表示跳过或无法完整验证，`fail` 会令命令退出 1；参数错误
退出 2。网络 TCP 可达不证明代理、TLS、GitHub Release 或 Docker GPG 下载成功；collection
检查只核对 lock 与已安装 manifest 元数据，不重新证明 Release 签名或逐文件内容。doctor
不替代一次性 VM E2E、真实 SSH 切换或发布验收。

## 安全边界

- 临时下载目录权限为 `0700`，资产文件为 `0600`。
- 系统安装会先检查安装目录及已有 `runtime`、`tools` 的所有权和可写权限；遇到非 root 持有或组/其他用户可写的路径会拒绝执行其中的程序。普通用户模式不受此限制。
- 系统安装的 `current` 与 launcher 符号链接会保持普通用户可遍历；即使安装器由 `sudo` 在 macOS 执行，
  非 root 用户也能解析 Release 根目录并读取正确版本。
- 安装器拒绝绝对路径、`..`、额外顶层目录、符号链接和设备文件，避免 tar 路径穿越。
- SHA256 用于完整性检查；Sigstore 进一步要求产物来自本仓库、指定 Release workflow 和对应 tag。
- Sigstore 验证失败时不会降级为只检查 SHA256。
- `raw.githubusercontent.com/.../main/install.sh` 本身仍是可变的 root 执行代码。高安全环境应先下载、审查并固定安装器提交，再执行固定 Release。
- 首次 SSH 连接仍会正常校验主机指纹，安装方式不会关闭该保护。

完整信任模型和 GitHub 手工加固清单见[发布供应链安全](SUPPLY_CHAIN_SECURITY.md)。

## 签名验证故障排查

### Release 缺少 `.sigstore.json`

通常表示该版本发布不完整或早于签名机制。不要手工伪造空 bundle，也不要改成只验证 SHA256；应重新发布新版本。

### Cosign SHA256 校验失败

不要执行已下载的 Cosign。先确认系统与架构：

```bash
uname -s
uname -m
```

然后检查网络代理是否返回了登录页、错误页或被替换的下载内容。安装器当前只支持 Linux/macOS 的 AMD64 与 ARM64。

### Sigstore 身份验证失败

这表示签名不存在、签名不绑定当前压缩包，或者证书身份不是本仓库的 Release workflow 和对应 tag。该错误不能通过重算 SHA256 修复，应检查 GitHub Actions 的 Release 运行记录和三个 Release 资产是否来自同一次发布。

### 网络或证书错误

确认系统时间、CA 证书和 HTTPS 代理正确：

```bash
date -u
curl -I https://github.com
curl -I https://tuf-repo-cdn.sigstore.dev
```

网络恢复后重新运行安装器即可；失败过程不会删除旧版本。

### 内置 collections 与旧版本兼容

从 `v0.1.5` 起，Release tarball 内置并签名覆盖固定版本的 Ansible collections。
2.21 控制端迁移已随 `v0.1.9` 及之后的正式版本发布，`v0.1.12` 内置 `ansible.posix`、
`community.general` 和其传递依赖 `community.library_inventory_filtering_v1`。
Release 构建先按 `ansible/collections.lock.json` 校验原始
tarball SHA256，再校验安装后的 manifest；安装器会核对 lock 摘要、manifest 和版本标记。安装阶段不再访问 Ansible Galaxy；
这消除了 GitHub 可达但 Galaxy 不可达时的安装单点。

`v0.1.4` 及更早的历史 Release 没有内置标记。新版安装器会明确提示兼容模式，并继续通过
`ansible-galaxy collection install` 安装固定依赖；下载失败时仍不会切换 `current`。从源码运行不包含
Release 产物内的 collections，仍应先显式完成：

```bash
.venv/bin/ansible-galaxy collection install -r ansible/requirements.yml
```

### GitHub Release 或 Cosign 下载过慢

安装器对远程下载启用有限重试和传输停滞检测。网络受限时可以分别覆盖本项目 Release 资产
与固定版本 Cosign 的下载目录；下载内容仍会经过 SHA256 和 Sigstore 身份验证：

```bash
curl -fsSL -o /tmp/devops-toolkit-install.sh \
  https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh

sudo env \
  DEVOPS_TOOLKIT_DOWNLOAD_BASE="https://可信镜像.example/DevOpsToolkit/releases/download/v0.1.12" \
  DEVOPS_TOOLKIT_COSIGN_BASE="https://可信镜像.example/sigstore/cosign/releases/download/v3.1.1" \
  bash /tmp/devops-toolkit-install.sh --version v0.1.12
```

`DEVOPS_TOOLKIT_DOWNLOAD_BASE` 必须直接包含三个固定名资产；`DEVOPS_TOOLKIT_COSIGN_BASE`
必须直接包含当前平台的 `cosign-<os>-<arch>`。镜像只能改善可达性，不能跳过校验。

不要从未经审查的镜像直接执行 `install.sh`：Release 资产和 Cosign 有内置校验，安装器脚本本身没有
独立签名。高安全环境应按供应链文档固定安装器 commit、先审查再执行。
