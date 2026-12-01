#!/usr/bin/env python3
"""Offline regression tests for installer lifecycle commands and trust boundaries."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import runpy
import shlex
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any
from unittest import mock


ROOT_DIR = Path(__file__).resolve().parent.parent
LIFECYCLE_PATH = ROOT_DIR / "bin" / "devops-toolkit-lifecycle"
LIFECYCLE = runpy.run_path(str(LIFECYCLE_PATH))
LifecycleError = LIFECYCLE["LifecycleError"]
MetadataReadRestricted = LIFECYCLE["MetadataReadRestricted"]
RECEIPT_NAME = LIFECYCLE["RECEIPT_NAME"]
MAX_RECEIPT_BYTES = LIFECYCLE["MAX_RECEIPT_BYTES"]
VERSION = "v0.1.0"


def write_executable(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


def snapshot_tree(root: Path) -> dict[str, tuple[Any, ...]]:
    result: dict[str, tuple[Any, ...]] = {}
    for path in (root, *root.rglob("*")):
        entry = path.lstat()
        content = b""
        if stat.S_ISREG(entry.st_mode):
            content = path.read_bytes()
        result[str(path.relative_to(root))] = (
            entry.st_ino,
            entry.st_mtime_ns,
            entry.st_mode,
            entry.st_size,
            hashlib.sha256(content).hexdigest()
            if stat.S_ISREG(entry.st_mode)
            else "",
        )
    return result


def make_release(
    base: Path,
    version: str,
    *,
    install_mode: str = "user",
    manifest: bool = True,
    installer: str | None = None,
) -> Path:
    release = base / "releases" / version
    release.mkdir(parents=True)
    (release / "VERSION").write_text(f"{version}\n", encoding="utf-8")
    (release / ".release-sha256").write_text(f"{'a' * 64}\n", encoding="ascii")
    (release / ".collections-ready").write_text(f"{'a' * 64}\n", encoding="ascii")
    write_executable(
        release / "bin" / "devops-toolkit",
        """#!/bin/sh
set -eu
source_path=$0
while [ -L "$source_path" ]; do
  source_dir=$(CDPATH= cd -- "$(dirname -- "$source_path")" && pwd)
  source_path=$(readlink "$source_path")
  case "$source_path" in
    /*) ;;
    *) source_path=$source_dir/$source_path ;;
  esac
done
root=$(CDPATH= cd -- "$(dirname -- "$source_path")/.." && pwd)
[ "${1:-}" = "--version" ] || exit 0
cat "$root/VERSION"
""",
    )
    (release / "ansible").mkdir()
    (release / "ansible" / "collections.lock.json").write_text(
        '{"collections": []}\n', encoding="utf-8"
    )
    collection = (
        release / "collections" / "ansible_collections" / "test" / "collection"
    )
    collection.mkdir(parents=True)
    (collection / "MANIFEST.json").write_text(
        json.dumps(
            {
                "collection_info": {
                    "namespace": "test",
                    "name": "collection",
                    "version": "1.0.0",
                }
            }
        )
        + "\n",
        encoding="utf-8",
    )
    (release / "collections" / ".bundled-collections").write_text(
        "test.collection=1.0.0\n", encoding="utf-8"
    )
    runtime = base / "runtime" / "ansible-core-2.21.4"
    write_executable(
        runtime / "bin" / "python",
        "#!/bin/sh\nprintf '%s\\n' '2.21.4'\n",
    )
    for command in ("ansible-playbook", "ansible-galaxy"):
        write_executable(
            runtime / "bin" / command,
            "#!/bin/sh\nprintf '%s\\n' '"
            f"{command} [core 2.21.4]'\n",
        )
    (runtime / ".ready").write_text("2.21.4\n", encoding="ascii")
    if installer is None:
        installer = """#!/bin/sh
# LIFECYCLE_PROTOCOL="1"
# acquire_install_lock()
# install_release "${release_version}"
exit 0
"""
    write_executable(release / "install.sh", installer)
    metadata_mode = 0o644 if install_mode == "system" else 0o600
    (release / ".release-sha256").chmod(metadata_mode)
    (release / ".collections-ready").chmod(metadata_mode)
    if manifest:
        receipt = LIFECYCLE["build_receipt"](
            release,
            version,
            install_mode,
            "a" * 64,
        )
        receipt_path = release / RECEIPT_NAME
        receipt_path.write_text(
            json.dumps(receipt, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        receipt_path.chmod(metadata_mode)
    return release


def link_current(base: Path, version: str, bin_dir: Path) -> None:
    current = base / "current"
    current.unlink(missing_ok=True)
    current.symlink_to(f"releases/{version}")
    launcher = bin_dir / "devops-toolkit"
    launcher.unlink(missing_ok=True)
    launcher.symlink_to(current / "bin" / "devops-toolkit")


def namespace(base: Path, bin_dir: Path, **values: Any) -> argparse.Namespace:
    return argparse.Namespace(
        install_base=str(base),
        bin_dir=str(bin_dir),
        **values,
    )


class LifecycleTest(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="devops-lifecycle-")
        self.root = Path(self.temp.name)
        self.base = self.root / "install"
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def test_version_key_accepts_supported_suffixes_and_rejects_invalid(self) -> None:
        versions = [
            "v1.0.0",
            "v1.0.0-rc.10",
            "v1.0.0-rc.2",
            "v1.0.0-rc.1",
            "v1.0.0+build.2",
            "v1.0.0+build.1",
            "v0.9.9",
        ]
        ordered = sorted(versions, key=LIFECYCLE["version_key"])
        self.assertEqual(
            ordered,
            [
                "v0.9.9",
                "v1.0.0+build.1",
                "v1.0.0+build.2",
                "v1.0.0-rc.1",
                "v1.0.0-rc.2",
                "v1.0.0-rc.10",
                "v1.0.0",
            ],
        )
        for invalid in ("1.0.0", "v1.0.0beta", "v1.0.0/escape"):
            with self.assertRaises(LifecycleError):
                LIFECYCLE["version_key"](invalid)

    def test_versions_and_verify_are_read_only(self) -> None:
        release = make_release(self.base, VERSION)
        link_current(self.base, VERSION, self.bin_dir)
        before = snapshot_tree(release)

        self.assertEqual(LIFECYCLE["release_versions"](self.base), [VERSION])
        details = LIFECYCLE["verify_release"](self.base, VERSION)
        self.assertEqual(details["mode"], "manifest")
        self.assertEqual(snapshot_tree(release), before)

        environment = os.environ.copy()
        environment["DEVOPS_TOOLKIT_INSTALL_BASE"] = str(self.base)
        command = subprocess.run(
            [str(ROOT_DIR / "bin" / "devops-toolkit"), "versions"],
            env=environment,
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(command.returncode, 0, command.stderr)
        self.assertIn(f"* {VERSION}", command.stdout)
        self.assertEqual(snapshot_tree(release), before)

    def test_manifest_tolerates_bytecode_cache_but_rejects_unknown_files(self) -> None:
        release = make_release(self.base, VERSION)
        cache = release / "bin" / "__pycache__"
        cache.mkdir()
        (cache / "devops-toolkit.cpython-314.pyc").write_bytes(b"cache")
        LIFECYCLE["verify_release"](self.base, VERSION)

        unknown = release / "unknown-but-ordinary.txt"
        unknown.write_text("unexpected\n", encoding="utf-8")
        with self.assertRaisesRegex(LifecycleError, "未记录"):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_manifest_cache_exception_only_covers_real_cache_directories(self) -> None:
        release = make_release(self.base, VERSION)
        nested_cache = release / "ansible" / "__pycache__"
        nested_cache.mkdir()
        (nested_cache / "module.cpython-312.pyc").write_bytes(b"cache")
        LIFECYCLE["verify_release"](self.base, VERSION)

        disguised_cache = release / "ansible" / ".cache"
        disguised_cache.mkdir()
        (disguised_cache / "module.pyc").write_bytes(b"not-ignored")
        with self.assertRaisesRegex(LifecycleError, "未记录"):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_manifest_rejects_symlink_named_like_bytecode_cache(self) -> None:
        release = make_release(self.base, VERSION)
        outside = self.root / "outside-cache"
        outside.mkdir()
        (release / "bin" / "__pycache__").symlink_to(outside, target_is_directory=True)
        with self.assertRaisesRegex(LifecycleError, "符号链接"):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_manifest_rejects_tampered_recorded_file(self) -> None:
        release = make_release(self.base, VERSION)
        (release / "VERSION").write_text("v9.9.9\n", encoding="utf-8")
        with self.assertRaises(LifecycleError):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_receipt_size_is_bounded(self) -> None:
        release = make_release(self.base, VERSION)
        receipt = release / RECEIPT_NAME
        with receipt.open("wb") as handle:
            handle.seek(MAX_RECEIPT_BYTES + 1)
            handle.write(b"\n")
        with self.assertRaisesRegex(LifecycleError, "超过允许大小"):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_runtime_python_must_report_the_locked_core_version(self) -> None:
        make_release(self.base, VERSION)
        python = self.base / "runtime" / "ansible-core-2.21.4" / "bin" / "python"
        write_executable(python, "#!/bin/sh\nprintf '%s\\n' '2.20.0'\n")
        with self.assertRaisesRegex(LifecycleError, "包元数据不是 2.21.4"):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_legacy_release_has_explicit_weak_scope_and_is_not_backfilled(self) -> None:
        release = make_release(self.base, VERSION, manifest=False)
        link_current(self.base, VERSION, self.bin_dir)
        before = snapshot_tree(release)
        details = LIFECYCLE["verify_release"](self.base, VERSION)
        self.assertEqual(details["mode"], "legacy")
        self.assertIn("未重新校验全部文件内容或 Sigstore", details["scope"])
        self.assertFalse((release / RECEIPT_NAME).exists())
        self.assertEqual(snapshot_tree(release), before)

    def test_legacy_collections_use_only_canonical_top_level_manifests(self) -> None:
        release = make_release(self.base, VERSION, manifest=False)
        nested = (
            release
            / "collections"
            / "ansible_collections"
            / "test"
            / "collection"
            / "tests"
            / "unit"
            / "plugins"
            / "modules"
            / "testns"
            / "testcoll_mf"
        )
        nested.mkdir(parents=True)
        (nested / "MANIFEST.json").write_text(
            json.dumps(
                {
                    "collection_info": {
                        "namespace": "nested",
                        "name": "fixture",
                        "version": "9.9.9",
                    }
                }
            )
            + "\n",
            encoding="utf-8",
        )
        details = LIFECYCLE["verify_release"](self.base, VERSION)
        self.assertEqual(details["mode"], "legacy")
        self.assertEqual(details["file_count"], 1)

    def test_legacy_collection_tree_rejects_nested_symlinks(self) -> None:
        release = make_release(self.base, VERSION, manifest=False)
        nested = (
            release
            / "collections"
            / "ansible_collections"
            / "test"
            / "collection"
            / "tests"
            / "nested"
        )
        nested.mkdir(parents=True)
        (release / "nested-target").write_text("target\n", encoding="utf-8")
        (nested / "unsafe-link").symlink_to(release / "nested-target")
        with self.assertRaisesRegex(LifecycleError, "符号链接"):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_legacy_collection_tree_rejects_extra_top_level_collection(self) -> None:
        release = make_release(self.base, VERSION, manifest=False)
        extra = (
            release
            / "collections"
            / "ansible_collections"
            / "extra"
            / "missing_manifest"
        )
        extra.mkdir(parents=True)
        with self.assertRaisesRegex(LifecycleError, "缺少 MANIFEST.json"):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_legacy_collections_ready_must_match_release_sha(self) -> None:
        release = make_release(self.base, VERSION, manifest=False)
        (release / ".collections-ready").write_text(f"{'b' * 64}\n", encoding="ascii")
        with self.assertRaisesRegex(LifecycleError, "collections-ready.*不一致"):
            LIFECYCLE["verify_release"](self.base, VERSION)

    def test_rollback_atomically_switches_and_corrupt_target_keeps_current(self) -> None:
        target = make_release(self.base, "v0.1.0")
        make_release(self.base, "v0.2.0")
        link_current(self.base, "v0.2.0", self.bin_dir)

        result = LIFECYCLE["command_rollback"](
            namespace(self.base, self.bin_dir, version="v0.1.0")
        )
        self.assertEqual(result, 0)
        self.assertEqual(os.readlink(self.base / "current"), "releases/v0.1.0")
        self.assertFalse((self.base / ".install.lock").exists())

        (target / "unknown.txt").write_text("tampered\n", encoding="utf-8")
        with self.assertRaises(LifecycleError):
            LIFECYCLE["command_rollback"](
                namespace(self.base, self.bin_dir, version="v0.1.0")
            )
        self.assertEqual(os.readlink(self.base / "current"), "releases/v0.1.0")

    def test_rollback_restores_previous_current_when_post_switch_check_fails(self) -> None:
        make_release(self.base, "v0.1.0")
        make_release(self.base, "v0.2.0")
        link_current(self.base, "v0.2.0", self.bin_dir)
        globals_dict = LIFECYCLE["command_rollback"].__globals__
        original = globals_dict["verify_release"]
        calls = 0

        def fail_after_switch(*args: Any, **kwargs: Any) -> dict[str, Any]:
            nonlocal calls
            calls += 1
            if calls == 2:
                raise LifecycleError("simulated post-switch failure")
            return original(*args, **kwargs)

        globals_dict["verify_release"] = fail_after_switch
        try:
            with self.assertRaisesRegex(LifecycleError, "post-switch"):
                LIFECYCLE["command_rollback"](
                    namespace(self.base, self.bin_dir, version="v0.1.0")
                )
        finally:
            globals_dict["verify_release"] = original
        self.assertEqual(os.readlink(self.base / "current"), "releases/v0.2.0")
        self.assertFalse((self.base / ".install.lock").exists())

    def test_update_uses_verified_release_installer_and_scrubs_overrides(self) -> None:
        v2 = self.base / "releases" / "v0.2.0"
        fake_installer = f"""#!/usr/bin/env bash
set -euo pipefail
LIFECYCLE_PROTOCOL="1"
acquire_install_lock() {{ :; }}
: 'install_release "${{release_version}}"'
printf '%s\\n' "$0" >"$DEVOPS_TOOLKIT_TEST_UPDATE_LOG"
[[ "$DEVOPS_TOOLKIT_BIN_DIR" == {shlex.quote(str(self.bin_dir))} ]]
[[ "$DEVOPS_TOOLKIT_INSTALL_BASE" == {shlex.quote(str(self.base))} ]]
[[ "${{DEVOPS_TOOLKIT_DOWNLOAD_BASE+x}}" != x ]]
[[ "${{DEVOPS_TOOLKIT_COSIGN_BASE+x}}" != x ]]
[[ "${{DEVOPS_TOOLKIT_VERSION+x}}" != x ]]
{shlex.quote(sys.executable)} - {shlex.quote(str(self.base / ".update-current"))} \
  {shlex.quote(str(self.base / "current"))} <<'PY'
import os
import sys

os.replace(sys.argv[1], sys.argv[2])
PY
"""
        release = make_release(self.base, "v0.1.0", installer=fake_installer)
        make_release(self.base, "v0.2.0")
        link_current(self.base, "v0.1.0", self.bin_dir)
        temporary_link = self.base / ".update-current"
        temporary_link.symlink_to("releases/v0.2.0")
        log = self.root / "update.log"
        previous_values = {
            name: os.environ.get(name)
            for name in (
                "DEVOPS_TOOLKIT_COSIGN_BASE",
                "DEVOPS_TOOLKIT_DOWNLOAD_BASE",
                "DEVOPS_TOOLKIT_VERSION",
                "DEVOPS_TOOLKIT_TEST_UPDATE_LOG",
            )
        }
        os.environ.update(
            {
                "DEVOPS_TOOLKIT_COSIGN_BASE": "https://untrusted.invalid/cosign",
                "DEVOPS_TOOLKIT_DOWNLOAD_BASE": "https://untrusted.invalid/release",
                "DEVOPS_TOOLKIT_VERSION": "v9.9.9",
                "DEVOPS_TOOLKIT_TEST_UPDATE_LOG": str(log),
            }
        )
        globals_dict = LIFECYCLE["command_update"].__globals__
        original_verify = globals_dict["verify_release"]
        printed: list[str] = []

        def scoped_verify(base: Path, version: str, **kwargs: Any) -> dict[str, Any]:
            result = original_verify(base, version, **kwargs)
            result["scope"] = f"scope-{version}"
            return result

        globals_dict["verify_release"] = scoped_verify
        try:
            with mock.patch(
                "builtins.print",
                side_effect=lambda *values, **_kwargs: printed.append(
                    " ".join(str(value) for value in values)
                ),
            ):
                result = LIFECYCLE["command_update"](
                    namespace(self.base, self.bin_dir, version=None)
                )
        finally:
            globals_dict["verify_release"] = original_verify
            for name, value in previous_values.items():
                if value is None:
                    os.environ.pop(name, None)
                else:
                    os.environ[name] = value
        self.assertEqual(result, 0)
        self.assertEqual(os.readlink(self.base / "current"), "releases/v0.2.0")
        self.assertEqual(Path(log.read_text(encoding="utf-8").strip()), release / "install.sh")
        self.assertTrue(v2.is_dir())
        self.assertIn("当前验证范围：scope-v0.2.0。", printed)

    def test_explicit_update_rejects_concurrent_current_without_restoring(self) -> None:
        requested = "v0.2.0"
        concurrent = "v0.3.0"
        installer = """#!/bin/bash
LIFECYCLE_PROTOCOL="1"
acquire_install_lock() { :; }
: 'install_release "${release_version}"'
"""
        make_release(self.base, VERSION, installer=installer)
        make_release(self.base, requested)
        make_release(self.base, concurrent)
        link_current(self.base, VERSION, self.bin_dir)
        globals_dict = LIFECYCLE["command_update"].__globals__
        original_run = globals_dict["subprocess"].run
        original_verify = globals_dict["verify_release"]

        for timing in ("before_verify", "during_verify", "during_failed_verify"):
            with self.subTest(timing=timing):
                LIFECYCLE["atomic_switch_current"](self.base, VERSION)

                def install_then_concurrent_switch(*args: Any, **kwargs: Any) -> Any:
                    if str(self.base / "releases" / VERSION / "install.sh") not in args[0]:
                        return original_run(*args, **kwargs)
                    LIFECYCLE["atomic_switch_current"](self.base, requested)
                    if timing == "before_verify":
                        LIFECYCLE["atomic_switch_current"](self.base, concurrent)
                    return mock.Mock(returncode=0)

                def verify_then_concurrent_switch(
                    base: Path, version: str, **kwargs: Any
                ) -> dict[str, Any]:
                    result = original_verify(base, version, **kwargs)
                    if version == requested:
                        LIFECYCLE["atomic_switch_current"](self.base, concurrent)
                        if timing == "during_failed_verify":
                            raise LifecycleError("simulated post-update verification failure")
                    return result

                verify = mock.Mock(side_effect=verify_then_concurrent_switch)
                with (
                    mock.patch.object(
                        globals_dict["subprocess"], "run",
                        side_effect=install_then_concurrent_switch,
                    ),
                    mock.patch.dict(globals_dict, {"verify_release": verify}),
                    mock.patch("builtins.print") as printed,
                ):
                    expected = (
                        "另一个进程改变" if timing == "during_failed_verify"
                        else f"{requested}.*{concurrent}"
                    )
                    with self.assertRaisesRegex(LifecycleError, expected):
                        LIFECYCLE["command_update"](
                            namespace(self.base, self.bin_dir, version=requested)
                        )
                    if timing == "before_verify":
                        verify.assert_called_once_with(self.base, VERSION)
                    self.assertFalse(
                        any("更新完成" in str(call) for call in printed.call_args_list)
                    )
                self.assertEqual(os.readlink(self.base / "current"), f"releases/{concurrent}")
                self.assertFalse((self.base / ".install.lock").exists())

    def test_update_rejects_historical_installer_without_lock_protocol(self) -> None:
        installer = "#!/bin/sh\nexit 0\n"
        release = make_release(self.base, VERSION, installer=installer)
        link_current(self.base, VERSION, self.bin_dir)
        with self.assertRaisesRegex(LifecycleError, "不包含同安装根锁协议"):
            LIFECYCLE["command_update"](
                namespace(self.base, self.bin_dir, version=None)
            )
        with self.assertRaisesRegex(LifecycleError, "不要仅重新安装当前旧版本"):
            LIFECYCLE["command_update"](
                namespace(self.base, self.bin_dir, version=None)
            )
        self.assertTrue((release / "install.sh").is_file())

    def test_update_restores_previous_current_when_post_install_verify_fails(
        self,
    ) -> None:
        new_version = "v0.2.0"
        fake_installer = f"""#!/usr/bin/env bash
set -euo pipefail
LIFECYCLE_PROTOCOL="1"
acquire_install_lock() {{ :; }}
: 'install_release "${{release_version}}"'
{shlex.quote(sys.executable)} - {shlex.quote(str(self.base / ".update-current"))} \
  {shlex.quote(str(self.base / "current"))} <<'PY'
import os
import sys

os.replace(sys.argv[1], sys.argv[2])
PY
"""
        make_release(self.base, VERSION, installer=fake_installer)
        make_release(self.base, new_version)
        link_current(self.base, VERSION, self.bin_dir)
        (self.base / ".update-current").symlink_to(f"releases/{new_version}")

        globals_dict = LIFECYCLE["command_update"].__globals__
        original = globals_dict["verify_release"]
        failed_once = False

        def fail_first_new_version(
            base: Path, version: str, **kwargs: Any
        ) -> dict[str, Any]:
            nonlocal failed_once
            if version == new_version and not failed_once:
                failed_once = True
                raise LifecycleError("simulated post-update verification failure")
            return original(base, version, **kwargs)

        globals_dict["verify_release"] = fail_first_new_version
        try:
            with self.assertRaisesRegex(LifecycleError, "已原子恢复"):
                LIFECYCLE["command_update"](
                    namespace(self.base, self.bin_dir, version=new_version)
                )
        finally:
            globals_dict["verify_release"] = original
        self.assertTrue(failed_once)
        self.assertEqual(os.readlink(self.base / "current"), f"releases/{VERSION}")
        self.assertFalse((self.base / ".install.lock").exists())

    def test_system_receipt_cannot_downgrade_forced_system_mode(self) -> None:
        make_release(self.base, VERSION, install_mode="user")
        globals_dict = LIFECYCLE["verify_release"].__globals__
        with mock.patch.dict(
            globals_dict,
            {
                "filesystem_forces_system_mode": lambda *_args: True,
                "assert_system_trusted_prefix": lambda *_args: None,
                "assert_system_release_trusted": lambda *_args: None,
                "assert_runtime_trusted": lambda *_args: None,
            },
        ):
            with self.assertRaisesRegex(LifecycleError, "不能降级"):
                LIFECYCLE["verify_release"](self.base, VERSION)

    def test_system_trust_is_checked_before_receipt_read(self) -> None:
        make_release(self.base, VERSION, install_mode="system")
        globals_dict = LIFECYCLE["verify_release"].__globals__
        receipt_read = False

        def reject_trust(*_args: Any) -> None:
            raise LifecycleError("untrusted boundary")

        def mark_receipt_read(*_args: Any, **_kwargs: Any) -> str:
            nonlocal receipt_read
            receipt_read = True
            raise AssertionError("receipt read before trust check")

        with mock.patch.dict(
            globals_dict,
            {
                "filesystem_forces_system_mode": lambda *_args: True,
                "assert_system_trusted_prefix": reject_trust,
                "read_text_nofollow": mark_receipt_read,
            },
        ):
            with self.assertRaisesRegex(LifecycleError, "untrusted boundary"):
                LIFECYCLE["verify_release"](self.base, VERSION)
        self.assertFalse(receipt_read)

    def test_system_verify_runs_as_ordinary_user_without_private_metadata(self) -> None:
        release = make_release(
            self.base,
            VERSION,
            install_mode="system",
        )
        self.assertEqual(stat.S_IMODE((release / ".release-sha256").stat().st_mode), 0o644)
        self.assertEqual(stat.S_IMODE((release / ".collections-ready").stat().st_mode), 0o644)
        globals_dict = LIFECYCLE["verify_release"].__globals__
        with mock.patch.dict(
            globals_dict,
            {
                "filesystem_forces_system_mode": lambda *_args: True,
                "assert_system_trusted_prefix": lambda *_args: None,
                "assert_system_release_trusted": lambda *_args: None,
                "assert_runtime_trusted": lambda *_args: None,
            },
        ):
            details = LIFECYCLE["verify_release"](self.base, VERSION)
        self.assertEqual(details["install_mode"], "system")
        self.assertEqual(details["status"], "complete")
        self.assertFalse(details["metadata_restricted"])

    def test_legacy_system_root_only_metadata_reports_restricted_not_success(
        self,
    ) -> None:
        release = make_release(self.base, VERSION, manifest=False)
        link_current(self.base, VERSION, self.bin_dir)
        original_read = LIFECYCLE["read_text_nofollow"]

        def deny_old_system_metadata(
            path: Path,
            label: str,
            *args: Any,
            **kwargs: Any,
        ) -> str:
            if path.name in {".release-sha256", ".collections-ready"}:
                raise MetadataReadRestricted(f"{label}只允许 root 读取：{path}")
            return original_read(path, label, *args, **kwargs)

        globals_dict = LIFECYCLE["command_verify"].__globals__
        printed: list[str] = []
        with mock.patch.dict(
            globals_dict,
            {
                "filesystem_forces_system_mode": lambda *_args: True,
                "assert_system_trusted_prefix": lambda *_args: None,
                "assert_system_release_trusted": lambda *_args: None,
                "assert_runtime_trusted": lambda *_args: None,
                "read_text_nofollow": deny_old_system_metadata,
            },
        ), mock.patch(
            "builtins.print",
            side_effect=lambda *values, **_kwargs: printed.append(
                " ".join(str(value) for value in values)
            ),
        ):
            result = LIFECYCLE["command_verify"](
                namespace(self.base, self.bin_dir, version=VERSION)
            )
        output = "\n".join(printed)
        self.assertEqual(result, 2)
        self.assertIn("验证受限", output)
        self.assertNotIn("验证通过", output)
        self.assertIn(".release-sha256", output)
        self.assertIn(".collections-ready", output)
        self.assertIn("以 root", output)
        self.assertIn("没有通过完整验证", output)
        self.assertTrue((release / ".release-sha256").is_file())

    def test_new_system_metadata_is_ordinary_user_readable(self) -> None:
        release = make_release(self.base, VERSION, install_mode="system")
        for marker in (".release-sha256", ".collections-ready", RECEIPT_NAME):
            path = release / marker
            self.assertEqual(stat.S_IMODE(path.stat().st_mode) & 0o004, 0o004, marker)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode) & 0o022, 0, marker)

    def test_root_cannot_mutate_non_root_install(self) -> None:
        make_release(self.base, VERSION)
        link_current(self.base, VERSION, self.bin_dir)
        with self.assertRaisesRegex(LifecycleError, "不要以 root"):
            LIFECYCLE["mutation_mode"](self.base, euid=0)

    def test_system_mutation_environment_has_fixed_execution_context(self) -> None:
        previous = os.environ.get("PYTHONPATH")
        previous_path = os.environ.get("PATH")
        previous_system_python = os.environ.get("DEVOPS_TOOLKIT_SYSTEM_PYTHON")
        os.environ["PYTHONPATH"] = "/untrusted/python"
        os.environ["PATH"] = "/untrusted/bin:/usr/bin:/bin"
        os.environ["DEVOPS_TOOLKIT_SYSTEM_PYTHON"] = "/opt/trusted/python3"
        try:
            environment = LIFECYCLE["mutation_environment"](
                "system",
                self.base,
                self.bin_dir,
            )
        finally:
            if previous is None:
                os.environ.pop("PYTHONPATH", None)
            else:
                os.environ["PYTHONPATH"] = previous
            if previous_path is None:
                os.environ.pop("PATH", None)
            else:
                os.environ["PATH"] = previous_path
            if previous_system_python is None:
                os.environ.pop("DEVOPS_TOOLKIT_SYSTEM_PYTHON", None)
            else:
                os.environ["DEVOPS_TOOLKIT_SYSTEM_PYTHON"] = previous_system_python
        self.assertEqual(environment["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
        self.assertEqual(environment["HOME"], "/root")
        self.assertEqual(
            environment["DEVOPS_TOOLKIT_SYSTEM_PYTHON"], "/opt/trusted/python3"
        )
        self.assertNotIn("PYTHONPATH", environment)
        self.assertNotIn("DEVOPS_TOOLKIT_DOWNLOAD_BASE", environment)

    def test_install_lock_releases_normally_on_signal_and_keeps_stale_on_sigkill(
        self,
    ) -> None:
        with LIFECYCLE["install_lock"](self.base, "user"):
            self.assertTrue((self.base / ".install.lock").is_dir())
        self.assertFalse((self.base / ".install.lock").exists())

        marker = self.root / "lock-ready"
        code = f"""
import runpy
import time
from pathlib import Path

module = runpy.run_path({str(LIFECYCLE_PATH)!r})
base = Path({str(self.base)!r})
context = module["install_lock"](base, "user")
context.__enter__()
Path({str(marker)!r}).write_text("ready", encoding="utf-8")
try:
    time.sleep(60)
finally:
    context.__exit__(None, None, None)
"""
        process = subprocess.Popen(
            [sys.executable, "-c", code],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(marker.exists(), "lock holder did not start")
            process.terminate()
            process.wait(timeout=10)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)
        self.assertFalse((self.base / ".install.lock").exists())

        marker.unlink()
        process = subprocess.Popen(
            [sys.executable, "-c", code],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            deadline = time.monotonic() + 10
            while not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(marker.exists(), "SIGKILL lock holder did not start")
            process.kill()
            process.wait(timeout=10)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)
        self.assertTrue((self.base / ".install.lock").is_dir())
        with self.assertRaisesRegex(LifecycleError, "不会自动删除未知锁"):
            with LIFECYCLE["install_lock"](self.base, "user"):
                self.fail("stale lock was accepted")


if __name__ == "__main__":
    unittest.main(verbosity=2)
