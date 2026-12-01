#!/usr/bin/env python3
"""Positive and negative checks for schema-2 Release VM evidence."""

import runpy
import subprocess
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path


ROOT_DIR = Path(__file__).resolve().parent.parent
VERIFIER = ROOT_DIR / "scripts/verify-vm-evidence.py"
module = runpy.run_path(str(VERIFIER))
load_report = module["load_report"]
validate_report = module["validate_report"]
source_sha = "0123456789abcdef0123456789abcdef01234567"
finished_at = datetime.now(timezone.utc)
started_at = finished_at - timedelta(minutes=30)


def write_report(path: Path, values: dict[str, str]) -> None:
    path.write_text(
        "\n".join(f"{key}={value}" for key, value in values.items()) + "\n",
        encoding="utf-8",
    )


base_values = {
    "schema": "2",
    "result": "passed",
    "source_sha": source_sha,
    "source_dirty": "false",
    "started_at": started_at.isoformat(),
    "finished_at": finished_at.isoformat(),
    "ansible_core": "2.21.4",
    "host_system": "Darwin",
    "host_arch": "arm64",
    "ubuntu_images": "22.04,24.04",
    "instances": (
        "devops-toolkit-2204-test-20260924010101-123,"
        "devops-toolkit-2404-test-20260924010101-123"
    ),
    "guest_architectures": (
        "devops-toolkit-2204-test-20260924010101-123=aarch64,"
        "devops-toolkit-2404-test-20260924010101-123=aarch64"
    ),
    "test_faults": "1",
    "cleanup_status": "passed",
    "emergency_cleanup": "passed",
}

with tempfile.TemporaryDirectory(prefix="devops-toolkit-vm-evidence-") as directory:
    root = Path(directory)
    report = root / "report.txt"
    write_report(report, base_values)
    values = load_report(report)
    assert validate_report(values, source_sha, "arm64") == "arm64"

    for field, bad_value in (
        ("result", "failed"),
        ("source_sha", "f" * 40),
        ("source_dirty", "true"),
        ("test_faults", "0"),
        ("cleanup_status", "failed"),
        ("host_system", "FreeBSD"),
        ("host_arch", "ppc64le"),
        ("instances", "devops-toolkit-2204-test-20260924010101-123"),
        (
            "instances",
            "devops-toolkit-2404-test-20260924010101-123,"
            "devops-toolkit-2204-test-20260924010101-123",
        ),
        (
            "instances",
            "devops-toolkit-2204-test-20260924010101-123,"
            "devops-toolkit-2404-test-20260924010102-123",
        ),
        (
            "guest_architectures",
            "devops-toolkit-2204-test-20260924010101-123=x86_64,"
            "devops-toolkit-2404-test-20260924010101-123=aarch64",
        ),
        (
            "guest_architectures",
            "devops-toolkit-2204-test-20260924010101-123=aarch64",
        ),
        ("finished_at", (finished_at - timedelta(days=9)).isoformat()),
        ("started_at", (finished_at + timedelta(days=1)).isoformat()),
    ):
        tampered = {**values, field: bad_value}
        try:
            validate_report(tampered, source_sha, "arm64")
        except ValueError:
            pass
        else:
            raise AssertionError(f"tampered VM report field was accepted: {field}")

    try:
        validate_report(values, source_sha, "amd64")
    except ValueError as exc:
        assert "guest architecture mismatch" in str(exc)
    else:
        raise AssertionError("architecture mismatch was accepted")

    try:
        validate_report(values, source_sha, "arm64", max_age_days=9)
    except ValueError as exc:
        assert "between 1 and 8 days" in str(exc)
    else:
        raise AssertionError("extended evidence age was accepted")

    cross_architecture = {**values, "host_arch": "x86_64"}
    try:
        validate_report(cross_architecture, source_sha, "arm64")
    except ValueError as exc:
        assert "host/guest architecture mismatch" in str(exc)
    else:
        raise AssertionError("host/guest architecture mismatch was accepted")

    linux_arm_values = {**values, "host_system": "Linux", "host_arch": "aarch64"}
    assert validate_report(linux_arm_values, source_sha, "arm64") == "arm64"

    legacy = {
        key: value
        for key, value in values.items()
        if key not in {"host_system", "host_arch", "guest_architectures"}
    }
    legacy["schema"] = "1"
    try:
        validate_report(legacy, source_sha, "arm64")
    except ValueError as exc:
        assert "legacy schema=1" in str(exc)
    else:
        raise AssertionError("legacy report was accepted without architecture evidence")

    amd64_report = root / "amd64.txt"
    arm64_report = root / "arm64.txt"
    amd64_values = {
        **values,
        "host_system": "Linux",
        "host_arch": "x86_64",
        "guest_architectures": (
            "devops-toolkit-2204-test-20260924010101-123=x86_64,"
            "devops-toolkit-2404-test-20260924010101-123=x86_64"
        ),
    }
    write_report(amd64_report, amd64_values)
    write_report(arm64_report, values)
    completed = subprocess.run(
        [
            sys.executable,
            str(VERIFIER),
            "verify-matrix",
            "--amd64-report",
            str(amd64_report),
            "--arm64-report",
            str(arm64_report),
            "--sha",
            source_sha,
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    assert completed.returncode == 0, completed.stdout + completed.stderr

    missing_arch = subprocess.run(
        [
            sys.executable,
            str(VERIFIER),
            "verify-report",
            "--report",
            str(arm64_report),
            "--sha",
            source_sha,
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    assert missing_arch.returncode == 2
    assert "--expected-arch" in missing_arch.stderr

print("VM smoke 双架构 Release 证据测试通过。")
