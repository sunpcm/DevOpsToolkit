#!/usr/bin/env python3
"""从已由调用方验签的 Release 归档生成最小发布内容清单。

本工具只以 tarfile 读取归档，不解包到磁盘；不执行签名认证、网络请求或依赖安装。
输出只描述归档内实际打包的锁定 Ansible collections，不是完整 SBOM。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import tarfile
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from urllib.parse import quote

ROOT_DIR = "devops-toolkit"
VERSION_PATH = f"{ROOT_DIR}/VERSION"
LOCK_PATH = f"{ROOT_DIR}/ansible/collections.lock.json"
MARKER_PATH = f"{ROOT_DIR}/collections/.bundled-collections"
MANIFEST_PREFIX = f"{ROOT_DIR}/collections/ansible_collections/"
RELEASE_VERSION_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+(?:[._+-][A-Za-z0-9.-]+)?$")
COLLECTION_NAME_RE = re.compile(r"^[a-z0-9_]+\.[a-z0-9_]+$")
COLLECTION_VERSION_RE = re.compile(r"^[0-9]+(?:\.[0-9]+)+(?:[-+._a-zA-Z0-9]*)?$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
MAX_ARCHIVE_MEMBERS = 50_000
MAX_METADATA_BYTES = 1_048_576
LOCK_KEYS = {"name", "version", "artifact", "sha256"}


class InventoryError(ValueError):
    """归档内容不满足可验证的发布物料条件。"""


@dataclass(frozen=True)
class Collection:
    name: str
    version: str
    artifact: str
    sha256: str

    @property
    def namespace(self) -> str:
        return self.name.partition(".")[0]

    @property
    def collection(self) -> str:
        return self.name.partition(".")[2]

    @property
    def purl(self) -> str:
        namespace = quote(self.namespace, safe="-._~")
        name = quote(self.collection, safe="-._~")
        version = quote(self.version, safe="-._~")
        return f"pkg:generic/{namespace}/{name}@{version}"


def _decode_metadata(data: bytes, label: str) -> str:
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise InventoryError(f"{label} 不是合法 UTF-8") from exc


def _safe_member_name(member: tarfile.TarInfo) -> str:
    name = member.name
    if not name or "\x00" in name or "\\" in name or name.startswith("/"):
        raise InventoryError(f"归档包含非法路径：{name!r}")
    if not (member.isfile() or member.isdir()):
        raise InventoryError(f"归档包含不支持的条目类型：{name}")
    raw = name[:-1] if member.isdir() and name.endswith("/") else name
    parts = raw.split("/")
    if (
        not raw
        or any(part in {"", ".", ".."} for part in parts)
        or parts[0] != ROOT_DIR
    ):
        raise InventoryError(f"归档路径不在唯一根目录 {ROOT_DIR}/ 下：{name!r}")
    return "/".join(parts)


def _sha256_fileobj(handle: Any) -> str:
    digest = hashlib.sha256()
    handle.seek(0)
    for chunk in iter(lambda: handle.read(1024 * 1024), b""):
        digest.update(chunk)
    return digest.hexdigest()


def _file_identity(handle: Any) -> tuple[int, int, int, int, int]:
    stat = os.fstat(handle.fileno())
    return (
        stat.st_dev,
        stat.st_ino,
        stat.st_size,
        stat.st_mtime_ns,
        stat.st_ctime_ns,
    )


def _canonical_manifest_parts(name: str) -> tuple[str, str] | None:
    if not name.startswith(MANIFEST_PREFIX):
        return None
    parts = name[len(MANIFEST_PREFIX) :].split("/")
    if len(parts) != 3 or parts[2] != "MANIFEST.json" or not parts[0] or not parts[1]:
        return None
    return parts[0], parts[1]


def _read_archive_metadata(path: Path) -> tuple[dict[str, bytes], set[str], str]:
    metadata: dict[str, bytes] = {}
    names: set[str] = set()
    with path.open("rb") as handle:
        initial_identity = _file_identity(handle)
        initial_sha256 = _sha256_fileobj(handle)
        handle.seek(0)
        try:
            with tarfile.open(fileobj=handle, mode="r:*", errorlevel=2) as archive:
                for index, member in enumerate(archive, start=1):
                    if index > MAX_ARCHIVE_MEMBERS:
                        raise InventoryError(f"归档条目超过 {MAX_ARCHIVE_MEMBERS} 个")
                    name = _safe_member_name(member)
                    if name in names:
                        raise InventoryError(f"归档包含重复路径：{name}")
                    names.add(name)
                    if member.isdir():
                        continue
                    if (
                        name in {VERSION_PATH, LOCK_PATH, MARKER_PATH}
                        or _canonical_manifest_parts(name) is not None
                    ):
                        if member.size < 0 or member.size > MAX_METADATA_BYTES:
                            raise InventoryError(f"元数据文件大小无效：{name}")
                        extracted = archive.extractfile(member)
                        if extracted is None:
                            raise InventoryError(f"无法读取归档元数据：{name}")
                        metadata[name] = extracted.read(MAX_METADATA_BYTES + 1)
                        if len(metadata[name]) > MAX_METADATA_BYTES:
                            raise InventoryError(f"元数据文件超过大小上限：{name}")
        except tarfile.TarError as exc:
            raise InventoryError("输入不是可读取的 tar 归档") from exc

        if _file_identity(handle) != initial_identity:
            raise InventoryError("归档在读取 metadata 期间发生变化")
        final_sha256 = _sha256_fileobj(handle)
        if _file_identity(handle) != initial_identity:
            raise InventoryError("归档在重新计算 SHA256 期间发生变化")
        if final_sha256 != initial_sha256:
            raise InventoryError("归档前后 SHA256 不一致")
    return metadata, names, initial_sha256


def _parse_lock(metadata: dict[str, bytes]) -> tuple[list[Collection], bytes]:
    if LOCK_PATH not in metadata:
        raise InventoryError(f"缺少 {LOCK_PATH}")
    lock_bytes = metadata[LOCK_PATH]
    try:
        raw: Any = json.loads(_decode_metadata(lock_bytes, LOCK_PATH))
    except json.JSONDecodeError as exc:
        raise InventoryError(f"{LOCK_PATH} 不是合法 JSON") from exc
    if (
        not isinstance(raw, dict)
        or raw.get("schema") != 1
        or not isinstance(raw.get("collections"), list)
    ):
        raise InventoryError("collection lock schema 必须是 1 且包含 collections 列表")

    collections: list[Collection] = []
    seen: set[str] = set()
    for index, item in enumerate(raw["collections"], start=1):
        if (
            not isinstance(item, dict)
            or set(item) != LOCK_KEYS
            or not all(isinstance(value, str) for value in item.values())
        ):
            raise InventoryError(f"collection lock 第 {index} 项字段无效")
        collection = Collection(
            name=item["name"],
            version=item["version"],
            artifact=item["artifact"],
            sha256=item["sha256"],
        )
        expected_artifact = (
            f"{collection.namespace}-{collection.collection}-{collection.version}.tar.gz"
        )
        if (
            not COLLECTION_NAME_RE.fullmatch(collection.name)
            or not COLLECTION_VERSION_RE.fullmatch(collection.version)
            or collection.artifact != expected_artifact
            or not SHA256_RE.fullmatch(collection.sha256)
            or collection.name in seen
        ):
            raise InventoryError(f"collection lock 第 {index} 项无效或重复")
        seen.add(collection.name)
        collections.append(collection)
    if not collections:
        raise InventoryError("collection lock 不能为空")
    return sorted(collections, key=lambda item: item.name), lock_bytes


def _parse_marker(metadata: dict[str, bytes], lock_bytes: bytes, lock: list[Collection]) -> None:
    if MARKER_PATH not in metadata:
        raise InventoryError(f"缺少 {MARKER_PATH}")
    lines = _decode_metadata(metadata[MARKER_PATH], MARKER_PATH).splitlines()
    expected = [f"lock-sha256={hashlib.sha256(lock_bytes).hexdigest()}"]
    expected.extend(f"{item.name}={item.version}" for item in lock)
    if lines != expected:
        raise InventoryError("collection marker 与 lock 内容或摘要不一致")


def _parse_manifests(
    metadata: dict[str, bytes], names: set[str]
) -> tuple[set[str], list[Collection]]:
    roots: set[str] = set()
    canonical_manifests: list[str] = []
    for name in names:
        if not name.startswith(MANIFEST_PREFIX):
            continue
        parts = name[len(MANIFEST_PREFIX) :].split("/")
        if len(parts) < 2 or not parts[0] or not parts[1]:
            continue
        roots.add(f"{parts[0]}.{parts[1]}")
        if _canonical_manifest_parts(name) is not None:
            canonical_manifests.append(name)

    collections: list[Collection] = []
    for name in sorted(canonical_manifests):
        relative_parts = name[len(MANIFEST_PREFIX) :].split("/")
        collection_name = f"{relative_parts[0]}.{relative_parts[1]}"
        if not COLLECTION_NAME_RE.fullmatch(collection_name):
            raise InventoryError(f"collection manifest 名称非法：{collection_name}")
        try:
            raw: Any = json.loads(_decode_metadata(metadata[name], name))
            info = raw["collection_info"]
        except (KeyError, TypeError, json.JSONDecodeError) as exc:
            raise InventoryError(f"{name} 缺少有效的 collection_info") from exc
        if not isinstance(info, dict):
            raise InventoryError(f"{name} 的 collection_info 不是对象")
        actual_name = f"{info.get('namespace')}.{info.get('name')}"
        actual_version = info.get("version")
        if (
            actual_name != collection_name
            or not isinstance(actual_version, str)
            or not COLLECTION_VERSION_RE.fullmatch(actual_version)
        ):
            raise InventoryError(f"{name} 的名称或版本无效")
        collections.append(
            Collection(
                name=actual_name,
                version=actual_version,
                artifact="",
                sha256="",
            )
        )
    return roots, sorted(collections, key=lambda item: item.name)


def build_release_inventory(archive_path: Path) -> dict[str, Any]:
    """读取并交叉核验归档内的 VERSION、collection lock、marker 与 MANIFEST。"""
    if not archive_path.is_file():
        raise InventoryError("输入 Release 归档不存在或不是普通文件")
    metadata, names, archive_sha256 = _read_archive_metadata(archive_path)
    if VERSION_PATH not in metadata:
        raise InventoryError(f"缺少 {VERSION_PATH}")
    version = _decode_metadata(metadata[VERSION_PATH], VERSION_PATH).strip()
    if not RELEASE_VERSION_RE.fullmatch(version):
        raise InventoryError("Release VERSION 格式无效")

    lock, lock_bytes = _parse_lock(metadata)
    _parse_marker(metadata, lock_bytes, lock)
    collection_roots, manifests = _parse_manifests(metadata, names)
    expected = [(item.name, item.version) for item in lock]
    actual = [(item.name, item.version) for item in manifests]
    if collection_roots != {item.name for item in lock}:
        missing = sorted({item.name for item in lock} - collection_roots)
        extra = sorted(collection_roots - {item.name for item in lock})
        details: list[str] = []
        if missing:
            details.append(f"缺少 {', '.join(missing)}")
        if extra:
            details.append(f"多出 {', '.join(extra)}")
        raise InventoryError(f"归档顶层 collection roots 与 lock 不一致：{'; '.join(details)}")
    if actual != expected:
        raise InventoryError("归档内 MANIFEST 与 collection lock 不一致")

    root_ref = "pkg:generic/devopstoolkit@" + quote(version, safe="-._~")
    components = [
        {
            "type": "library",
            "bom-ref": item.purl,
            "group": item.namespace,
            "name": item.name,
            "version": item.version,
            "purl": item.purl,
            "scope": "required",
        }
        for item in lock
    ]
    serial_uuid = uuid.uuid5(
        uuid.NAMESPACE_URL,
        f"https://devopstoolkit.invalid/release-inventory/{archive_sha256}/{version}",
    )
    return {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "serialNumber": f"urn:uuid:{serial_uuid}",
        "version": 1,
        "metadata": {
            "component": {
                "type": "application",
                "bom-ref": root_ref,
                "name": "devops-toolkit",
                "version": version,
                "purl": root_ref,
            },
            "properties": [
                {
                    "name": "devopstoolkit:inventory-scope",
                    "value": "verified-release-archive-content",
                },
                {
                    "name": "devopstoolkit:release-version",
                    "value": version,
                },
                {
                    "name": "devopstoolkit:release-archive-sha256",
                    "value": archive_sha256,
                },
                {
                    "name": "devopstoolkit:signature-verification",
                    "value": "precondition-asserted-by-caller-not-reperformed",
                },
                {
                    "name": "devopstoolkit:collection-source",
                    "value": "VERSION+lock+marker+MANIFEST-cross-checked",
                },
                {
                    "name": "devopstoolkit:coverage-limit",
                    "value": "archive-collections-only-not-runtime-system-or-full-dependency-graph",
                },
            ],
        },
        "components": components,
        "dependencies": [
            {
                "ref": root_ref,
                "dependsOn": [component["bom-ref"] for component in components],
            }
        ],
    }


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="从已验签 Release 归档生成最小 CycloneDX 1.5 发布内容清单"
    )
    parser.add_argument("archive", type=Path, help="已由调用方完成签名验证的 Release tar 归档")
    parser.add_argument("--output", type=Path, help="JSON 输出路径；省略时写到标准输出")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        inventory = build_release_inventory(args.archive)
        text = json.dumps(inventory, ensure_ascii=False, indent=2) + "\n"
        if args.output is None:
            print(text, end="")
            return 0
        if args.output.resolve() == args.archive.resolve():
            raise InventoryError("输出路径不能覆盖输入 Release 归档")
        args.output.parent.mkdir(parents=True, exist_ok=True)
        temporary = args.output.with_name(
            f".{args.output.name}.tmp-{os.getpid()}-{uuid.uuid4().hex}"
        )
        try:
            temporary.write_text(text, encoding="utf-8")
            os.replace(temporary, args.output)
        finally:
            temporary.unlink(missing_ok=True)
    except (InventoryError, OSError) as exc:
        print(f"release inventory failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
