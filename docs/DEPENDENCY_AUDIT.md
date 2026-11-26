# 依赖审计与 runtime 物料清单

`scripts/dependency-audit.py` 提供两条相互补充的审计证据：

- **源码声明**：核对仓库内固定的 Ansible Core、Python/Go 工具、Cosign、Go、Node 与 Git commit 坐标。
- **一次实际 venv runtime 快照**：指定一个已创建的 Python virtualenv 解释器，通过该环境的
  `importlib.metadata` 枚举已安装分发包及其解析后的传递依赖。

两者结论分开陈述。一个 runtime 快照只证明该 Python 实现和版本、OS、`sys.platform` 与
`platform.machine()` 组合当时的安装状态，不能代表其他架构、所有目标平台，也不能替代源码声明的
完整覆盖。探测结果必须满足 `sys.prefix != sys.base_prefix`；非 venv 解释器会标记为“未完成”，
不会被误称为隔离 runtime。

## 本地用法

默认运行仍完全离线，只检查仓库固定值：

```bash
python3 scripts/dependency-audit.py --output dependency-audit.md
```

要同时审计一个实际隔离环境并生成 CycloneDX 1.5 JSON，应先从 `install.sh` 读取同一组固定
pip wheel 参数，在 `--without-pip` 的 venv 中用已校验 wheel 自举 pip，再安装精确的
`ansible-core`。不要使用 Ubuntu seed pip 或直接执行无哈希校验的网络安装：

```bash
runtime_dir=/tmp/devopstoolkit-audit-runtime
core_version="$(awk -F '==' '$1 == "ansible-core" { print $2; exit }' requirements-dev.txt)"
pip_version="$(
  awk -F '"' '$1 == "readonly RUNTIME_PIP_VERSION=" { print $2; exit }' install.sh
)"
pip_url="$(
  awk -F '"' '$1 == "readonly RUNTIME_PIP_WHEEL_URL=" { print $2; exit }' install.sh
)"
pip_sha256="$(
  awk -F '"' '$1 == "readonly RUNTIME_PIP_WHEEL_SHA256=" { print $2; exit }' install.sh
)"
if [[ -z "${core_version}" || ! "${core_version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "requirements-dev.txt 缺少完整 X.Y.Z 的 ansible-core pin" >&2
  exit 1
fi
if [[ ! "${pip_version}" =~ ^[0-9]+\.[0-9]+$ || ! "${pip_sha256}" =~ ^[0-9a-f]{64}$ ]]; then
  echo "install.sh 缺少有效的 runtime pip pin" >&2
  exit 1
fi
pip_wheel="/tmp/pip-${pip_version}-py3-none-any.whl"
curl --fail --show-error --silent --location --proto '=https' \
  --proto-redir '=https' --output "${pip_wheel}" "${pip_url}"
printf '%s  %s\n' "${pip_sha256}" "${pip_wheel}" | sha256sum --check -
python3 -m venv --without-pip "${runtime_dir}"
PIP_CONFIG_FILE=/dev/null PIP_DISABLE_PIP_VERSION_CHECK=1 \
  "${runtime_dir}/bin/python" -I -B - "${pip_wheel}" <<'PY'
import runpy
import sys

wheel = sys.argv[1]
sys.path.insert(0, wheel)
sys.argv = [
    "pip", "install", "--no-index", "--no-deps", "--no-cache-dir",
    "--disable-pip-version-check", "--force-reinstall", wheel,
]
runpy.run_module("pip.__main__", run_name="__main__", alter_sys=True)
PY
PIP_CONFIG_FILE=/dev/null PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_INPUT=1 \
  "${runtime_dir}/bin/python" -I -B -m pip install \
  --disable-pip-version-check \
  --no-cache-dir \
  --no-input \
  --only-binary=:all: \
  "ansible-core==${core_version}"

python3 scripts/dependency-audit.py \
  --check-security \
  --runtime-python "${runtime_dir}/bin/python" \
  --runtime-expect "ansible-core==${core_version}" \
  --runtime-expect "pip==${pip_version}" \
  --runtime-inventory dependency-audit-runtime.cdx.json \
  --output dependency-audit.md
```

`--runtime-expect` 只接受精确 `NAME==VERSION`，可重复。CI 从 `requirements-dev.txt` 读取
`ansible-core` 精确 pin，并从 `install.sh` 读取固定 pip 版本、wheel URL 与 SHA256，同时校验
实际 venv。指定 runtime 后，以下任一情况都会使审计失败并写入“未完成”：

- 解释器无法启动、超时、退出非零或输出无效 JSON；
- 解释器不是 venv；
- metadata 缺少名称/版本，名称重复，或版本不是可识别的精确版本；
- 显式期望的包或版本缺失；
- 任一新纳入的 PyPI 坐标 OSV 查询失败；
- Markdown 或 CycloneDX 物料清单未生成。

探测子进程只继承最小 `PATH` 与 Python 编码设置，不继承认证相关环境变量；脚本只读取每个分发包的
`Name` 和 `Version`，不读取 `Requires-Dist`、`direct_url.json`、pip 配置或凭据。

## 产物边界

- `dependency-audit.md` 是人工可读报告，分别列出源码声明、runtime 快照和合并后的 OSV 唯一坐标。
- `dependency-audit-runtime.cdx.json` 使用公开 CycloneDX 1.5 字段，但本仓库生成的是最小结构：
  包含 `components` 与 PyPI PURL，`dependencies` 只记录 snapshot root 到显式期望包的边，不包含
  `Requires-Dist` 推导出的完整依赖边图，因此不将其称为完整 SBOM。
- 本次实施留存的一个实际产物 `actual-linux-runtime.cdx.json` 来自 Linux ARM64、Python 3.12
  的 10 组件快照，已使用 CycloneDX/specification `1.5` 官方 JSON Schema 验证通过；回执为
  `actual-linux-cyclonedx-schema-verification.json`。这证明该次具体产物满足对应 schema，
  不证明它覆盖其他平台、完整传递依赖，也不把最小运行时快照升级为完整 SBOM。
- CycloneDX 中的 `devopstoolkit:dependency-scope`、`devopstoolkit:coverage-limit` 与
  `devopstoolkit:snapshot-status` 属性，以及 Python、OS、platform、machine、venv 属性，明确标出
  快照口径。
- 该 JSON 是 CI 或本地审计产物，随 workflow artifact 保留；它不是随 Release 分发的 Python runtime，
  也不是发布资产内容。

## CI 行为

`.github/workflows/dependency-audit.yml` 使用 `contents: read`，在 Ubuntu 24.04 的
Python 3.12、3.13、3.14 矩阵中明确调用 setup action。它从 `requirements-dev.txt` 读取
`ansible-core` 精确 pin，并从 `install.sh` 读取同一组
`RUNTIME_PIP_VERSION`、`RUNTIME_PIP_WHEEL_URL` 与 `RUNTIME_PIP_WHEEL_SHA256`。workflow
只在下载 wheel 后 SHA256 匹配时才继续，在 `RUNNER_TEMP` 创建 `--without-pip` venv，通过
`runpy` 从该 wheel 以 `--no-index --no-deps` 自举 pip，再安装精确 core。安装前后都从
`importlib.metadata` 验证 pip 与 core 的精确版本，因此 Ubuntu 镜像自带的 pip 24.0 不会成为
本审计 runtime 的输入。

安装、OSV 查询或快照任一步失败时，workflow 仍执行审计脚本；安装失败会把解释器强制标记为
不可用，使 Markdown 与 CycloneDX 明确记录 `incomplete`，随后按 Python 版本分别上传两类工件，
最后由独立步骤失败。该流程不自动升级依赖、不创建 issue/PR，也不跳过失败。

## Release 归档内容清单

`scripts/release-inventory.py` 是独立离线工具，输入必须已由调用方完成 SHA256 与 Sigstore
签名验证的静态 Release tar 归档；工具本身不重复执行签名认证。它只使用 `tarfile` 读取，不解包到
磁盘，也不访问网络：

```bash
python3 scripts/release-inventory.py \
  /path/to/devops-toolkit.tar.gz \
  --output devops-toolkit-release.cdx.json
```

输出为最小 CycloneDX 1.5，记录 Release `VERSION`、归档 SHA256，以及归档内实际存在且经
`VERSION`、`ansible/collections.lock.json`、`collections/.bundled-collections` 和 collection
`MANIFEST.json` 交叉核对的 Ansible collection 名称与版本。顶层 manifest 只接受
`collections/ansible_collections/<namespace>/<name>/MANIFEST.json` 这一 canonical 路径；collection
自身测试目录中更深层、内部还带有 `collections/ansible_collections/` 的 fixture manifest 会作为
集合内容忽略。工具还会枚举 canonical 路径下实际的顶层 collection roots，并要求其名称集合与 lock
完全一致；额外顶层集合、lock 集合缺失顶层 root/manifest，或名称/版本漂移都会失败。

归档 SHA256 与 tar metadata 从同一个已打开的只读文件描述符读取。读取前计算 SHA256，再回卷读取
metadata，最后在同一描述符上重新计算 SHA256，并在两个阶段核对 `dev/inode/size/mtime/ctime`；
只要身份或摘要发生变化就 fail closed。因此清单中的哈希与 metadata 绑定到本次打开的那个静态文件。
这不能证明调用方忽略的文件替换竞态不存在，调用方仍须只传入已经完成哈希和签名验证的归档。

非法或重复路径、符号链接/硬链接、缺失或漂移的 marker/lock/manifest 都会 fail closed，不生成
部分输出。输出不会包含输入归档的绝对主机路径或认证信息。

该产物只证明“这个已验签归档内打包了哪些锁定 collection”。它不代表运行时已安装内容，也不覆盖
Python/ansible-core 的传递依赖、apt/Homebrew、预编译二进制、系统库或完整依赖图，因此不称为
完整 SBOM。

正式 Release workflow 已把该工具接到 release job 中：归档完成 Cosign 签名、Sigstore 身份校验、
打包版本与 SHA256 校验后，才从同一个固定路径 `dist/devops-toolkit.tar.gz` 生成 inventory。JSON
写入 runner 临时目录，并通过固定 SHA 的 `actions/upload-artifact` 上传为
`release-inventory-<tag>-<source-sha>`；artifact 保留 8 天。生成或上传失败会阻止后续
`gh release create`，避免在没有发布内容清单时继续创建 Release。

该 inventory artifact 是 Actions 运行证据，不是第四个正式 Release asset，也不随 installer 下载。
inventory 本身没有单独签名；它的输入来自已经完成 Sigstore 身份校验的归档，生成后只作为该次
Actions run 的 evidence artifact 保留。它仍只覆盖归档内实际打包的锁定 collection，不是完整
SBOM，也不代表 runtime、系统包、二进制或完整依赖图。

本次另用一个包含两个锁定 collection 的合成归档生成最小 JSON，并离线通过
CycloneDX/specification `1.5` 官方 JSON Schema；报告目录中的
`release-inventory-fixture-schema-verification.json` 保存了 schema SHA256、输入归档 SHA256
和校验结果。

本轮还独立运行了历史已验签的正式 v0.1.12 归档。工具自身没有重新验签，只接受“调用方已静态验证”
这一前置条件：

- 归档 SHA256：`0fb24d072b3e3b1c0abdeada384af0a56a4dd53a010a186f78977e27be0e182e`；
- 输出：`actual-v0.1.12-release-inventory.cdx.json`；
- 顶层 collection：3 个，分别为 `ansible.posix 2.2.2`、`community.general 13.4.0`、
  `community.library_inventory_filtering_v1 1.1.5`；
- 归档内确有一个 `community.general` 测试 fixture manifest，新增解析只取 canonical 顶层 manifest，
  因而没有把它误算为第四个集合；
- 产物已用 CycloneDX/specification `1.5` 官方 JSON Schema 离线验证通过，
  `actual-v0.1.12-release-inventory-schema-verification.json` 保存了 schema、归档和产物 SHA256
  以及 0 条错误的回执。

上述 schema 回执证明这两个具体 JSON 产物符合对应 schema；它不证明工具覆盖其他归档、全平台或完整
依赖图，也不把本工具称为完整 SBOM 生成器。

OSV “无匹配记录”只表示数据库当前未匹配，不代表包无风险；apt、Homebrew、预编译二进制和其他生态
仍需各自审计。运行时快照中的版本变化表示环境和上游解析结果发生变化，应人工评估后按正常 PR 流程
决定是否更新源码 pin。
