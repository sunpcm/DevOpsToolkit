#!/usr/bin/env python3
"""Validate one-time local VM-smoke reports before manual release approval."""

import argparse
import re
from datetime import datetime, timedelta, timezone
from pathlib import Path


SHA_RE = re.compile(r"^[0-9a-f]{40}$")
CURRENT_SCHEMA = "2"
MAX_REPORT_AGE_DAYS = 8
EXPECTED_REPORT = {
    "result": "passed",
    "source_dirty": "false",
    "ansible_core": "2.21.4",
    "ubuntu_images": "22.04,24.04",
    "test_faults": "1",
    "cleanup_status": "passed",
}
EXPECTED_INSTANCE_PATTERNS = (
    re.compile(r"^devops-toolkit-2204-test-[0-9]{14}-[0-9]+$"),
    re.compile(r"^devops-toolkit-2404-test-[0-9]{14}-[0-9]+$"),
)
ARCHITECTURE_ALIASES = {
    "amd64": "amd64",
    "x86_64": "amd64",
    "arm64": "arm64",
    "aarch64": "arm64",
}


def utc_timestamp(value: str) -> datetime:
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("timestamp must include a timezone")
    return parsed.astimezone(timezone.utc)


def load_report(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if not separator or not key or key in result:
            raise ValueError(f"invalid or duplicate report field: {line}")
        result[key] = value
    return result


def normalize_architecture(value: str) -> str:
    try:
        return ARCHITECTURE_ALIASES[value]
    except KeyError:
        raise ValueError(f"unsupported architecture: {value}") from None


def parse_guest_architectures(
    values: dict[str, str], instances: list[str]
) -> list[str]:
    entries = values.get("guest_architectures", "").split(",")
    if len(entries) != len(instances):
        raise ValueError("guest architecture entries must match the VM instances")
    architectures: list[str] = []
    for entry, instance in zip(entries, instances):
        name, separator, architecture = entry.partition("=")
        if not separator or name != instance or not architecture:
            raise ValueError(f"invalid guest architecture entry: {entry}")
        architectures.append(normalize_architecture(architecture))
    if architectures[0] != architectures[1]:
        raise ValueError("Ubuntu 22.04 and 24.04 guests must use the same architecture")
    return architectures


def validate_report(
    values: dict[str, str],
    source_sha: str,
    expected_arch: str,
    max_age_days: int = 8,
) -> str:
    if not 1 <= max_age_days <= MAX_REPORT_AGE_DAYS:
        raise ValueError(f"max age must be between 1 and {MAX_REPORT_AGE_DAYS} days")
    schema = values.get("schema")
    if schema == "1":
        raise ValueError(
            "legacy schema=1 cannot be accepted by the current gate because it "
            "does not contain observed host/guest architectures"
        )
    if schema != CURRENT_SCHEMA:
        raise ValueError(f"unsupported VM smoke report schema: {schema}")
    expected_architecture = normalize_architecture(expected_arch)
    expected = {**EXPECTED_REPORT, "source_sha": source_sha}
    mismatches = {
        key: {"expected": value, "actual": values.get(key)}
        for key, value in expected.items()
        if values.get(key) != value
    }
    if mismatches:
        raise ValueError(f"VM smoke report mismatch: {mismatches}")
    instances = values.get("instances", "").split(",")
    if (
        len(instances) != 2
        or any(
            not pattern.fullmatch(instance)
            for pattern, instance in zip(EXPECTED_INSTANCE_PATTERNS, instances)
        )
        or instances[0].replace("2204", "2404", 1) != instances[1]
    ):
        raise ValueError(
            "VM smoke report must contain one 22.04 and one 24.04 instance"
        )
    if values.get("host_system") not in {"Darwin", "Linux"}:
        raise ValueError("VM smoke report has an unsupported host_system")
    host_architecture = normalize_architecture(values.get("host_arch", ""))
    guest_architectures = parse_guest_architectures(values, instances)
    if guest_architectures[0] != expected_architecture:
        raise ValueError(
            "VM smoke report guest architecture mismatch: "
            f"expected {expected_architecture}, observed {guest_architectures[0]}"
        )
    if host_architecture != guest_architectures[0]:
        raise ValueError(
            "VM smoke report host/guest architecture mismatch: "
            f"host={host_architecture}, guest={guest_architectures[0]}"
        )
    started = utc_timestamp(values["started_at"])
    finished = utc_timestamp(values["finished_at"])
    now = datetime.now(timezone.utc)
    if not (now - timedelta(days=max_age_days) <= started <= finished <= now):
        raise ValueError(
            "VM smoke report is expired, future-dated or has invalid timestamps"
        )
    return expected_architecture


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["verify-report", "verify-matrix"])
    parser.add_argument("--report", type=Path)
    parser.add_argument("--amd64-report", type=Path)
    parser.add_argument("--arm64-report", type=Path)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--expected-arch", choices=["amd64", "arm64"])
    parser.add_argument("--max-age-days", type=int, default=MAX_REPORT_AGE_DAYS)
    args = parser.parse_args()
    if args.command == "verify-report":
        if args.report is None or args.expected_arch is None:
            parser.error("verify-report requires --report and --expected-arch")
        if args.amd64_report is not None or args.arm64_report is not None:
            parser.error("verify-report only accepts --report")
    else:
        if args.amd64_report is None or args.arm64_report is None:
            parser.error("verify-matrix requires --amd64-report and --arm64-report")
        if args.report is not None or args.expected_arch is not None:
            parser.error(
                "verify-matrix derives architecture from its two report options"
            )
    return args


def main() -> int:
    args = parse_args()
    try:
        if not SHA_RE.fullmatch(args.sha):
            raise ValueError("source SHA must be 40 lowercase hex characters")
        if not 1 <= args.max_age_days <= MAX_REPORT_AGE_DAYS:
            raise ValueError(
                f"max age must be between 1 and {MAX_REPORT_AGE_DAYS} days"
            )
        if args.command == "verify-report":
            validate_report(
                load_report(args.report),
                args.sha,
                args.expected_arch,
                args.max_age_days,
            )
        else:
            validate_report(
                load_report(args.amd64_report),
                args.sha,
                "amd64",
                args.max_age_days,
            )
            validate_report(
                load_report(args.arm64_report),
                args.sha,
                "arm64",
                args.max_age_days,
            )
    except (KeyError, OSError, TypeError, ValueError) as exc:
        print(f"VM evidence verification failed: {exc}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
