# 安装器生命周期、验证与恢复

本文适用于包含生命周期命令的 DevOpsToolkit 安装。`versions` 和 `verify` 只读；
`update` 和 `rollback` 只修改同一安装根的版本选择，不卸载 Release、不删除 runtime，
也不清理用户数据。

未签名源码 checkout 中的这些命令仍属于候选代码。Release 的供应链保证只覆盖经过
SHA256 和 Sigstore/Cosign 身份验证的签名资产；`main/install.sh` 本身仍是可变输入，
高安全环境应先审查并固定安装器。

## 命令

安装后的统一入口是 `devops-toolkit`。以下固定版本仅为命令参数示例，
先确认目标为已发布的签名 Release；rollback 目标还必须已安装：

```bash
devops-toolkit versions
devops-toolkit verify
devops-toolkit verify v0.1.12
devops-toolkit update
devops-toolkit update "${VERSION:?请先设置目标签名版本}"
devops-toolkit rollback v0.1.12
```

- `versions` 列出 `releases/` 下的有效版本，并用 `*` 标记 `current`。
- `verify` 默认验证 `current`，也可以验证一个已安装的明确版本。
- `update [VERSION]` 调用当前已验证 Release 内固定的本地 installer，从官方 Release
  资产更新；省略版本时由该 installer 选择 latest。
- `rollback VERSION` 先验证目标版本，再原子替换 `current`；成功后只报告，不执行向导。

所有错误使用中文输出。`verify` 完整通过返回 `0`；旧 system 元数据受限时返回 `2`；
其他验证或参数错误返回非零。验证失败、更新失败或回滚目标不可用时，命令不会把失败状态
报告为成功。

## 新安装的 receipt 范围

包含内置 collections 的新 Release 安装后，安装器会在 Release 根目录生成
`.install-receipt.json`。receipt：

- 绑定版本、安装模式、已验证 archive SHA256 和锁定
  `ansible-core==2.21.4`；
- 记录安装时每个普通文件的相对路径、SHA256、大小和文件 mode；
- 拒绝绝对路径、`..`、重复记录、符号链接、未知普通文件和非普通文件；
- 允许 Python 正常生成且没有写入 receipt 的 `__pycache__/` 缓存目录，但该例外只匹配
  真实目录名 `__pycache__`，不忽略 `.cache/` 或伪装成缓存目录的符号链接。

receipt 证明的是“安装时登记文件在之后没有发生内容或文件 mode 变化”。它不会重新执行
Sigstore 来源证明，也不把目录权限、未登记文件或整个系统的状态纳入密码学证明。来源可信
仍来自安装时的 SHA256 与 Sigstore/Cosign 身份验证。

## 兼容旧安装

`v0.1.12` 等没有 receipt 的旧安装继续使用明确的 legacy 验证范围，安装器不会把现有文件
重新 hash 后回填成 receipt，也不会修改旧签名 payload。legacy 验证核对：

- `VERSION`、CLI 入口和隔离 runtime；
- 可读的 `.release-sha256`；
- `.collections-ready`，并要求其值等于 archive SHA；
- collection lock、marker、顶层 canonical
  `ansible_collections/<namespace>/<name>/MANIFEST.json` 及版本集合；
- collection 全树不含符号链接。

legacy 验证不逐文件比较整棵 Release，也不重新证明 Sigstore 来源。旧安装的
`.release-sha256` 或 `.collections-ready` 如果是 root-only，普通用户不会为了让命令变绿
而提升权限或修改旧文件。命令会在完成可读边界和 runtime 检查后输出“验证受限”、列出
未完成的 SHA 检查并返回 `2`；完整验证需在受控终端以 root 重新执行同一 `verify` 命令。

不带 receipt 的旧版本即使当前文件 hash 可算，也不能据此倒推出安装时的官方签名来源。

## 系统安装边界

系统模式先根据实际安装根、文件所有权和调用身份建立信任，再读取 receipt、执行本地
installer 或运行 Release 入口。不能通过 receipt 自报的 `install_mode`、用户可控环境变量
或待验证元数据把 system 降级成 user。

- `/opt/devops-toolkit`、`/usr/local/bin`、现有 runtime、tools 和相关父路径必须由 root
  持有，且不能由 group/other 写入；
- 系统路径中的符号链接必须可解析到 root 持有的非可写目标，逃出安装根或不安全的目标会
  被拒绝；
- 系统 Release、runtime、installer 和入口必须先通过所有权、类型、可写位和符号链接检查；
- 普通用户可以对系统安装执行只读 `versions`/`verify`，但 `update`、`rollback` 和其他
  状态修改仍只能由 root 执行，命令不会自动调用 `sudo`；
- root 不能借此修改普通用户 HOME 中的安装；
- system mutator 不继承不可信 `PATH`、Python 加载变量或安装位置覆盖，只保留必要的代理，
  并保留已经由安装器重新校验的可信显式 `DEVOPS_TOOLKIT_SYSTEM_PYTHON`。

包含 lifecycle 的新 system 安装把 `.release-sha256`、`.collections-ready` 和 receipt
写为 root 持有、group/other 不可写但可读的 `0644` 元数据；runtime 保持 root 持有和
不可由 group/other 写入，同时满足普通用户只读与遍历。已经存在的旧 root-only 元数据不做
追溯修改。

## 互斥、信号和中断恢复

同一安装根只允许一个安装、update 或 rollback 修改操作。锁是
`<install-base>/.install.lock`；竞争操作会失败，并说明已有锁的 PID、token 和恢复边界。
正常结束、可处理的 `HUP`、`INT`、`TERM`、`QUIT` 后，命令释放自己持有的锁。

`SIGKILL`、断电或主机崩溃可能留下 stale lock。安装器不会根据 PID 复用、超时或猜测自动
删除未知锁：

```bash
ps -p <锁中记录的PID> -o pid=,lstart=,command=
```

确认该进程已经退出后，人工把整个 `.install.lock` 移到单独恢复目录，再重试。不要删除
`releases`、`runtime`、`current` 或用户 HOME 中的未知数据来“修锁”。

新 Release 先在 `releases/.install-<version>.*` 中 staging，并登记本轮 PID、token 和
stage 路径。只有本轮明确创建且尚未发布的 stage 可由本轮 trap 清理，且只删除与 token
匹配的项。失败或信号不会切换 `current`，旧版本继续可用；已存在的完整 release、runtime 和
未知目录不会被自动删除。

失败后先按错误信息确认：

- 网络、签名或归档问题通常可以修复后重试；
- 缺失或不完整的 runtime 需要人工检查，安装器不会覆盖未知目录；
- stale lock 需要确认进程已退出后人工移走；
- 已切换后的自检失败会尝试把 `current` 原子恢复到上一个已验证版本；恢复失败会明确要求
  人工检查。

## update

`update` 不会执行 `current` 漂移路径中的可变脚本。它先验证当前 `current`，再把已验证
Release 的绝对不可变路径 `<release>/install.sh` 交给 installer。该 installer 仍执行官方
Release 下载、SHA256、Sigstore 身份、内置 collections、runtime 和入口验证，并保留历史
release。

只有明确包含同安装根锁协议的本地 installer 才能被 lifecycle `update` 调用。旧 installer
没有该协议时会安全拒绝。从 `v0.1.12` 首次迁移也不能直接依赖旧 installer 或 lifecycle 命令。
正确迁移方式是：先独立取得并验证新版可信 installer，从官方签名
Release 安装到明确支持 lifecycle 命令的新版本；如果 `current` 已回滚到旧版，再用该可信
新版 installer 前滚。重新安装同一个旧版不会让它获得新锁协议。

installer 成功退出后，显式指定版本时必须确认 `current` 与请求版本一致；若不一致，
报告失败且不覆盖实际状态。随后再次验证新 `current`，并检查自检期间是否发生版本变更。
如果验证失败且 `current` 仍指向本次新版本，命令会尝试
恢复旧版本并再次验证；若竞争进程已经改变 `current`，命令不会覆盖其结果。

## rollback

`rollback VERSION` 只接受 `releases/` 中已经安装且版本格式有效的目录。必须先通过该版本
的 receipt 或 legacy 范围、bundled collection 元数据、隔离 runtime 和 CLI 入口检查；
随后在同一安装根锁内重新读取 `current`，原子切换，再对新 `current` 做一次验证。失败时会
保留或恢复旧 `current`。

新版应优先使用上述受安装根锁保护的命令，而不是手工替换链接。
回滚不删除新版本、新 runtime 或用户数据，也不降低权限检查。包含 lifecycle 的新版本可以
通过 `rollback` 切回不含该命令的旧签名 Release；切换成功后，旧 Release 没有的命令会暂时
不可用。要继续前滚，请使用独立验证过的可信新版 installer 从官方签名 Release 安装。

## 隔离 runtime 和 pip 安全 pin

候选安装器在最终 runtime 路径直接创建
`<install-base>/runtime/ansible-core-2.21.4`，不会再在临时目录创建 venv 后搬迁带有绝对
shebang 的入口。入口自检在正式路径执行真实的 `ansible-playbook --version` 和
`ansible-galaxy --version`。

新 runtime 使用 `venv --without-pip`，不执行发行版预置的旧 pip。固定输入为：

```text
pip 26.3
https://files.pythonhosted.org/packages/07/25/ee8c38ae72d66b844ce8eb9711ba905dba21ca1a8a0c960057c41cd23337/pip-26.3-py3-none-any.whl
sha256:f3b60b20ffaadd4415ed7957212a38ac63fa4c5fa375bd0f4a797777940fad13
```

安装器先用目标 Python 的 `-I -B` 从已校验本地 wheel 临时导入 pip，再以
`--isolated --no-index --no-deps --no-cache-dir` 安装该 wheel；之后才用固定 pip 安装
精确的 `ansible-core==2.21.4`。安装环境使用 `PIP_CONFIG_FILE=/dev/null`，清理
`PIP_TARGET`、`PIP_PREFIX`、`PYTHONPATH` 等重定向或加载变量，只显式保留网络所需的代理。

已有可信 runtime 的 core 有效但 pip 不是 `26.3` 时，只允许在同一安装根锁下用同一个已
校验 wheel 原位升级 pip，不覆写 core 或旧 release。升级后必须重新验证 core 和真实入口；
失败时 `current` 不变，安装器也不会删除已有 runtime。system runtime 升级 pip 后按原有
共享只读约定恢复 `a+rX`，并重新检查 group/other 不可写。

`v0.1.12` 的 Linux ARM64 CPython 3.12 安装样本曾观测到 pip `24.0`，
这不是签名资产中固定的 pip pin；本候选安装器的 pin 不会追溯修改已发布资产，
也不能把一个旧签名版本描述成“已通过更新修复”。

## 自动清理边界

生命周期命令没有自动卸载或清理入口。它们不会删除：

- 其他已安装 Release；
- 正在使用或历史隔离 runtime；
- 用户配置、Playbook 变量、日志或 HOME 数据；
- 所有权或用途未知的 stage、runtime、collection 或 Release 目录。

需要释放磁盘空间时应人工盘点并单独制定保留、备份和删除步骤；不要用清空安装根的方式
解决一次安装失败。

## 测试门禁

`tests/verify-ansible.sh` 离线运行以下与 lifecycle 相关的测试，不需要网络或 VM：

```bash
python3 tests/test-lifecycle.py
python3 tests/test-release-inventory.py
python3 tests/test-multipass-release-acceptance.py
```

`test-lifecycle.py` 覆盖只读命令、receipt 与旧版范围、普通用户 system 受限/完整验证、
`.collections-ready` 比对、`__pycache__` 正常边界、符号链接拒绝、锁竞争与信号释放、
stale lock、stage 恢复、原子 rollback、update installer 固定和失败恢复。

主协调者执行的真实 ARM64/macOS 安装、并发、实际 Playbook、旧 runtime pip 升级、system
root/普通用户验证和两份签名 Release 回滚/前滚，属于独立环境验收；仓库离线门禁本身不启动
VM，也不能替代这些平台证据。
