#!/usr/bin/env python3
"""Run signed Release installation acceptance inside one disposable Ubuntu VM.

The tool only accepts the pinned, already-published tags in RELEASES. It never
accepts a user-supplied download base or skips the installer's SHA256/Sigstore
verification. All package, HOME and system writes occur inside the strictly
named Multipass instance, which is removed before the command exits.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit


ROOT_DIR = Path(__file__).resolve().parent.parent
REPOSITORY = "sunpcm/DevOpsToolkit"
DEFAULT_OLDER_TAG = "v0.1.11"
DEFAULT_NEWER_TAG = "v0.1.12"
TEST_USER = "devops_accept"
IMAGE = "24.04"
INSTANCE_RE = re.compile(r"^devops-toolkit-release-2404-test-[0-9]{14}-[0-9]+$")
PROXY_AUTHORITY_RE = re.compile(
    r"^(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]{1,5})?$"
)
RECAP_RE = re.compile(r"changed=(\d+).*unreachable=(\d+).*failed=(\d+).*skipped=(\d+)")
RELEASES = {
    "v0.1.11": "4cc4af56e1a6e828e5386f35488b7e89065b5182a0772951face51cea356101a",
    "v0.1.12": "32d27cdf884a8725254307d7f7ebac871bfe5a3da9ec793ae069f09f296f3a66",
}
RELEASE_COMMITS = {
    "v0.1.11": "6ce133f0214f6c1d4192ce3d81a831d8ce4e43a6",
    "v0.1.12": "9ef2afacadc60057d00df0be37ceb1cc72f530cb",
}
MANAGED_ENV_KEYS = (
    "DEVOPS_TOOLKIT_DOWNLOAD_BASE",
    "DEVOPS_TOOLKIT_COSIGN_BASE",
    "DEVOPS_TOOLKIT_INSTALL_BASE",
    "DEVOPS_TOOLKIT_BIN_DIR",
    "DEVOPS_TOOLKIT_SYSTEM_PYTHON",
    "DEVOPS_TOOLKIT_VERSION",
    "DEVOPS_TOOLKIT_UV_RELEASE_BASE_URL",
    "DEVOPS_TOOLKIT_GOENV_RELEASE_BASE_URL",
)
PROXY_ENV_KEYS = (
    "ALL_PROXY",
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "NO_PROXY",
    "all_proxy",
    "https_proxy",
    "http_proxy",
    "no_proxy",
)
PROXY_URL_ENV_KEYS = tuple(
    key for key in PROXY_ENV_KEYS if "NO_PROXY" not in key.upper()
)
USER_ONLY_OBSERVED_PATHS = (
    "/etc",
    "/opt/devops-toolkit",
    "/usr/local/bin",
    "/root",
    "/home/ubuntu",
)
TREE_SNAPSHOT_SCRIPT = r"""
import hashlib
import os
import stat
import sys

digest = hashlib.sha256()
for root in sys.argv[1:]:
    root = os.path.normpath(root)
    digest.update(f"ROOT\0{root}\0".encode())
    if not os.path.lexists(root):
        digest.update(b"MISSING\0")
        continue

    def visit(path):
        entry_stat = os.lstat(path)
        relative = os.path.relpath(path, root)
        digest.update(
            f"PATH\0{relative}\0{entry_stat.st_mode:o}\0"
            f"{entry_stat.st_uid}\0{entry_stat.st_gid}\0"
            f"{entry_stat.st_size}\0".encode()
        )
        if stat.S_ISLNK(entry_stat.st_mode):
            digest.update(f"LINK\0{os.readlink(path)}\0".encode())
        elif stat.S_ISREG(entry_stat.st_mode):
            digest.update(b"FILE\0")
            with open(path, "rb") as handle:
                for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                    digest.update(chunk)
            digest.update(b"\0")
        elif stat.S_ISDIR(entry_stat.st_mode):
            digest.update(b"DIRECTORY\0")
            with os.scandir(path) as entries:
                children = sorted(entries, key=lambda entry: entry.name)
            for child in children:
                visit(child.path)
        else:
            digest.update(b"OTHER\0")

    visit(root)

print(digest.hexdigest())
""".strip()


class AcceptanceError(RuntimeError):
    """A controlled acceptance failure."""


@dataclass(frozen=True)
class RunConfig:
    older_tag: str
    newer_tag: str
    report: Path
    allow_dirty: bool
    proxy: str | None = None
    progress: bool = False

    def __post_init__(self) -> None:
        object.__setattr__(self, "proxy", validate_proxy(self.proxy))


def utc_now() -> str:
    return (
        datetime.now(timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )


def version_key(tag: str) -> tuple[int, int, int]:
    match = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)", tag)
    if match is None:
        raise AcceptanceError(f"only stable vMAJOR.MINOR.PATCH tags are allowed: {tag}")
    return tuple(map(int, match.groups()))


def validate_versions(older_tag: str, newer_tag: str) -> None:
    unknown = {older_tag, newer_tag}.difference(RELEASES)
    if unknown:
        allowed = ", ".join(sorted(RELEASES))
        raise AcceptanceError(
            f"tag is not in the pinned signed Release allowlist: {sorted(unknown)}; allowed: {allowed}"
        )
    if version_key(older_tag) >= version_key(newer_tag):
        raise AcceptanceError("older tag must sort before newer tag")


def cleanup_instance_name(run_id: str) -> str:
    name = f"devops-toolkit-release-2404-test-{run_id}"
    if INSTANCE_RE.fullmatch(name) is None:
        raise AcceptanceError(f"refusing unsafe generated instance name: {name}")
    return name


def require_disposable_instance(name: str) -> None:
    if INSTANCE_RE.fullmatch(name) is None:
        raise AcceptanceError(
            f"refusing to operate on a non-disposable instance: {name}"
        )


def validate_proxy(value: str | None) -> str | None:
    if value is None:
        return None
    if any(character.isspace() for character in value):
        raise AcceptanceError("proxy URL must not contain whitespace or credentials")
    try:
        parsed = urlsplit(value)
        port = parsed.port
    except ValueError:
        raise AcceptanceError("proxy URL is invalid") from None
    if (
        parsed.scheme != "http"
        or not parsed.hostname
        or PROXY_AUTHORITY_RE.fullmatch(parsed.netloc) is None
        or parsed.username is not None
        or parsed.password is not None
        or parsed.path not in {"", "/"}
        or parsed.query
        or parsed.fragment
        or port == 0
    ):
        raise AcceptanceError(
            "proxy must be an unauthenticated http URL with optional port and no path"
        )
    return value.rstrip("/")


def run_command(
    command: list[str],
    *,
    stage: str,
    check: bool = True,
    timeout: int = 1200,
) -> subprocess.CompletedProcess[str]:
    completed = subprocess.run(
        command,
        check=False,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if check and completed.returncode != 0:
        details = "\n".join(
            part
            for part in (completed.stdout.strip(), completed.stderr.strip())
            if part
        )
        raise AcceptanceError(
            f"{stage} failed with exit {completed.returncode}"
            + (f":\n{details[-4000:]}" if details else "")
        )
    return completed


def repository_state() -> tuple[str, bool]:
    sha = run_command(
        ["git", "-C", str(ROOT_DIR), "rev-parse", "HEAD"],
        stage="read source SHA",
        timeout=30,
    ).stdout.strip()
    dirty = bool(
        run_command(
            ["git", "-C", str(ROOT_DIR), "status", "--porcelain"],
            stage="read source status",
            timeout=30,
        ).stdout
    )
    return sha, dirty


def parse_recap(output: str) -> tuple[int, int, int, int]:
    for line in reversed(output.splitlines()):
        match = RECAP_RE.search(line)
        if match is not None:
            return tuple(map(int, match.groups()))
    raise AcceptanceError("user-only output did not contain a PLAY RECAP")


def record_recap(
    values: dict[str, str], prefix: str, output: str
) -> tuple[int, int, int, int]:
    counts = parse_recap(output)
    names = ("changed", "unreachable", "failed", "skipped")
    for name, count in zip(names, counts):
        values[f"{prefix}_{name}"] = str(count)
    values[f"{prefix}_recap"] = ",".join(
        f"{name}={count}" for name, count in zip(names, counts)
    )
    return counts


def validate_doctor_no_network(output: str) -> str:
    try:
        report = json.loads(output)
        checks = report["checks"]
        result = report["result"]
    except (KeyError, TypeError, json.JSONDecodeError):
        raise AcceptanceError(
            "doctor --no-network did not return a valid JSON report"
        ) from None
    if result not in {"pass", "warn", "fail"}:
        raise AcceptanceError(f"doctor --no-network returned unknown result: {result}")
    if result == "fail":
        raise AcceptanceError("doctor --no-network reported failed checks")
    controller_network = [
        check
        for check in checks
        if isinstance(check, dict) and check.get("name") == "controller_network"
    ]
    if len(controller_network) != 1:
        raise AcceptanceError(
            "doctor --no-network report is missing controller_network"
        )
    network_check = controller_network[0]
    if (
        network_check.get("status") != "warn"
        or network_check.get("detail") != "skipped by --no-network"
    ):
        raise AcceptanceError(
            "doctor --no-network did not explicitly mark controller networking as skipped"
        )
    if any(
        isinstance(check, dict) and str(check.get("name", "")).startswith("target_")
        for check in checks
    ):
        raise AcceptanceError(
            "doctor --no-network unexpectedly performed target checks"
        )
    return result


def switch_current(base: Path, version: str) -> str:
    release = base / "releases" / version
    if not release.is_dir():
        raise AcceptanceError(f"rollback target is missing: {release}")
    temporary = base / f".current-acceptance-{os.getpid()}"
    temporary.unlink(missing_ok=True)
    temporary.symlink_to(Path("releases") / version)
    os.replace(temporary, base / "current")
    return (base / "current").resolve().name


def render_report(values: dict[str, str]) -> str:
    lines = []
    for key, value in values.items():
        if not re.fullmatch(r"[a-z][a-z0-9_]*", key):
            raise AcceptanceError(f"invalid report field name: {key}")
        normalized = str(value).replace("\r", " ").replace("\n", " ")
        lines.append(f"{key}={normalized}")
    return "\n".join(lines) + "\n"


class AcceptanceRunner:
    def __init__(self, config: RunConfig):
        validate_versions(config.older_tag, config.newer_tag)
        self.config = config
        self.run_id = datetime.now().strftime("%Y%m%d%H%M%S") + f"-{os.getpid()}"
        self.instance = cleanup_instance_name(self.run_id)
        self.created = False
        self.cleanup_status = "not-owned"
        self.stage = "preflight"
        self.values = {
            "schema": "1",
            "kind": "signed_release_install_acceptance",
            "result": "failed",
            "started_at": utc_now(),
            "host_system": os.uname().sysname,
            "host_arch": os.uname().machine,
            "ubuntu_image": IMAGE,
            "instance": self.instance,
            "older_tag": config.older_tag,
            "newer_tag": config.newer_tag,
            "older_tag_commit": RELEASE_COMMITS[config.older_tag],
            "newer_tag_commit": RELEASE_COMMITS[config.newer_tag],
            "test_user": TEST_USER,
            "official_sources_only": "true",
            "signature_verification": "installer-enforced",
            "system_scope": "disposable-vm-only",
            "proxy_used": str(config.proxy is not None).lower(),
            "system_baseline": config.newer_tag,
            "historical_system_baseline": (
                "v0.1.11 excluded because its Linux --system install fails closed "
                "before current is switched"
            ),
            "gate_eligible": "false",
        }

    def progress(self, message: str) -> None:
        if self.config.progress:
            print(f"[devops-toolkit-acceptance] {message}", file=sys.stderr, flush=True)

    def begin_stage(self, stage: str) -> None:
        self.stage = stage
        self.progress(stage)

    def guest(
        self,
        script: str,
        *,
        user: str | None = None,
        timeout: int = 1800,
    ) -> subprocess.CompletedProcess[str]:
        require_disposable_instance(self.instance)
        command = ["multipass", "exec", self.instance, "--", "sudo"]
        if user is not None:
            command.extend(["-H", "-u", user])
            script = f'cd "$HOME"\n{script}'
        environment: list[str] = []
        for key in (*MANAGED_ENV_KEYS, *PROXY_ENV_KEYS):
            environment.extend(["-u", key])
        environment.extend(
            [
                f"HOME={f'/home/{user}' if user else '/root'}",
                f"USER={user or 'root'}",
                f"LOGNAME={user or 'root'}",
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "DEBIAN_FRONTEND=noninteractive",
            ]
        )
        if self.config.proxy is not None:
            for key in PROXY_URL_ENV_KEYS:
                environment.append(f"{key}={self.config.proxy}")
        command.extend(
            [
                "env",
                *environment,
                "sh",
                "-eu",
                "-c",
                script,
            ]
        )
        return run_command(command, stage=self.stage, timeout=timeout)

    def launch(self) -> None:
        self.begin_stage("launch disposable Ubuntu 24.04 VM")
        listed = run_command(
            ["multipass", "list", "--format", "json"],
            stage="inspect existing Multipass instances",
            timeout=60,
        )
        existing = {item["name"] for item in json.loads(listed.stdout)["list"]}
        if self.instance in existing:
            raise AcceptanceError(
                f"refusing to overwrite existing instance: {self.instance}"
            )
        # Mark ownership before launch so a timeout or partial failure still
        # triggers the strict, name-validated cleanup path.
        self.created = True
        run_command(
            [
                "multipass",
                "launch",
                IMAGE,
                "--name",
                self.instance,
                "--cpus",
                "2",
                "--memory",
                "3G",
                "--disk",
                "15G",
                "--timeout",
                "900",
            ],
            stage=self.stage,
            timeout=1000,
        )
        self.begin_stage("write disposable VM ownership marker")
        self.guest(
            f"printf '%s\\n' {shlex.quote(f'{self.run_id}:{self.instance}')} "
            "> /etc/devops-toolkit-acceptance-owner"
        )

    def assert_vm(self) -> None:
        self.begin_stage("verify VM identity, Ubuntu image and architecture")
        marker = shlex.quote(f"{self.run_id}:{self.instance}")
        output = self.guest(
            f'test "$(cat /etc/devops-toolkit-acceptance-owner)" = {marker}; '
            ". /etc/os-release; "
            'test "$ID" = ubuntu; '
            'test "$VERSION_ID" = 24.04; '
            "printf 'guest_arch=%s\\n' \"$(uname -m)\"; "
            "printf 'guest_dpkg_arch=%s\\n' \"$(dpkg --print-architecture)\""
        ).stdout
        fields = dict(line.split("=", 1) for line in output.splitlines() if "=" in line)
        guest_arch = fields.get("guest_arch", "")
        guest_dpkg_arch = fields.get("guest_dpkg_arch", "")
        if guest_arch not in {"x86_64", "aarch64"}:
            raise AcceptanceError(f"unsupported guest architecture: {guest_arch}")
        expected_dpkg = "amd64" if guest_arch == "x86_64" else "arm64"
        if guest_dpkg_arch != expected_dpkg:
            raise AcceptanceError(
                f"guest architecture disagreement: uname={guest_arch}, dpkg={guest_dpkg_arch}"
            )
        host_arch = self.values["host_arch"]
        expected_host_arch = "amd64" if host_arch in {"x86_64", "amd64"} else None
        if host_arch in {"aarch64", "arm64"}:
            expected_host_arch = "arm64"
        if expected_host_arch is None:
            raise AcceptanceError(f"unsupported host architecture: {host_arch}")
        if expected_host_arch != guest_dpkg_arch:
            raise AcceptanceError(
                f"host/guest architecture mismatch: host={host_arch}, guest={guest_arch}"
            )
        self.values["guest_arch"] = guest_arch
        self.values["guest_dpkg_arch"] = guest_dpkg_arch

    def prepare_guest(self) -> None:
        self.begin_stage("install VM-only prerequisites and create a fresh user")
        proxy_setup = ""
        if self.config.proxy is not None:
            apt_proxy = (
                f'Acquire::http::Proxy "{self.config.proxy}";\n'
                f'Acquire::https::Proxy "{self.config.proxy}";\n'
            )
            proxy_setup = (
                "install -d /etc/apt/apt.conf.d; "
                "printf '%s' "
                f"{shlex.quote(apt_proxy)} "
                "> /etc/apt/apt.conf.d/99devops-toolkit-acceptance-proxy; "
            )
        self.guest(
            f"{proxy_setup}apt-get update; "
            "apt-get install -y --no-install-recommends "
            "ca-certificates curl git openssl python3-venv; "
            f"id -u {TEST_USER} >/dev/null 2>&1 && exit 1 || true; "
            f"useradd --create-home --shell /bin/bash --user-group {TEST_USER}; "
            f"if runuser -u {TEST_USER} -- sudo -n true >/dev/null 2>&1; then "
            "echo 'fresh acceptance user unexpectedly has sudo' >&2; exit 1; fi"
        )

    def download_installer(self, tag: str) -> None:
        self.begin_stage(f"download and hash-check official installer {tag}")
        url = f"https://raw.githubusercontent.com/{REPOSITORY}/{tag}/install.sh"
        destination = f"/tmp/devops-toolkit-install-{tag}.sh"
        self.guest(
            f"curl --proto '=https' --tlsv1.2 --fail --silent --show-error "
            f"--location --retry 5 --retry-all-errors {shlex.quote(url)} "
            f"--output {shlex.quote(destination)}; "
            f"printf '%s  %s\\n' {shlex.quote(RELEASES[tag])} {shlex.quote(destination)} "
            "| sha256sum -c -; "
            f"chmod 0755 {shlex.quote(destination)}"
        )
        self.values[f"installer_{tag.replace('.', '_')}_sha256"] = RELEASES[tag]

    def install_user(self, tag: str) -> None:
        self.begin_stage(f"fresh-user install {tag}")
        installer = f"/tmp/devops-toolkit-install-{tag}.sh"
        self.guest(
            f"bash {shlex.quote(installer)} --version {tag} --user --no-run",
            user=TEST_USER,
        )
        launcher = f"/home/{TEST_USER}/.local/bin/devops-toolkit"
        version = self.guest(
            f'test "$({launcher} --version)" = {tag}',
            user=TEST_USER,
        ).stdout
        if version.strip():
            raise AcceptanceError(
                "user install version assertion produced unexpected output"
            )

    def install_system(self, tag: str) -> None:
        self.begin_stage(f"system install {tag}")
        installer = f"/tmp/devops-toolkit-install-{tag}.sh"
        self.guest(f"bash {shlex.quote(installer)} --version {tag} --system --no-run")
        self.guest(
            'test "$(stat -c %U:%G /opt/devops-toolkit)" = root:root; '
            'test "$(stat -c %U:%G /usr/local/bin/devops-toolkit)" = root:root'
        )
        self.guest(
            f'test "$(/usr/local/bin/devops-toolkit --version)" = {tag}',
            user=TEST_USER,
        )
        doctor = self.guest(
            "/usr/local/bin/devops-toolkit doctor --no-network --json",
            user=TEST_USER,
        ).stdout
        result = validate_doctor_no_network(doctor)
        self.values["system_user_launcher"] = "passed"
        self.values["system_doctor_no_network"] = "passed"
        self.values["system_doctor_result"] = result
        self.values["system_network_checks"] = "skipped-by-no-network"

    def manifest(self, base: str, user: str | None = None) -> str:
        return self.guest(
            f"find {shlex.quote(base + '/releases')} -type f -print0 "
            "| sort -z | xargs -0 sha256sum",
            user=user,
        ).stdout

    def run_user_cycle(self) -> None:
        user_base = f"/home/{TEST_USER}/.local/share/devops-toolkit"
        launcher = f"/home/{TEST_USER}/.local/bin/devops-toolkit"
        self.install_user(self.config.older_tag)
        first_manifest = self.manifest(user_base, TEST_USER)
        self.begin_stage("repeat fresh-user install")
        self.install_user(self.config.older_tag)
        if self.manifest(user_base, TEST_USER) != first_manifest:
            raise AcceptanceError(
                "repeating the same user install changed immutable release files"
            )
        self.values["user_repeat"] = "passed"

        self.begin_stage("fresh-user upgrade")
        self.install_user(self.config.newer_tag)
        self.guest(
            f'test "$({launcher} --version)" = {self.config.newer_tag}; '
            f"test -d {shlex.quote(user_base + '/releases/' + self.config.older_tag)}",
            user=TEST_USER,
        )
        self.values["user_install"] = "passed"
        self.values["upgrade"] = "passed"

        self.begin_stage("fresh-user rollback to retained signed Release")
        self.guest(
            f"python3 - {shlex.quote(user_base)} {self.config.older_tag} <<'PY'\n"
            "import os, sys\n"
            "from pathlib import Path\n"
            "base, version = Path(sys.argv[1]), sys.argv[2]\n"
            "release = base / 'releases' / version\n"
            "if not release.is_dir(): raise SystemExit('missing rollback target')\n"
            "temporary = base / f'.current-acceptance-{os.getpid()}'\n"
            "temporary.symlink_to(Path('releases') / version)\n"
            "os.replace(temporary, base / 'current')\n"
            "PY\n"
            f'test "$({launcher} --version)" = {self.config.older_tag}',
            user=TEST_USER,
        )
        self.values["rollback"] = "passed"
        self.values["rollback_mechanism"] = "atomic-symlink-to-retained-release"

        self.begin_stage("fresh-user roll-forward by reverified newer Release")
        self.install_user(self.config.newer_tag)
        self.values["roll_forward"] = "passed"

        archive_sha = self.guest(
            f"cat {shlex.quote(user_base + '/releases/' + self.config.newer_tag + '/.release-sha256')}",
            user=TEST_USER,
        ).stdout.strip()
        if re.fullmatch(r"[0-9a-f]{64}", archive_sha) is None:
            raise AcceptanceError(
                "user install did not retain a valid verified archive SHA256"
            )
        self.values["user_release_archive_sha256"] = archive_sha

    def run_system_cycle(self) -> None:
        # v0.1.11 is retained for the signed user-level upgrade/rollback chain,
        # but its known --system failure is intentionally not treated as a
        # successful baseline. Current system acceptance must exercise the
        # repaired Release.
        self.install_system(self.config.newer_tag)
        first_manifest = self.manifest("/opt/devops-toolkit")
        self.begin_stage("repeat system install")
        self.install_system(self.config.newer_tag)
        if self.manifest("/opt/devops-toolkit") != first_manifest:
            raise AcceptanceError(
                "repeating the same system install changed immutable release files"
            )
        self.values["system_repeat"] = "passed"

        self.begin_stage("system launcher and archive evidence")
        archive_sha = self.guest(
            f"cat /opt/devops-toolkit/releases/{self.config.newer_tag}/.release-sha256"
        ).stdout.strip()
        if re.fullmatch(r"[0-9a-f]{64}", archive_sha) is None:
            raise AcceptanceError(
                "system install did not retain a valid verified archive SHA256"
            )
        self.values["system_install"] = "passed"
        self.values["system_release_archive_sha256"] = archive_sha

    def snapshot_user_only_observed_paths(self) -> str:
        command = f"python3 -c {shlex.quote(TREE_SNAPSHOT_SCRIPT)}"
        command += " " + " ".join(
            shlex.quote(path) for path in USER_ONLY_OBSERVED_PATHS
        )
        digest = self.guest(command).stdout.strip()
        if re.fullmatch(r"[0-9a-f]{64}", digest) is None:
            raise AcceptanceError(
                "user-only scope snapshot did not return a valid SHA256"
            )
        return digest

    def run_user_only(self) -> None:
        self.begin_stage("exercise signed user-only Playbook entry")
        user_home = f"/home/{TEST_USER}"
        release = (
            f"{user_home}/.local/share/devops-toolkit/releases/{self.config.newer_tag}"
        )
        inventory = "/tmp/devops-toolkit-user-only.ini"
        extra_vars = "/tmp/devops-toolkit-user-only-vars.json"
        self.guest(
            f"cat >{inventory} <<'EOF'\n"
            "[user_only]\n"
            f"acceptance-local ansible_connection=local ansible_user={TEST_USER}\n"
            "\n[user_only:vars]\n"
            "ansible_python_interpreter=/usr/bin/python3\n"
            "EOF\n"
            f"cat >{extra_vars} <<'EOF'\n"
            '{"configure_shell":false,"install_oh_my_zsh":false,'
            '"configure_git":true,"git_user_name":"Acceptance Bot",'
            '"git_user_email":"acceptance@example.invalid","configure_uv":false,'
            '"configure_node":false,"configure_go":false,'
            '"configure_homebrew_environment":false,"configure_wsl_integration":false,'
            '"user_only_allow_system_dependencies":false}\n'
            "EOF\n"
            f"chown {TEST_USER}:{TEST_USER} {inventory} {extra_vars}"
        )
        observed_before = self.snapshot_user_only_observed_paths()
        first = self.guest(
            f"{shlex.quote(release + '/bin/user-only')} {inventory} -e @{extra_vars}",
            user=TEST_USER,
        ).stdout
        changed, unreachable, failed, _ = record_recap(
            self.values, "user_only_first", first
        )
        if unreachable or failed:
            raise AcceptanceError(
                f"first user-only run failed: changed={changed}, unreachable={unreachable}, failed={failed}"
            )
        second = self.guest(
            f"{shlex.quote(release + '/bin/user-only')} {inventory} -e @{extra_vars}",
            user=TEST_USER,
        ).stdout
        changed, unreachable, failed, _ = record_recap(
            self.values, "user_only_repeat", second
        )
        if (changed, unreachable, failed) != (0, 0, 0):
            raise AcceptanceError(
                "second signed user-only run was not fully idempotent"
            )
        observed_after = self.snapshot_user_only_observed_paths()
        if observed_before != observed_after:
            raise AcceptanceError(
                "user-only Playbook changed a selected path outside its test HOME"
            )
        self.guest(
            f"test -f {shlex.quote(user_home + '/.gitconfig')}; "
            f"test -d {shlex.quote(user_home + '/.config/devops-toolkit')}",
            user=TEST_USER,
        )
        self.guest("test ! -e /root/.gitconfig")
        self.guest(f"rm -f {inventory} {extra_vars}")
        self.values["user_only_playbook"] = "passed"
        self.values["user_only_repeat"] = "passed"
        self.values["user_only_scope"] = "selected-persistent-outside-home"
        self.values["user_only_scope_claim"] = (
            "no-change-detected-in-selected-outside-home-paths"
        )
        self.values["user_only_observed_paths"] = ",".join(USER_ONLY_OBSERVED_PATHS)
        self.values["user_only_unobserved_scope"] = (
            "filesystem-outside-selected-paths-and-volatile-runtime-paths"
        )
        self.values["user_only_allowed_home"] = user_home
        self.values["user_only_home_markers_observed"] = (
            f"{user_home}/.gitconfig,{user_home}/.config/devops-toolkit"
        )
        self.values["user_only_observed_paths_sha256_before"] = observed_before
        self.values["user_only_observed_paths_sha256_after"] = observed_after

    def cleanup(self) -> None:
        if not self.created:
            self.cleanup_status = "not-owned"
            return
        require_disposable_instance(self.instance)
        self.progress("stop and remove disposable acceptance VM")
        run_command(
            ["multipass", "stop", "--force", self.instance],
            stage="stop disposable acceptance VM",
            check=False,
            timeout=180,
        )
        deleted = run_command(
            ["multipass", "delete", "--purge", self.instance],
            stage="delete disposable acceptance VM",
            check=False,
            timeout=180,
        )
        cleanup_passed = deleted.returncode == 0
        if cleanup_passed:
            self.progress("confirm disposable acceptance VM was deleted")
            remaining = run_command(
                ["multipass", "list", "--format", "json"],
                stage="verify disposable acceptance VM was deleted",
                check=False,
                timeout=60,
            )
            if remaining.returncode != 0:
                cleanup_passed = False
            else:
                names = {item["name"] for item in json.loads(remaining.stdout)["list"]}
                cleanup_passed = self.instance not in names
        self.cleanup_status = "passed" if cleanup_passed else "failed"
        self.created = False
        if self.cleanup_status != "passed":
            raise AcceptanceError("failed to delete the disposable acceptance VM")

    def write_report(self) -> None:
        self.values.update(
            {
                "finished_at": utc_now(),
                "last_stage": self.stage,
                "cleanup_status": self.cleanup_status,
            }
        )
        self.config.report.parent.mkdir(parents=True, exist_ok=True)
        temporary = self.config.report.with_name(
            self.config.report.name + f".tmp.{os.getpid()}"
        )
        temporary.write_text(render_report(self.values), encoding="utf-8")
        temporary.chmod(0o644)
        os.replace(temporary, self.config.report)

    def progress_summary(self) -> None:
        self.progress(
            "summary "
            f"result={self.values.get('result', 'unknown')} "
            f"gate_eligible={self.values.get('gate_eligible', 'false')} "
            f"cleanup={self.values.get('cleanup_status', 'unknown')} "
            f"host_arch={self.values.get('host_arch', 'unknown')} "
            f"guest_arch={self.values.get('guest_arch', 'unknown')} "
            f"user_only_first={self.values.get('user_only_first_recap', 'unknown')} "
            f"user_only_repeat={self.values.get('user_only_repeat_recap', 'unknown')} "
            f"doctor={self.values.get('system_doctor_result', 'unknown')}"
        )

    def mark_complete(self, runner_dirty: bool) -> None:
        self.begin_stage("complete")
        self.values["result"] = "passed"
        self.values["gate_eligible"] = str(not runner_dirty).lower()
        if runner_dirty:
            self.values["diagnostic_only"] = "true"

    def run(self) -> None:
        source_sha, dirty = repository_state()
        self.values["runner_source_sha"] = source_sha
        self.values["runner_source_dirty"] = str(dirty).lower()
        if dirty and not self.config.allow_dirty:
            raise AcceptanceError(
                "runner worktree is dirty; commit or pass --allow-dirty for diagnostics"
            )
        self.launch()
        self.assert_vm()
        self.prepare_guest()
        for tag in (self.config.older_tag, self.config.newer_tag):
            self.download_installer(tag)
        self.run_user_cycle()
        self.run_system_cycle()
        self.run_user_only()
        self.mark_complete(dirty)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["run"])
    parser.add_argument("--older-tag", default=DEFAULT_OLDER_TAG)
    parser.add_argument("--newer-tag", default=DEFAULT_NEWER_TAG)
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument(
        "--allow-dirty",
        action="store_true",
        help="write diagnostics from a dirty runner worktree; this report is not gate-eligible",
    )
    parser.add_argument(
        "--proxy",
        help=(
            "optional unauthenticated HTTP proxy visible from the disposable VM, "
            "for example http://192.168.252.1:7897"
        ),
    )
    parser.add_argument(
        "--progress",
        action="store_true",
        help="print concise stage progress and a sanitized result summary",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    try:
        config = RunConfig(
            older_tag=args.older_tag,
            newer_tag=args.newer_tag,
            report=args.report,
            allow_dirty=args.allow_dirty,
            proxy=args.proxy,
            progress=args.progress,
        )
        runner = AcceptanceRunner(config)
    except AcceptanceError as exc:
        print(f"签名 Release VM 验收参数错误：{exc}", file=sys.stderr)
        return 2
    error: str | None = None
    try:
        runner.run()
    except (
        AcceptanceError,
        json.JSONDecodeError,
        OSError,
        subprocess.TimeoutExpired,
    ) as exc:
        error = str(exc)
        runner.values["error"] = error
        print(f"签名 Release VM 验收失败：{exc}", file=sys.stderr)
    finally:
        try:
            runner.cleanup()
        except (AcceptanceError, OSError, subprocess.TimeoutExpired) as exc:
            runner.values["error"] = f"{error + '; ' if error else ''}cleanup: {exc}"
            print(f"一次性 VM 清理失败：{exc}", file=sys.stderr)
        if error is not None or runner.cleanup_status != "passed":
            runner.values["result"] = "failed"
            runner.values["gate_eligible"] = "false"
        runner.write_report()
        runner.progress_summary()
    gate_eligible = runner.values.get("gate_eligible") == "true"
    return 0 if runner.values["result"] == "passed" and gate_eligible else 1


if __name__ == "__main__":
    raise SystemExit(main())
