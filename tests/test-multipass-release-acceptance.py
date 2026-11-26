#!/usr/bin/env python3
"""Focused tests for the disposable signed-Release acceptance runner."""

import hashlib
import io
import json
import runpy
import subprocess
import sys
import tempfile
from contextlib import redirect_stderr
from pathlib import Path
from types import SimpleNamespace


ROOT_DIR = Path(__file__).resolve().parent.parent
SCRIPT = ROOT_DIR / "tests/multipass-release-acceptance.py"
module = runpy.run_path(str(SCRIPT))
AcceptanceError = module["AcceptanceError"]
AcceptanceRunner = module["AcceptanceRunner"]
RELEASES = module["RELEASES"]
RELEASE_COMMITS = module["RELEASE_COMMITS"]
RunConfig = module["RunConfig"]
TEST_USER = module["TEST_USER"]
TREE_SNAPSHOT_SCRIPT = module["TREE_SNAPSHOT_SCRIPT"]
USER_ONLY_OBSERVED_PATHS = module["USER_ONLY_OBSERVED_PATHS"]
cleanup_instance_name = module["cleanup_instance_name"]
parse_recap = module["parse_recap"]
record_recap = module["record_recap"]
render_report = module["render_report"]
switch_current = module["switch_current"]
validate_doctor_no_network = module["validate_doctor_no_network"]
validate_versions = module["validate_versions"]
validate_proxy = module["validate_proxy"]


def snapshot_tree(path: Path) -> str:
    completed = subprocess.run(
        [sys.executable, "-c", TREE_SNAPSHOT_SCRIPT, str(path)],
        check=True,
        capture_output=True,
        text=True,
    )
    digest = completed.stdout.strip()
    assert len(digest) == 64
    return digest


validate_versions("v0.1.11", "v0.1.12")
assert validate_proxy(None) is None
assert validate_proxy("http://192.168.252.1:7897") == "http://192.168.252.1:7897"
for unsafe_proxy in (
    "http://user:" + "{{PASSWORD_xhx7iu7p}}@192.168.252.1:7897",
    "https://192.168.252.1:7897",
    "http://192.168.252.1:7897/path",
    "socks5://192.168.252.1:7897",
    'http://192.168.252.1:7897";upload-file=/tmp/leak',
):
    try:
        validate_proxy(unsafe_proxy)
    except AcceptanceError as exc:
        assert "secret" not in str(exc)
    else:
        raise AssertionError(f"unsafe proxy was accepted: {unsafe_proxy}")
assert RELEASES == {
    "v0.1.11": "4cc4af56e1a6e828e5386f35488b7e89065b5182a0772951face51cea356101a",
    "v0.1.12": "32d27cdf884a8725254307d7f7ebac871bfe5a3da9ec793ae069f09f296f3a66",
}
assert RELEASE_COMMITS == {
    "v0.1.11": "6ce133f0214f6c1d4192ce3d81a831d8ce4e43a6",
    "v0.1.12": "9ef2afacadc60057d00df0be37ceb1cc72f530cb",
}
for tag, expected_sha256 in RELEASES.items():
    installer = subprocess.run(
        ["git", "-C", str(ROOT_DIR), "show", f"{tag}:install.sh"],
        check=True,
        capture_output=True,
    ).stdout
    assert hashlib.sha256(installer).hexdigest() == expected_sha256
    tag_commit = subprocess.run(
        ["git", "-C", str(ROOT_DIR), "rev-parse", f"{tag}^{{commit}}"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    assert tag_commit == RELEASE_COMMITS[tag]
for older, newer in (
    ("v0.1.12", "v0.1.12"),
    ("v0.1.12", "v0.1.11"),
    ("v0.1.10", "v0.1.12"),
    ("v0.1.11", "v9.9.9"),
):
    try:
        validate_versions(older, newer)
    except AcceptanceError:
        pass
    else:
        raise AssertionError(f"unsafe Release pair was accepted: {older}, {newer}")

assert cleanup_instance_name("20261126010101-123") == (
    "devops-toolkit-release-2404-test-20261126010101-123"
)
for unsafe in (
    "production-server",
    "../20261126010101-123",
):
    try:
        cleanup_instance_name(unsafe)
    except AcceptanceError:
        pass
    else:
        raise AssertionError(f"unsafe instance name was accepted: {unsafe}")

recap = """
localhost : ok=3 changed=0 unreachable=0 failed=0 skipped=4 rescued=0 ignored=0
"""
assert parse_recap(recap) == (0, 0, 0, 4)
recap_values = {}
assert record_recap(recap_values, "first", recap) == (0, 0, 0, 4)
assert recap_values == {
    "first_changed": "0",
    "first_unreachable": "0",
    "first_failed": "0",
    "first_skipped": "4",
    "first_recap": "changed=0,unreachable=0,failed=0,skipped=4",
}
try:
    parse_recap("no recap")
except AcceptanceError:
    pass
else:
    raise AssertionError("missing PLAY RECAP was accepted")

doctor_report = {
    "schema": 1,
    "result": "warn",
    "checks": [
        {"name": "controller_platform", "status": "pass", "detail": "ubuntu"},
        {
            "name": "controller_network",
            "status": "warn",
            "detail": "skipped by --no-network",
        },
    ],
}
assert validate_doctor_no_network(json.dumps(doctor_report)) == "warn"
for invalid_doctor_report in (
    {**doctor_report, "result": "fail"},
    {
        **doctor_report,
        "checks": [
            {
                "name": "controller_network",
                "status": "pass",
                "detail": "tcp/443 reachable",
            }
        ],
    },
    {
        **doctor_report,
        "checks": [
            *doctor_report["checks"],
            {"name": "target_network_x", "status": "pass", "detail": "reachable"},
        ],
    },
):
    try:
        validate_doctor_no_network(json.dumps(invalid_doctor_report))
    except AcceptanceError:
        pass
    else:
        raise AssertionError("invalid doctor --no-network report was accepted")

report = render_report({"schema": "1", "kind": "test", "note": "line one\nline two"})
assert report == "schema=1\nkind=test\nnote=line one line two\n"
try:
    render_report({"bad key": "value"})
except AcceptanceError:
    pass
else:
    raise AssertionError("invalid report key was accepted")

with tempfile.TemporaryDirectory(
    prefix="devops-toolkit-release-acceptance-"
) as directory:
    root = Path(directory)
    base = root / "toolkit"
    (base / "releases/v0.1.11").mkdir(parents=True)
    assert switch_current(base, "v0.1.11") == "v0.1.11"
    assert (base / "current").is_symlink()
    try:
        switch_current(base, "v0.1.12")
    except AcceptanceError:
        pass
    else:
        raise AssertionError(
            "rollback target outside retained signed releases was accepted"
        )

    tree = root / "tree"
    tree.mkdir()
    (tree / "a").write_text("one\n", encoding="utf-8")
    first_digest = snapshot_tree(tree)
    assert snapshot_tree(tree) == first_digest
    (tree / "a").write_text("two\n", encoding="utf-8")
    assert first_digest != snapshot_tree(tree)

    config = RunConfig("v0.1.11", "v0.1.12", root / "report.txt", True)
    runner = AcceptanceRunner(config)
    assert runner.values["official_sources_only"] == "true"
    assert runner.values["signature_verification"] == "installer-enforced"
    assert runner.values["system_scope"] == "disposable-vm-only"
    assert runner.values["proxy_used"] == "false"
    assert runner.values["system_baseline"] == "v0.1.12"
    assert runner.values["gate_eligible"] == "false"
    assert runner.values["older_tag_commit"] == RELEASE_COMMITS["v0.1.11"]
    assert runner.values["newer_tag_commit"] == RELEASE_COMMITS["v0.1.12"]
    proxied_runner = AcceptanceRunner(
        RunConfig(
            "v0.1.11",
            "v0.1.12",
            root / "proxied-report.txt",
            True,
            "http://192.168.252.1:7897",
        )
    )
    assert proxied_runner.values["proxy_used"] == "true"
    assert "192.168.252.1" not in render_report(proxied_runner.values)

    guest_commands = []
    guest_globals = AcceptanceRunner.guest.__globals__
    original_run_command = guest_globals["run_command"]

    def capture_run_command(command, *, stage, check=True, timeout=1200):
        guest_commands.append((command, stage, check, timeout))
        return SimpleNamespace(stdout="", stderr="", returncode=0)

    guest_globals["run_command"] = capture_run_command
    try:
        runner.guest("printf user-ok", user=TEST_USER)
    finally:
        guest_globals["run_command"] = original_run_command
    command = guest_commands[0][0]
    assert command[:6] == [
        "multipass",
        "exec",
        runner.instance,
        "--",
        "sudo",
        "-H",
    ]
    assert command[6:8] == ["-u", TEST_USER]
    assert not any(argument.startswith(("--chdir", "-D")) for argument in command)
    assert command[-1].startswith('cd "$HOME"\nprintf user-ok')

    install_runner = AcceptanceRunner(
        RunConfig("v0.1.11", "v0.1.12", root / "install-report.txt", True)
    )
    install_calls = []

    def capture_install_guest(script, *, user=None, timeout=1800):
        install_calls.append((script, user))
        return SimpleNamespace(stdout="", stderr="", returncode=0)

    install_runner.guest = capture_install_guest
    install_runner.install_user("v0.1.11")
    assert len(install_calls) == 2
    assert all(user == TEST_USER for _, user in install_calls)
    assert "/.local/bin/devops-toolkit --version" in install_calls[1][0]

    cycle_runner = AcceptanceRunner(
        RunConfig("v0.1.11", "v0.1.12", root / "cycle-report.txt", True)
    )
    cycle_guest_calls = []
    cycle_runner.install_user = lambda tag: None
    cycle_runner.manifest = lambda base, user=None: "unchanged"

    def capture_cycle_guest(script, *, user=None, timeout=1800):
        cycle_guest_calls.append((script, user))
        output = "a" * 64 + "\n" if ".release-sha256" in script else ""
        return SimpleNamespace(stdout=output, stderr="", returncode=0)

    cycle_runner.guest = capture_cycle_guest
    cycle_runner.run_user_cycle()
    assert cycle_guest_calls
    assert all(user == TEST_USER for _, user in cycle_guest_calls)
    assert any(
        "/.local/bin/devops-toolkit --version" in script
        for script, _ in cycle_guest_calls
    )
    assert any(".release-sha256" in script for script, _ in cycle_guest_calls)

    system_runner = AcceptanceRunner(
        RunConfig("v0.1.11", "v0.1.12", root / "system-report.txt", True)
    )
    system_guest_calls = []

    def capture_system_guest(script, *, user=None, timeout=1800):
        system_guest_calls.append((script, user))
        output = (
            json.dumps(doctor_report) + "\n" if "doctor --no-network" in script else ""
        )
        return SimpleNamespace(stdout=output, stderr="", returncode=0)

    system_runner.guest = capture_system_guest
    system_runner.install_system("v0.1.12")
    assert [user for _, user in system_guest_calls] == [
        None,
        None,
        TEST_USER,
        TEST_USER,
    ]
    assert "/usr/local/bin/devops-toolkit --version" in system_guest_calls[2][0]
    assert "doctor --no-network --json" in system_guest_calls[3][0]
    assert system_runner.values["system_user_launcher"] == "passed"
    assert system_runner.values["system_doctor_no_network"] == "passed"
    assert system_runner.values["system_doctor_result"] == "warn"
    assert system_runner.values["system_network_checks"] == "skipped-by-no-network"

    scope_runner = AcceptanceRunner(
        RunConfig("v0.1.11", "v0.1.12", root / "scope-report.txt", True)
    )
    scope_calls = []
    user_only_recaps = iter(
        (
            "localhost : ok=3 changed=2 unreachable=0 failed=0 skipped=5\n",
            "localhost : ok=3 changed=0 unreachable=0 failed=0 skipped=3\n",
        )
    )

    def capture_scope_guest(script, *, user=None, timeout=1800):
        scope_calls.append((script, user))
        if "python3 -c" in script:
            output = "b" * 64 + "\n"
        elif "/bin/user-only" in script:
            output = next(user_only_recaps)
        else:
            output = ""
        return SimpleNamespace(stdout=output, stderr="", returncode=0)

    scope_runner.guest = capture_scope_guest
    scope_runner.run_user_only()
    assert scope_runner.values["user_only_first_recap"] == (
        "changed=2,unreachable=0,failed=0,skipped=5"
    )
    assert scope_runner.values["user_only_repeat_recap"] == (
        "changed=0,unreachable=0,failed=0,skipped=3"
    )
    assert scope_runner.values["user_only_first_changed"] == "2"
    assert scope_runner.values["user_only_repeat_changed"] == "0"
    assert scope_runner.values["user_only_first_unreachable"] == "0"
    assert scope_runner.values["user_only_first_failed"] == "0"
    assert scope_runner.values["user_only_first_skipped"] == "5"
    assert scope_runner.values["user_only_repeat_unreachable"] == "0"
    assert scope_runner.values["user_only_repeat_failed"] == "0"
    assert scope_runner.values["user_only_repeat_skipped"] == "3"
    assert scope_runner.values["user_only_scope"] == "selected-persistent-outside-home"
    assert scope_runner.values["user_only_scope_claim"] == (
        "no-change-detected-in-selected-outside-home-paths"
    )
    assert scope_runner.values["user_only_observed_paths"] == ",".join(
        USER_ONLY_OBSERVED_PATHS
    )
    assert scope_runner.values["user_only_unobserved_scope"] == (
        "filesystem-outside-selected-paths-and-volatile-runtime-paths"
    )
    assert scope_runner.values["user_only_allowed_home"] == f"/home/{TEST_USER}"
    assert scope_runner.values["user_only_home_markers_observed"].endswith(
        "/.config/devops-toolkit"
    )
    assert scope_runner.values["user_only_observed_paths_sha256_before"] == "b" * 64
    assert scope_runner.values["user_only_observed_paths_sha256_after"] == "b" * 64
    assert "home-only-observed" not in scope_runner.values.values()
    assert [user for script, user in scope_calls if "/bin/user-only" in script] == [
        TEST_USER,
        TEST_USER,
    ]
    assert any(
        "test -f " in script and user == TEST_USER for script, user in scope_calls
    )
    snapshot_scripts = [script for script, _ in scope_calls if "python3 -c" in script]
    assert len(snapshot_scripts) == 2
    assert all(
        all(path in script for path in USER_ONLY_OBSERVED_PATHS)
        for script in snapshot_scripts
    )

    progress_runner = AcceptanceRunner(
        RunConfig(
            "v0.1.11",
            "v0.1.12",
            root / "progress-report.txt",
            True,
            progress=True,
        )
    )
    progress_runner.values.update(
        {
            "result": "passed",
            "cleanup_status": "passed",
            "guest_arch": "aarch64",
            "user_only_first_recap": "changed=2,unreachable=0,failed=0,skipped=5",
            "user_only_repeat_recap": "changed=0,unreachable=0,failed=0,skipped=3",
            "system_doctor_result": "warn",
        }
    )
    progress_output = io.StringIO()
    with redirect_stderr(progress_output):
        progress_runner.progress_summary()
    assert "user_only_first=changed=2" in progress_output.getvalue()
    assert "doctor=warn" in progress_output.getvalue()

    runner.mark_complete(runner_dirty=True)
    assert runner.values["result"] == "passed"
    assert runner.values["gate_eligible"] == "false"
    assert runner.values["diagnostic_only"] == "true"

    system_calls = []
    runner.install_system = lambda tag: system_calls.append(tag)
    runner.manifest = lambda base, user=None: "manifest"
    runner.guest = lambda *args, **kwargs: SimpleNamespace(stdout="a" * 64 + "\n")
    runner.run_system_cycle()
    assert system_calls == ["v0.1.12", "v0.1.12"]
    assert runner.values["system_repeat"] == "passed"

source = SCRIPT.read_text(encoding="utf-8")
assert "https://github.com/" not in source
assert "https://raw.githubusercontent.com/" in source
assert "--allow-dirty" in source
assert "installer-enforced" in source
assert "--proto '=https'" in source
assert "sha256sum -c -" in source
assert "--chdir" not in source

help_result = subprocess.run(
    [sys.executable, str(SCRIPT), "--help"],
    check=False,
    capture_output=True,
    text=True,
)
assert help_result.returncode == 0
assert "--older-tag" in help_result.stdout
assert "--newer-tag" in help_result.stdout
assert "--proxy" in help_result.stdout
assert "--progress" in help_result.stdout

print("签名 Release VM 验收工具定向测试通过。")
