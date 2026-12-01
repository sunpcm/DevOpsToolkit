# 发布流程

本文是发布操作手册。发布产物的安全模型（SHA256 + Sigstore 双重校验、GitHub 加固）见
[发布供应链安全](SUPPLY_CHAIN_SECURITY.md)，跨架构 VM 报告和 schema 2 契约见
[跨平台 VM 与正式 Release 验收](PLATFORM_ACCEPTANCE.md)。

截至 2026-11-26，最新正式 Release 为 `v0.1.12`，来源提交是
`9ef2afacadc60057d00df0be37ceb1cc72f530cb`，远端 `main` 也指向该提交。
`v0.1.11` 因 Linux `--system` 在切换 `current` 前安全中止而保留为历史签名版本；
修复后的 `v0.1.12` 没有覆盖它。

`v0.1.12` 的发布前 VM 回执绑定同一精确来源 SHA，`result=passed`、`source_dirty=false`，
SHA256 为 `cd8274b4660913fad500389690afae64daad02c7f2094431c31aa0bd1ef0393e`；
受保护 `release` Environment 的审批回执也记录该 SHA 和报告摘要。以下是未来发布必须
重新执行的门禁，历史通过不能替代下一次候选。

发布后又以 `v0.1.12` 的固定安装器和官方签名资产补充了限定安装验收：Ubuntu 24.04
ARM64 Multipass 真实 VM 通过普通用户 `v0.1.11` 安装到 `v0.1.12` 升级、重复安装、
回滚/前滚、系统安装和 Git + uv 子集；原生 x86_64 Docker 严格隔离容器通过同类安装
生命周期，但容器不替代完整 amd64 VM。这些结果只针对已发布 `v0.1.12`，不表示后续
候选或未发布代码已形成正式 Release，也不替代下文的发布前门禁。

## 一条铁律

**绝不要在 GitHub 网页上手动创建 Release。** `release.yml` 工作流由推送 `v*` tag 触发，
它会**自己创建 Release 并上传资产**（`devops-toolkit.tar.gz` 及其 `.sha256`、`.sigstore.json`）。

如果你先手动建了同名 Release，工作流最后一步 `gh release create` 会因
`a release with the same tag name already exists` 失败——**前面的构建和签名都成功，但资产不会上传**，
于是 Release 是空的，`install.sh` 下载不到产物，装不了。

## 发布前检查

先完成独立 PR 复核并合并到 `main`。开发分支的 push 检查验证精确提交，PR 检查验证与
`main` 的模拟合并结果；两者都不能代替合并后提交的检查，更不能代替 tag SHA 的
Release workflow 门禁。当前 `main` 规则要求 quality 与 Python 3.12/3.14 三项检查。

```bash
git fetch origin
git switch main && git pull --ff-only
./scripts/verify-dev.sh             # release.yml 复用同一静态验证入口
git status --short                 # 应为空
test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" || exit 1
```

`release.yml` 会在同一 tag SHA 上调用完整 `env-check.yml`，quality 与 Ansible/Python 矩阵任一失败都会
阻止发布；另一个 push 事件触发的 Validate 运行不能替代这条同 SHA 门禁。
首次使用或 `requirements-dev.txt` 变化后，先显式运行
`./scripts/verify-dev.sh --bootstrap --python /path/to/python3.12-3.14` 创建仓库内隔离环境。

发布前必须核对目标 SHA 实际引用的依赖 pin 和已确认的 security advisory。源码中的 pin 更新
只有在进入候选、通过依赖检查与实际安装验收、再打入签名 Release 后才算形成新的已发布资产；
不能把主线更新描述为已经修改旧版本，也不能把单次数据库零匹配当作完整安全保证。
候选依赖审计必须运行：

```bash
python3 scripts/dependency-audit.py --check-security \
  --output /tmp/devops-toolkit-dependency-audit.md
```

脚本会保留报告；退出码非零可能表示发现有效漏洞、固定值不一致，或任一 OSV 查询因网络、
HTTP、JSON、响应格式或分页上限而未完成。退出 0 只表示脚本声明覆盖的目标均完成查询且当前
未匹配；它不覆盖 collections、uv/goenv/Cosign 预编译二进制、
apt/Homebrew、二进制 SBOM 或未登记的传递依赖，不能据此宣称全面无漏洞。
源码 pin、runtime 快照和 CycloneDX 产物的具体口径见
[依赖审计与 runtime 物料清单](DEPENDENCY_AUDIT.md)。

推 tag 前还必须在隔离测试主机上，为将要发布的精确 commit 手工运行一次性 VM 验收。
该主机须事先具备 Multipass、SSH、Python 3.12–3.14、ansible-core 2.21.4 和已锁定的
collections；新增安装需事先获得机主同意。切到干净的候选提交后执行：

```bash
RELEASE_SHA="$(git rev-parse HEAD)"
test -z "$(git status --porcelain)" || exit 1
test "${RELEASE_SHA}" = "$(git rev-parse origin/main)" || exit 1
REPORT_FILE="$(mktemp "${TMPDIR:-/tmp}/devops-toolkit-vm-report.XXXXXX")"
./tests/multipass-smoke.sh run --with-faults --report "${REPORT_FILE}"
python3 scripts/verify-vm-evidence.py verify-report \
  --report "${REPORT_FILE}" --sha "${RELEASE_SHA}" \
  --expected-arch arm64
shasum -a 256 "${REPORT_FILE}"
```

上例对应当前 macOS Apple Silicon 宿主（宿主 `uname` 为 `Darwin` / `arm64`）；在 AMD64
宿主执行时把 `--expected-arch arm64` 改为 `--expected-arch amd64`。目标架构必须由操作者按
实际验收要求显式给出，不能从文件名或另一平台报告推断。

保留原始报告及其 SHA256 到受控发布记录，不要提交含敏感信息的运行日志。检查报告中的
`result=passed`、`source_sha=${RELEASE_SHA}`、`source_dirty=false`、`test_faults=1`、
`cleanup_status=passed`、`schema=2`、`host_system`、`host_arch` 和两个 guest 的实际
`uname -m`（`guest_architectures`），并确认清理后不存在遗留测试实例。架构别名可以归一化，
但报告必须保留实际观测值。schema 1 仅用于历史归档，当前 `verify-report` 和
`verify-matrix` 会拒绝它；不能把旧报告或手工补写的字段当作当次证据。
`v0.1.12` 的 `main-vm.report` 是发布当时合同下的 schema 1 历史原件，仍可用于审计该次发布，
但不是当前 schema 2 校验器的输入，也不应追溯补写成 schema 2。

当任务明确需要同时收证两份报告时，可在 arm64 与 amd64 原生宿主分别通过单报告校验后，
再执行可选组合校验：

```bash
python3 scripts/verify-vm-evidence.py verify-matrix \
  --amd64-report "${AMD64_REPORT}" \
  --arm64-report "${ARM64_REPORT}" \
  --sha "${RELEASE_SHA}"
```

`verify-matrix` 只合并两份已经完成且同 SHA 的 schema 2 报告，不启动 VM，也不合成缺失证据。
当前既有发布门禁仍要求一份通过的单架构报告；双架构矩阵是可选收证方式，本次没有把既有正式
门禁升级为双架构必需。详细字段、宿主一致性和归档边界见
[跨平台 VM 与正式 Release 验收](PLATFORM_ACCEPTANCE.md)。

报告必须在 8 天内；如果候选提交改变、报告过期、环境不同或失败，重新跑验收。没有安全可用的
一次性 VM 时停止发布，不能用容器或 syntax check 代替。
工作流保存的已验证 collections 中间产物也保留 8 天，以覆盖人工审批窗口；审批前仍须分别核对
VM 报告和中间产物未过期，不能因其中一项尚在有效期内就忽略另一项。

## 发布步骤

完成上述同 SHA VM 验收后，打 tag、推 tag，并在 GitHub 的 `release` Environment 待审批阶段
再次核对报告原件、报告 SHA256、来源 SHA 与 tag SHA。只有证据一致且同 SHA CI 通过，审批人
才批准；不能为了解除等待而直接批准。当前环境限制为 `v*` tag、要求 `sunpcm` 审批且
禁止管理员强制绕过。单维护者自审只是人工暂停点，不是独立第二人复核；GitHub 无法自动
证明本地 VM 报告的真实性。

审批前还要检查 `.github/workflows/release.yml` 中已验证 collections 中间产物的
`retention-days` 为 `8`。它与 VM 报告的 8 天有效期一致，但不会延长过期报告，
也不恢复已经过期的中间产物。
若等待审批导致中间产物过期，不要绕过门禁或手工创建 Release，应保留失败现场，
修复工作流后按新候选 SHA 重做同 SHA VM 验收，并使用未占用的新版本号。

```bash
# 版本号遵循 vMAJOR.MINOR.PATCH。v0.1.2–v0.1.12 均已占用，其中 v0.1.8 的
# Release 虽取消，标签也不可复用。先从已获授权且实时查重的新版本号设置 NEW_VERSION。
VERSION="${NEW_VERSION:?先设置已授权且未占用的 NEW_VERSION}"
git fetch --tags origin || exit 1
if git show-ref --verify --quiet "refs/tags/${VERSION}"; then
  echo "版本号已经使用：${VERSION}" >&2
  exit 1
fi
git tag -a "${VERSION}" origin/main -m "DevOpsToolkit ${VERSION}"
git push origin "${VERSION}"
```

若已配置 GPG/SSH signing key，可把上面 `git tag -a` 那一行替换为签名 tag，
其他检查与推送步骤保持不变；两种创建方式只能选一种，不能在已有同名 tag 上再执行：

```bash
git tag -s "${VERSION}" origin/main -m "DevOpsToolkit ${VERSION}"
```

推送后工作流会：下载并按 lock SHA256 验证固定 collection 归档 → 从归档安装并运行 `verify-ansible.sh` →
将原始归档和已验证 collections 传给全新 release runner → 等待受保护 Environment 的人工审批 →
构建固定名产物 → Cosign 用 GitHub OIDC 签名 → 自校验 Sigstore 身份与打包版本 →
从已验签归档生成 collection-only CycloneDX inventory 并上传为 Actions artifact →
创建 Release 并上传三个资产。release runner 本身不会从 PyPI 或 Ansible Galaxy 安装依赖。

inventory artifact 名称为 `release-inventory-<tag>-<source-sha>`，保留 8 天。它不进入
Release asset 列表，也没有单独签名；它证明的是该次 Actions run 中，已经通过 Sigstore 身份和
SHA256 校验的固定归档包含哪些锁定 Ansible collections。它不覆盖 runtime、系统包、预编译二进制
或完整依赖图，不能称为完整 SBOM。inventory 生成或上传失败时，工作流不会继续创建 Release。

## 发布后验证

```bash
gh run watch $(gh run list --workflow=Release --limit 1 --json databaseId -q '.[0].databaseId')
gh release view "${VERSION}" --json assets -q '.assets[].name'
```

必须只看到三个正式 Release 资产：

```
devops-toolkit.tar.gz
devops-toolkit.tar.gz.sha256
devops-toolkit.tar.gz.sigstore.json
```

collection inventory 不在上述列表中。应在 artifact 的 8 天保留期内从同一次 Actions run 下载并
核对：

```bash
RUN_ID="$(gh run list --workflow=Release --limit 1 --json databaseId -q '.[0].databaseId')"
RELEASE_SHA="$(gh run view "${RUN_ID}" --json headSha -q '.headSha')"
EVIDENCE_DIR="$(mktemp -d)"
gh run download "${RUN_ID}" \
  --name "release-inventory-${VERSION}-${RELEASE_SHA}" \
  --dir "${EVIDENCE_DIR}"
python3 -m json.tool \
  "${EVIDENCE_DIR}/devops-toolkit-${VERSION}-${RELEASE_SHA}-release-inventory.cdx.json" >/dev/null
rm -rf "${EVIDENCE_DIR}"
```

下载成功只证明 Actions artifact 可读取且 JSON 语法有效；inventory 自身没有独立签名，不能把
这次检查表述为 inventory 已签名或已成为第四个 Release asset。

确认签名 tarball 内包含精确的 collection 标记：

```bash
TMP_DIR="$(mktemp -d)"
gh release download "${VERSION}" --pattern devops-toolkit.tar.gz --dir "${TMP_DIR}"
tar -xOf "${TMP_DIR}/devops-toolkit.tar.gz" \
  devops-toolkit/collections/.bundled-collections
rm -rf "${TMP_DIR}"
```

应只输出：

```text
lock-sha256=<ansible/collections.lock.json 的 64 位 SHA256>
ansible.posix=2.2.2
community.general=13.4.0
community.library_inventory_filtering_v1=1.1.5
```

再模拟安装器的 latest 下载确认可达：

```bash
curl -fsSL -o /dev/null -w "%{http_code}\n" \
  https://github.com/sunpcm/DevOpsToolkit/releases/latest/download/devops-toolkit.tar.gz
```

## 失败后的恢复

若 Release 工作流失败或产物缺失（例如误建过同名 Release），先保留失败的 tag、Release、
Actions 日志和资产现场，确认失败原因。不要删除或重指向已推送的 tag，也不要尝试覆盖已有
Release；启用 immutable releases 后，这些操作本应被拒绝。修复代码、重新通过同 SHA 的
质量与 VM 门禁，再取得新版本授权并使用尚未占用的版本。以下命令要求执行者先填入
已授权且实时查重的新版本；不得复用任何历史 tag：

```bash
# 在新版本代码已合并到 main，且完成全部发布门禁后执行。
VERSION="${NEW_VERSION:?先设置已授权且未占用的 NEW_VERSION}"
git fetch --tags origin || exit 1
if git show-ref --verify --quiet "refs/tags/${VERSION}"; then
  echo "版本号已经使用：${VERSION}" >&2
  exit 1
fi
git tag -a "${VERSION}" origin/main -m "DevOpsToolkit ${VERSION}"
git push origin "${VERSION}"
```

## 安装（发布成功后）

服务器初始化「建用户 + 配置系统」**必须以 root 运行**（普通用户是 `--user` 模式，不会建用户也不提权）：

```bash
sudo /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/sunpcm/DevOpsToolkit/main/install.sh)"
# 固定刚发布的版本：在上述命令末尾追加 -- --version "${VERSION}"
```

安装器会同时校验 SHA256 与 Sigstore 身份，任一失败都不会降级安装。
