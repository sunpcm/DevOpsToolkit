# DevOpsToolkit

基于 Ansible 的 Linux 环境配置工具，明确区分系统配置、root 配置和普通用户配置。

## 选择你的场景

| 场景 | 登录/执行身份 | 会修改系统 | 会创建用户 | 用户配置范围 | 入口 |
|---|---|---:|---:|---|---|
| WSL2 初始化 | WSL 内 root | 是 | 是 | root 最小配置 + 目标用户完整配置 | `bin/wsl-bootstrap` |
| Ubuntu 服务器初始化 | 首次 root，后续目标用户 + sudo | 是 | 是 | root 最小配置 + 目标用户完整配置 | `bin/ubuntu-bootstrap` |
| Ubuntu SSH 第二阶段 | 目标用户的新端口连接 | 是 | 否 | 收紧 SSH/UFW | `bin/ubuntu-ssh-finalize` |
| 已有用户配置 | 普通用户密码或密钥 | 默认否 | 否 | 只修改当前用户 HOME | `bin/user-only` |

如果不确定该选哪个：

- 新装 WSL2，需要创建开发用户：选择 WSL2 初始化。
- 新买 Ubuntu VPS，需要初始化系统和创建运维用户：选择 Ubuntu 服务器初始化。
- 公司服务器已有账号，只想配置自己的 Shell 和开发工具：选择 user-only。

## 快速开始

### 便捷入口：Release 一行安装

新 Ubuntu/WSL 已经以 root 登录时：

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)"
```

安装完成后会在交互终端自动启动向导。选择 `Ubuntu` → `当前服务器本地执行`，即可创建目标用户并配置系统；普通用户执行同一命令时只安装到 `~/.local`，且绝不提权。

安装器会同时验证 Release 的 SHA256 和 Sigstore 身份，要求产物来自本仓库的 Release workflow 与对应 tag；验证失败不会降级安装。首次运行会下载并缓存固定版本 Cosign。
但上面的 `main/install.sh` 本身是可变的，不能视为完整的供应链信任链；高安全环境应先审查并固定安装器提交。

自 `v0.1.5` 起，签名 Release 内置固定版本的 Ansible collections，目标服务器安装阶段不再
依赖 Ansible Galaxy；从源码运行仍需按下节安装 collections。
Release 构建会依据 `ansible/collections.lock.json` 校验原始 tarball SHA256。该锁不覆盖 apt、Docker
仓库或 Homebrew formula 等滚动输入，不能把它理解为整机 bit-for-bit 可复现；完整边界见
[发布供应链安全](docs/SUPPLY_CHAIN_SECURITY.md)。

如需固定版本，先在 [GitHub Releases](https://github.com/sunpcm/DevOpsToolkit/releases) 确认目标为已发布的签名版本，
再将下面的变量设为该版本：

```bash
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)" -- --version "${VERSION:?请先设置目标签名版本}"
```

历史验收记录：2026-11-26 的正式 Release `v0.1.12` 来源提交为
`9ef2afacadc60057d00df0be37ceb1cc72f530cb`；当时远端 `main` 也指向该提交。
从该旧版首次迁移到支持 lifecycle 的版本，应独立验证可信新版 installer，
用它安装已签名发布的目标新版本；迁移完成后优先使用 `devops-toolkit update`
和受安装根锁保护的 `devops-toolkit rollback VERSION`。
`v0.1.11` 是保留不可变的历史签名版本：普通用户安装通过，但 Linux `--system`
在切换 `current` 前因误判可信 venv 链接而安全中止。`v0.1.12` 修复该问题后重新发布，
`v0.1.11` 的标签和资产没有被覆盖。

`v0.1.10` 仍固定 uv `0.9.18` 和旧 NVM commit；独立审计确认它们命中已知漏洞记录。
因此 `v0.1.10` 只是历史签名资产，不能作为当前生产安全基线，也不推荐用于新安装。

`v0.1.12` 已固定 uv `0.13.7`、NVM `v0.41.0`
（commit `4e8758a801eea9479b32a904f31093e410ddaba4`）、Node `24.22.2` 和
Go `1.27.3`。2026-11-11 的依赖审计在脚本声明的 17 个目标中完成全部查询，结果为
0 匹配、0 未完成；该范围不包含 Ansible collections、预编译二进制、apt/Homebrew、
二进制 SBOM 和未登记的传递依赖，不能解释为全面无漏洞。
审计输入、runtime 快照与 CycloneDX 产物口径见
[依赖审计与 runtime 物料清单](docs/DEPENDENCY_AUDIT.md)。

2026-11-26 又对已安装 `v0.1.12` 的一个 Linux ARM64 CPython 3.12 runtime 执行物料审计：
26 个目标中 2 个受影响、0 个未完成。受影响项是 Go 标准库 `1.27.3` 和 runtime pip
`24.0`；初次报告的错误标签展示已在复核时纠正，不改变该计数和坐标结论。其中 pip 版本是该
安装样本的观测值，而非签名资产中的固定 pin。因此这些是该 `v0.1.12` 安装样本的真实安全边界，不能由后来更新的源码自动消除，也不能把
`v0.1.12` 写成全面无漏洞的生产安全基线。

官方修复版本已核对为 Go `1.27.4` 和 pip `26.3`。当前未发布候选源码已把默认 Go
改为 `1.27.4`，并在安装器中固定 pip `26.3`
universal wheel 及其 SHA256；截至 2026-11-26，对这两个精确坐标的 OSV 查询均为
0 匹配。候选尚未签名发布，不能写成已修复 `v0.1.12`。另有一次限定测试使用已安装的正式
`v0.1.12` 包，以版本 override 在 ARM64 将 Go `1.27.3` 切到 `1.27.4`；二次运行
`changed=0`，旧版本、用户“禁用工具”策略和旧目录 sentinel 均保留。该结果只证明这条
patch 路径，尚未验证完整候选或复杂 goenv v2 迁移。

2026-11-11 的验收已覆盖精确来源提交
`9ef2afacadc60057d00df0be37ceb1cc72f530cb` 上的 Ubuntu 22.04/24.04 ARM64 源码 VM
门禁，报告摘要为 `cd8274b4660913fad500389690afae64daad02c7f2094431c31aa0bd1ef0393e`。
同一发布还验证了 Ubuntu 24.04 ARM64 上 `v0.1.12` 的普通用户升级、全新普通用户安装、
系统安装和三种场景重复安装，三者均核对为 3,728 个文件。
2026-11-26 又在 Ubuntu 24.04 ARM64 Multipass 真实 VM 上，用固定 `v0.1.12` 安装器和
官方签名资产完成 `v0.1.11` 普通用户安装到 `v0.1.12` 升级、重复安装、手工回滚/前滚、
全新系统安装、普通用户系统 launcher 和 `doctor --no-network` 检查；重复安装保持
release/runtime 的 inode 和 mtime 不变。由已安装包执行的 user-only Playbook 仍只覆盖
Git + uv，首次 `changed=11`，第二次 `changed=0`、`unreachable=0`、`failed=0`，
uv 为 `0.13.7` aarch64。该结果关闭了这一普通用户链路在本轮 `v0.1.12` 验收中的
回滚/前滚缺口。
2026-11-26 又在原生 x86_64 Ubuntu 24.04 Docker 严格隔离容器（不是虚拟机）中，用
`v0.1.12` 精确来源 SHA 的安装器和官方签名资产完成 `v0.1.11` 普通用户安装到
`v0.1.12` 升级、重复安装、手工回滚/前滚、全新系统安装，以及普通用户 launcher 和
`doctor --no-network` 检查。由该签名包执行的 user-only Playbook 只覆盖 Git + uv：
首次 `changed=11`，第二次 `changed=0`、`unreachable=0`、`failed=0`，
uv 为 `0.13.7` x86_64。

上述容器结果不能替代完整 amd64 虚拟机验收，也未覆盖 Node/Go 复杂迁移或全部交互配置。
ARM64 真实 VM 结果也只覆盖本轮记录的安装生命周期和 Git + uv 子集，未完成完整交互
Playbook 或全系统 bootstrap。真实 WSL2、macOS 系统模式、由已安装签名包执行完整 Playbook、
完整 amd64 平台验收仍未完成；已有证据不能外推到这些平台或流程。

注意：这里只固定了 Release，未固定安装器本身。完整的安装位置、
`--no-run`、受限网络镜像、升级、回滚和供应链边界见
[安装、升级与回滚](docs/INSTALLATION.md)。
安装后的 `versions`、`verify`、`update`、`rollback`、旧版元数据限制和锁恢复见
[安装器生命周期、验证与恢复](docs/INSTALLER_LIFECYCLE.md)。

### 从源码运行（CI 与高级用户）

```bash
git clone https://github.com/sunpcm/DevOpsToolkit.git
cd DevOpsToolkit

# Ubuntu 24.04 / WSL2 Ubuntu 24.04 控制端；Ubuntu 22.04 只作为远程受管目标
sudo apt update
sudo apt install -y python3 python3-venv git

python3 -m venv .venv
.venv/bin/python -m pip install 'ansible-core==2.21.4'

# 仅密码 SSH 登录需要
sudo apt install -y sshpass

# 安装项目需要的 Ansible collection
.venv/bin/ansible-galaxy collection install -r ansible/requirements.yml
export PATH="${PWD}/.venv/bin:${PATH}"
```

Linux 控制端仅支持 x86_64/aarch64 的 Ubuntu 24.04；WSL 初始化还要求可验证的 WSL2 内核，
WSL1 会在任何 apt/系统配置前被拒绝。远程受管 Ubuntu 22.04/24.04 也只支持这两种架构。

macOS 源码控制端同样使用隔离 runtime；先确认 `python3 --version` 为 3.12–3.14：

```bash
python3 -m venv .venv
.venv/bin/python -m pip install 'ansible-core==2.21.4'
.venv/bin/ansible-galaxy collection install -r ansible/requirements.yml
export PATH="${PWD}/.venv/bin:${PATH}"
# macOS 控制端推荐使用 SSH 私钥认证
```

### 使用交互式向导

```bash
./bin/devops-toolkit
```

向导会依次选择：

- WSL2、Ubuntu 或 user-only 模式。
- 密码或私钥认证。
- 目标用户，以及密码、公钥、两者或保留已有凭据。
- 批量选择 Shell、Git、uv、Node.js、Go、Linuxbrew、Docker、Nginx、UFW 等组件。
- Node.js 和 Go 的精确版本。

无需编辑 inventory 或变量文件。密码只用于内存中生成 SHA-512 哈希；inventory 和变量写入权限为 `0600` 的临时目录，执行结束自动删除。成功执行后只记住组件、Git 身份和工具版本等非敏感选择，高风险选项仍会逐次确认。

WSL2 模式需要：

```bash
sudo ./bin/devops-toolkit
```

如果已经以 root 登录一台全新 Ubuntu 服务器，也可以 clone 本项目后直接运行 `./bin/devops-toolkit`，选择 `Ubuntu` → `当前服务器本地执行`，无需创建 inventory。

### 手工配置（适合 CI 和长期自动化）

修改前先备份：

```bash
cp ansible/group_vars/all.yml "ansible/group_vars/all.yml.bak.$(date +%Y%m%d_%H%M%S)"
vim ansible/group_vars/all.yml
```

新建目标用户时，至少提供一种登录凭据：

```yaml
target_authorized_keys:
  - "ssh-ed25519 AAAA... your-device"

# 或使用 openssl passwd -6 生成的密码哈希
target_password_hash: "$6$..."
```

### 执行对应入口

WSL2：

```bash
sudo ./bin/wsl-bootstrap developer
```

Ubuntu 服务器：

```bash
cp ansible/inventories/ubuntu.ini.example ansible/inventories/ubuntu.ini
vim ansible/inventories/ubuntu.ini

# root 密钥登录
./bin/ubuntu-bootstrap ansible/inventories/ubuntu.ini developer \
  --private-key ~/.ssh/id_ed25519

# root 密码登录则使用 --ask-pass
```

若修改 SSH 端口，`ubuntu-bootstrap` 只执行安全准备阶段：SSH 与 UFW 同时保留当前端口和新端口。
从控制端确认目标普通用户能通过新端口登录并使用 sudo 后，改用该普通用户的新端口 inventory 执行：

```bash
./bin/ubuntu-ssh-finalize ansible/inventories/ubuntu-finalize.ini developer \
  --private-key ~/.ssh/id_ed25519 \
  -e @ansible/your-vars.yml \
  -e ssh_finalize_key_verified=true
```

finalize 临时保护已验证的新 SSH 端口，切换后重建普通用户连接，再收敛受管 UFW profile；
全部成功后才移除临时保护。若 UFW 阶段失败，不要假定旧 root 端口可用，应按输出从新端口
检查并使用相同配置重跑。交互式向导仅在“连接私钥对应的公钥已写入目标用户且目标用户有免密 sudo”时自动执行第二阶段；
否则停在可恢复的双端口准备态。

已有普通用户：

```bash
cp ansible/inventories/user-only.ini.example ansible/inventories/user-only.ini
vim ansible/inventories/user-only.ini

# 用户密钥登录
./bin/user-only ansible/inventories/user-only.ini \
  --private-key ~/.ssh/id_ed25519

# 用户密码登录则使用 --ask-pass
```

## 默认安装内容

- Zsh、Oh My Zsh 和常用插件
- Git 用户配置
- uv、NVM、Node.js、goenv/Go
- 系统托管的 Linuxbrew 和现代 CLI 工具
- WSL2 Windows 目录与剪贴板集成
- Ubuntu 可选 Docker、Nginx、UFW 和 SSH 加固

所有功能均由 [公共变量](ansible/group_vars/all.yml) 控制。Docker 和 Nginx 默认关闭；SSH 禁用 root/密码登录默认关闭。

## 安全边界

- user-only 拒绝 root，且要求登录用户、目标用户和 HOME 所有者一致。
- user-only 默认不使用 sudo；它会按所选组件检查 `git`、`zsh`、`curl`、`bash`、`tar`、`cc`、`make`。
- 显式允许白名单 apt 安装后会重新检查实际命令；依赖仍缺失时会 fail closed，不把 apt 成功当成工具可用。
- Oh My Zsh、插件、Linuxbrew 和语言工具使用集中版本配置，重复执行不会自动跟随上游分支。
- 设置 `user_only_allow_system_dependencies=true` 后，只允许通过 sudo 安装上述白名单依赖。
- 不在 inventory 中保存 SSH 密码或 sudo 密码。
- 默认开启 SSH 主机指纹校验。
- Release 同时执行 SHA256 与 Sigstore/Cosign 身份验证，任一失败都不会切换已安装版本。
- 基础 Zsh 配置写入 `~/.config/devops-toolkit/shell.zsh`；语言工具环境写入独立的
  `environment.sh` 并由 `.profile`/`.zshrc` 托管区块加载，因此关闭基础 Shell 管理不会让已选工具从 PATH 消失。

## 文档

- [安装、升级与回滚](docs/INSTALLATION.md)
- [发布流程](docs/RELEASING.md)
- [发布供应链安全与 GitHub 加固](docs/SUPPLY_CHAIN_SECURITY.md)
- [三个场景完整使用指南](docs/GETTING_STARTED.md)
- [交互式向导说明](docs/INTERACTIVE.md)
- [配置、安全与故障排查](docs/CONFIGURATION.md)
- [Multipass 真实环境测试](docs/MULTIPASS_TESTING.md)
- [跨平台 VM 与正式 Release 验收](docs/PLATFORM_ACCEPTANCE.md)
- [依赖审计与 runtime 物料清单](docs/DEPENDENCY_AUDIT.md)
- [ACME 证书实验组件（暂缓，未进入主线 Release，暂勿用于生产）](AcmeConfig/README.md)；[独立维护边界决策](docs/ACME_BOUNDARY.md)
- [历史文档](archive/README.md)

## 验证代码

```bash
# 首次或依赖更新后显式创建仓库内隔离环境
./scripts/verify-dev.sh --bootstrap --python /path/to/python3.12-3.14

# 执行全部静态检查
./scripts/verify-dev.sh
```

该入口使用 `requirements-dev.txt` 中固定的工具版本和 `.verify-dev/` 隔离环境，覆盖 ShellCheck、
Ansible lint/语法、YAML、Ruff、workflow 语法、secret 扫描、安装器失败边界、Release 包内容、
Sigstore 身份参数、Action 固定引用，以及全局提权、主机指纹和弃用模块检查。

Ubuntu 22.04/24.04 系统级验证使用严格命名的一次性实例，详见
[Multipass 真实环境测试](docs/MULTIPASS_TESTING.md)。不要在长期保留的 Multipass 实例上测试 SSH 端口切换。

## 历史实现

旧 `wsl-dev/`、`ubuntu-server/` 入口和根目录兼容 Playbook 已全部移入 `archive/`。
它们仅用于追溯，不能执行、不能作为配置来源，也不会进入 Release 包。历史报告只证明其记录的
精确提交和平台，不能替代当前改动或发布门禁的全量真实验收。当前只支持 `bin/` 与 `ansible/`
下的入口和实现；尚未关闭的验收项见 [TODO](TODO.md)。
