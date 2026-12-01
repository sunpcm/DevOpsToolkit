#!/usr/bin/env python3
"""生成只读的月度依赖审计清单与可选 runtime 物料快照。

默认离线检查仓库内固定值一致性；`--check-security` 额外调用 OSV API 查询已知漏洞，
`--runtime-python` 可读取一个实际隔离环境的分布包 metadata 并生成 CycloneDX JSON。
所有模式仍为只读，不更新依赖、不自动升级、不创建或合并 PR。
"""

import argparse
import http.client
import json
import math
import os
import re
import subprocess
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")

OSV_QUERY_URL = "https://api.osv.dev/v1/query"
PYPI_ECOSYSTEM = "PyPI"
DEFAULT_TIMEOUT = 20.0
DEFAULT_RUNTIME_TIMEOUT = 20.0
DEFAULT_MAX_PAGES = 5
DEFAULT_MAX_RESPONSE_BYTES = 5_000_000
MAX_RUNTIME_PROBE_BYTES = 5_000_000
PYPI_NAME_RE = re.compile(r"^[A-Za-z0-9]+(?:[._-][A-Za-z0-9]+)*$")
EXACT_VERSION_RE = re.compile(
    r"^[vV]?(?:[0-9]+!)?[0-9]+(?:\.[0-9]+)*"
    r"(?:(?:a|b|rc)[0-9]+)?(?:\.post[0-9]+)?(?:\.dev[0-9]+)?"
    r"(?:\+[A-Za-z0-9]+(?:[._-][A-Za-z0-9]+)*)?$"
)


class OsvError(Exception):
    """OSV 查询未能完成，调用方应报告「未完成」而非「安全」."""


def yaml_scalar(text: str, key: str) -> str:
    match = re.search(rf"^{re.escape(key)}:\s*[\"']?([^\s\"'#]+)", text, re.MULTILINE)
    if not match:
        raise ValueError(f"missing YAML scalar: {key}")
    return match.group(1)


def shell_constant(text: str, key: str) -> str:
    match = re.search(rf'^readonly {re.escape(key)}="([^"]+)"$', text, re.MULTILINE)
    if not match:
        raise ValueError(f"missing shell constant: {key}")
    return match.group(1)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--output", type=Path)
    parser.add_argument(
        "--check-security",
        action="store_true",
        help="调用 OSV API 查询已知漏洞（需要联网；默认关闭，保持离线）",
    )
    parser.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT)
    parser.add_argument("--max-pages", type=int, default=DEFAULT_MAX_PAGES)
    parser.add_argument("--max-response-bytes", type=int, default=DEFAULT_MAX_RESPONSE_BYTES)
    parser.add_argument(
        "--runtime-python",
        type=Path,
        help="可选的 venv Python；只读取该环境 importlib.metadata 的 Name/Version",
    )
    parser.add_argument(
        "--runtime-expect",
        action="append",
        default=[],
        metavar="NAME==VERSION",
        help="要求隔离 runtime 必须存在的精确 PyPI 坐标；可重复",
    )
    parser.add_argument(
        "--runtime-inventory",
        type=Path,
        help="把本次隔离 runtime 快照写成 CycloneDX 1.5 JSON",
    )
    args = parser.parse_args()
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout 必须为有限的非零正数")
    if args.max_pages < 1:
        parser.error("--max-pages 必须至少为 1")
    if args.max_response_bytes < 1:
        parser.error("--max-response-bytes 必须至少为 1")
    return args


def build_report(root: Path) -> tuple[str, list[str]]:
    errors: list[str] = []
    variables = (root / "ansible/group_vars/all.yml").read_text(encoding="utf-8")
    installer = (root / "install.sh").read_text(encoding="utf-8")
    release = (root / ".github/workflows/release.yml").read_text(encoding="utf-8")
    lock = json.loads((root / "ansible/collections.lock.json").read_text(encoding="utf-8"))
    if not isinstance(lock, dict) or not isinstance(lock.get("collections"), list):
        raise TypeError("collection lock must contain a collections list")
    collections = lock["collections"]
    if not all(isinstance(entry, dict) for entry in collections):
        raise TypeError("collection lock entries must be objects")

    ansible_core = shell_constant(installer, "ANSIBLE_CORE_VERSION")
    requirements_path = root / "requirements-dev.txt"
    if requirements_path.exists():
        requirements_text = requirements_path.read_text(encoding="utf-8")
        requirements_core = [
            version
            for name, version in parse_requirements_pins(requirements_text)
            if canonicalize_pypi_name(name) == "ansible-core"
        ]
        if requirements_core != [ansible_core]:
            errors.append(
                "requirements-dev.txt ansible-core pins "
                f"{requirements_core} do not match install.sh {ansible_core}"
            )
    else:
        errors.append("requirements-dev.txt is missing")
    cosign = shell_constant(installer, "COSIGN_VERSION")
    runtime_pip = shell_constant(installer, "RUNTIME_PIP_VERSION")
    runtime_pip_wheel_url = shell_constant(installer, "RUNTIME_PIP_WHEEL_URL")
    runtime_pip_wheel_sha256 = shell_constant(installer, "RUNTIME_PIP_WHEEL_SHA256")
    if EXACT_VERSION_RE.fullmatch(runtime_pip) is None:
        errors.append("install.sh RUNTIME_PIP_VERSION is not an exact version")
    parsed_pip_wheel_url = urllib.parse.urlsplit(runtime_pip_wheel_url)
    pip_wheel_filename = urllib.parse.unquote(parsed_pip_wheel_url.path).rsplit("/", 1)[-1]
    expected_pip_wheel_filename = f"pip-{runtime_pip}-py3-none-any.whl"
    if (
        parsed_pip_wheel_url.scheme != "https"
        or parsed_pip_wheel_url.hostname != "files.pythonhosted.org"
        or "@" in parsed_pip_wheel_url.netloc
        or parsed_pip_wheel_url.query
        or parsed_pip_wheel_url.fragment
        or pip_wheel_filename != expected_pip_wheel_filename
    ):
        errors.append(
            "install.sh RUNTIME_PIP_WHEEL_URL must be a userinfo-free HTTPS "
            f"Pythonhosted URL for {expected_pip_wheel_filename}"
        )
    if SHA256_RE.fullmatch(runtime_pip_wheel_sha256) is None:
        errors.append("install.sh RUNTIME_PIP_WHEEL_SHA256 is not a lowercase SHA256")
    values = {
        "uv": yaml_scalar(variables, "uv_version"),
        "NVM": yaml_scalar(variables, "nvm_version"),
        "goenv": yaml_scalar(variables, "goenv_version"),
        "goenv source": yaml_scalar(variables, "goenv_source_commit"),
        "Go": yaml_scalar(variables, "go_version"),
        "Node LTS": yaml_scalar(variables, "node_version"),
    }

    workflow_dir = root / ".github/workflows"
    workflow_text = "\n".join(
        path.read_text(encoding="utf-8") for path in sorted(workflow_dir.glob("*.yml"))
    )
    dependency_workflow = (workflow_dir / "dependency-audit.yml").read_text(
        encoding="utf-8"
    )
    workflow_ansible = set(re.findall(r"ansible-core==([0-9.]+)", workflow_text))
    workflow_ansible.update(re.findall(r'ansible_core:\s*"([0-9.]+)"', workflow_text))
    if workflow_ansible != {ansible_core}:
        errors.append(
            f"workflow ansible-core pins {sorted(workflow_ansible)} do not match {ansible_core}"
        )
    for constant in (
        "RUNTIME_PIP_VERSION",
        "RUNTIME_PIP_WHEEL_URL",
        "RUNTIME_PIP_WHEEL_SHA256",
    ):
        if constant not in dependency_workflow:
            errors.append(f"dependency-audit workflow does not use install.sh {constant}")
    required_runtime_pip_fragments = {
        "pip wheel SHA verification": (
            'actual_sha256="$(sha256sum "${pip_wheel}" | awk \'{print $1}\')"',
            'if [[ "${actual_sha256}" != "${runtime_pip_wheel_sha256}" ]]; then',
        ),
        "pip wheel bootstrap without seed pip": (
            'python3 -m venv --without-pip "${runtime_dir}"',
            'runpy.run_module("pip.__main__", run_name="__main__", alter_sys=True)',
        ),
        "exact runtime pip expectation": (
            '--runtime-expect "pip==${runtime_pip_version}"',
        ),
    }
    for check, fragments in required_runtime_pip_fragments.items():
        if not all(fragment in dependency_workflow for fragment in fragments):
            errors.append(f"dependency-audit workflow is missing {check}")
    workflow_cosign = re.search(r"^\s+COSIGN_VERSION:\s*(\S+)$", release, re.MULTILINE)
    if workflow_cosign is None or workflow_cosign.group(1) != cosign:
        errors.append("release.yml COSIGN_VERSION does not match install.sh")
    if not COMMIT_RE.fullmatch(values["NVM"]):
        errors.append("nvm_version is not an immutable 40-character commit")
    if not COMMIT_RE.fullmatch(values["goenv source"]):
        errors.append("goenv_source_commit is not an immutable 40-character commit")

    collection_rows: list[str] = []
    for entry in sorted(collections, key=lambda item: item["name"]):
        digest = str(entry.get("sha256", ""))
        if not SHA256_RE.fullmatch(digest):
            errors.append(f"{entry.get('name', '<unknown>')} has an invalid SHA256")
        collection_rows.append(
            f"| `{entry['name']}` | `{entry['version']}` | `{entry['artifact']}` | `{digest}` |"
        )

    cosign_rows: list[str] = []
    for asset, digest in re.findall(
        r"(cosign-(?:darwin|linux)-(?:amd64|arm64))\) printf '%s\\n' '([0-9a-f]+)'",
        installer,
    ):
        if not SHA256_RE.fullmatch(digest):
            errors.append(f"{asset} has an invalid SHA256")
        cosign_rows.append(f"| `{asset}` | `{digest}` |")
    if len(cosign_rows) != 4:
        errors.append("installer must pin four supported Cosign artifacts")
    release_cosign_hash = re.search(
        r"^\s+COSIGN_LINUX_AMD64_SHA256:\s*([0-9a-f]+)$", release, re.MULTILINE
    )
    installer_linux_amd64 = re.search(
        r"cosign-linux-amd64\) printf '%s\\n' '([0-9a-f]+)'", installer
    )
    if (
        release_cosign_hash is None
        or installer_linux_amd64 is None
        or release_cosign_hash.group(1) != installer_linux_amd64.group(1)
    ):
        errors.append("release.yml Cosign linux-amd64 checksum does not match install.sh")

    uv_rows: list[str] = []
    uv_artifact_block = variables.split("uv_artifacts:\n", 1)[1].split(
        "\nuv_release_base_url_default:", 1
    )[0]
    for architecture, archive, digest in re.findall(
        r"^  (x86_64|aarch64):\n    archive: (\S+)\n    sha256: ([0-9a-f]+)$",
        uv_artifact_block,
        re.MULTILINE,
    ):
        if not SHA256_RE.fullmatch(digest):
            errors.append(f"uv {architecture} has an invalid SHA256")
        uv_rows.append(f"| `{architecture}` | `{archive}` | `{digest}` |")
    if len(uv_rows) != 2:
        errors.append("uv must pin x86_64 and aarch64 artifacts")

    goenv_rows: list[str] = []
    goenv_artifact_block = variables.split("goenv_artifacts:\n", 1)[1].split(
        "\ngoenv_release_base_url_default:", 1
    )[0]
    for architecture, archive, digest, binary_digest in re.findall(
        r"^  (x86_64|aarch64):\n    archive: (\S+)\n    sha256: ([0-9a-f]+)\n"
        r"    binary_sha256: ([0-9a-f]+)$",
        goenv_artifact_block,
        re.MULTILINE,
    ):
        if not SHA256_RE.fullmatch(digest):
            errors.append(f"goenv {architecture} has an invalid SHA256")
        if not SHA256_RE.fullmatch(binary_digest):
            errors.append(f"goenv {architecture} has an invalid binary SHA256")
        platform = "amd64" if architecture == "x86_64" else "arm64"
        if archive != f"goenv_{values['goenv']}_linux_{platform}.tar.gz":
            errors.append(f"goenv {architecture} archive does not match version")
        goenv_rows.append(
            f"| `{architecture}` | `{archive}` | `{digest}` | `{binary_digest}` |"
        )
    if len(goenv_rows) != 2:
        errors.append("goenv must pin x86_64 and aarch64 artifacts")

    action_rows: list[str] = []
    for workflow in sorted((root / ".github/workflows").glob("*.yml")):
        text = workflow.read_text(encoding="utf-8")
        for reference in re.findall(r"uses:\s+([^\s]+)", text):
            if not reference.startswith("./") and not re.fullmatch(r"[^@\s]+@[0-9a-f]{40}", reference):
                errors.append(f"{workflow.name} has a non-immutable action reference: {reference}")
        for action, revision, label in re.findall(
            r"uses:\s+([^@\s]+)@([0-9a-f]{40})(?:\s+#\s*([^\n]+))?",
            text,
        ):
            action_rows.append(
                f"| `{workflow.name}` | `{action}` | `{revision}` | {label.strip() or '-'} |"
            )

    generated = datetime.now(timezone.utc).replace(microsecond=0).isoformat()
    error_lines = [f"- {error}" for error in errors] or ["- 无；仓库内固定值一致性检查通过。"]
    report = f"""# DevOpsToolkit 月度依赖审计

生成时间：`{generated}`

来源：当前 checkout；本报告只读，不更新依赖、不创建或合并 PR。

## 核心版本

| 依赖 | 当前固定值 | 人工复核入口 |
|---|---|---|
| Ansible Core | `{ansible_core}` | https://pypi.org/project/ansible-core/ |
| Cosign | `{cosign}` | https://github.com/sigstore/cosign/releases |
| uv | `{values['uv']}` | https://github.com/astral-sh/uv/releases |
| NVM | `{values['NVM']}` | https://github.com/nvm-sh/nvm/commits/master/ |
| goenv | `{values['goenv']}` (source `{values['goenv source']}`) | https://github.com/go-nv/goenv/releases/tag/{values['goenv']} |
| Go | `{values['Go']}` | https://go.dev/dl/ |
| Node LTS | `{values['Node LTS']}` | https://nodejs.org/en/about/previous-releases |
| Runtime pip | `{runtime_pip}` | https://pypi.org/project/pip/ |

## Runtime pip wheel

| 文件名 | 来源 | SHA256 |
|---|---|---|
| `{pip_wheel_filename}` | `{runtime_pip_wheel_url}` | `{runtime_pip_wheel_sha256}` |

## Ansible collections

| 名称 | 版本 | 归档 | SHA256 |
|---|---|---|---|
{chr(10).join(collection_rows)}

## Cosign 归档校验值

| 归档 | SHA256 |
|---|---|
{chr(10).join(cosign_rows)}

## uv 归档校验值

| 架构 | 归档 | SHA256 |
|---|---|---|
{chr(10).join(uv_rows)}

## goenv 归档校验值

| 架构 | 归档 | 归档 SHA256 | 二进制 SHA256 |
|---|---|---|---|
{chr(10).join(goenv_rows)}

## GitHub Actions

| Workflow | Action | 固定 commit | 注释版本 |
|---|---|---|---|
{chr(10).join(action_rows)}

## 一致性检查

{chr(10).join(error_lines)}

## 审核规则

1. 在官方来源确认新版本、支持周期、变更日志与安全公告，不根据本报告自动升级。
2. 所有更新通过独立 PR；归档类依赖必须由维护者重新下载并独立复核 SHA256。
3. PR 必须通过静态门禁、篡改负向测试与一次性 VM smoke；高风险更新禁止自动合并。
4. apt、Docker APT 仓库与 Homebrew formula 是滚动输入，需单独审查，不能由固定 Git commit 推导为 bit-for-bit 可复现。
"""
    return report, errors


@dataclass(frozen=True)
class PackageRef:
    label: str
    name: str
    version: str
    ecosystem: str = PYPI_ECOSYSTEM


@dataclass(frozen=True)
class CommitRef:
    label: str
    commit: str


@dataclass(frozen=True)
class RuntimeDistribution:
    name: str
    version: str


@dataclass(frozen=True)
class RuntimeSnapshot:
    captured_at: str
    python_implementation: str
    python_version: str
    os_name: str
    platform: str
    machine: str
    virtual_environment: bool
    distributions: tuple[RuntimeDistribution, ...]
    expected: tuple[RuntimeDistribution, ...]
    errors: tuple[str, ...]

    @property
    def ok(self) -> bool:
        return not self.errors


RUNTIME_PROBE_CODE = r"""
import importlib.metadata as metadata
import json
import platform
import sys

packages = []
for distribution in metadata.distributions():
    try:
        packages.append(
            {
                "name": distribution.metadata.get("Name"),
                "version": str(distribution.version),
            }
        )
    except Exception:
        packages.append({"name": None, "version": None})

print(
    json.dumps(
        {
            "implementation": platform.python_implementation(),
            "python_version": platform.python_version(),
            "os": platform.system(),
            "platform": sys.platform,
            "machine": platform.machine(),
            "virtual_environment": sys.prefix != sys.base_prefix,
            "packages": packages,
        },
        ensure_ascii=False,
        sort_keys=True,
    )
)
"""


def _quoted(value: object) -> str:
    text = json.dumps(str(value)[:160], ensure_ascii=False)
    return f"`{text}`"


def canonicalize_pypi_name(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


def _is_exact_version(version: str) -> bool:
    return bool(EXACT_VERSION_RE.fullmatch(version))


def parse_exact_expectation(value: str) -> tuple[RuntimeDistribution | None, str | None]:
    match = re.fullmatch(
        rf"({PYPI_NAME_RE.pattern[1:-1]})\s*==\s*(\S+)",
        value.strip(),
    )
    if match is None:
        return None, f"runtime 期望 {_quoted(value)} 不是精确 `NAME==VERSION`。"
    name, version = match.groups()
    if not PYPI_NAME_RE.fullmatch(name):
        return None, f"runtime 期望名称 {_quoted(name)} 不是有效 PyPI 名称。"
    if not _is_exact_version(version):
        return None, f"runtime 期望版本 {_quoted(version)} 不是可识别的精确版本。"
    return RuntimeDistribution(canonicalize_pypi_name(name), version), None


def _runtime_timestamp() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def _failed_runtime_snapshot(*errors: str) -> RuntimeSnapshot:
    return RuntimeSnapshot(
        captured_at=_runtime_timestamp(),
        python_implementation="unknown",
        python_version="unknown",
        os_name="unknown",
        platform="unknown",
        machine="unknown",
        virtual_environment=False,
        distributions=(),
        expected=(),
        errors=tuple(errors),
    )


def _with_runtime_error(snapshot: RuntimeSnapshot, error: str) -> RuntimeSnapshot:
    return RuntimeSnapshot(
        captured_at=snapshot.captured_at,
        python_implementation=snapshot.python_implementation,
        python_version=snapshot.python_version,
        os_name=snapshot.os_name,
        platform=snapshot.platform,
        machine=snapshot.machine,
        virtual_environment=snapshot.virtual_environment,
        distributions=snapshot.distributions,
        expected=snapshot.expected,
        errors=snapshot.errors + (error,),
    )


def parse_runtime_probe(
    payload: object, expected_values: list[str] | tuple[str, ...]
) -> RuntimeSnapshot:
    """严格解析探测结果；无效名称、版本、重复包或缺失期望均使快照失败。"""
    errors: list[str] = []
    if not isinstance(payload, dict):
        return _failed_runtime_snapshot("runtime 探测结果不是 JSON 对象。")

    implementation = payload.get("implementation")
    python_version = payload.get("python_version")
    os_name = payload.get("os")
    platform_name = payload.get("platform")
    machine = payload.get("machine")
    virtual_environment = payload.get("virtual_environment")
    packages_raw = payload.get("packages")
    for field, value in (
        ("implementation", implementation),
        ("python_version", python_version),
        ("os", os_name),
        ("platform", platform_name),
        ("machine", machine),
    ):
        if not isinstance(value, str) or not value:
            errors.append(f"runtime 探测字段 `{field}` 缺失或无效。")
    if not isinstance(virtual_environment, bool):
        errors.append("runtime 探测字段 `virtual_environment` 缺失或不是布尔值。")
    elif not virtual_environment:
        errors.append("指定的 Python 不是 venv；该快照不能标记为隔离 runtime。")
    if not isinstance(packages_raw, list):
        errors.append("runtime 探测字段 `packages` 缺失或不是列表。")
        packages_raw = []

    distributions: list[RuntimeDistribution] = []
    seen_names: set[str] = set()
    for index, item in enumerate(packages_raw):
        if not isinstance(item, dict):
            errors.append(f"runtime 第 {index + 1} 个发行包 metadata 不是对象。")
            continue
        name = item.get("name")
        version = item.get("version")
        if not isinstance(name, str) or not PYPI_NAME_RE.fullmatch(name):
            errors.append(f"runtime 第 {index + 1} 个发行包名称无效：{_quoted(name)}。")
            continue
        if not isinstance(version, str) or not _is_exact_version(version):
            errors.append(
                f"runtime 发行包 `{canonicalize_pypi_name(name)}` 版本无效：{_quoted(version)}。"
            )
            continue
        canonical_name = canonicalize_pypi_name(name)
        if canonical_name in seen_names:
            errors.append(f"runtime 发行包 `{canonical_name}` 重复出现，快照歧义。")
            continue
        seen_names.add(canonical_name)
        distributions.append(RuntimeDistribution(canonical_name, version))

    if not distributions and not errors:
        errors.append("runtime metadata 未包含任何 Python 分发包。")

    expected: list[RuntimeDistribution] = []
    for raw in expected_values:
        distribution, error = parse_exact_expectation(raw)
        if error is not None:
            errors.append(error)
            continue
        assert distribution is not None
        if distribution in expected:
            continue
        expected.append(distribution)
        actual_versions = [
            item.version for item in distributions if item.name == distribution.name
        ]
        if not actual_versions:
            errors.append(
                f"runtime 缺少期望坐标 `{distribution.name}=={distribution.version}`。"
            )
        elif distribution.version not in actual_versions:
            errors.append(
                f"runtime 坐标不匹配：期望 `{distribution.name}=={distribution.version}`，"
                f"实际为 {', '.join(f'`{version}`' for version in actual_versions)}。"
            )

    return RuntimeSnapshot(
        captured_at=_runtime_timestamp(),
        python_implementation=implementation if isinstance(implementation, str) else "unknown",
        python_version=python_version if isinstance(python_version, str) else "unknown",
        os_name=os_name if isinstance(os_name, str) else "unknown",
        platform=platform_name if isinstance(platform_name, str) else "unknown",
        machine=machine if isinstance(machine, str) else "unknown",
        virtual_environment=virtual_environment if isinstance(virtual_environment, bool) else False,
        distributions=tuple(sorted(distributions, key=lambda item: item.name)),
        expected=tuple(sorted(expected, key=lambda item: item.name)),
        errors=tuple(errors),
    )


def collect_runtime_snapshot(
    interpreter: Path,
    expected_values: list[str] | tuple[str, ...] = (),
    *,
    timeout: float = DEFAULT_RUNTIME_TIMEOUT,
) -> RuntimeSnapshot:
    """调用目标解释器读取其 importlib.metadata，且不继承认证相关环境变量。"""
    interpreter = interpreter.expanduser()
    try:
        completed = subprocess.run(
            [str(interpreter), "-I", "-B", "-c", RUNTIME_PROBE_CODE],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=timeout,
            check=False,
            env={
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "PYTHONIOENCODING": "utf-8",
                "PYTHONNOUSERSITE": "1",
            },
        )
    except (OSError, subprocess.TimeoutExpired):
        return _failed_runtime_snapshot("无法启动或按时完成目标 Python runtime metadata 探测。")

    if completed.returncode != 0:
        return _failed_runtime_snapshot(
            f"目标 Python runtime metadata 探测失败（退出码 {completed.returncode}）。"
        )
    if len(completed.stdout) > MAX_RUNTIME_PROBE_BYTES:
        return _failed_runtime_snapshot("目标 Python runtime metadata 输出超过大小限制。")
    try:
        payload = json.loads(completed.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return _failed_runtime_snapshot("目标 Python runtime metadata 探测结果不是合法 UTF-8 JSON。")
    return parse_runtime_probe(payload, expected_values)


def _pypi_purl(distribution: RuntimeDistribution) -> str:
    name = urllib.parse.quote(distribution.name, safe="-._~")
    version = urllib.parse.quote(distribution.version, safe=".-_~")
    return f"pkg:pypi/{name}@{version}"


def build_cyclonedx_inventory(snapshot: RuntimeSnapshot) -> dict:
    """生成一次 venv 快照的最小 CycloneDX 1.5 JSON；不是完整或全平台 SBOM。"""
    status = "complete" if snapshot.ok else "incomplete"
    properties = [
        {
            "name": "devopstoolkit:dependency-scope",
            "value": "one-actual-isolated-python-runtime-snapshot",
        },
        {
            "name": "devopstoolkit:metadata-source",
            "value": "target-python-importlib.metadata-name-version-only",
        },
        {
            "name": "devopstoolkit:coverage-limit",
            "value": "this-python-os-machine-snapshot-only-not-all-platforms",
        },
        {
            "name": "devopstoolkit:python-implementation",
            "value": snapshot.python_implementation,
        },
        {"name": "devopstoolkit:python-version", "value": snapshot.python_version},
        {"name": "devopstoolkit:os", "value": snapshot.os_name},
        {"name": "devopstoolkit:platform", "value": snapshot.platform},
        {"name": "devopstoolkit:machine", "value": snapshot.machine},
        {
            "name": "devopstoolkit:virtual-environment",
            "value": "true" if snapshot.virtual_environment else "false",
        },
        {
            "name": "devopstoolkit:dependency-graph",
            "value": "installed-components-plus-explicit-expected-root-edges-only",
        },
        {"name": "devopstoolkit:snapshot-status", "value": status},
    ]
    properties.extend(
        {"name": "devopstoolkit:snapshot-error", "value": error}
        for error in snapshot.errors
    )

    components = [
        {
            "type": "library",
            "bom-ref": _pypi_purl(distribution),
            "name": distribution.name,
            "version": distribution.version,
            "purl": _pypi_purl(distribution),
            "scope": "required",
        }
        for distribution in snapshot.distributions
    ]
    component_refs = {component["bom-ref"] for component in components}
    expected_refs = [
        _pypi_purl(distribution)
        for distribution in snapshot.expected
        if _pypi_purl(distribution) in component_refs
    ]
    return {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "serialNumber": f"urn:uuid:{uuid.uuid4()}",
        "version": 1,
        "metadata": {
            "timestamp": snapshot.captured_at,
            "component": {
                "type": "application",
                "bom-ref": "devopstoolkit-runtime-snapshot",
                "name": "devopstoolkit-dependency-audit-runtime",
                "version": snapshot.python_version,
            },
            "properties": properties,
        },
        "components": components,
        "dependencies": [
            {
                "ref": "devopstoolkit-runtime-snapshot",
                "dependsOn": expected_refs,
            }
        ],
    }


def write_cyclonedx_inventory(path: Path, snapshot: RuntimeSnapshot) -> None:
    path.write_text(
        json.dumps(build_cyclonedx_inventory(snapshot), indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )


def runtime_package_refs(snapshot: RuntimeSnapshot | None) -> list[PackageRef]:
    if snapshot is None:
        return []
    return [
        PackageRef(f"runtime:{distribution.name}", distribution.name, distribution.version)
        for distribution in snapshot.distributions
    ]


def _merge_package_refs(refs: list[PackageRef]) -> list[PackageRef]:
    labels: dict[tuple[str, str, str], set[str]] = {}
    for ref in refs:
        key = (ref.ecosystem, ref.name, ref.version)
        labels.setdefault(key, set()).add(ref.label)
    return [
        PackageRef(" + ".join(sorted(label_values)), name, version, ecosystem)
        for (ecosystem, name, version), label_values in sorted(labels.items())
    ]


def build_runtime_report_section(
    snapshot: RuntimeSnapshot, inventory_path: Path | None
) -> str:
    status = "完整" if snapshot.ok else "未完成"
    rows = [
        f"| `{distribution.name}` | `{distribution.version}` |"
        for distribution in snapshot.distributions
    ]
    expected = (
        ", ".join(
            f"`{distribution.name}=={distribution.version}`"
            for distribution in snapshot.expected
        )
        or "未显式要求"
    )
    errors = "\n".join(f"- {error}" for error in snapshot.errors) or "- 无。"
    inventory = (
        f"\n物料清单：`{inventory_path.name}`（本次 CI/本地审计产物，不是 Release 资产）。\n"
        if inventory_path is not None
        else ""
    )
    return (
        "\n## Python runtime 快照\n\n"
        "口径：本次指定的一个实际 Python 环境；通过该解释器的 "
        "`importlib.metadata` 只读取分发包 `Name` 与 `Version`，包含解析后已安装的传递依赖。"
        "只有 `virtual_environment=true` 才视为隔离 venv。该快照与仓库源码声明分开记录，"
        "只代表此 Python、OS 与 machine 组合，不代表所有平台或所有源码声明都已覆盖。\n\n"
        f"- 状态：**{status}**\n"
        f"- Python：`{snapshot.python_implementation} {snapshot.python_version}`\n"
        f"- OS / platform / machine：`{snapshot.os_name}` / `{snapshot.platform}` / `{snapshot.machine}`\n"
        f"- venv：`{str(snapshot.virtual_environment).lower()}`\n"
        f"- 显式期望：{expected}\n"
        f"- 分发包数：{len(snapshot.distributions)}\n"
        f"{inventory}\n"
        "| PyPI 名称 | 精确版本 |\n|---|---|\n"
        + ("\n".join(rows) if rows else "| （无可验证快照） | |")
        + "\n\n### 快照问题\n\n"
        + errors
        + "\n"
    )


SEMVER_TRIPLET_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")


def _cosign_go_module(version: str) -> tuple[str, str] | None:
    """把 Cosign tag 映射为 (Go module, 数字版本)，仅支持当前 v3.X.Y。

    未来若升到 v4，模块路径应为 github.com/sigstore/cosign/v4，沿用 /v3 会得空
    结果；因此仅 major==3 且完整三段数字时映射，其余返回 None 交未检查。
    """
    if not version.startswith("v"):
        return None
    numeric = version[1:]
    if not SEMVER_TRIPLET_RE.match(numeric):
        return None
    if numeric.split(".", 1)[0] != "3":
        return None
    return "github.com/sigstore/cosign/v3", numeric


GO_TOOL_REGISTRY: dict[str, dict[str, str]] = {
    "actionlint": {
        "module": "github.com/rhysd/actionlint",
        "install_path": "github.com/rhysd/actionlint/cmd/actionlint",
        "version_var": "ACTIONLINT_VERSION",
    },
    "gitleaks": {
        "module": "github.com/zricethezav/gitleaks/v8",
        "install_path": "github.com/zricethezav/gitleaks/v8",
        "version_var": "GITLEAKS_VERSION",
    },
}
GO_TOOL_PIN_RE = re.compile(r"^#\s+go-tool\s+(\S+)\s+(\S+)\s*$")
READ_GO_PIN_RE = re.compile(
    r'^\s*([A-Z][A-Z0-9_]*_VERSION)="\$\(read_go_pin ([a-z0-9-]+)\)"\s*$', re.MULTILINE
)
GO_INSTALL_REF_RE = re.compile(
    r'^\s*go install "([^"]+)@v\$\{([A-Z][A-Z0-9_]*_VERSION)\}"\s*$', re.MULTILINE
)


def _verify_dev_go_pin_bindings(verify_dev_text: str) -> dict[str, str]:
    """只读解析 verify-dev.sh 的 `VAR="$(read_go_pin tool_name)"` 精确绑定，返回 {tool_name: VAR}。"""
    bindings: dict[str, str] = {}
    for m in READ_GO_PIN_RE.finditer(verify_dev_text):
        bindings[m.group(2)] = m.group(1)
    return bindings


def _verify_dev_go_install_refs(verify_dev_text: str) -> dict[str, str]:
    """只读解析 verify-dev.sh 的 `go install "import_path@v${VAR}"` 精确引用，返回 {import_path: VAR}。"""
    refs: dict[str, str] = {}
    for m in GO_INSTALL_REF_RE.finditer(verify_dev_text):
        refs[m.group(1)] = m.group(2)
    return refs


def classify_go_tool_pins(
    reqs_text: str, verify_dev_text: str
) -> tuple[list[tuple[str, str, str]], list[str]]:
    """从 requirements-dev.txt 提取 go-tool pin，并精确核对 verify-dev.sh 引用。

    返回 (可映射的 (label, module, version) 列表, 失败项列表)。失败 = 应覆盖工具漂移
    （未知 tool、缺失、重复、非精确版本、read_go_pin 绑定漂移、go install 引用漂移），
    调用方必须计入「未完成」并置非零，不能当作无风险或普通未覆盖。
    """
    pins: list[tuple[str, str, str]] = []
    failures: list[str] = []
    found: dict[str, list[str]] = {}
    for line in reqs_text.splitlines():
        match = GO_TOOL_PIN_RE.match(line.strip())
        if not match:
            continue
        name, version = match.group(1), match.group(2)
        found.setdefault(name, []).append(version)

    bindings = _verify_dev_go_pin_bindings(verify_dev_text)
    install_refs = _verify_dev_go_install_refs(verify_dev_text)

    for name, versions in found.items():
        reg = GO_TOOL_REGISTRY.get(name)
        if reg is None:
            failures.append(f"`go-tool {name}` 无已知 Go module 路径。")
            continue
        if len(versions) != 1:
            failures.append(f"`go-tool {name}` 重复声明 {len(versions)} 次。")
            continue
        version = versions[0]
        if not SEMVER_TRIPLET_RE.match(version):
            failures.append(f"`go-tool {name}` 版本 `{version}` 非完整 `X.Y.Z` 数字版本。")
            continue
        if bindings.get(name) != reg["version_var"]:
            failures.append(
                f"`go-tool {name}` 的 read_go_pin 未绑定到 `{reg['version_var']}`。"
            )
            continue
        if install_refs.get(reg["install_path"]) != reg["version_var"]:
            failures.append(
                f"`go-tool {name}` 的 go install 未精确引用 `{reg['install_path']}@v${{{reg['version_var']}}}`。"
            )
            continue
        pins.append((f"go-tool:{name}", reg["module"], version))

    for name in GO_TOOL_REGISTRY:
        if name not in found:
            failures.append(f"`go-tool {name}` 固定定义缺失。")

    return pins, failures


def classify_requirements_lines(text: str) -> tuple[list[tuple[str, str]], list[str]]:
    """把 requirements 文本拆成精确 `name==version` pin 与未支持的声明。

    未支持的声明包含 extras、通配、范围/标记、VCS/URL、`-r`/`-e` 等；它们不能
    当作准确 PyPI 生态坐标，必须由调用方显式列入「未检查」，不能静默丢弃。
    """
    pins: list[tuple[str, str]] = []
    unsupported: list[str] = []
    for raw in text.splitlines():
        stripped = raw.split("#", 1)[0].strip()
        if not stripped:
            continue
        if (
            stripped.startswith(("-", "--"))
            or stripped.startswith(("git+", "hg+", "svn+", "bzr+"))
            or "://" in stripped
            or "==" not in stripped
        ):
            unsupported.append(stripped)
            continue
        name, _, version = stripped.partition("==")
        name = name.strip()
        version = version.strip()
        if (
            not name
            or not version
            or any(ch in name for ch in ("[", "]", "*"))
            or any(op in name for op in ("<", ">", "~=", "!=", ";", ","))
            or any(op in version for op in ("<", ">", "~=", "!=", "*", ";", ","))
        ):
            unsupported.append(stripped)
            continue
        pins.append((name, version))
    return pins, unsupported


def parse_requirements_pins(text: str) -> list[tuple[str, str]]:
    """从 requirements 文本提取精确 `name==version` 的 PyPI 固定值。

    只返回可明确映射为 PyPI 生态坐标的精确 pin；其余声明由
    `classify_requirements_lines` 显式列入「未检查」，不静默丢弃。
    """
    pins, _ = classify_requirements_lines(text)
    return pins


def collect_package_refs(root: Path) -> list[PackageRef]:
    """收集可明确映射到生态坐标的依赖固定值（PyPI / Go / GIT）。"""
    refs: list[PackageRef] = []
    seen: set[tuple[str, str]] = set()
    installer = (root / "install.sh").read_text(encoding="utf-8")
    variables = (root / "ansible/group_vars/all.yml").read_text(encoding="utf-8")
    ansible_core = shell_constant(installer, "ANSIBLE_CORE_VERSION")
    refs.append(PackageRef("ansible-core", "ansible-core", ansible_core))
    seen.add(("ansible-core", ansible_core))

    try:
        runtime_pip = shell_constant(installer, "RUNTIME_PIP_VERSION")
    except ValueError:
        runtime_pip = None
    if runtime_pip is not None and _is_exact_version(runtime_pip):
        refs.append(PackageRef("install.sh:RUNTIME_PIP_VERSION", "pip", runtime_pip))
        seen.add(("pip", runtime_pip))

    uv = yaml_scalar(variables, "uv_version")
    refs.append(PackageRef("uv", "uv", uv))
    seen.add(("uv", uv))

    try:
        go_version = yaml_scalar(variables, "go_version")
    except ValueError:
        go_version = None
    if go_version and SEMVER_TRIPLET_RE.match(go_version):
        refs.append(PackageRef("Go 标准库", "stdlib", go_version, "Go"))

    try:
        node_version = yaml_scalar(variables, "node_version")
    except ValueError:
        node_version = None
    if node_version and SEMVER_TRIPLET_RE.match(node_version):
        refs.append(PackageRef("Node", "https://github.com/nodejs/node.git", f"v{node_version}", "GIT"))

    try:
        cosign_version = shell_constant(installer, "COSIGN_VERSION")
    except ValueError:
        cosign_version = None
    if cosign_version:
        mapped = _cosign_go_module(cosign_version)
        if mapped is not None:
            module, numeric = mapped
            refs.append(PackageRef("Cosign", module, numeric, "Go"))

    reqs_path = root / "requirements-dev.txt"
    if reqs_path.exists():
        reqs_text = reqs_path.read_text(encoding="utf-8")
        verify_dev_path = root / "scripts" / "verify-dev.sh"
        verify_dev_text = verify_dev_path.read_text(encoding="utf-8") if verify_dev_path.exists() else ""
        for name, version in parse_requirements_pins(reqs_text):
            if (name, version) in seen:
                continue
            seen.add((name, version))
            refs.append(PackageRef(f"requirements-dev.txt:{name}", name, version))
        for label, module, version in classify_go_tool_pins(reqs_text, verify_dev_text)[0]:
            if (module, version) in seen:
                continue
            seen.add((module, version))
            refs.append(PackageRef(label, module, version, "Go"))
    return refs


COMMIT_KEYS: tuple[tuple[str, str], ...] = (
    ("nvm_version", "nvm (nvm-sh/nvm)"),
    ("goenv_source_commit", "goenv (go-nv/goenv)"),
    ("ohmyzsh_version", "Oh My Zsh (ohmyzsh/ohmyzsh)"),
    ("linuxbrew_version", "Linuxbrew (Homebrew/brew)"),
)


def _zsh_plugin_version(text: str, repo: str) -> str | None:
    match = re.search(
        rf"^  {re.escape(repo)}:\n(?:    [^\n]+\n)*?    version: ([^\n#]+)",
        text,
        re.MULTILINE,
    )
    return match.group(1).strip() if match else None


def classify_commit_pins(text: str) -> tuple[list[CommitRef], list[str]]:
    """从 all.yml 文本提取 40 位 hex 的 commit refs，并显式列出未覆盖/非 hex 缺口。"""
    refs: list[CommitRef] = []
    unchecked: list[str] = []
    for key, label in COMMIT_KEYS:
        try:
            value = yaml_scalar(text, key)
        except ValueError:
            unchecked.append(f"`{key}` 缺失或无法解析（{label}），未查询。")
            continue
        if COMMIT_RE.fullmatch(value):
            refs.append(CommitRef(label, value))
        else:
            unchecked.append(f"`{key}` 当前值 `{value}` 非 40 位 commit（{label}），未查询。")
    for repo in ("zsh-autosuggestions", "zsh-syntax-highlighting"):
        value = _zsh_plugin_version(text, repo)
        if value is None:
            unchecked.append(f"zsh 插件 `{repo}` 未提供 40 位 commit 固定值，未查询。")
        elif COMMIT_RE.fullmatch(value):
            refs.append(CommitRef(f"{repo} (zsh-users)", value))
        else:
            unchecked.append(f"zsh 插件 `{repo}` 的 `version` 为 `{value}`，非 40 位 commit，未查询。")
    return refs, unchecked


def collect_commit_refs(root: Path) -> list[CommitRef]:
    """收集 all.yml 中 40 位 hex 的精确提交 pin，走 OSV commit 查询（无需假设生态坐标）。"""
    variables = (root / "ansible/group_vars/all.yml").read_text(encoding="utf-8")
    refs, _ = classify_commit_pins(variables)
    return refs


def _http_post(url: str, payload: bytes, timeout: float, max_response_bytes: int) -> bytes:
    request = urllib.request.Request(
        url,
        data=payload,
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": "DevOpsToolkit-dependency-audit",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body = response.read(max_response_bytes + 1)
    except urllib.error.HTTPError as exc:
        raise OsvError(f"OSV HTTP 错误 {exc.code}") from exc
    except urllib.error.URLError as exc:
        raise OsvError("OSV 网络错误") from exc
    except OSError as exc:
        raise OsvError("OSV 请求失败") from exc
    except http.client.HTTPException as exc:
        raise OsvError("OSV HTTP 读取失败") from exc
    if len(body) > max_response_bytes:
        raise OsvError("OSV 响应超过大小限制")
    return body


def _parse_page(body: bytes, label: str) -> tuple[list[dict], str | None]:
    try:
        data = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise OsvError(f"OSV 响应不是合法 JSON（{label}）") from exc
    if not isinstance(data, dict):
        raise OsvError(f"OSV 响应不是 JSON 对象（{label}）")
    unknown = set(data) - {"vulns", "next_page_token"}
    if unknown:
        raise OsvError(f"OSV 响应包含非标准字段（{label}）")
    if "vulns" not in data:
        vulns: list = []
    else:
        vulns = data["vulns"]
        if not isinstance(vulns, list):
            raise OsvError(f"OSV `vulns` 字段类型异常（{label}）")
        if not all(isinstance(v, dict) for v in vulns):
            raise OsvError(f"OSV `vulns` 字段格式异常（{label}）")
    token = data.get("next_page_token")
    if token is not None and not isinstance(token, str):
        raise OsvError(f"OSV `next_page_token` 字段格式异常（{label}）")
    if token == "":
        token = None
    return vulns, token


def query_osv(
    query: dict,
    label: str,
    *,
    timeout: float,
    max_pages: int,
    max_response_bytes: int,
) -> list[dict]:
    """按需分页查询 OSV，返回收集到的漏洞对象列表；无法完成时抛 OsvError。"""
    page_token: str | None = None
    collected: list[dict] = []
    for _ in range(max_pages):
        payload = dict(query)
        if page_token is not None:
            payload["page_token"] = page_token
        body = _http_post(
            OSV_QUERY_URL,
            json.dumps(payload).encode("utf-8"),
            timeout,
            max_response_bytes,
        )
        vulns, next_token = _parse_page(body, label)
        collected.extend(vulns)
        if next_token is None:
            return collected
        page_token = next_token
    raise OsvError(f"OSV 分页超过上限（{max_pages} 页）")


def _valid_withdrawn_time(value: object) -> bool:
    """仅接受带时区的 RFC3339 时间字符串，其余（bool/对象/数字/无时区）均为非法。"""
    if not isinstance(value, str):
        return False
    text = value.strip()
    if not text:
        return False
    try:
        parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return False
    return parsed.tzinfo is not None and parsed.utcoffset() is not None


def split_vulns(vulns: list[dict]) -> tuple[list[dict], list[dict]]:
    """把 OSV 漏洞拆成「有效」与「已撤回（withdrawn）」两组。

    仅缺失/null 或合法带时区 RFC3339 撤回时间视为已撤回；非法值抛 OsvError，
    避免有效漏洞被静默过滤。
    """
    active: list[dict] = []
    withdrawn: list[dict] = []
    for vuln in vulns:
        if "withdrawn" not in vuln or vuln["withdrawn"] is None:
            active.append(vuln)
        elif _valid_withdrawn_time(vuln["withdrawn"]):
            withdrawn.append(vuln)
        else:
            raise OsvError("OSV `withdrawn` 字段格式异常")
    return active, withdrawn

def vuln_text(vuln: dict) -> str:
    vuln_id = vuln.get("id") or "<unknown-id>"
    summary = vuln.get("summary") or ""
    aliases = vuln.get("aliases")
    if isinstance(aliases, list) and aliases:
        alias_text = ", ".join(str(alias) for alias in aliases)
        return f"`{vuln_id}` — {summary}（别名：{alias_text}）"
    return f"`{vuln_id}` — {summary}"


def distinct_vulns(vulns: list[dict]) -> int:
    """按共享 ID/别名去重，返回独立漏洞数量（跨生态别名合并为同一漏洞）。"""
    id_to_root: dict[str, int] = {}
    parent: list[int] = []

    def find(x: int) -> int:
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a: int, b: int) -> None:
        ra, rb = find(a), find(b)
        if ra != rb:
            parent[rb] = ra

    for vuln in vulns:
        idx = len(parent)
        parent.append(idx)
        identifiers: list[str] = []
        vid = vuln.get("id")
        if isinstance(vid, str) and vid:
            identifiers.append(vid)
        aliases = vuln.get("aliases")
        if isinstance(aliases, list):
            identifiers.extend(a for a in aliases if isinstance(a, str) and a)
        for identifier in identifiers:
            if identifier in id_to_root:
                union(idx, id_to_root[identifier])
            else:
                id_to_root[identifier] = idx
    return len({find(i) for i in range(len(parent))})


def collect_unchecked(
    root: Path, runtime_snapshot: RuntimeSnapshot | None = None
) -> list[str]:
    lines: list[str] = []
    lock = json.loads((root / "ansible/collections.lock.json").read_text(encoding="utf-8"))
    names = sorted(entry["name"] for entry in lock["collections"])
    lines.append(
        f"- Ansible collections（非 PyPI 生态坐标，未查询）：{', '.join(f'`{n}`' for n in names)}。"
    )

    variables = (root / "ansible/group_vars/all.yml").read_text(encoding="utf-8")
    _, commit_unchecked = classify_commit_pins(variables)
    lines.extend(f"- {note}" for note in commit_unchecked)

    installer = (root / "install.sh").read_text(encoding="utf-8")
    try:
        go_version = yaml_scalar(variables, "go_version")
    except ValueError:
        lines.append("- Go 标准库版本缺失，无法映射 Go 生态坐标，未查询。")
    else:
        if not SEMVER_TRIPLET_RE.match(go_version):
            lines.append(
                f"- Go 版本 `{go_version}` 非完整 `X.Y.Z` 数字版本，无法映射 OSV Go 标准库坐标，未查询。"
            )
    try:
        node_version = yaml_scalar(variables, "node_version")
    except ValueError:
        lines.append("- Node 版本缺失，无法映射 GIT tag，未查询。")
    else:
        if not SEMVER_TRIPLET_RE.match(node_version):
            lines.append(
                f"- Node 版本 `{node_version}` 非完整 `X.Y.Z` 数字版本，无法映射 OSV GIT tag，未查询。"
            )
    try:
        cosign_version = shell_constant(installer, "COSIGN_VERSION")
    except ValueError:
        lines.append("- Cosign 版本缺失，无法映射 Go module 坐标，未查询。")
    else:
        if _cosign_go_module(cosign_version) is None:
            lines.append(
                f"- Cosign 版本 `{cosign_version}` 非当前支持的 `v3.X.Y`，无法映射 Go module 坐标，未查询。"
            )

    reqs_path = root / "requirements-dev.txt"
    if not reqs_path.exists():
        lines.append("- `requirements-dev.txt` 未提供，无 Python 开发依赖可查。")
    else:
        reqs_text = reqs_path.read_text(encoding="utf-8")
        _, unsupported = classify_requirements_lines(reqs_text)
        if unsupported:
            lines.append(
                "- `requirements-dev.txt` 中未支持的声明（非精确 `==`、extras、范围/标记、VCS/URL、通配等，未当作准确 PyPI 坐标查询）："
                + "；".join(f"`{line}`" for line in unsupported)
                + "。"
            )
    lines.append("- uv/goenv/Cosign 预编译归档二进制：无 OSV 包坐标，未查询（源码坐标已按上方逻辑查询）。")
    lines.append("- apt 系统包与 Homebrew 公式为发行版/滚动输入，未锁定，未查询。")
    if runtime_snapshot is None:
        lines.append("- 未提供实际隔离 Python runtime，Python 传递依赖与 runtime 物料清单未检查。")
    else:
        lines.append(
            "- Python runtime 快照只覆盖本次指定的单个环境；其他 Python 版本、架构、"
            "平台组合以及未进入该环境的源码声明不能由此外推为已覆盖。"
        )
    lines.append("- 非 Python 二进制 SBOM 与其他生态的传递依赖未覆盖，未查询。")
    return lines


def collect_go_tool_failures(root: Path) -> list[str]:
    """收集 go-tool 应覆盖但漂移/失败的项（由调用方计入未完成，非零退出）。"""
    reqs_path = root / "requirements-dev.txt"
    verify_dev_path = root / "scripts" / "verify-dev.sh"
    reqs_text = reqs_path.read_text(encoding="utf-8") if reqs_path.exists() else ""
    verify_dev_text = verify_dev_path.read_text(encoding="utf-8") if verify_dev_path.exists() else ""
    _, failures = classify_go_tool_pins(reqs_text, verify_dev_text)
    return failures


def build_security_report(
    root: Path,
    *,
    timeout: float,
    max_pages: int,
    max_response_bytes: int,
    runtime_snapshot: RuntimeSnapshot | None = None,
) -> tuple[str, bool]:
    """返回 (markdown 段落, 是否有问题)。有问题 = 发现漏洞或任一查询未完成。"""
    try:
        source_package_refs = collect_package_refs(root)
        package_refs = _merge_package_refs(
            source_package_refs + runtime_package_refs(runtime_snapshot)
        )
        commit_refs = collect_commit_refs(root)
        unchecked = collect_unchecked(root, runtime_snapshot)
        go_tool_failures = collect_go_tool_failures(root)
    except (OSError, ValueError, TypeError, json.JSONDecodeError) as exc:
        section = (
            "\n## 已知漏洞查询（OSV）\n\n"
            f"安全查询未能完成：{exc}。本结果表示「未完成」，不代表安全。\n"
        )
        return section, True

    rows: list[str] = []
    affected_count = 0
    runtime_failures = list(runtime_snapshot.errors) if runtime_snapshot is not None else []
    incomplete_count = len(go_tool_failures) + len(runtime_failures)
    checked_count = len(package_refs) + len(commit_refs)
    all_active: list[dict] = []
    all_withdrawn: list[dict] = []

    for failure in go_tool_failures:
        rows.append(f"| `go-tool` | | 未完成：{failure} |")
    for failure in runtime_failures:
        rows.append(f"| `python-runtime` | | 未完成：{failure} |")

    for ref in package_refs:
        query = {"package": {"name": ref.name, "ecosystem": ref.ecosystem}, "version": ref.version}
        try:
            vulns = query_osv(
                query, ref.label, timeout=timeout, max_pages=max_pages,
                max_response_bytes=max_response_bytes,
            )
            active, withdrawn = split_vulns(vulns)
        except OsvError as exc:
            incomplete_count += 1
            rows.append(f"| `{ref.label}` | `{ref.version}` | 未完成：{exc} |")
            continue
        all_active.extend(active)
        all_withdrawn.extend(withdrawn)
        if active:
            affected_count += 1
            detail = "；".join(vuln_text(v) for v in active)
            if withdrawn:
                detail += f"（另有 {len(withdrawn)} 条已撤回，不计入风险）"
            rows.append(f"| `{ref.label}` | `{ref.version}` | 发现 {len(active)} 条漏洞记录：{detail} |")
        elif withdrawn:
            rows.append(f"| `{ref.label}` | `{ref.version}` | 无有效漏洞（{len(withdrawn)} 条已撤回） |")
        else:
            rows.append(f"| `{ref.label}` | `{ref.version}` | OSV 未记录已知漏洞 |")

    for ref in commit_refs:
        try:
            vulns = query_osv(
                {"commit": ref.commit}, ref.label, timeout=timeout, max_pages=max_pages,
                max_response_bytes=max_response_bytes,
            )
            active, withdrawn = split_vulns(vulns)
        except OsvError as exc:
            incomplete_count += 1
            rows.append(f"| `{ref.label}` | `{ref.commit}` | 未完成：{exc} |")
            continue
        all_active.extend(active)
        all_withdrawn.extend(withdrawn)
        if active:
            affected_count += 1
            detail = "；".join(vuln_text(v) for v in active)
            if withdrawn:
                detail += f"（另有 {len(withdrawn)} 条已撤回，不计入风险）"
            rows.append(f"| `{ref.label}` | `{ref.commit}` | 发现 {len(active)} 条漏洞记录：{detail} |")
        elif withdrawn:
            rows.append(f"| `{ref.label}` | `{ref.commit}` | 无有效漏洞（{len(withdrawn)} 条已撤回） |")
        else:
            rows.append(f"| `{ref.label}` | `{ref.commit}` | OSV 未记录已知漏洞 |")

    record_count = len(all_active)
    distinct_count = distinct_vulns(all_active)
    withdrawn_total = len(all_withdrawn)
    has_issues = affected_count > 0 or incomplete_count > 0
    status = "存在已知漏洞或未完成" if has_issues else "未发现已知漏洞（不等于无风险）"
    rows_md = "\n".join(rows) if rows else "| （无可查询目标） | | |"
    summary = (
        f"本次按源码声明与可选 runtime 快照的合并唯一坐标检查 {checked_count} 个目标："
        f"{affected_count} 个受影响目标，"
        f"共 {record_count} 条 OSV 漏洞记录（去重后 {distinct_count} 个独立漏洞，"
        f"跨生态别名已合并），另有 {withdrawn_total} 条已撤回记录不计入风险，"
        f"未完成 {incomplete_count} 个；其余目标 OSV 未记录漏洞。结论：{status}。"
    )
    section = (
        "\n## 已知漏洞查询（OSV）\n\n"
        f"查询接口：`POST {OSV_QUERY_URL}`（`PyPI`/`Go` 包坐标、`GIT` tag 或精确 `commit`）。\n\n"
        f"{summary}\n\n"
        "| 目标 | 固定值 | 结果 |\n|---|---|---|\n"
        f"{rows_md}\n\n"
        "### 未检查 / 未覆盖\n\n"
        + "\n".join(unchecked)
        + "\n\n"
        "### 结论与限制\n\n"
        "- 本查询只读，不更新依赖、不自动升级、不创建或合并 PR。\n"
        "- 受影响目标数、OSV 记录数与去重后独立漏洞数分开统计；同一 CVE 的 GHSA/PYSEC 等跨生态别名按共享 ID/别名合并。\n"
        "- `GIT` tag 查询与精确 `commit` 查询的匹配记录数可能有轻微差异；本报告仅陈述 OSV 当前匹配情况，不宣称全面无漏洞。\n"
        "- 「OSV 未记录漏洞」仅表示 OSV 数据库当前无匹配，不代表无风险；OSV 覆盖率有限。\n"
        "- 已撤回（`withdrawn`）的漏洞记录不计入有效风险，并在结果中单独标注。\n"
        "- 任一查询因网络、HTTP、JSON 或分页超限而未完成时，本报告视为「未完成」，不会报告为「全部安全」。\n"
    )
    return section, has_issues


def main() -> int:
    args = parse_args()
    try:
        report, errors = build_report(args.root.resolve())
    except (KeyError, OSError, TypeError, ValueError, json.JSONDecodeError) as exc:
        report = (
            "# DevOpsToolkit 月度依赖审计\n\n"
            "## 源码声明检查失败\n\n"
            f"本次审计无法完成源码声明检查：{exc}。该结果表示“未完成”，不代表安全。\n"
        )
        errors = [str(exc)]

    runtime_snapshot: RuntimeSnapshot | None = None
    inventory_written: Path | None = None
    runtime_requested = (
        args.runtime_python is not None
        or args.runtime_inventory is not None
        or bool(args.runtime_expect)
    )
    if runtime_requested:
        if args.runtime_python is None:
            runtime_snapshot = _failed_runtime_snapshot(
                "提供了 runtime 期望或物料清单输出，但未提供 `--runtime-python`。"
            )
        else:
            runtime_snapshot = collect_runtime_snapshot(
                args.runtime_python,
                args.runtime_expect,
            )
        if args.runtime_inventory is not None:
            try:
                write_cyclonedx_inventory(args.runtime_inventory, runtime_snapshot)
                inventory_written = args.runtime_inventory
            except OSError as exc:
                runtime_snapshot = _with_runtime_error(
                    runtime_snapshot,
                    f"无法写入 runtime CycloneDX 物料清单：{exc}。",
                )
        report += build_runtime_report_section(runtime_snapshot, inventory_written)

    security_issue = False
    if args.check_security:
        security_section, security_issue = build_security_report(
            args.root.resolve(),
            timeout=args.timeout,
            max_pages=args.max_pages,
            max_response_bytes=args.max_response_bytes,
            runtime_snapshot=runtime_snapshot,
        )
        report += security_section

    if args.output:
        args.output.write_text(report, encoding="utf-8")
    else:
        print(report, end="")

    runtime_issue = runtime_snapshot is not None and not runtime_snapshot.ok
    return 1 if (errors or runtime_issue or security_issue) else 0


if __name__ == "__main__":
    raise SystemExit(main())
