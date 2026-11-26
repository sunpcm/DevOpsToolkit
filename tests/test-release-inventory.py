#!/usr/bin/env python3
"""Offline fixtures for scripts/release-inventory.py."""

from __future__ import annotations

import hashlib
import importlib.util
import io
import json
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = ROOT / "scripts" / "release-inventory.py"

spec = importlib.util.spec_from_file_location("release_inventory", SCRIPT_PATH)
assert spec is not None and spec.loader is not None
ri = importlib.util.module_from_spec(spec)
sys.modules["release_inventory"] = ri
spec.loader.exec_module(ri)


def _lock_bytes(versions: dict[str, str] | None = None) -> bytes:
    versions = versions or {
        "ansible.posix": "2.2.2",
        "community.general": "13.4.0",
    }
    entries = []
    for name, version in versions.items():
        namespace, collection = name.split(".", 1)
        entries.append(
            {
                "name": name,
                "version": version,
                "artifact": f"{namespace}-{collection}-{version}.tar.gz",
                "sha256": hashlib.sha256(name.encode()).hexdigest(),
            }
        )
    return (
        json.dumps({"schema": 1, "collections": entries}, indent=2) + "\n"
    ).encode()


def _fixture_files(
    *,
    version: str = "v0.1.12",
    lock_bytes: bytes | None = None,
    marker_bytes: bytes | None = None,
    manifest_versions: dict[str, str] | None = None,
) -> list[tuple[str, bytes]]:
    lock_bytes = lock_bytes or _lock_bytes()
    lock = json.loads(lock_bytes)["collections"]
    marker_lines = [f"lock-sha256={hashlib.sha256(lock_bytes).hexdigest()}"]
    marker_lines.extend(
        f"{item['name']}={item['version']}" for item in sorted(lock, key=lambda item: item["name"])
    )
    marker_bytes = marker_bytes or ("\n".join(marker_lines) + "\n").encode()
    manifest_versions = manifest_versions or {
        item["name"]: item["version"] for item in lock
    }
    files = [
        ("devops-toolkit/VERSION", f"{version}\n".encode()),
        ("devops-toolkit/ansible/collections.lock.json", lock_bytes),
        ("devops-toolkit/collections/.bundled-collections", marker_bytes),
    ]
    for name, manifest_version in manifest_versions.items():
        namespace, collection = name.split(".", 1)
        manifest = {
            "collection_info": {
                "namespace": namespace,
                "name": collection,
                "version": manifest_version,
            }
        }
        files.append(
            (
                f"devops-toolkit/collections/ansible_collections/{namespace}/{collection}/MANIFEST.json",
                (json.dumps(manifest) + "\n").encode(),
            )
        )
    return files


def _write_archive(path: Path, files: list[tuple[str, bytes]]) -> None:
    with tarfile.open(path, "w:gz") as archive:
        for name, data in files:
            member = tarfile.TarInfo(name)
            member.size = len(data)
            member.mode = 0o644
            archive.addfile(member, io.BytesIO(data))


def _expect_error(files: list[tuple[str, bytes]], needle: str) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / "release.tar.gz"
        _write_archive(archive, files)
        try:
            ri.build_release_inventory(archive)
        except ri.InventoryError as exc:
            assert needle in str(exc)
        else:
            raise AssertionError(f"expected InventoryError containing {needle!r}")


def test_build_release_inventory_minimal_fixture() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / "release.tar.gz"
        _write_archive(archive, _fixture_files())
        inventory = ri.build_release_inventory(archive)
        archive_sha = hashlib.sha256(archive.read_bytes()).hexdigest()

    assert inventory["bomFormat"] == "CycloneDX"
    assert inventory["specVersion"] == "1.5"
    assert inventory["metadata"]["component"]["version"] == "v0.1.12"
    properties = {
        item["name"]: item["value"] for item in inventory["metadata"]["properties"]
    }
    assert properties["devopstoolkit:release-archive-sha256"] == archive_sha
    assert properties["devopstoolkit:inventory-scope"] == "verified-release-archive-content"
    assert properties["devopstoolkit:signature-verification"] == (
        "precondition-asserted-by-caller-not-reperformed"
    )
    assert [
        (component["name"], component["version"])
        for component in inventory["components"]
    ] == [
        ("ansible.posix", "2.2.2"),
        ("community.general", "13.4.0"),
    ]
    assert inventory["dependencies"][0]["dependsOn"] == [
        component["bom-ref"] for component in inventory["components"]
    ]
    serialized = json.dumps(inventory)
    assert str(archive) not in serialized
    assert "/Users/" not in serialized
    assert "/private/" not in serialized


def test_main_writes_output_and_rejects_archive_overwrite() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / "release.tar.gz"
        output = Path(tmp) / "inventory.json"
        _write_archive(archive, _fixture_files())
        assert ri.main([str(archive), "--output", str(output)]) == 0
        assert json.loads(output.read_text(encoding="utf-8"))["specVersion"] == "1.5"
        assert ri.main([str(archive), "--output", str(archive)]) == 1


def test_archive_hash_and_metadata_use_same_open_file() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / "release.tar.gz"
        _write_archive(archive, _fixture_files())
        handles = []
        original = ri._sha256_fileobj

        def tracked_sha256(handle: object) -> str:
            handles.append(handle)
            return original(handle)

        ri._sha256_fileobj = tracked_sha256
        try:
            inventory = ri.build_release_inventory(archive)
        finally:
            ri._sha256_fileobj = original

    assert len(handles) == 2
    assert handles[0] is handles[1]
    assert any(
        item["name"] == "devopstoolkit:release-archive-sha256"
        for item in inventory["metadata"]["properties"]
    )


def test_rejects_unsafe_absolute_and_duplicate_paths() -> None:
    files = _fixture_files()
    _expect_error(
        files + [("../outside", b"x")],
        "不在唯一根目录",
    )
    _expect_error(
        files + [("devops-toolkit/VERSION", b"v9.9.9\n")],
        "重复路径",
    )
    _expect_error(
        files + [("/tmp/host-path", b"x")],
        "非法路径",
    )


def test_rejects_missing_or_drifted_metadata() -> None:
    _expect_error(
        [item for item in _fixture_files() if not item[0].endswith(".bundled-collections")],
        "缺少",
    )
    lock = _lock_bytes()
    marker_lines = [f"lock-sha256={hashlib.sha256(lock).hexdigest()}"]
    marker_lines.extend(
        f"{item['name']}={item['version']}"
        for item in sorted(json.loads(lock)["collections"], key=lambda item: item["name"])
    )
    marker = ("\n".join(marker_lines).replace("2.2.2", "2.2.1") + "\n").encode()
    _expect_error(
        _fixture_files(lock_bytes=lock, marker_bytes=marker),
        "marker",
    )
    _expect_error(
        _fixture_files(
            manifest_versions={
                "ansible.posix": "2.2.2",
                "community.general": "13.3.0",
            }
        ),
        "MANIFEST",
    )
    _expect_error(
        _fixture_files(
            manifest_versions={"ansible.posix": "2.2.2"},
        ),
        "collection roots",
    )


def test_ignores_nested_fixture_manifests() -> None:
    files = _fixture_files()
    files.append(
        (
            "devops-toolkit/collections/ansible_collections/community/general/"
            "tests/integration/targets/lookup_collection_version/collections/"
            "ansible_collections/testns/testcoll_mf/MANIFEST.json",
            b'{"collection_info":{"namespace":"testns","name":"testcoll_mf","version":"9.9.9"}}',
        )
    )
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / "release.tar.gz"
        _write_archive(archive, files)
        inventory = ri.build_release_inventory(archive)
    assert [
        (component["name"], component["version"])
        for component in inventory["components"]
    ] == [
        ("ansible.posix", "2.2.2"),
        ("community.general", "13.4.0"),
    ]


def test_rejects_extra_or_unmanifested_top_level_collection_roots() -> None:
    files = _fixture_files()
    files.append(
        (
            "devops-toolkit/collections/ansible_collections/extra/collection/README.md",
            b"extra collection\n",
        )
    )
    _expect_error(files, "多出 extra.collection")

    files = _fixture_files()
    files = [
        item
        for item in files
        if item[0]
        != (
            "devops-toolkit/collections/ansible_collections/"
            "community/general/MANIFEST.json"
        )
    ]
    files.append(
        (
            "devops-toolkit/collections/ansible_collections/community/general/README.md",
            b"missing top-level manifest\n",
        )
    )
    _expect_error(files, "MANIFEST 与 collection lock 不一致")


def test_failure_does_not_create_output() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        archive = Path(tmp) / "release.tar.gz"
        output = Path(tmp) / "inventory.json"
        _write_archive(archive, _fixture_files(version="bad"))
        assert ri.main([str(archive), "--output", str(output)]) == 1
        assert not output.exists()


if __name__ == "__main__":
    test_build_release_inventory_minimal_fixture()
    test_main_writes_output_and_rejects_archive_overwrite()
    test_archive_hash_and_metadata_use_same_open_file()
    test_rejects_unsafe_absolute_and_duplicate_paths()
    test_rejects_missing_or_drifted_metadata()
    test_ignores_nested_fixture_manifests()
    test_rejects_extra_or_unmanifested_top_level_collection_roots()
    test_failure_does_not_create_output()
    print("Release inventory unit tests passed.")
