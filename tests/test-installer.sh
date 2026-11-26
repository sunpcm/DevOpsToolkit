#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
cleanup() {
  local status=$?
  if [[ -n "${DEVOPS_TOOLKIT_TEST_KEEP_TMP:-}" ]]; then
    echo "保留测试目录：${TMP_DIR}" >&2
  else
    rm -rf "${TMP_DIR}"
  fi
  return "${status}"
}
trap cleanup EXIT

fail() {
  echo "错误：$*" >&2
  exit 1
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

install_state_fingerprint() {
  python3 - "$1" <<'PY'
import hashlib
import os
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1])
entries = []
for path in sorted((root, *root.rglob("*"))):
    relative = path.relative_to(root).as_posix()
    if relative == ".install.lock" or relative.startswith(".install.lock/"):
        continue
    entry = path.lstat()
    if stat.S_ISLNK(entry.st_mode):
        entries.append((relative, "link", os.readlink(path), stat.S_IMODE(entry.st_mode)))
    elif stat.S_ISREG(entry.st_mode):
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        entries.append((relative, "file", digest, stat.S_IMODE(entry.st_mode)))
    elif stat.S_ISDIR(entry.st_mode):
        entries.append((relative, "dir", stat.S_IMODE(entry.st_mode)))
for item in entries:
    print("\t".join(map(str, item)))
PY
}

make_release() {
  local version="$1" output_dir="$2"
  local collection_mode="${3:-bundled}"
  local stage="${TMP_DIR}/stage-${version}"
  rm -rf "${stage}" "${output_dir}"
  mkdir -p "${stage}/devops-toolkit/bin" "${stage}/devops-toolkit/ansible"
  printf '%s\n' "${version}" >"${stage}/devops-toolkit/VERSION"
  cat >"${stage}/devops-toolkit/bin/devops-toolkit" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_PATH="${BASH_SOURCE[0]}"
while [[ -L "${SCRIPT_PATH}" ]]; do
  SCRIPT_DIR="$(cd "$(dirname "${SCRIPT_PATH}")" && pwd)"
  SCRIPT_PATH="$(readlink "${SCRIPT_PATH}")"
  [[ "${SCRIPT_PATH}" == /* ]] || SCRIPT_PATH="${SCRIPT_DIR}/${SCRIPT_PATH}"
done
ROOT="$(cd "$(dirname "${SCRIPT_PATH}")/.." && pwd)"
if [[ "${1:-}" == "--version" ]]; then
  cat "${ROOT}/VERSION"
  exit 0
fi
if [[ "${1:-}" == "--help" ]]; then
  echo "fixture help"
  exit 0
fi
if [[ -n "${DEVOPS_TOOLKIT_TEST_RUN_MARKER:-}" ]]; then
  : >"${DEVOPS_TOOLKIT_TEST_RUN_MARKER}"
fi
EOF
  chmod +x "${stage}/devops-toolkit/bin/devops-toolkit"
  cat >"${stage}/devops-toolkit/ansible/requirements.yml" <<'EOF'
---
collections: []
EOF
  if [[ "${collection_mode}" != "legacy" ]]; then
    cp "${ROOT_DIR}/ansible/collections.lock.json" \
      "${stage}/devops-toolkit/ansible/collections.lock.json"
    python3 - \
      "${stage}/devops-toolkit/ansible/collections.lock.json" \
      "${stage}/devops-toolkit/collections" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

lock_path, collection_root = map(Path, sys.argv[1:])
lock_bytes = lock_path.read_bytes()
entries = json.loads(lock_bytes)["collections"]
marker = [f"lock-sha256={hashlib.sha256(lock_bytes).hexdigest()}"]
for entry in sorted(entries, key=lambda item: item["name"]):
    namespace, name = entry["name"].split(".", 1)
    directory = collection_root / "ansible_collections" / namespace / name
    directory.mkdir(parents=True, exist_ok=True)
    manifest = {
        "collection_info": {
            "namespace": namespace,
            "name": name,
            "version": entry["version"],
        }
    }
    (directory / "MANIFEST.json").write_text(
        json.dumps(manifest) + "\n", encoding="utf-8"
    )
    marker.append(f"{entry['name']}={entry['version']}")
(collection_root / ".bundled-collections").write_text(
    "\n".join(marker) + "\n", encoding="utf-8"
)
PY
    if [[ "${collection_mode}" == "invalid-bundle" ]]; then
      printf '%s\n' \
        '{"collection_info":{"namespace":"community","name":"general","version":"9.9.9"}}' \
        >"${stage}/devops-toolkit/collections/ansible_collections/community/general/MANIFEST.json"
    elif [[ "${collection_mode}" == "invalid-marker" ]]; then
      sed -i.bak '1s/[0-9a-f][0-9a-f]*$/0000000000000000000000000000000000000000000000000000000000000000/' \
        "${stage}/devops-toolkit/collections/.bundled-collections"
      rm -f "${stage}/devops-toolkit/collections/.bundled-collections.bak"
    elif [[ "${collection_mode}" == "invalid-lock" ]]; then
      printf '\n' >>"${stage}/devops-toolkit/ansible/collections.lock.json"
    fi
  fi
  if [[ "${collection_mode}" == "world-writable" ]]; then
    chmod 0777 "${stage}/devops-toolkit/VERSION"
  fi
  mkdir -p "${output_dir}"
  COPYFILE_DISABLE=1 tar -C "${stage}" -czf "${output_dir}/devops-toolkit.tar.gz" devops-toolkit
  printf '%s  devops-toolkit.tar.gz\n' \
    "$(sha256_file "${output_dir}/devops-toolkit.tar.gz")" \
    >"${output_dir}/devops-toolkit.tar.gz.sha256"
  printf '{"fixture":"%s"}\n' "${version}" \
    >"${output_dir}/devops-toolkit.tar.gz.sigstore.json"
}

make_unsafe_release() {
  local output_dir="$1"
  mkdir -p "${output_dir}"
  python3 - "${output_dir}/devops-toolkit.tar.gz" <<'PY'
import io
import tarfile
import sys

with tarfile.open(sys.argv[1], "w:gz") as archive:
    version = b"v0.4.0\n"
    version_member = tarfile.TarInfo("devops-toolkit/VERSION")
    version_member.size = len(version)
    archive.addfile(version_member, io.BytesIO(version))
    data = b"escape"
    member = tarfile.TarInfo("../escape")
    member.size = len(data)
    archive.addfile(member, io.BytesIO(data))
PY
  printf '%s  devops-toolkit.tar.gz\n' \
    "$(sha256_file "${output_dir}/devops-toolkit.tar.gz")" \
    >"${output_dir}/devops-toolkit.tar.gz.sha256"
  printf '{"fixture":"unsafe"}\n' \
    >"${output_dir}/devops-toolkit.tar.gz.sigstore.json"
}

MOCK_BIN="${TMP_DIR}/mock-bin"
mkdir -p "${MOCK_BIN}"
cat >"${MOCK_BIN}/ansible-playbook" <<'EOF'
#!/usr/bin/env bash
echo 'ansible-playbook [core 2.21.4]'
EOF
cat >"${MOCK_BIN}/ansible-galaxy" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  echo 'ansible-galaxy [core 2.21.4]'
  exit 0
fi
printf '%s\n' "$*" >>"${DEVOPS_TOOLKIT_TEST_GALAXY_LOG}"
[[ -z "${DEVOPS_TOOLKIT_TEST_GALAXY_FAIL:-}" ]]
EOF
chmod +x "${MOCK_BIN}/ansible-playbook" "${MOCK_BIN}/ansible-galaxy"

MOCK_COSIGN_DIR="${TMP_DIR}/mock-cosign"
mkdir -p "${MOCK_COSIGN_DIR}"
cat >"${TMP_DIR}/fake-cosign" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${DEVOPS_TOOLKIT_TEST_COSIGN_LOG}"
if [[ -n "${DEVOPS_TOOLKIT_TEST_ASSERT_PREEXTRACT:-}" ]]; then
  for argument in "$@"; do
    if [[ "${argument}" == */devops-toolkit.tar.gz ]]; then
      [[ ! -e "${argument%/*}/extracted" ]] || exit 1
      : >"${DEVOPS_TOOLKIT_TEST_PREEXTRACT_MARKER}"
      break
    fi
  done
fi
[[ -z "${DEVOPS_TOOLKIT_TEST_COSIGN_FAIL:-}" ]]
EOF
chmod +x "${TMP_DIR}/fake-cosign"
for asset in cosign-darwin-amd64 cosign-darwin-arm64 cosign-linux-amd64 cosign-linux-arm64; do
  cp "${TMP_DIR}/fake-cosign" "${MOCK_COSIGN_DIR}/${asset}"
done

export PATH="${MOCK_BIN}:${PATH}"
export HOME="${TMP_DIR}/home"
LOCK_HOME="${TMP_DIR}/home"
export DEVOPS_TOOLKIT_TEST_GALAXY_LOG="${TMP_DIR}/galaxy.log"
export DEVOPS_TOOLKIT_TEST_COSIGN_LOG="${TMP_DIR}/cosign.log"
: >"${DEVOPS_TOOLKIT_TEST_GALAXY_LOG}"
FAKE_COSIGN_SHA256="$(sha256_file "${TMP_DIR}/fake-cosign")"
INSTALLER="${TMP_DIR}/test-install.sh"
cat >"${INSTALLER}" <<EOF
#!/usr/bin/env bash
source "${ROOT_DIR}/install.sh"
cosign_download_base() { printf '%s\\n' 'file://${MOCK_COSIGN_DIR}'; }
cosign_expected_sha256() {
  printf '%s\\n' "\${DEVOPS_TOOLKIT_TEST_EXPECTED_COSIGN_SHA256:-${FAKE_COSIGN_SHA256}}"
}
ensure_managed_runtime() {
  local runtime_dir
  runtime_dir="\$(managed_runtime_dir)"
  if [[ ! -f "\${runtime_dir}/.ready" ]]; then
    mkdir -p "\${runtime_dir}/bin"
    cp "${MOCK_BIN}/ansible-playbook" "${MOCK_BIN}/ansible-galaxy" "\${runtime_dir}/bin/"
    printf '%s\\n' '#!/bin/sh' 'printf "%s\\n" "2.21.4"' >"\${runtime_dir}/bin/python"
    chmod 0755 "\${runtime_dir}/bin/python"
    printf '%s\\n' '2.21.4' >"\${runtime_dir}/.ready"
    printf '%s\\n' "\${runtime_dir}" >>"${TMP_DIR}/runtime-created.log"
  fi
}
main "\$@"
EOF
chmod +x "${INSTALLER}"
mkdir -p "${HOME}"

RELEASE_V1="${TMP_DIR}/release-v1"
RELEASE_V2="${TMP_DIR}/release-v2"
RELEASE_LEGACY="${TMP_DIR}/release-legacy"
RELEASE_MISSING_BUNDLE="${TMP_DIR}/release-missing-bundle"
RELEASE_INVALID_BUNDLE="${TMP_DIR}/release-invalid-bundle"
RELEASE_INVALID_MARKER="${TMP_DIR}/release-invalid-marker"
RELEASE_INVALID_LOCK="${TMP_DIR}/release-invalid-lock"
RELEASE_WORLD_WRITABLE="${TMP_DIR}/release-world-writable"
make_release v0.1.0 "${RELEASE_V1}"
make_release v0.2.0 "${RELEASE_V2}"
make_release v0.1.7 "${RELEASE_LEGACY}" legacy
make_release v0.1.8 "${RELEASE_MISSING_BUNDLE}" legacy
make_release v0.3.0 "${RELEASE_INVALID_BUNDLE}" invalid-bundle
make_release v0.3.1 "${RELEASE_INVALID_MARKER}" invalid-marker
make_release v0.3.2 "${RELEASE_INVALID_LOCK}" invalid-lock
make_release v0.3.3 "${RELEASE_WORLD_WRITABLE}" world-writable

DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user --no-run --version v0.1.0
[[ "$("${HOME}/.local/bin/devops-toolkit" --version)" == "v0.1.0" ]] || fail "v0.1.0 安装失败"
grep -F -- '--certificate-identity https://github.com/sunpcm/DevOpsToolkit/.github/workflows/release.yml@refs/tags/v0.1.0' \
  "${DEVOPS_TOOLKIT_TEST_COSIGN_LOG}" >/dev/null || fail "Cosign 没有校验精确 workflow 身份"
grep -F -- '--certificate-github-workflow-ref refs/tags/v0.1.0' \
  "${DEVOPS_TOOLKIT_TEST_COSIGN_LOG}" >/dev/null || fail "Cosign 没有校验 tag ref"
"${HOME}/.local/bin/devops-toolkit" --help >/dev/null
python3 - "${HOME}" <<'PY'
import stat
import sys
from pathlib import Path

home = Path(sys.argv[1])
launcher = home / ".local/bin/devops-toolkit"
current = home / ".local/share/devops-toolkit/current"
release = home / ".local/share/devops-toolkit/releases/v0.1.0/bin/devops-toolkit"
assert launcher.is_symlink()
assert current.is_symlink()
assert stat.S_IMODE(launcher.lstat().st_mode) & 0o055 == 0o055
assert stat.S_IMODE(current.lstat().st_mode) & 0o055 == 0o055
assert stat.S_IMODE(release.stat().st_mode) == 0o755
assert stat.S_IMODE((release.parents[1] / ".release-sha256").stat().st_mode) == 0o600
assert stat.S_IMODE(release.parents[1].stat().st_mode) == 0o755
assert (release.parents[1] / ".install-receipt.json").is_file()
PY
[[ ! -e "${HOME}/.local/share/devops-toolkit/.install.lock" ]] || \
  fail "正常安装结束后安装锁未释放"
python3 "${ROOT_DIR}/bin/devops-toolkit-lifecycle" \
  --install-base "${HOME}/.local/share/devops-toolkit" \
  --bin-dir "${HOME}/.local/bin" \
  verify v0.1.0 >/dev/null

# Reinstalling the same verified version must keep working without a duplicate release.
mkdir -p \
  "${HOME}/.local/share/devops-toolkit/releases/unknown-release" \
  "${HOME}/.local/share/devops-toolkit/runtime/unknown-runtime" \
  "${HOME}/.local/share/devops-toolkit/releases/v0.1.0/bin/__pycache__"
printf 'keep-release\n' \
  >"${HOME}/.local/share/devops-toolkit/releases/unknown-release/data"
printf 'keep-runtime\n' \
  >"${HOME}/.local/share/devops-toolkit/runtime/unknown-runtime/data"
printf 'cache\n' \
  >"${HOME}/.local/share/devops-toolkit/releases/v0.1.0/bin/__pycache__/fixture.pyc"
DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user --no-run --version v0.1.0
[[ "$(find "${HOME}/.local/share/devops-toolkit/releases" -mindepth 1 -maxdepth 1 -type d -name 'v0.1.0' | wc -l | tr -d ' ')" == "1" ]] || \
  fail "重复安装产生了重复版本目录或删除了未知 release"
[[ "$(wc -l <"${TMP_DIR}/runtime-created.log" | tr -d ' ')" == "1" ]] || \
  fail "重复安装重建了隔离 runtime"
[[ "$(wc -l <"${DEVOPS_TOOLKIT_TEST_GALAXY_LOG}" | tr -d ' ')" == "0" ]] || \
  fail "内置 collections 的安装或重复安装仍调用了 Galaxy"
[[ -f "${HOME}/.local/share/devops-toolkit/releases/unknown-release/data" ]] || \
  fail "重复安装删除了未知 release"
[[ -f "${HOME}/.local/share/devops-toolkit/runtime/unknown-runtime/data" ]] || \
  fail "重复安装删除了未知 runtime"
python3 "${ROOT_DIR}/bin/devops-toolkit-lifecycle" \
  --install-base "${HOME}/.local/share/devops-toolkit" \
  --bin-dir "${HOME}/.local/bin" \
  verify v0.1.0 >/dev/null

MODE_HOME="${TMP_DIR}/world-writable-home"
mkdir -p "${MODE_HOME}"
HOME="${MODE_HOME}" DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_WORLD_WRITABLE}" \
  "${INSTALLER}" --user --no-run --version v0.3.3 >/dev/null
python3 - "${MODE_HOME}" <<'PY'
import stat
import sys
from pathlib import Path

path = Path(sys.argv[1]) / ".local/share/devops-toolkit/releases/v0.3.3/VERSION"
assert stat.S_IMODE(path.stat().st_mode) & 0o022 == 0
PY

# A tampered Cosign cache must be replaced from the pinned, verified source.
COSIGN_CACHE="$(find "${HOME}/.local/share/devops-toolkit/tools" -type f -name 'cosign-v3.1.1-*' -print -quit)"
[[ -n "${COSIGN_CACHE}" ]] || fail "没有创建 Cosign 缓存"
printf 'tampered\n' >"${COSIGN_CACHE}"
DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user --no-run --version v0.1.0
[[ "$(sha256_file "${COSIGN_CACHE}")" == "${FAKE_COSIGN_SHA256}" ]] || \
  fail "被篡改的 Cosign 缓存未被修复"

# Updating switches current while retaining the previous release.
DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V2}" \
  "${INSTALLER}" --user --no-run
[[ "$("${HOME}/.local/bin/devops-toolkit" --version)" == "v0.2.0" ]] || fail "升级切换失败"
[[ -d "${HOME}/.local/share/devops-toolkit/releases/v0.1.0" ]] || fail "旧版本未保留"

# A version mismatch must fail before switching current.
if DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V2}" \
  "${INSTALLER}" --user --no-run --version v0.1.0 >/dev/null 2>&1; then
  fail "版本不匹配未被拒绝"
fi
[[ "$("${HOME}/.local/bin/devops-toolkit" --version)" == "v0.2.0" ]] || fail "失败安装改变了 current"

# A tampered existing release must be rejected before current changes.
RECEIPT_HOME="${TMP_DIR}/receipt-home"
mkdir -p "${RECEIPT_HOME}"
HOME="${RECEIPT_HOME}" DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user --no-run --version v0.1.0 >/dev/null
RECEIPT_RELEASE="${RECEIPT_HOME}/.local/share/devops-toolkit/releases/v0.1.0"
printf 'tampered\n' >>"${RECEIPT_RELEASE}/VERSION"
if HOME="${RECEIPT_HOME}" DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user --no-run --version v0.1.0 >/dev/null 2>&1; then
  fail "receipt 校验失败后仍允许重复安装"
fi
[[ "$(readlink "${RECEIPT_HOME}/.local/share/devops-toolkit/current")" == \
  "releases/v0.1.0" ]] || fail "receipt 校验失败破坏了 current"

# Bad and missing checksums must fail without changing current.
BAD_CHECKSUM="${TMP_DIR}/bad-checksum"
cp -R "${RELEASE_V2}" "${BAD_CHECKSUM}"
printf '%064d  devops-toolkit.tar.gz\n' 0 >"${BAD_CHECKSUM}/devops-toolkit.tar.gz.sha256"
if DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${BAD_CHECKSUM}" \
  "${INSTALLER}" --user --no-run >/dev/null 2>&1; then
  fail "错误 checksum 未被拒绝"
fi
MISSING_CHECKSUM="${TMP_DIR}/missing-checksum"
mkdir -p "${MISSING_CHECKSUM}"
cp "${RELEASE_V2}/devops-toolkit.tar.gz" "${MISSING_CHECKSUM}/"
if DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${MISSING_CHECKSUM}" \
  "${INSTALLER}" --user --no-run >/dev/null 2>&1; then
  fail "缺失 checksum 未被拒绝"
fi

# Unsafe archive entries must be rejected.
UNSAFE_RELEASE="${TMP_DIR}/unsafe-release"
make_unsafe_release "${UNSAFE_RELEASE}"
if DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${UNSAFE_RELEASE}" \
  "${INSTALLER}" --user --no-run >/dev/null 2>&1; then
  fail "危险 tar 路径未被拒绝"
fi
grep -F -- 'refs/tags/v0.4.0' "${DEVOPS_TOOLKIT_TEST_COSIGN_LOG}" >/dev/null || \
  fail "危险 tar 测试未进入验签后的解包路径"
[[ ! -e "${TMP_DIR}/escape" ]] || fail "危险 tar 写出了目标目录"

# A missing bundle, bad Cosign bootstrap hash, or failed identity must stop before publication.
MISSING_BUNDLE="${TMP_DIR}/missing-bundle"
cp -R "${RELEASE_V1}" "${MISSING_BUNDLE}"
rm "${MISSING_BUNDLE}/devops-toolkit.tar.gz.sigstore.json"
if HOME="${TMP_DIR}/missing-bundle-home" \
  DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${MISSING_BUNDLE}" \
  "${INSTALLER}" --user --no-run >/dev/null 2>&1; then
  fail "缺失 Sigstore bundle 未被拒绝"
fi

if HOME="${TMP_DIR}/bad-cosign-home" DEVOPS_TOOLKIT_TEST_EXPECTED_COSIGN_SHA256="$(printf '%064d' 0)" \
  DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user --no-run >/dev/null 2>&1; then
  fail "错误 Cosign checksum 未被拒绝"
fi
[[ ! -e "${TMP_DIR}/bad-cosign-home/.local/share/devops-toolkit/current" ]] || \
  fail "Cosign 引导校验失败后切换了 current"

PREEXTRACT_MARKER="${TMP_DIR}/signature-before-extraction.marker"
if HOME="${TMP_DIR}/bad-signature-home" DEVOPS_TOOLKIT_TEST_COSIGN_FAIL=1 \
  DEVOPS_TOOLKIT_TEST_ASSERT_PREEXTRACT=1 \
  DEVOPS_TOOLKIT_TEST_PREEXTRACT_MARKER="${PREEXTRACT_MARKER}" \
  DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user --no-run >/dev/null 2>&1; then
  fail "错误 Sigstore 身份未被拒绝"
fi
[[ -e "${PREEXTRACT_MARKER}" ]] || fail "Sigstore 身份验证未在解包前执行"
[[ ! -e "${TMP_DIR}/bad-signature-home/.local/share/devops-toolkit/current" ]] || \
  fail "Sigstore 验证失败后切换了 current"

# Never execute a pre-existing system runtime from a non-root-owned path.
UNTRUSTED_PYTHON_DIR="${TMP_DIR}/untrusted-python"
UNTRUSTED_PYTHON_MARKER="${TMP_DIR}/untrusted-python-executed"
mkdir -p "${UNTRUSTED_PYTHON_DIR}"
cat >"${UNTRUSTED_PYTHON_DIR}/python3" <<'EOF'
#!/usr/bin/env bash
: >"${DEVOPS_TOOLKIT_TEST_UNTRUSTED_PYTHON_MARKER}"
exit 0
EOF
chmod +x "${UNTRUSTED_PYTHON_DIR}/python3"
PATH="${UNTRUSTED_PYTHON_DIR}:${PATH}" \
  DEVOPS_TOOLKIT_TEST_UNTRUSTED_PYTHON_MARKER="${UNTRUSTED_PYTHON_MARKER}" \
  bash -c 'source "$1"; effective_uid() { printf 0; }; parse_args --system; [[ "$PATH" == /usr/bin:/bin:/usr/sbin:/sbin ]]' \
    _ "${ROOT_DIR}/install.sh" || fail "系统安装没有清理继承的 PATH"
[[ ! -e "${UNTRUSTED_PYTHON_MARKER}" ]] || fail "系统安装执行了 PATH 中的不可信 Python"
if DEVOPS_TOOLKIT_SYSTEM_PYTHON="${UNTRUSTED_PYTHON_DIR}/python3" \
  DEVOPS_TOOLKIT_TEST_UNTRUSTED_PYTHON_MARKER="${UNTRUSTED_PYTHON_MARKER}" \
  bash -c 'source "$1"; INSTALL_MODE=system; check_controller_python' _ "${ROOT_DIR}/install.sh" >/dev/null 2>&1; then
  fail "系统安装接受了不可信 Python"
fi
[[ ! -e "${UNTRUSTED_PYTHON_MARKER}" ]] || fail "验证路径前执行了不可信 Python"

UNTRUSTED_RUNTIME_BASE="${TMP_DIR}/untrusted-system-runtime"
UNTRUSTED_RUNTIME_MARKER="${TMP_DIR}/untrusted-runtime-executed"
mkdir -p "${UNTRUSTED_RUNTIME_BASE}/runtime/ansible-core-2.21.4/bin"
printf '%s\n' '2.21.4' >"${UNTRUSTED_RUNTIME_BASE}/runtime/ansible-core-2.21.4/.ready"
cat >"${UNTRUSTED_RUNTIME_BASE}/runtime/ansible-core-2.21.4/bin/ansible-playbook" <<'EOF'
#!/usr/bin/env bash
: >"${DEVOPS_TOOLKIT_TEST_UNTRUSTED_RUNTIME_MARKER}"
echo 'ansible-playbook [core 2.21.4]'
EOF
chmod +x "${UNTRUSTED_RUNTIME_BASE}/runtime/ansible-core-2.21.4/bin/ansible-playbook"
cp "${MOCK_BIN}/ansible-galaxy" "${UNTRUSTED_RUNTIME_BASE}/runtime/ansible-core-2.21.4/bin/ansible-galaxy"
if DEVOPS_TOOLKIT_INSTALL_BASE="${UNTRUSTED_RUNTIME_BASE}" \
  DEVOPS_TOOLKIT_TEST_UNTRUSTED_RUNTIME_MARKER="${UNTRUSTED_RUNTIME_MARKER}" \
  bash -c 'source "$1"; INSTALL_MODE=system; CONTROLLER_PYTHON=/usr/bin/python3; check_controller_python() { :; }; ensure_managed_runtime' _ "${ROOT_DIR}/install.sh" >/dev/null 2>&1; then
  fail "不可信系统 runtime 未被拒绝"
fi
[[ ! -e "${UNTRUSTED_RUNTIME_MARKER}" ]] || fail "验证权限前执行了不可信系统 runtime"

# Exercise the real validator source with deterministic Linux symlink metadata.
python3 "${ROOT_DIR}/tests/test-system-runtime.py" "${ROOT_DIR}/install.sh" || \
  fail "runtime symlink 路径验证回归失败"

# A bundled release must install even when Galaxy is unavailable.
OFFLINE_HOME="${TMP_DIR}/offline-home"
mkdir -p "${OFFLINE_HOME}"
HOME="${OFFLINE_HOME}" DEVOPS_TOOLKIT_TEST_GALAXY_FAIL=1 \
  DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user --no-run --version v0.1.0 >/dev/null
[[ "$("${OFFLINE_HOME}/.local/bin/devops-toolkit" --version)" == "v0.1.0" ]] || \
  fail "Galaxy 不可用时未能安装内置 collections 的 Release"

# A bundle marker cannot hide a missing, extra, or wrong manifest version.
INVALID_BUNDLE_HOME="${TMP_DIR}/invalid-bundle-home"
mkdir -p "${INVALID_BUNDLE_HOME}"
if HOME="${INVALID_BUNDLE_HOME}" \
  DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_INVALID_BUNDLE}" \
  "${INSTALLER}" --user --no-run --version v0.3.0 >/dev/null 2>&1; then
  fail "安装器接受了与标记不一致的 collection manifest"
fi
[[ ! -e "${INVALID_BUNDLE_HOME}/.local/share/devops-toolkit/current" ]] || \
  fail "内置 collection 校验失败后切换了 current"
[[ -z "$(find "${INVALID_BUNDLE_HOME}/.local/share/devops-toolkit/releases" \
  -maxdepth 1 \( -name '.install-*' -o -name '.install-*.owner' \) -print -quit)" ]] || \
  fail "本轮失败安装遗留 release staging 或 owner 标记"

for invalid_case in marker lock; do
  invalid_home="${TMP_DIR}/invalid-${invalid_case}-home"
  invalid_version=v0.3.1
  invalid_release="${RELEASE_INVALID_MARKER}"
  if [[ "${invalid_case}" == lock ]]; then
    invalid_version=v0.3.2
    invalid_release="${RELEASE_INVALID_LOCK}"
  fi
  mkdir -p "${invalid_home}"
  if HOME="${invalid_home}" \
    DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${invalid_release}" \
    "${INSTALLER}" --user --no-run --version "${invalid_version}" >/dev/null 2>&1; then
    fail "安装器接受了被篡改的 collection ${invalid_case}"
  fi
  [[ ! -e "${invalid_home}/.local/share/devops-toolkit/current" ]] || \
    fail "collection ${invalid_case} 校验失败后切换了 current"
done

# Legacy releases keep the runtime Galaxy compatibility path.
LEGACY_HOME="${TMP_DIR}/legacy-home"
mkdir -p "${LEGACY_HOME}"
galaxy_before="$(wc -l <"${DEVOPS_TOOLKIT_TEST_GALAXY_LOG}" | tr -d ' ')"
HOME="${LEGACY_HOME}" DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_LEGACY}" \
  "${INSTALLER}" --user --no-run --version v0.1.7 >/dev/null
galaxy_after="$(wc -l <"${DEVOPS_TOOLKIT_TEST_GALAXY_LOG}" | tr -d ' ')"
[[ "$((galaxy_after - galaxy_before))" == "1" ]] || \
  fail "旧版 Release 没有调用 Galaxy 兼容安装"
LEGACY_RELEASE="${LEGACY_HOME}/.local/share/devops-toolkit/releases/v0.1.7"
LEGACY_MARKER_SHA="$(sha256_file "${LEGACY_RELEASE}/.release-sha256")"
LEGACY_READY_SHA="$(sha256_file "${LEGACY_RELEASE}/.collections-ready")"
[[ ! -e "${LEGACY_RELEASE}/.install-receipt.json" ]] || \
  fail "旧版 Release 被未经证明地回填 receipt"
HOME="${LEGACY_HOME}" DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_LEGACY}" \
  "${INSTALLER}" --user --no-run --version v0.1.7 >/dev/null
[[ ! -e "${LEGACY_RELEASE}/.install-receipt.json" ]] || \
  fail "重复安装旧版 Release 时生成了伪造完整性 receipt"
[[ "$(sha256_file "${LEGACY_RELEASE}/.release-sha256")" == "${LEGACY_MARKER_SHA}" ]] || \
  fail "重复安装改写了旧版 archive SHA 元数据"
[[ "$(sha256_file "${LEGACY_RELEASE}/.collections-ready")" == "${LEGACY_READY_SHA}" ]] || \
  fail "重复安装改写了旧版 collection ready 元数据"

# Existing releases must not bypass the collections-ready metadata contract.
# Exercise the legacy no-receipt path so this specifically reaches the marker
# check rather than failing earlier in receipt validation.
printf '%064d\n' 0 >"${LEGACY_RELEASE}/.collections-ready"
if HOME="${LEGACY_HOME}" DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_LEGACY}" \
  "${INSTALLER}" --user --no-run --version v0.1.7 >/dev/null 2>&1; then
  fail "已有版本的错误 collection ready SHA 被接受"
fi
[[ "$("${LEGACY_HOME}/.local/bin/devops-toolkit" --version)" == "v0.1.7" ]] || \
  fail "collection ready SHA 校验失败改变了旧版本入口"
[[ "$(readlink "${LEGACY_HOME}/.local/share/devops-toolkit/current")" == \
  "releases/v0.1.7" ]] || fail "collection ready SHA 校验失败改变了 current"

mv "${LEGACY_RELEASE}/.collections-ready" "${LEGACY_RELEASE}/.collections-ready.real"
ln -s .collections-ready.real "${LEGACY_RELEASE}/.collections-ready"
if HOME="${LEGACY_HOME}" DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_LEGACY}" \
  "${INSTALLER}" --user --no-run --version v0.1.7 >/dev/null 2>&1; then
  fail "已有版本将 collection ready 符号链接当作可信元数据"
fi
[[ "$("${LEGACY_HOME}/.local/bin/devops-toolkit" --version)" == "v0.1.7" ]] || \
  fail "collection ready 类型校验失败改变了旧版本入口"
rm "${LEGACY_RELEASE}/.collections-ready"
mv "${LEGACY_RELEASE}/.collections-ready.real" "${LEGACY_RELEASE}/.collections-ready"

# A new signed release cannot silently lose its bundle and fetch from Galaxy.
MISSING_BUNDLE_HOME="${TMP_DIR}/missing-bundle-home"
mkdir -p "${MISSING_BUNDLE_HOME}"
galaxy_before="$(wc -l <"${DEVOPS_TOOLKIT_TEST_GALAXY_LOG}" | tr -d ' ')"
if HOME="${MISSING_BUNDLE_HOME}" DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_MISSING_BUNDLE}" \
  "${INSTALLER}" --user --no-run --version v0.1.8 >/dev/null 2>&1; then
  fail "新版 Release 缺少 bundle 标记时未被拒绝"
fi
galaxy_after="$(wc -l <"${DEVOPS_TOOLKIT_TEST_GALAXY_LOG}" | tr -d ' ')"
[[ "${galaxy_after}" == "${galaxy_before}" ]] || fail "新版 Release 缺标记时调用了 Galaxy"
[[ ! -e "${MISSING_BUNDLE_HOME}/.local/share/devops-toolkit/current" ]] || \
  fail "新版 Release 缺标记时切换了 current"

# A legacy collection failure must not publish or activate a partial version.
FAILED_HOME="${TMP_DIR}/failed-home"
mkdir -p "${FAILED_HOME}"
if HOME="${FAILED_HOME}" DEVOPS_TOOLKIT_TEST_GALAXY_FAIL=1 \
  DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_LEGACY}" \
  "${INSTALLER}" --user --no-run --version v0.1.7 >/dev/null 2>&1; then
  fail "collection 安装失败未传递错误"
fi
[[ ! -e "${FAILED_HOME}/.local/share/devops-toolkit/current" ]] || fail "失败安装切换了 current"
[[ ! -e "${FAILED_HOME}/.local/share/devops-toolkit/releases/v0.1.7" ]] || fail "失败安装发布了不完整版本"

# Non-TTY execution installs but never starts the wizard.
NON_TTY_HOME="${TMP_DIR}/non-tty-home"
mkdir -p "${NON_TTY_HOME}"
NON_TTY_MARKER="${TMP_DIR}/non-tty-ran"
HOME="${NON_TTY_HOME}" DEVOPS_TOOLKIT_TEST_RUN_MARKER="${NON_TTY_MARKER}" \
  DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
  "${INSTALLER}" --user </dev/null
[[ ! -e "${NON_TTY_MARKER}" ]] || fail "非 TTY 错误启动了向导"

# A pseudo-terminal triggers the wizard after installation.
TTY_HOME="${TMP_DIR}/tty-home"
TTY_MARKER="${TMP_DIR}/tty-ran"
mkdir -p "${TTY_HOME}"
HOME="${TTY_HOME}" DEVOPS_TOOLKIT_TEST_RUN_MARKER="${TTY_MARKER}" \
DEVOPS_TOOLKIT_DOWNLOAD_BASE="file://${RELEASE_V1}" \
python3 - "${INSTALLER}" <<'PY'
import os
import pty
import sys

status = pty.spawn([sys.argv[1], "--user"])
raise SystemExit(os.waitstatus_to_exitcode(status) if hasattr(os, "waitstatus_to_exitcode") else status)
PY
[[ -e "${TTY_MARKER}" ]] || fail "TTY 安装后未启动向导"

# Dependency policy: user mode never calls apt; system mode uses only the whitelist.
APT_LOG="${TMP_DIR}/apt.log"
(
  source "${ROOT_DIR}/install.sh"
  CONTROLLER_PYTHON=/bin/false
  missing_core_commands | grep -Fx python3-venv >/dev/null
) || fail "缺少 ensurepip 时未识别 python3-venv 依赖"
if (
  source "${ROOT_DIR}/install.sh"
  INSTALL_MODE=user
  missing_core_commands() { echo git; }
  run_apt_get() { echo "$*" >>"${APT_LOG}"; }
  ensure_dependencies
) >/dev/null 2>&1; then
  fail "普通用户缺少依赖时未失败"
fi
[[ ! -e "${APT_LOG}" ]] || fail "普通用户模式调用了 apt"

(
  source "${ROOT_DIR}/install.sh"
  INSTALL_MODE=system
  marker="${TMP_DIR}/deps-installed"
  missing_core_commands() {
    [[ -e "${marker}" ]] || echo git
    return 0
  }
  apt_get_available() { return 0; }
  run_apt_get() {
    echo "$*" >>"${APT_LOG}"
    if [[ "${1:-}" == install ]]; then
      : >"${marker}"
    fi
    return 0
  }
  ensure_dependencies
)
grep -Fx 'update' "${APT_LOG}" >/dev/null
grep -Fx 'install -y python3 python3-venv git curl ca-certificates openssl sshpass' "${APT_LOG}" >/dev/null

# Platform checks run before any apt/runtime/system installation. WSL1 and
# unsupported Linux distributions cannot be mistaken for supported WSL2.
assert_platform() (
  local test_os="$1" test_arch="$2" test_id="$3" test_version="$4" test_kernel="$5"
  source "${ROOT_DIR}/install.sh"
  uname() {
    case "$1" in
      -s) printf '%s\n' "${test_os}" ;;
      -m) printf '%s\n' "${test_arch}" ;;
      *) return 1 ;;
    esac
  }
  read_controller_os_release() { printf '%s %s\n' "${test_id}" "${test_version}"; }
  controller_kernel_release() { printf '%s\n' "${test_kernel}"; }
  check_controller_platform
)
assert_platform Linux x86_64 ubuntu 24.04 6.8.0-generic || fail "Ubuntu 24.04 被错误拒绝"
assert_platform Linux aarch64 ubuntu 24.04 5.15-microsoft-standard-WSL2 || \
  fail "WSL2 Ubuntu 24.04 被错误拒绝"
assert_platform Darwin arm64 ignored ignored ignored || fail "macOS arm64 被错误拒绝"
for platform in \
  'Linux x86_64 ubuntu 22.04 6.8.0-generic' \
  'Linux x86_64 debian 24.04 6.8.0-generic' \
  'Linux ppc64le ubuntu 24.04 6.8.0-generic' \
  'Linux x86_64 ubuntu 24.04 4.4-microsoft'; do
  # Deliberately split the fixed five-field test tuple.
  # shellcheck disable=SC2086
  if assert_platform ${platform} >/dev/null 2>&1; then
    fail "不支持的平台未被拒绝：${platform}"
  fi
done
GUARD_MARKER="${TMP_DIR}/platform-guard-was-bypassed"
if (
  source "${ROOT_DIR}/install.sh"
  check_controller_platform() { return 1; }
  check_controller_python() { : >"${GUARD_MARKER}"; }
  ensure_dependencies() { : >"${GUARD_MARKER}"; }
  main --user --no-run
) >/dev/null 2>&1; then
  fail "平台检查失败后安装器仍继续执行"
fi
[[ ! -e "${GUARD_MARKER}" ]] || fail "平台检查未在依赖安装前运行"

# Unit tests for calculate_sha256 (sha256sum and shasum fallback branches).
SHA_TEST_FILE="${TMP_DIR}/sha256_sample.txt"
printf 'test payload' >"${SHA_TEST_FILE}"
EXPECTED_HASH="813ca5285c28ccee5cab8b10ebda9c908fd6d78ed9dc94cc65ea6cb67a7f13ae"

(
  source "${ROOT_DIR}/install.sh"
  res="$(calculate_sha256 "${SHA_TEST_FILE}")"
  [[ "${res}" == "${EXPECTED_HASH}" ]]
) || fail "calculate_sha256 默认路径计算失败"

MOCK_SHA256SUM_DIR="${TMP_DIR}/mock-sha256sum"
mkdir -p "${MOCK_SHA256SUM_DIR}"
cat >"${MOCK_SHA256SUM_DIR}/sha256sum" <<'EOF'
#!/usr/bin/env bash
python3 - "$1" <<'PY'
import hashlib
import sys

with open(sys.argv[1], "rb") as source:
    print(f"{hashlib.file_digest(source, 'sha256').hexdigest()}  {sys.argv[1]}")
PY
EOF
chmod +x "${MOCK_SHA256SUM_DIR}/sha256sum"

(
  source "${ROOT_DIR}/install.sh"
  PATH="${MOCK_SHA256SUM_DIR}:${PATH}"
  res="$(calculate_sha256 "${SHA_TEST_FILE}")"
  [[ "${res}" == "${EXPECTED_HASH}" ]]
) || fail "calculate_sha256 sha256sum 分支计算失败"

MOCK_SHASUM_DIR="${TMP_DIR}/mock-shasum"
mkdir -p "${MOCK_SHASUM_DIR}"
cat >"${MOCK_SHASUM_DIR}/shasum" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "-a" && "${2:-}" == "256" ]] || exit 1
python3 - "$3" <<'PY'
import hashlib
import sys

with open(sys.argv[1], "rb") as source:
    print(f"{hashlib.file_digest(source, 'sha256').hexdigest()}  {sys.argv[1]}")
PY
EOF
chmod +x "${MOCK_SHASUM_DIR}/shasum"

NO_SHA256SUM_DIR="${TMP_DIR}/no-sha256sum-bin"
mkdir -p "${NO_SHA256SUM_DIR}"
ln -s "$(type -P awk)" "${NO_SHA256SUM_DIR}/awk"
ln -s "$(type -P bash)" "${NO_SHA256SUM_DIR}/bash"
ln -s "$(type -P python3)" "${NO_SHA256SUM_DIR}/python3"
ln -s "${MOCK_SHASUM_DIR}/shasum" "${NO_SHA256SUM_DIR}/shasum"

(
  source "${ROOT_DIR}/install.sh"
  PATH="${NO_SHA256SUM_DIR}"
  res="$(calculate_sha256 "${SHA_TEST_FILE}")"
  [[ "${res}" == "${EXPECTED_HASH}" ]]
) || fail "calculate_sha256 shasum 回退分支计算失败"

# Unit test for effective_uid function in install.sh
(
  source "${ROOT_DIR}/install.sh"
  [[ "$(effective_uid)" == "${EUID}" ]] || fail "effective_uid 返回值与 EUID 不一致"
)

# Shared-root lock contention and signals must preserve the installed state.
LOCK_BASE="${LOCK_HOME}/.local/share/devops-toolkit"
LOCK_HOLDER="${TMP_DIR}/lock-holder.sh"
LOCK_READY_ONE="${TMP_DIR}/lock-ready-one"
LOCK_READY_TWO="${TMP_DIR}/lock-ready-two"
cat >"${LOCK_HOLDER}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$1"
INSTALL_MODE=user
trap cleanup EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 131' QUIT
acquire_install_lock --user --no-run
: >"$2"
sleep 60 &
wait "$!" || true
EOF
chmod +x "${LOCK_HOLDER}"
STATE_BEFORE_LOCK="$(install_state_fingerprint "${LOCK_BASE}")"
env HOME="${LOCK_HOME}" DEVOPS_TOOLKIT_INSTALL_BASE="${LOCK_BASE}" \
  "${LOCK_HOLDER}" "${ROOT_DIR}/install.sh" "${LOCK_READY_ONE}" \
  >"${TMP_DIR}/lock-holder-one.log" 2>&1 &
LOCK_PID_ONE=$!
deadline=$((SECONDS + 10))
while [[ ! -e "${LOCK_READY_ONE}" && "${SECONDS}" -lt "${deadline}" ]]; do
  sleep 0.05
done
[[ -e "${LOCK_READY_ONE}" ]] || {
  kill -KILL "${LOCK_PID_ONE}" 2>/dev/null || true
  fail "安装锁持有进程未启动"
}
if (
  source "${ROOT_DIR}/install.sh"
  INSTALL_MODE=user
  acquire_install_lock --user --no-run
) >"${TMP_DIR}/lock-competitor.out" 2>"${TMP_DIR}/lock-competitor.err"; then
  fail "竞争的安装操作没有互斥失败"
fi
grep -F '不会自动删除未知锁' "${TMP_DIR}/lock-competitor.err" >/dev/null || \
  fail "锁竞争错误缺少人工恢复提示"
kill -TERM "${LOCK_PID_ONE}"
LOCK_STATUS_ONE=0
wait "${LOCK_PID_ONE}" || LOCK_STATUS_ONE=$?
[[ "${LOCK_STATUS_ONE}" -ne 0 ]] || fail "收到 TERM 的锁持有进程异常成功退出"
[[ ! -e "${LOCK_BASE}/.install.lock" ]] || fail "TERM 后未释放安装锁"
[[ "$(install_state_fingerprint "${LOCK_BASE}")" == "${STATE_BEFORE_LOCK}" ]] || \
  fail "锁竞争或 TERM 改变了 release/runtime/current"

env HOME="${LOCK_HOME}" DEVOPS_TOOLKIT_INSTALL_BASE="${LOCK_BASE}" \
  "${LOCK_HOLDER}" "${ROOT_DIR}/install.sh" "${LOCK_READY_TWO}" \
  >"${TMP_DIR}/lock-holder-two.log" 2>&1 &
LOCK_PID_TWO=$!
deadline=$((SECONDS + 10))
while [[ ! -e "${LOCK_READY_TWO}" && "${SECONDS}" -lt "${deadline}" ]]; do
  sleep 0.05
done
[[ -e "${LOCK_READY_TWO}" ]] || {
  kill -KILL "${LOCK_PID_TWO}" 2>/dev/null || true
  fail "SIGKILL 测试的锁持有进程未启动"
}
kill -KILL "${LOCK_PID_TWO}"
wait "${LOCK_PID_TWO}" 2>/dev/null || true
[[ -d "${LOCK_BASE}/.install.lock" ]] || fail "SIGKILL 后 stale lock 被静默删除"
[[ -f "${LOCK_BASE}/.install.lock/owner" ]] || \
  fail "SIGKILL 遗留锁缺少 owner 文件"
STALE_OWNER_HAS_PID=false
while IFS= read -r owner_line; do
  if [[ "${owner_line}" == pid=* ]]; then
    STALE_OWNER_HAS_PID=true
    break
  fi
done <"${LOCK_BASE}/.install.lock/owner"
[[ "${STALE_OWNER_HAS_PID}" == true ]] || \
  fail "SIGKILL 遗留锁缺少 PID 记录"
(
  source "${ROOT_DIR}/install.sh"
  INSTALL_MODE=user
  acquire_install_lock --user --no-run
) >"${TMP_DIR}/stale-lock.out" 2>"${TMP_DIR}/stale-lock.err" && \
  fail "stale lock 被自动接管"
grep -F '不会自动删除未知锁' "${TMP_DIR}/stale-lock.err" >/dev/null || \
  fail "stale lock 错误缺少人工恢复提示"
[[ "$(install_state_fingerprint "${LOCK_BASE}")" == "${STATE_BEFORE_LOCK}" ]] || \
  fail "SIGKILL 或 stale lock 检查改变了已安装状态"
rm -rf "${LOCK_BASE}/.install.lock"

# TERM after release staging begins removes only this process's stage and marker.
RELEASE_SIGNAL="${TMP_DIR}/release-signal"
make_release v0.9.0 "${RELEASE_SIGNAL}"
STAGE_SIGNAL_TEMP="${TMP_DIR}/stage-signal-temp"
STAGE_SIGNAL_READY="${TMP_DIR}/stage-signal-ready"
mkdir -p "${STAGE_SIGNAL_TEMP}/extracted"
cp -R "${TMP_DIR}/stage-v0.9.0/devops-toolkit" \
  "${STAGE_SIGNAL_TEMP}/extracted/devops-toolkit"
printf '%064d\n' 1 >"${STAGE_SIGNAL_TEMP}/verified.sha256"
STAGE_SIGNAL_WRAPPER="${TMP_DIR}/stage-signal.sh"
cat >"${STAGE_SIGNAL_WRAPPER}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$1"
INSTALL_MODE=user
TEMP_DIR="$2"
CONTROLLER_PYTHON="$3"
trap cleanup EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 131' QUIT
acquire_install_lock --user --no-run
SIGNAL_READY="$4"
cp() {
  : >"${SIGNAL_READY}"
  kill -TERM "$$"
}
install_release "$5"
EOF
chmod +x "${STAGE_SIGNAL_WRAPPER}"
CURRENT_BEFORE_STAGE_SIGNAL="$(readlink "${LOCK_BASE}/current")"
STAGE_SIGNAL_STATUS=0
env HOME="${LOCK_HOME}" DEVOPS_TOOLKIT_INSTALL_BASE="${LOCK_BASE}" \
  "${STAGE_SIGNAL_WRAPPER}" \
  "${ROOT_DIR}/install.sh" "${STAGE_SIGNAL_TEMP}" "$(type -P python3)" \
  "${STAGE_SIGNAL_READY}" v0.9.0 \
  >"${TMP_DIR}/stage-signal.log" 2>&1 || STAGE_SIGNAL_STATUS=$?
[[ "${STAGE_SIGNAL_STATUS}" -ne 0 ]] || fail "stage 阶段 TERM 没有中断安装"
[[ -e "${STAGE_SIGNAL_READY}" ]] || fail "测试没有进入 release staging 的复制阶段"
[[ "$(readlink "${LOCK_BASE}/current")" == "${CURRENT_BEFORE_STAGE_SIGNAL}" ]] || \
  fail "stage 阶段 TERM 改变了 current"
[[ ! -e "${LOCK_BASE}/.install.lock" ]] || fail "stage 阶段 TERM 后未释放锁"
[[ -z "$(find "${LOCK_BASE}/releases" -maxdepth 1 \
  \( -name '.install-*' -o -name '.install-*.owner' \) -print -quit)" ]] || \
  fail "stage 阶段 TERM 遗留了本轮 stage 或 owner 标记"

# The pip security pin is exact and must not drift to a movable source.
grep -Fx 'readonly RUNTIME_PIP_VERSION="26.3"' "${ROOT_DIR}/install.sh" >/dev/null
grep -Fx 'readonly RUNTIME_PIP_WHEEL_URL="https://files.pythonhosted.org/packages/07/25/ee8c38ae72d66b844ce8eb9711ba905dba21ca1a8a0c960057c41cd23337/pip-26.3-py3-none-any.whl"' \
  "${ROOT_DIR}/install.sh" >/dev/null
grep -Fx 'readonly RUNTIME_PIP_WHEEL_SHA256="f3b60b20ffaadd4415ed7957212a38ac63fa4c5fa375bd0f4a797777940fad13"' \
  "${ROOT_DIR}/install.sh" >/dev/null

# pip bootstrap and ansible installation receive an explicit, clean environment.
PIP_ENV_FILE="${TMP_DIR}/pip-environment.txt"
env \
  PIP_CONFIG_FILE=/untrusted/pip.conf \
  PIP_TARGET=/untrusted/target \
  PIP_PREFIX=/untrusted/prefix \
  PYTHONPATH=/untrusted/python \
  HTTPS_PROXY=http://127.0.0.1:9 \
  NO_PROXY=localhost \
  bash -c "
    source \"\$1\"
    INSTALL_MODE=user
    TEMP_DIR=\"\$2\"
    runtime_pip_environment /usr/bin/env
  " _ "${ROOT_DIR}/install.sh" "${TMP_DIR}/pip-environment" >"${PIP_ENV_FILE}"
grep -Fx 'PIP_CONFIG_FILE=/dev/null' "${PIP_ENV_FILE}" >/dev/null || \
  fail "pip 环境没有禁用外部 pip 配置"
grep -Fx 'HTTPS_PROXY=http://127.0.0.1:9' "${PIP_ENV_FILE}" >/dev/null || \
  fail "pip 环境没有保留必要代理"
grep -Fx 'NO_PROXY=localhost' "${PIP_ENV_FILE}" >/dev/null || \
  fail "pip 环境没有保留 no_proxy"
if grep -Eq '^(PIP_TARGET|PIP_PREFIX|PYTHONPATH)=' "${PIP_ENV_FILE}"; then
  fail "pip 环境继承了重定向或 Python 加载变量"
fi

# Build a real venv at the final runtime path, then execute real ansible console
# entries whose shebangs point at that final path. No network is used.
SOURCE_PYTHON="$(type -P python3)"
SOURCE_SITE="$(python3 -c \
  'from pathlib import Path; import ansible; print(Path(ansible.__file__).resolve().parent.parent)')"
SOURCE_PIP_VERSION="$(python3 -c \
  'import importlib.metadata; print(importlib.metadata.version("pip"))')"
RUNTIME_TEST_HOME="${TMP_DIR}/runtime-test-home"
RUNTIME_TEST_TEMP="${TMP_DIR}/runtime-test-temp"
mkdir -p "${RUNTIME_TEST_HOME}" "${RUNTIME_TEST_TEMP}"
RUNTIME_INSTALL_COUNT="${TMP_DIR}/runtime-install-count"
RUNTIME_PIP_EXECUTED="${TMP_DIR}/runtime-pip-executed"
cat >"${TMP_DIR}/runtime-test.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$1"
INSTALL_MODE=user
TEMP_DIR="$2"
CONTROLLER_PYTHON="$3"
prepare_runtime_pip_wheel() {
  RUNTIME_PIP_WHEEL_PATH="/fixture/pip-26.3-py3-none-any.whl"
}
bootstrap_runtime_pip() {
  [[ "$1" == "$(managed_runtime_dir)" ]]
}
install_runtime_packages() {
  local runtime_dir="$1"
  printf 'called\n' >>"${RUNTIME_TEST_INSTALL_COUNT}"
  python3 - "$runtime_dir" "${RUNTIME_TEST_SOURCE_SITE}" \
    "${RUNTIME_TEST_PIP_MARKER}" <<'PY'
import json
import os
import shutil
import sys
from pathlib import Path

runtime = Path(sys.argv[1])
source_site = Path(sys.argv[2])
pip_marker = sys.argv[3]
target_site = next((runtime / "lib").glob("python*/site-packages"))
shutil.copytree(source_site, target_site, dirs_exist_ok=True)
for metadata in list(target_site.glob("pip-*.dist-info")):
    metadata.rename(target_site / "pip-26.3.dist-info")
metadata = target_site / "pip-26.3.dist-info" / "METADATA"
lines = metadata.read_text(encoding="utf-8").splitlines()
metadata.write_text(
    "\n".join(
        "Version: 26.3" if line.startswith("Version: ") else line
        for line in lines
    )
    + "\n",
    encoding="utf-8",
)

def entry(name: str, module: str) -> None:
    path = runtime / "bin" / name
    path.write_text(
        f"#!{runtime}/bin/python\n"
        "import sys\n"
        f"from {module} import main\n"
        "if __name__ == '__main__':\n"
        f"    sys.argv[0] = sys.argv[0].removesuffix('.exe')\n"
        "    main()\n",
        encoding="utf-8",
    )
    path.chmod(0o755)

entry("ansible-playbook", "ansible.cli.playbook")
entry("ansible-galaxy", "ansible.cli.galaxy")
pip = runtime / "bin" / "pip"
pip.write_text(
    "#!/bin/sh\n"
    f"printf '%s\\n' executed > {json.dumps(pip_marker)}\n"
    "exit 42\n",
    encoding="utf-8",
)
pip.chmod(0o755)
PY
}
ensure_managed_runtime
ensure_managed_runtime
EOF
chmod +x "${TMP_DIR}/runtime-test.sh"
RUNTIME_TEST_INSTALL_COUNT="${RUNTIME_INSTALL_COUNT}" \
  RUNTIME_TEST_SOURCE_SITE="${SOURCE_SITE}" \
  RUNTIME_TEST_PIP_MARKER="${RUNTIME_PIP_EXECUTED}" \
  HOME="${RUNTIME_TEST_HOME}" "${TMP_DIR}/runtime-test.sh" \
  "${ROOT_DIR}/install.sh" "${RUNTIME_TEST_TEMP}" "${SOURCE_PYTHON}" \
  >"${TMP_DIR}/runtime-test.log"
RUNTIME_TEST_DIR="${RUNTIME_TEST_HOME}/.local/share/devops-toolkit/runtime/ansible-core-2.21.4"
[[ "$(wc -l <"${RUNTIME_INSTALL_COUNT}" | tr -d ' ')" == "1" ]] || \
  fail "完整 runtime 的重复 ensure 重建了包或重复安装"
[[ ! -e "${RUNTIME_TEST_DIR}/.install-runtime-owner" ]] || \
  fail "成功 runtime 残留本轮 owner 标记"
[[ ! -e "${RUNTIME_PIP_EXECUTED}" ]] || \
  fail "pip 版本检查执行了旧 pip 模块或入口"
[[ "$(head -n 1 "${RUNTIME_TEST_DIR}/bin/ansible-playbook")" == \
  "#!${RUNTIME_TEST_DIR}/bin/python" ]] || fail "ansible-playbook shebang 未指向最终 runtime"
[[ "$(head -n 1 "${RUNTIME_TEST_DIR}/bin/ansible-galaxy")" == \
  "#!${RUNTIME_TEST_DIR}/bin/python" ]] || fail "ansible-galaxy shebang 未指向最终 runtime"
HOME="${RUNTIME_TEST_HOME}" ANSIBLE_LOCAL_TEMP="${RUNTIME_TEST_TEMP}" \
  "${RUNTIME_TEST_DIR}/bin/ansible-playbook" --version | grep -F '[core 2.21.4]' >/dev/null
HOME="${RUNTIME_TEST_HOME}" ANSIBLE_LOCAL_TEMP="${RUNTIME_TEST_TEMP}" \
  "${RUNTIME_TEST_DIR}/bin/ansible-galaxy" --version | grep -F '[core 2.21.4]' >/dev/null

# Upgrading pip in an existing system runtime must retain the shared
# read/traverse convention without adding group or other write permission.
SYSTEM_RUNTIME_TEST_UMASK="$(umask)"
umask 0022
SYSTEM_RUNTIME_TEST_HOME="${TMP_DIR}/system-runtime-test-home"
SYSTEM_RUNTIME_TEST_TEMP="${TMP_DIR}/system-runtime-test-temp"
mkdir -p "${SYSTEM_RUNTIME_TEST_HOME}" "${SYSTEM_RUNTIME_TEST_TEMP}"
cat >"${TMP_DIR}/system-runtime-permission-test.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
source "$1"
INSTALL_MODE=system
TEMP_DIR="$2"
CONTROLLER_PYTHON="$3"
RUNTIME_DIR="$(managed_runtime_dir)"
PIP_UPGRADED="${TEMP_DIR}/pip-upgraded"
VALIDATE_COUNT=0

managed_runtime_valid() {
  return 0
}

managed_runtime_pip_valid() {
  [[ -f "${PIP_UPGRADED}" ]]
}

prepare_runtime_pip_wheel() {
  RUNTIME_PIP_WHEEL_PATH="/fixture/pip-26.3-py3-none-any.whl"
}

bootstrap_runtime_pip() {
  local runtime_dir="$1"
  mkdir -p "${runtime_dir}/lib/python-venv/site-packages/new-pip"
  umask 077
  printf 'pip\n' >"${runtime_dir}/lib/python-venv/site-packages/new-pip/__init__.py"
  printf '#!/bin/sh\nexit 0\n' >"${runtime_dir}/bin/new-pip-helper"
  chmod 0700 "${runtime_dir}/lib/python-venv/site-packages/new-pip"
  chmod 0600 \
    "${runtime_dir}/lib/python-venv/site-packages/new-pip/__init__.py" \
    "${runtime_dir}/bin/new-pip-helper"
  : >"${PIP_UPGRADED}"
}

validate_system_install_paths() {
  VALIDATE_COUNT=$((VALIDATE_COUNT + 1))
  if [[ ! -f "${PIP_UPGRADED}" ]]; then
    return 0
  fi
  "${CONTROLLER_PYTHON}" -I - "${RUNTIME_DIR}" <<'PY'
import os
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1])
for path in (root, *root.rglob("*")):
    info = path.lstat()
    mode = stat.S_IMODE(info.st_mode)
    if mode & 0o022:
        raise SystemExit(f"unexpected non-root write permission: {path} {mode:04o}")
    if stat.S_ISDIR(info.st_mode) and mode & 0o005 != 0o005:
        raise SystemExit(f"runtime directory is not user readable/traversable: {path}")
    if stat.S_ISREG(info.st_mode) and mode & 0o004 == 0:
        raise SystemExit(f"runtime file is not user readable: {path}")
PY
}

ensure_managed_runtime
[[ "${VALIDATE_COUNT}" -ge 2 ]]
EOF
chmod +x "${TMP_DIR}/system-runtime-permission-test.sh"
SYSTEM_RUNTIME_DIR="${SYSTEM_RUNTIME_TEST_HOME}/.local/share/devops-toolkit/runtime/ansible-core-2.21.4"
mkdir -p "${SYSTEM_RUNTIME_DIR}/bin"
printf '#!/bin/sh\nexit 0\n' >"${SYSTEM_RUNTIME_DIR}/bin/python"
chmod 0755 "${SYSTEM_RUNTIME_DIR}/bin/python"
HOME="${SYSTEM_RUNTIME_TEST_HOME}" \
  DEVOPS_TOOLKIT_INSTALL_BASE="${SYSTEM_RUNTIME_TEST_HOME}/.local/share/devops-toolkit" \
  "${TMP_DIR}/system-runtime-permission-test.sh" \
  "${ROOT_DIR}/install.sh" "${SYSTEM_RUNTIME_TEST_TEMP}" "${SOURCE_PYTHON}" \
  >"${TMP_DIR}/system-runtime-permission-test.log"
python3 - "${SYSTEM_RUNTIME_DIR}" <<'PY'
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1])
for path in (root, *root.rglob("*")):
    mode = stat.S_IMODE(path.lstat().st_mode)
    assert not mode & 0o022, f"non-root write permission remains: {path}"
    if path.is_dir():
        assert mode & 0o005 == 0o005, f"directory not user-readable/traversable: {path}"
    elif path.is_file():
        assert mode & 0o004 == 0o004, f"file not user-readable: {path}"
PY
umask "${SYSTEM_RUNTIME_TEST_UMASK}"

# Exercise the wheel-runpy self-install mechanism with a locally built universal
# pip wheel. This proves final-path venv bootstrap works without using old pip.
PIP_MECHANISM_RUNTIME="${TMP_DIR}/pip-mechanism-runtime"
"${SOURCE_PYTHON}" -I -B -m venv --without-pip "${PIP_MECHANISM_RUNTIME}"
PIP_MECHANISM_WHEEL="${TMP_DIR}/pip-${SOURCE_PIP_VERSION}-py3-none-any.whl"
python3 - "${SOURCE_SITE}" "${PIP_MECHANISM_WHEEL}" "${SOURCE_PIP_VERSION}" <<'PY'
import sys
import zipfile
from pathlib import Path

site = Path(sys.argv[1])
wheel = Path(sys.argv[2])
version = sys.argv[3]
dist_info = site / f"pip-{version}.dist-info"
assert (site / "pip").is_dir()
assert dist_info.is_dir()
with zipfile.ZipFile(wheel, "w", compression=zipfile.ZIP_DEFLATED) as archive:
    for root in (site / "pip", dist_info):
        for path in sorted(root.rglob("*")):
            if path.is_file():
                archive.write(path, path.relative_to(site).as_posix())
PY
(
  source "${ROOT_DIR}/install.sh"
  INSTALL_MODE=user
  TEMP_DIR="${TMP_DIR}/pip-mechanism-temp"
  runtime_pip_environment "${PIP_MECHANISM_RUNTIME}/bin/python" \
    -I -B - "${PIP_MECHANISM_WHEEL}" <<'PY'
import runpy
import sys

wheel = sys.argv[1]
sys.path.insert(0, wheel)
sys.argv = [
    "pip",
    "--isolated",
    "install",
    "--no-index",
    "--no-deps",
    "--no-cache-dir",
    "--disable-pip-version-check",
    "--force-reinstall",
    wheel,
]
runpy.run_module("pip.__main__", run_name="__main__", alter_sys=True)
PY
)
[[ "$("${PIP_MECHANISM_RUNTIME}/bin/python" -I -B -c \
  'import importlib.metadata; print(importlib.metadata.version("pip"))')" == \
  "${SOURCE_PIP_VERSION}" ]] || fail "从已校验 wheel 自安装 pip 后版本不一致"

"${ROOT_DIR}/install.sh" --help >/dev/null
echo "安装器测试通过。"
