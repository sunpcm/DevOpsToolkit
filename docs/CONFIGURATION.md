# 配置、安全与故障排查

## 修改配置

当前统一实现只使用：

```text
ansible/group_vars/all.yml
```

旧 Ansible 实现位于 `archive/legacy-implementations/`，仅用于历史追溯，不能执行或作为配置来源。

修改前备份：

```bash
cp ansible/group_vars/all.yml "ansible/group_vars/all.yml.bak.$(date +%Y%m%d_%H%M%S)"
vim ansible/group_vars/all.yml
```

## 常用变量

### 账户和认证

| 变量 | 默认值 | 说明 |
|---|---|---|
| `target_user` | 空 | WSL/Ubuntu 入口通过命令行传入；user-only 自动使用登录用户 |
| `target_password_hash` | 空 | 新用户密码哈希，不接受明文密码 |
| `target_authorized_keys` | `[]` | 新用户 SSH 公钥列表 |
| `target_passwordless_sudo` | `false` | 是否授予目标用户 `NOPASSWD:ALL` |

新用户至少需要密码哈希或 SSH 公钥。已有用户不会被强制重置密码。

目标用户会加入 `sudo` 组。如果新用户只配置了 SSH 密钥而没有可用密码，交互式 sudo 无法输入账户密码；
此时应根据安全策略设置账户密码，或在向导中明确确认启用 `target_passwordless_sudo`。
`NOPASSWD:ALL` 权限很高，默认保持关闭；bootstrap 向导每次都会显示该选择，避免失败重跑时静默改变
已有账户的 sudo 策略。

### 用户环境

| 变量 | 默认值 | 说明 |
|---|---:|---|
| `configure_shell` | `true` | 基础 Zsh 环境、常用别名和提示工具初始化 |
| `install_oh_my_zsh` | 跟随 `configure_shell` | 安装并加载 Oh My Zsh 和固定版本插件 |
| `configure_git` | `true` | Git 全局配置 |
| `configure_uv` | `true` | uv |
| `configure_node` | `true` | NVM 和 Node.js |
| `configure_go` | `true` | 在目标用户 HOME 内安装固定版本的 goenv 和 Go |
| `configure_homebrew_environment` | `true` | 在 Shell 中加载已有 Linuxbrew |
| `configure_wsl_integration` | `true` | WSL Windows 互操作配置 |
| `enable_wsl_docker_integration` | `true` | 检查 Docker Desktop 可用性 |

uv、NVM/Node、goenv/Go 和共享 Linuxbrew 的环境加载写入独立的
`~/.config/devops-toolkit/environment.sh`，由 `.profile` 和 `.zshrc` 各自的托管区块加载，
不依赖 `configure_shell=true`。`install_oh_my_zsh=true` 则必须同时启用
`configure_shell`；交互向导遇到不兼容组合会明确提示并关闭 Oh My Zsh。

`configure_homebrew_environment=true` 但 `/home/linuxbrew/.linuxbrew/bin/brew` 不存在时，
角色会给出警告并保留带存在性判断的 loader，不会伪装成成功加载，也不会让整次配置失败。
以后由系统级流程安装共享 Linuxbrew 后，新 Shell 会自动加载它。

Git 身份默认留空，不会写入虚假姓名或邮箱：

```yaml
git_user_name: "Your Name"
git_user_email: "you@example.com"
git_editor: nvim
```

工具版本均集中配置并按实际版本校验。uv 不执行远程安装脚本，而是按 CPU 架构下载固定版本的官方发布包，先校验仓库内固定的 SHA256，再复制 `uv`/`uvx`。下例摘自当前未发布候选源码，其中 Go `1.27.4` 是候选安全修复；正式 `v0.1.12` 发布时 Go 仍为 `1.27.3`：

```yaml
uv_version: "0.13.7"
uv_artifacts:
  x86_64:
    archive: uv-x86_64-unknown-linux-gnu.tar.gz
    sha256: c5221ff41b7892bfc223543883600125f6a47fe845093e0f5bdff4f359196d83
  aarch64:
    archive: uv-aarch64-unknown-linux-gnu.tar.gz
    sha256: 71279f8d3c67241e807b9d8db872d1bf541579fb9f08b7d1eb1682196d1e57dc
uv_release_base_url_default: "https://github.com/astral-sh/uv/releases/download/{{ uv_version }}"
nvm_version: 4e8758a801eea9479b32a904f31093e410ddaba4
node_version: "24.22.2"
goenv_version: "3.1.4"
goenv_source_commit: 66571a3851c83e1341dce284aba907964c3d6a48
goenv_artifacts:
  x86_64:
    archive: goenv_3.1.4_linux_amd64.tar.gz
    sha256: 6fe050330f1fc14b3cdd84467a76e93245817bb9526629f1ae0e25d0c6d3baab
    binary_sha256: 5a37b77bc5ba4f8cdb973b46b270f4d69c9ed381aeace7f3a967a461f7ec2f79
  aarch64:
    archive: goenv_3.1.4_linux_arm64.tar.gz
    sha256: 990847f599b36a8bf6f933cbc6fe475220813db0d805741e2a9a785ab1ecd162
    binary_sha256: a25cb3515c70c71a0be23539522a7d96009d332a558d82f008f3313eb966b81a
go_version: "1.27.4"
```

上述 uv `0.13.7`、NVM/Node 与 Go `1.27.3` 已随 `v0.1.12` 签名发布；示例中的
Go `1.27.4` 只属于当前未发布候选。2026-11-11 曾在一次性 Ubuntu
22.04/24.04 ARM64 VM 上完成限定的 user-only 组件升级验收：二次运行
`changed=0`、`unreachable=0`、`failed=0`，
严格主机指纹 SSH 后的新 Bash/Zsh 登录版本正确，旧 goenv v2 + Go `1.26.7`、插件、
自定义 Go 策略 hash、旧 Node `24.11.1`/托管 Go `1.27.1` 可执行文件和 NVM 用户文件均保留。
2026-11-26 的 x86_64 Ubuntu 24.04 Docker 严格隔离容器则只验证了已安装 `v0.1.12` 签名包的
user-only Git + uv 子集：首次 `changed=11`，第二次
`changed=0`、`unreachable=0`、`failed=0`，uv 为 `0.13.7` x86_64。
Ubuntu 24.04 ARM64 Multipass 真实 VM 也验证了相同的已安装包 Git + uv 子集：
首次 `changed=11`，第二次 `changed=0`、`unreachable=0`、`failed=0`，uv 为
`0.13.7` aarch64。
依赖审计在声明的 17 个目标中为 0 匹配、0 未完成，但不覆盖 collections、预编译二进制、
apt/Homebrew、二进制 SBOM 和未登记传递依赖；这些组件结果也不替代完整 x86_64 VM/平台、
WSL2 或已安装包执行完整交互 Playbook、全系统 bootstrap 的验收。

2026-11-26 的 ARM64 runtime 审计发现了正式 `v0.1.12` 的两个受影响坐标：Go 标准库
`1.27.3` 与 runtime pip `24.0`；审计结果为 26 个目标、2 个受影响、0 个未完成。
当前未发布候选已改固定 Go `1.27.4` 和 pip `26.3`，精确坐标 OSV 查询均为 0 匹配，
但候选尚未发布。对已安装 `v0.1.12` 包执行的 Go `1.27.3`→`1.27.4` override patch
测试在 ARM64 通过，二次运行 `changed=0`，旧版本、用户“禁用工具”策略及旧目录 sentinel
保留；该测试没有验证复杂 goenv v2 迁移或完整候选。

goenv v3 使用经 SHA256 校验的官方预编译包，安装到当前用户的
`~/.local/share/devops-toolkit/goenv-bin`；数据和 Go 版本继续使用
`~/.local/share/devops-toolkit/goenv`。不会执行上游安装脚本，也不会删除既有 v2 Git checkout。
每次运行都先核对现有可执行文件的固定 SHA256；不匹配时重新下载已校验归档，
在摘要与版本都核对通过前不会执行该文件。
受限网络可通过 `DEVOPS_TOOLKIT_GOENV_RELEASE_BASE_URL` 指向同版本的可信 HTTPS 镜像；
仓库内固定的架构归档名与 SHA256 仍必须匹配。
上游 goenv v3 默认会在安装 Go 后获取 `@latest` 开发工具；新的数据目录会写入
`default-tools.yaml` 关闭该隐式行为。若该文件已存在，保留用户配置并提示，
不擅自覆盖用户选择；已启用额外工具时默认拒绝安装，只有明确设置
`goenv_allow_default_tools=true` 才允许这些可能未固定版本的下载。

受限网络可以通过控制端环境变量覆盖 uv 的版本目录，所有入口都会继承该值：

```bash
DEVOPS_TOOLKIT_UV_RELEASE_BASE_URL="https://可信镜像.example/astral-sh/uv/releases/download/0.13.7" \
  ./bin/ubuntu-bootstrap ansible/inventories/ubuntu.ini developer
```

覆盖地址必须是 HTTPS，且仍会使用 `uv_artifacts` 中固定的 SHA256 校验下载结果。镜像不能改变
版本、架构或完整性约束；不要把变量指向自动跟随 `latest` 的地址。

交互式向导启用 Node.js 或 Go 时会询问精确版本，并通过 extra vars 覆盖本次执行；手工 Playbook 和 CI 仍以这里的公共变量为准。系统 Python 不由工具切换，项目 Python 应使用 uv 管理。

Oh My Zsh、插件和 Linuxbrew 固定到不可变 Git commit。升级时应修改对应 revision，先在测试机运行两次幂等验证，再推广到正式机器。不要把 revision 改回 `main`、`master` 或开启自动更新，否则不同时间部署的机器可能得到不同结果。

### 系统组件

| 变量 | 默认值 | 说明 |
|---|---:|---|
| `install_linuxbrew` | `true` | root 场景安装系统托管 Linuxbrew |
| `install_docker` | `false` | Ubuntu 安装 Docker CE |
| `install_nginx` | `false` | Ubuntu 安装并启动 Nginx |
| `enable_firewall` | `true` | Ubuntu 启用 UFW |
| `configure_ssh` | `true` | 管理 OpenSSH drop-in |
| `ssh_port` | `22` | SSH 监听端口及 UFW 放行端口 |
| `disable_root_login` | `false` | 禁止 SSH root 登录 |
| `disable_password_auth` | `false` | 禁止 SSH 密码认证 |

Docker APT 签名公钥使用官方 Ubuntu 仓库地址和 `docker_apt_gpg_sha256` 固定摘要。
已有文件摘要匹配时，Ansible 不再为每次重跑访问下载站；文件缺失或摘要不匹配时才重新下载并验证，
失败则停止，不接受未经校验的密钥。Docker 轮换公钥时，应先独立核对官方来源与指纹，
再更新摘要并完成两版 Ubuntu VM 回归。

防火墙默认只放行 SSH。启用 Nginx 不会自动开放 80/443，需要显式添加：

```yaml
firewall_allowed_ports:
  - { port: "{{ ssh_port }}", proto: tcp }
  - { port: "80", proto: tcp }
  - { port: "443", proto: tcp }
```

这些端口统一写入名为 `DevOpsToolkit` 的 UFW application profile。配置删除端口后，`ufw app update DevOpsToolkit` 只收敛该 profile 关联的规则，不删除或改写管理员手工创建的其他 UFW 规则。不要把人工规则也命名为 `DevOpsToolkit`。

## 使用 Vault 保存敏感变量

```bash
ansible-vault create ansible/secrets.yml
```

示例：

```yaml
target_password_hash: "$6$..."
```

执行时：

```bash
./bin/ubuntu-bootstrap ansible/inventories/ubuntu.ini developer \
  --private-key ~/.ssh/id_ed25519 \
  --ask-vault-pass -e @ansible/secrets.yml
```

不要提交以下内容：

- SSH 私钥
- 明文密码
- Vault 密码文件
- 包含真实密码的 inventory

SSH 公钥可以提交，但更推荐放在环境专用变量文件中。

## 权限模型

### WSL2 和 Ubuntu

- 系统角色明确使用 `become: true`。
- root profile 只写 `/root/.config/devops-toolkit` 和 root Shell source 区块。
- user profile 切换为目标用户后，只写 passwd 数据库返回的目标 HOME。
- Linuxbrew 使用独立 `linuxbrew` 系统账号管理共享目录。

### user-only

- Playbook 全局 `become: false`。
- 只有显式开启依赖安装例外时，单个 apt 任务提权。
- 不允许把 user-only 当作 root 或任意用户配置器使用。
- goenv 及其 Go 版本安装在当前用户的 `~/.local/share/devops-toolkit/goenv`，不再依赖共享 Linuxbrew。旧实现产生的 `~/.goenv` 不会被自动删除。

## 功能开关的关闭语义

关闭功能时，只自动删除能够确定由 DevOpsToolkit 独占管理的内容：

- `configure_shell=false`：删除基础 Zsh source 区块和托管 `shell.zsh`，但不会影响已启用语言工具的独立环境 loader。
- uv、Node、Go 和 Linuxbrew 环境开关全部关闭：删除 `.profile`/`.zshrc` 的环境 source 区块及托管 `environment.sh`。
- `configure_wsl_integration=false`：删除托管 WSL source 区块和 `wsl.sh`。
- `target_passwordless_sudo=false`：删除 `90-devops-toolkit-<user>` sudoers 文件。

出于数据安全考虑，不会自动删除 `.oh-my-zsh`、`.nvm`、`.goenv`、uv、Docker、Nginx、Linuxbrew 或用户自己的 Git 配置。安装类开关表示“是否安装或继续管理”，不表示卸载。卸载系统软件和用户工具应单独执行并先备份数据。

## SSH 变更安全流程

修改 SSH 前备份配置：

```bash
ssh root@SERVER 'cp /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak.$(date +%Y%m%d_%H%M%S)"'
```

SSH 变更是显式两阶段事务。`ubuntu-bootstrap` 的 prepare 阶段使用
`/etc/ssh/sshd_config.d/99-devops-toolkit.conf`，先检查新端口未被其他进程占用，再让传统
`ssh.service` 或 socket 激活的 `ssh.socket` 同时监听当前端口和新端口；UFW 的受管 profile
也同时放行两者。prepare 不会新应用 root/password 禁用，但会保留已经生效的托管加固。

每次写入都会先执行：

```bash
/usr/sbin/sshd -t
```

prepare 成功后，在控制端建立全新的目标普通用户连接，不要复用 root ControlMaster：

```bash
ssh -F /dev/null -o IdentitiesOnly=yes -i ~/.ssh/id_ed25519 \
  -p 2222 developer@SERVER 'sudo true'
```

然后把 finalize inventory 的 `ansible_user` 和 `ansible_port` 分别设为目标普通用户和新端口，执行：

```bash
./bin/ubuntu-ssh-finalize ansible/inventories/ubuntu-finalize.ini developer \
  --private-key ~/.ssh/id_ed25519 \
  -e @ansible/your-vars.yml \
  -e ssh_finalize_key_verified=true
```

finalize 会拒绝 root 连接、错误端口，以及在禁用密码认证时未经显式确认的密钥验证。启用 UFW 时，
它先以独立的 `DevOpsToolkitSSHFinalizeGuard` profile 临时放行已验证的新端口，再收敛单一
SSH 端口并应用认证策略；强制建立一次全新普通用户连接后，才从主 UFW profile 移除旧端口。
主 profile 和新连接均通过后才清理临时 guard。prepare 失败时旧端口与原认证方式仍保留；
finalize 若在 SSH 收敛后、UFW 收敛前失败，旧端口可能已关闭，但临时 guard 会保留新端口，
并再次检查普通用户连接。不要假定旧 root 端口可用，也不要提前删除 guard。先用以下只读命令
检查实际状态，再使用原 inventory、变量文件和密钥重跑上面的 finalize 命令：

```bash
sudo /usr/sbin/sshd -t
sudo ss -lntp
sudo ufw app info DevOpsToolkit
sudo ufw app info DevOpsToolkitSSHFinalizeGuard
sudo systemctl status ssh.service ssh.socket --no-pager
```

如果仅临时 guard 清理失败，主 profile 与新连接已在此前验证；仍应检查实际状态，
不要把清理错误误认为旧端口已恢复，也不要手工删除未知的 UFW 规则。

如果要删除管理配置，先验证主配置和其他 drop-in 能维持正确登录方式：

```bash
sudo /usr/sbin/sshd -t
sudo ls -la /etc/ssh/sshd_config.d/
```

确认无误后才删除文件并重启 SSH。删除会改变远程登录行为，必须保持备用控制台或现有会话。

## 故障排查

### 提示找不到 Ansible collection

```bash
ansible-galaxy collection install -r ansible/requirements.yml
```

### 新用户没有登录方式

错误原因：用户不存在，同时 `target_password_hash` 和 `target_authorized_keys` 都为空。

处理：配置其中一种凭据，或先由管理员创建该用户。

### user-only 提示缺少 tar、curl、git 或 zsh

推荐让管理员安装：

```bash
sudo apt update
sudo apt install -y tar curl git zsh
```

不要为了绕过检查而启用全局 sudo。

### user-only 拒绝 HOME

检查远端账户数据库和当前环境：

```bash
whoami
printf '%s\n' "$HOME"
getent passwd "$(whoami)"
```

三者必须对应同一个普通用户及真实 HOME。通过 `sudo su`、错误的 SSH 用户或手工覆盖 HOME 都会被拒绝。

### 修改 SSH 后无法新建连接

不要关闭原会话。执行：

```bash
sudo /usr/sbin/sshd -t
sudo systemctl status ssh --no-pager
sudo ss -lntp
sudo ufw status verbose
```

检查 prepare/finalize inventory 的用户和端口、`ssh_port`、UFW profile、目标用户公钥及 sudo
是否一致。不要通过删除旧端口或手工关闭 root/password 登录来“修复”未完成的 prepare。

### WSL Docker 检查失败

确认：

1. Windows Docker Desktop 已启动。
2. Docker Desktop 已为该 WSL 发行版启用 Integration。
3. 目标用户运行 `docker version` 成功。

如果不需要 Docker 检查：

```yaml
enable_wsl_docker_integration: false
```

## 开发验证

```bash
./tests/verify-ansible.sh
git diff --check
```

静态检查通过不代表系统级运行一定安全。SSH、UFW、用户创建和 Docker 安装必须先在临时 VM 验证首次执行与第二次幂等执行。

在测试目标上真实执行两次并要求第二次 `changed=0`：

```bash
./tests/verify-idempotence.sh -- \
  ./bin/user-only ansible/inventories/user-only.ini \
  --private-key ~/.ssh/id_ed25519
```

该命令会真实修改目标机，不要直接拿生产服务器作为首次验证环境。
