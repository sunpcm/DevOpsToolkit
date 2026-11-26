#!/usr/bin/env bash
set -euo pipefail

readonly REPOSITORY="sunpcm/DevOpsToolkit"
readonly ARCHIVE_NAME="devops-toolkit.tar.gz"
readonly CHECKSUM_NAME="${ARCHIVE_NAME}.sha256"
readonly BUNDLE_NAME="${ARCHIVE_NAME}.sigstore.json"
readonly COSIGN_VERSION="v3.1.1"
readonly ANSIBLE_CORE_VERSION="2.21.4"
readonly ANSIBLE_CORE_PIP_SPEC="ansible-core==${ANSIBLE_CORE_VERSION}"
readonly RUNTIME_PIP_VERSION="26.3"
readonly RUNTIME_PIP_WHEEL_URL="https://files.pythonhosted.org/packages/07/25/ee8c38ae72d66b844ce8eb9711ba905dba21ca1a8a0c960057c41cd23337/pip-26.3-py3-none-any.whl"
readonly RUNTIME_PIP_WHEEL_SHA256="f3b60b20ffaadd4415ed7957212a38ac63fa4c5fa375bd0f4a797777940fad13"
readonly MAX_DOWNLOAD_BYTES=$((512 * 1024 * 1024))
readonly MAX_EXTRACT_BYTES=$((1024 * 1024 * 1024))
readonly MAX_ARCHIVE_MEMBERS=20000
readonly LIFECYCLE_PROTOCOL="1"

INSTALL_MODE=""
REQUESTED_VERSION="${DEVOPS_TOOLKIT_VERSION:-}"
RUN_AFTER_INSTALL=true
TEMP_DIR=""
CONTROLLER_PYTHON=""
INSTALL_LOCK_OWNED=false
INSTALL_LOCK_TOKEN=""
RUNTIME_CREATED_DIR=""
RUNTIME_PIP_WHEEL_PATH=""
RELEASE_STAGING_DIR=""
RELEASE_STAGING_MARKER=""
INSTALLED_LAUNCHER=""

usage() {
  cat <<'EOF'
DevOpsToolkit 安装器

用法：
  install.sh [--version v0.1.0] [--no-run] [--user|--system]

选项：
  --version VERSION    安装指定 GitHub Release tag。
  --no-run             只安装，不启动交互向导。
  --user               安装到 ~/.local，不提权。
  --system             安装到 /opt 与 /usr/local/bin，需要 root。
  --capabilities-json  输出机器可读能力，不修改系统。
  -h, --help           显示帮助。

环境变量：
  DEVOPS_TOOLKIT_VERSION        等价于 --version。
  DEVOPS_TOOLKIT_DOWNLOAD_BASE  覆盖 Release 资产目录（镜像/测试）；签名仍强制验证。
  DEVOPS_TOOLKIT_COSIGN_BASE    覆盖固定 Cosign 资产目录（镜像）。
  DEVOPS_TOOLKIT_SYSTEM_PYTHON  系统模式的绝对可信 Python 路径。

安全边界：
  同一安装根用原子目录锁串行化。安装器不会调用 sudo，不会自动删除未知 release、
  runtime、current 或用户数据；失败时 current 保持原版本。SIGKILL 无法执行清理，
  此时会留下带 PID/token 的锁，需人工核实进程已退出后按错误提示恢复。
EOF
}

fail() {
  printf '错误：%s\n' "$*" >&2
  exit 1
}

info() {
  printf '==> %s\n' "$*"
}

effective_uid() {
  printf '%s\n' "${EUID}"
}

cleanup() {
  local status
  status=$?
  if [[ -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]]; then
    rm -rf "${TEMP_DIR}"
  fi
  if [[ -n "${RUNTIME_CREATED_DIR}" && -d "${RUNTIME_CREATED_DIR}" && \
        ! -L "${RUNTIME_CREATED_DIR}" ]]; then
    local runtime_owner="${RUNTIME_CREATED_DIR}/.install-runtime-owner"
    local runtime_token=""
    if [[ -f "${runtime_owner}" && ! -L "${runtime_owner}" ]]; then
      runtime_token="$(sed -n 's/^token=//p' "${runtime_owner}" | head -n 1)"
    fi
    if [[ "${runtime_token}" == "${INSTALL_LOCK_TOKEN}" ]]; then
      rm -rf "${RUNTIME_CREATED_DIR}"
    fi
  fi
  if [[ -n "${RELEASE_STAGING_MARKER}" && -f "${RELEASE_STAGING_MARKER}" && \
        ! -L "${RELEASE_STAGING_MARKER}" ]]; then
    local stage_token=""
    stage_token="$(sed -n 's/^token=//p' "${RELEASE_STAGING_MARKER}" | head -n 1)"
    if [[ "${stage_token}" == "${INSTALL_LOCK_TOKEN}" && \
          "${RELEASE_STAGING_DIR}" == "$(toolkit_base_dir)/releases"/.install-* && \
          -d "${RELEASE_STAGING_DIR}" && ! -L "${RELEASE_STAGING_DIR}" ]]; then
      rm -rf "${RELEASE_STAGING_DIR}"
    fi
    rm -f "${RELEASE_STAGING_MARKER}"
  fi
  if [[ "${INSTALL_LOCK_OWNED}" == true ]]; then
    local lock_dir owner_file current_token
    lock_dir="$(toolkit_base_dir)/.install.lock"
    owner_file="${lock_dir}/owner"
    if [[ -f "${owner_file}" && ! -L "${owner_file}" ]]; then
      current_token="$(sed -n 's/^token=//p' "${owner_file}" | head -n 1)"
      if [[ "${current_token}" == "${INSTALL_LOCK_TOKEN}" ]]; then
        rm -f "${owner_file}"
        rmdir "${lock_dir}" 2>/dev/null || \
          printf '警告：无法移除安装锁目录 %s，请人工检查。\n' "${lock_dir}" >&2
      fi
    fi
    INSTALL_LOCK_OWNED=false
  fi
  return "${status}"
}

on_signal() {
  local status="$1"
  exit "${status}"
}

parse_args() {
  if [[ "${1:-}" == "--capabilities-json" && $# -eq 1 ]]; then
    printf '{"schema":1,"component":"installer","version":null,"ansible_core":"%s","installation_modes":["user","system"],"controller":{"macos":{"architectures":["arm64","x86_64"],"python":"3.12-3.14"},"ubuntu":{"versions":["24.04"],"architectures":["aarch64","x86_64"],"python":"3.12-3.14"}},"verification":["sha256","sigstore-identity"]}\n' "${ANSIBLE_CORE_VERSION}"
    exit 0
  fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --version)
        [[ $# -ge 2 ]] || fail "--version 需要版本号。"
        REQUESTED_VERSION="$2"
        shift 2
        ;;
      --no-run)
        RUN_AFTER_INSTALL=false
        shift
        ;;
      --user|--system)
        local requested_mode="${1#--}"
        if [[ -n "${INSTALL_MODE}" && "${INSTALL_MODE}" != "${requested_mode}" ]]; then
          fail "--user 与 --system 不能同时使用。"
        fi
        INSTALL_MODE="${requested_mode}"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --capabilities-json)
        fail "--capabilities-json 不能与安装参数组合。"
        ;;
      *)
        fail "未知参数：$1"
        ;;
    esac
  done

  if [[ -n "${REQUESTED_VERSION}" && ! "${REQUESTED_VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([._+-][A-Za-z0-9.-]+)?$ ]]; then
    fail "版本格式无效：${REQUESTED_VERSION}，应类似 v0.1.0。"
  fi

  if [[ -z "${INSTALL_MODE}" ]]; then
    if [[ "$(effective_uid)" -eq 0 ]]; then
      INSTALL_MODE="system"
    else
      INSTALL_MODE="user"
    fi
  fi
  if [[ "${INSTALL_MODE}" == "system" && "$(effective_uid)" -ne 0 ]]; then
    fail "--system 需要 root；请使用 sudo 或改用 --user。"
  fi
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    # Do not let a sudo-inherited, user-writable PATH supply root-run commands.
    PATH="/usr/bin:/bin:/usr/sbin:/sbin"
    HOME="/root"
    TMPDIR="/tmp"
    unset BASH_ENV CDPATH ENV GIT_CONFIG_COUNT GIT_CONFIG_GLOBAL \
      GIT_CONFIG_NOSYSTEM GIT_CONFIG_PARAMETERS GIT_CONFIG_SYSTEM \
      PIP_CONFIG_FILE PIP_DISABLE_PIP_VERSION_CHECK PIP_EXTRA_INDEX_URL \
      PIP_FIND_LINKS PIP_INDEX_URL PIP_NO_CACHE_DIR PIP_NO_INDEX \
      PIP_PREFIX PIP_TARGET PIP_TRUSTED_HOST PYTHONHOME PYTHONPATH \
      PYTHONSTARTUP PYTHONUSERBASE SSL_CERT_DIR SSL_CERT_FILE \
      XDG_CACHE_HOME XDG_CONFIG_HOME
    export PATH
    export HOME TMPDIR
    export PYTHONNOUSERSITE=1
    export PYTHONSAFEPATH=1
  fi
}

system_python_path_trusted() {
  local candidate="$1" path prefix remaining component suffix link_target unsafe
  local links=0
  [[ "${candidate}" == /* ]] || return 1
  path="${candidate}"
  while :; do
    prefix=""
    remaining="${path#/}"
    while [[ -n "${remaining}" ]]; do
      component="${remaining%%/*}"
      if [[ "${remaining}" == */* ]]; then
        suffix="/${remaining#*/}"
      else
        suffix=""
      fi
      [[ -n "${component}" ]] || return 1
      prefix="${prefix}/${component}"
      [[ -e "${prefix}" || -L "${prefix}" ]] || return 1
      unsafe="$(/usr/bin/find -H "${prefix}" -maxdepth 0 \
        \( ! -uid 0 -o -perm -020 -o -perm -002 \) -print -quit)" || return 1
      [[ -z "${unsafe}" ]] || return 1
      if [[ -L "${prefix}" ]]; then
        ((links += 1))
        ((links <= 32)) || return 1
        link_target="$(/usr/bin/readlink "${prefix}")" || return 1
        if [[ "${link_target}" == /* ]]; then
          path="${link_target}${suffix}"
        else
          path="${prefix%/*}/${link_target}${suffix}"
        fi
        break
      fi
      remaining="${suffix#/}"
    done
    [[ -z "${remaining}" ]] && [[ ! -L "${prefix}" ]] && break
  done
  [[ -f "${path}" && -x "${path}" ]]
}

select_controller_python() {
  local candidate
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    candidate="${DEVOPS_TOOLKIT_SYSTEM_PYTHON:-/usr/bin/python3}"
    system_python_path_trusted "${candidate}" || \
      fail "系统安装需要 root 持有且路径不可由普通用户写入的 Python；请使用 --user 或设置 DEVOPS_TOOLKIT_SYSTEM_PYTHON 为可信的绝对路径。"
  else
    candidate="$(type -P python3)" || fail "缺少 Python 3.12–3.14 控制端运行时。"
  fi
  CONTROLLER_PYTHON="${candidate}"
}

missing_core_commands() {
  local command_name
  for command_name in curl tar git openssl; do
    if ! command -v "${command_name}" >/dev/null 2>&1; then
      printf '%s\n' "${command_name}"
    fi
  done
  [[ -n "${CONTROLLER_PYTHON}" ]] || printf '%s\n' python3
  if [[ -n "${CONTROLLER_PYTHON}" ]] && \
     ! "${CONTROLLER_PYTHON}" -I -c 'import ensurepip' >/dev/null 2>&1; then
    printf '%s\n' python3-venv
  fi
}

run_apt_get() {
  apt-get "$@"
}

apt_get_available() {
  command -v apt-get >/dev/null 2>&1
}

check_controller_python() {
  [[ -n "${CONTROLLER_PYTHON}" ]] || select_controller_python
  "${CONTROLLER_PYTHON}" -I -c 'import sys; sys.exit(0 if (3, 12) <= sys.version_info[:2] <= (3, 14) else 1)' || \
    fail "控制端需要 Python 3.12–3.14；Ubuntu 22.04/Python 3.10 仅支持作为远程受管目标。"
}

read_controller_os_release() {
  local key value os_id="" os_version=""
  [[ -r /etc/os-release ]] || fail "Linux 控制端缺少 /etc/os-release，拒绝安装。"
  while IFS='=' read -r key value; do
    value="${value#\"}"
    value="${value%\"}"
    case "${key}" in
      ID) os_id="${value}" ;;
      VERSION_ID) os_version="${value}" ;;
    esac
  done </etc/os-release
  printf '%s %s\n' "${os_id}" "${os_version}"
}

controller_kernel_release() {
  [[ -r /proc/sys/kernel/osrelease ]] || fail "无法确认 Linux 内核版本，拒绝安装。"
  cat /proc/sys/kernel/osrelease
}

check_controller_platform() {
  local operating_system architecture os_id os_version kernel_release
  operating_system="$(uname -s)"
  architecture="$(uname -m)"
  case "${operating_system}" in
    Darwin)
      [[ "${architecture}" == x86_64 || "${architecture}" == arm64 ]] || \
        fail "macOS 控制端只支持 x86_64 或 arm64。"
      ;;
    Linux)
      read -r os_id os_version < <(read_controller_os_release)
      [[ "${os_id}" == ubuntu && "${os_version}" == 24.04 ]] || \
        fail "Linux 控制端只支持 Ubuntu 24.04；Ubuntu 22.04 仅支持作为远程受管目标。"
      [[ "${architecture}" == x86_64 || "${architecture}" == aarch64 ]] || \
        fail "Ubuntu 控制端只支持 x86_64 或 aarch64。"
      kernel_release="$(controller_kernel_release)"
      if [[ "$(printf '%s' "${kernel_release}" | tr '[:upper:]' '[:lower:]')" == *microsoft* ]]; then
        [[ "$(printf '%s' "${kernel_release}" | tr '[:upper:]' '[:lower:]')" == *microsoft*wsl2* ]] || \
          fail "检测到 WSL1 或无法验证的 WSL 内核；只支持 WSL2。"
      fi
      ;;
    *) fail "不支持的控制端系统：${operating_system}。" ;;
  esac
}

managed_runtime_dir() {
  printf '%s/runtime/ansible-core-%s\n' "$(toolkit_base_dir)" "${ANSIBLE_CORE_VERSION}"
}

managed_ansible_command() {
  printf '%s/bin/%s\n' "$(managed_runtime_dir)" "$1"
}

validate_system_install_paths() {
  [[ "${INSTALL_MODE}" == "system" ]] || return 0
  "${CONTROLLER_PYTHON}" -I - "$(toolkit_base_dir)" <<'PY'
import stat
import sys
from pathlib import Path

base = Path(sys.argv[1])
if not base.is_absolute() or ".." in base.parts:
    raise SystemExit("system install base must be an absolute path without '..'")


def trusted(path: Path, *, allow_link: bool = False) -> None:
    entry = path.lstat()
    if entry.st_uid != 0:
        raise SystemExit(f"untrusted system install path: {path}")
    if stat.S_ISLNK(entry.st_mode):
        # A symlink's own mode is 0777 on Linux and is not a writable target;
        # ownership of the link, its resolved target, and every parent are what
        # matter. The write-bit check below applies only to regular files and
        # directories, so a root-owned venv lib64 -> lib link is accepted while
        # its target and parents are still held to the non-writable rule.
        if not allow_link:
            raise SystemExit(f"symlink in system install path: {path}")
        target = path.resolve(strict=True)
        # An external venv interpreter may be linked, but must itself be in a
        # root-owned, non-writable path. External directory links are refused.
        if target.is_dir() and not target.is_relative_to(base / "runtime"):
            raise SystemExit(f"external directory link in runtime: {path}")
        for parent in reversed(target.parents):
            trusted(parent)
        trusted(target)
    else:
        if entry.st_mode & 0o022:
            raise SystemExit(f"untrusted system install path: {path}")
        if not (stat.S_ISDIR(entry.st_mode) or stat.S_ISREG(entry.st_mode)):
            raise SystemExit(f"unsupported system install entry: {path}")


current = Path("/")
trusted(current)
for part in base.parts[1:]:
    current /= part
    if not current.exists() and not current.is_symlink():
        break
    trusted(current)

for tree in (base / "runtime", base / "tools"):
    if not tree.exists() and not tree.is_symlink():
        continue
    trusted(tree)
    if not tree.is_dir():
        raise SystemExit(f"system install path is not a directory: {tree}")
    for entry in tree.rglob("*"):
        trusted(entry, allow_link=tree.name == "runtime")
PY
}

validate_system_bin_dir() {
  [[ "${INSTALL_MODE}" == "system" ]] || return 0
  "${CONTROLLER_PYTHON}" -I - "$1" <<'PY'
import stat
import sys
from pathlib import Path

bin_dir = Path(sys.argv[1])
if not bin_dir.is_absolute() or ".." in bin_dir.parts:
    raise SystemExit("system launcher directory must be absolute without '..'")

current = Path("/")
for part in bin_dir.parts[1:]:
    current /= part
    try:
        entry = current.lstat()
    except FileNotFoundError:
        break
    except OSError as exc:
        raise SystemExit(f"cannot inspect system launcher path: {current}: {exc}")
    if stat.S_ISLNK(entry.st_mode):
        raise SystemExit(f"system launcher path contains symlink: {current}")
    if entry.st_uid != 0 or entry.st_mode & 0o022:
        raise SystemExit(
            f"system launcher path is not root-owned and non-writable: {current}"
        )
    if not stat.S_ISDIR(entry.st_mode):
        raise SystemExit(f"system launcher path is not a directory: {current}")

if bin_dir.exists() and not bin_dir.is_dir():
    raise SystemExit(f"system launcher directory is not a directory: {bin_dir}")
PY
}

managed_runtime_valid() {
  local runtime_dir="${1:-$(managed_runtime_dir)}" version core_version
  [[ -f "${runtime_dir}/.ready" && -x "${runtime_dir}/bin/ansible-playbook" && \
     -x "${runtime_dir}/bin/ansible-galaxy" && \
     -x "${runtime_dir}/bin/python" ]] || return 1
  [[ "$(cat "${runtime_dir}/.ready")" == "${ANSIBLE_CORE_VERSION}" ]] || return 1
  core_version="$(env \
    -u PYTHONHOME -u PYTHONPATH -u PYTHONSTARTUP -u PYTHONUSERBASE \
    PYTHONNOUSERSITE=1 PYTHONSAFEPATH=1 PYTHONDONTWRITEBYTECODE=1 \
    "${runtime_dir}/bin/python" -I -B -c \
      'import importlib.metadata; print(importlib.metadata.version("ansible-core"))' \
      2>/dev/null)" || return 1
  [[ "${core_version}" == "${ANSIBLE_CORE_VERSION}" ]] || return 1
  for command in ansible-playbook ansible-galaxy; do
    version="$(env \
      -u PYTHONHOME -u PYTHONPATH -u PYTHONSTARTUP -u PYTHONUSERBASE \
      PYTHONNOUSERSITE=1 PYTHONSAFEPATH=1 PYTHONDONTWRITEBYTECODE=1 \
      ANSIBLE_LOCAL_TEMP="${TEMP_DIR:-${TMPDIR:-/tmp}}" \
      "${runtime_dir}/bin/${command}" --version 2>/dev/null | \
      sed -nE '1s/.*\[core ([0-9]+\.[0-9]+\.[0-9]+)\].*/\1/p')"
    [[ "${version}" == "${ANSIBLE_CORE_VERSION}" ]] || return 1
  done
}

managed_runtime_pip_valid() {
  local runtime_dir="${1:-$(managed_runtime_dir)}" pip_version
  [[ -x "${runtime_dir}/bin/python" ]] || return 1
  # Do not execute a distro-seeded or otherwise obsolete pip merely to inspect
  # its version. Metadata lookup cannot honor PIP_TARGET/PIP_PREFIX or cause
  # installation side effects.
  pip_version="$(env \
    -u PYTHONHOME -u PYTHONPATH -u PYTHONSTARTUP -u PYTHONUSERBASE \
    PYTHONNOUSERSITE=1 PYTHONSAFEPATH=1 PYTHONDONTWRITEBYTECODE=1 \
    "${runtime_dir}/bin/python" -I -B -c \
      'import importlib.metadata; print(importlib.metadata.version("pip"))' \
      2>/dev/null)" || return 1
  [[ "${pip_version}" == "${RUNTIME_PIP_VERSION}" ]]
}

prepare_runtime_pip_wheel() {
  local tools_dir cache_tmp cached_wheel actual_sha
  tools_dir="$(toolkit_base_dir)/tools"
  cached_wheel="${tools_dir}/pip-${RUNTIME_PIP_VERSION}-py3-none-any.whl"
  validate_system_install_paths || \
    fail "系统 tools 目录权限不安全，拒绝使用 Pip wheel 缓存。"
  if [[ -f "${cached_wheel}" ]] && \
    [[ "$(calculate_sha256 "${cached_wheel}")" == "${RUNTIME_PIP_WHEEL_SHA256}" ]]; then
    RUNTIME_PIP_WHEEL_PATH="${cached_wheel}"
    info "复用已校验的 Pip ${RUNTIME_PIP_VERSION}"
    return 0
  fi
  info "下载并校验 Pip ${RUNTIME_PIP_VERSION} 官方 wheel"
  curl_download "${RUNTIME_PIP_WHEEL_URL}" "${TEMP_DIR}/pip-${RUNTIME_PIP_VERSION}.whl"
  actual_sha="$(calculate_sha256 "${TEMP_DIR}/pip-${RUNTIME_PIP_VERSION}.whl")"
  [[ "${actual_sha}" == "${RUNTIME_PIP_WHEEL_SHA256}" ]] || \
    fail "Pip ${RUNTIME_PIP_VERSION} wheel SHA256 校验失败，拒绝执行下载内容。"
  mkdir -p "${tools_dir}"
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    chmod 0755 "$(toolkit_base_dir)" "${tools_dir}"
  else
    chmod 0700 "${tools_dir}"
  fi
  cache_tmp="${tools_dir}/.pip-${RUNTIME_PIP_VERSION}-$$"
  cp "${TEMP_DIR}/pip-${RUNTIME_PIP_VERSION}.whl" "${cache_tmp}"
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    chown 0:0 "${cache_tmp}"
    chmod 0644 "${cache_tmp}"
  else
    chmod 0600 "${cache_tmp}"
  fi
  "${CONTROLLER_PYTHON}" -I - "${cache_tmp}" "${cached_wheel}" <<'PY'
import os
import sys

os.replace(sys.argv[1], sys.argv[2])
PY
  validate_system_install_paths || \
    fail "写入 Pip wheel 缓存后系统 tools 目录权限不安全。"
  RUNTIME_PIP_WHEEL_PATH="${cached_wheel}"
}

runtime_pip_environment() {
  local pip_home="${TEMP_DIR:-${TMPDIR:-/tmp}}/pip-environment"
  local runtime_path="/usr/bin:/bin:/usr/sbin:/sbin"
  local -a environment=(
    "HOME=${pip_home}/home"
    "XDG_CACHE_HOME=${pip_home}/cache"
    "XDG_CONFIG_HOME=${pip_home}/config"
    "TMPDIR=${pip_home}/tmp"
    "PATH=${runtime_path}"
    "LANG=C"
    "LC_ALL=C"
    "PYTHONDONTWRITEBYTECODE=1"
    "PYTHONNOUSERSITE=1"
    "PYTHONSAFEPATH=1"
    "PIP_CONFIG_FILE=/dev/null"
    "PIP_DISABLE_PIP_VERSION_CHECK=1"
  )
  mkdir -p \
    "${pip_home}/home" \
    "${pip_home}/cache" \
    "${pip_home}/config" \
    "${pip_home}/tmp"
  chmod 0700 "${pip_home}" "${pip_home}/home" "${pip_home}/cache" \
    "${pip_home}/config" "${pip_home}/tmp"

  # The pinned wheel and package indexes still need normal egress. Preserve
  # proxy routing explicitly while dropping every other inherited PIP_* or
  # Python policy variable. CA overrides are deliberately not inherited in
  # system mode because sudo-inherited trust stores are root-privileged input.
  for proxy_name in \
    ALL_PROXY HTTPS_PROXY HTTP_PROXY NO_PROXY \
    all_proxy https_proxy http_proxy no_proxy; do
    case "${proxy_name}" in
      ALL_PROXY) proxy_value="${ALL_PROXY-}" ;;
      HTTPS_PROXY) proxy_value="${HTTPS_PROXY-}" ;;
      HTTP_PROXY) proxy_value="${HTTP_PROXY-}" ;;
      NO_PROXY) proxy_value="${NO_PROXY-}" ;;
      all_proxy) proxy_value="${all_proxy-}" ;;
      https_proxy) proxy_value="${https_proxy-}" ;;
      http_proxy) proxy_value="${http_proxy-}" ;;
      no_proxy) proxy_value="${no_proxy-}" ;;
    esac
    if [[ -n "${proxy_value}" ]]; then
      environment+=("${proxy_name}=${proxy_value}")
    fi
  done
  /usr/bin/env -i "${environment[@]}" "$@"
}

bootstrap_runtime_pip() {
  local runtime_dir="$1" wheel_path="$2"
  # -I ignores ambient Python loading variables; -B prevents bytecode writes.
  # The verified wheel is imported directly into the target interpreter before
  # it installs itself, so distro-seeded or obsolete pip is never executed.
  runtime_pip_environment \
    "${runtime_dir}/bin/python" -I -B - "${wheel_path}" <<'PY'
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
  managed_runtime_pip_valid "${runtime_dir}" || \
    fail "隔离 runtime 未能安装并验证 Pip ${RUNTIME_PIP_VERSION}；current 未切换。"
}

install_runtime_packages() {
  local runtime_dir="$1"
  runtime_pip_environment \
    "${runtime_dir}/bin/python" -I -B -m pip --isolated install \
    --disable-pip-version-check \
    --no-input \
    --no-cache-dir \
    "${ANSIBLE_CORE_PIP_SPEC}"
}

release_entry_smoke() {
  local entry="$1" expected_version="$2" smoke_home output
  smoke_home="${TEMP_DIR}/release-entry-smoke"
  mkdir -p "${smoke_home}/home" "${smoke_home}/cache" "${smoke_home}/config"
  chmod 0700 \
    "${smoke_home}" \
    "${smoke_home}/home" \
    "${smoke_home}/cache" \
    "${smoke_home}/config"
  output="$(/usr/bin/env -i \
    "HOME=${smoke_home}/home" \
    "XDG_CACHE_HOME=${smoke_home}/cache" \
    "XDG_CONFIG_HOME=${smoke_home}/config" \
    "TMPDIR=${smoke_home}" \
    "PATH=${PATH}" \
    "LANG=C" \
    "LC_ALL=C" \
    "PYTHONDONTWRITEBYTECODE=1" \
    "PYTHONNOUSERSITE=1" \
    "PYTHONSAFEPATH=1" \
    "ANSIBLE_LOCAL_TEMP=${smoke_home}" \
    "${entry}" --version 2>/dev/null)" || return 1
  [[ "${output}" == "${expected_version}" ]]
}

ensure_managed_runtime() {
  local runtime_dir runtime_parent
  check_controller_python
  validate_system_install_paths || fail "系统安装路径或已有 runtime 权限不安全。"
  runtime_dir="$(managed_runtime_dir)"
  if managed_runtime_valid; then
    if ! managed_runtime_pip_valid "${runtime_dir}"; then
      prepare_runtime_pip_wheel
      info "隔离 runtime 的 Pip 不是固定安全版本 ${RUNTIME_PIP_VERSION}，在原路径加固"
      bootstrap_runtime_pip "${runtime_dir}" "${RUNTIME_PIP_WHEEL_PATH}" || \
        fail "隔离 runtime 的 Pip 加固失败；current 未切换，已安装 core 未被删除。"
      if [[ "${INSTALL_MODE}" == "system" ]]; then
        # The installer runs with umask 077. Pip replacement files must remain
        # root-only writable, but ordinary users still need to read and traverse
        # the shared runtime used by system installations.
        chmod -R a+rX "${runtime_dir}"
        validate_system_install_paths || \
          fail "Pip 加固后的系统 runtime 权限不安全；current 未切换，runtime 未被删除。"
      fi
      managed_runtime_valid "${runtime_dir}" || \
        fail "Pip 加固后隔离 runtime 的 ansible-core 自检失败；current 未切换，runtime 未被删除。请人工检查后重试。"
      managed_runtime_pip_valid "${runtime_dir}" || \
        fail "Pip 加固后隔离 runtime 的 Pip 自检失败；current 未切换，runtime 未被删除。"
    fi
    info "复用隔离的 ${ANSIBLE_CORE_PIP_SPEC} runtime（Pip ${RUNTIME_PIP_VERSION}）"
    return 0
  fi
  if [[ -e "${runtime_dir}" || -L "${runtime_dir}" ]]; then
    fail "隔离 runtime ${runtime_dir} 不完整或版本不符。安装器没有删除它；请确认没有其他安装进程后，人工检查或把该特定目录移到恢复位置，再重试。current 未切换。"
  fi
  runtime_parent="$(dirname "${runtime_dir}")"
  mkdir -p "${runtime_parent}"
  chmod 0755 "${runtime_parent}"
  mkdir -m 0700 "${runtime_dir}" || \
    fail "无法独占创建隔离 runtime ${runtime_dir}；current 未切换，安装器不会删除未知目录。"
  RUNTIME_CREATED_DIR="${runtime_dir}"
  {
    printf 'pid=%s\n' "$$"
    printf 'token=%s\n' "${INSTALL_LOCK_TOKEN}"
  } >"${runtime_dir}/.install-runtime-owner"
  chmod 0600 "${runtime_dir}/.install-runtime-owner"
  "${CONTROLLER_PYTHON}" -I -B -m venv --without-pip "${runtime_dir}" || \
    fail "创建隔离 runtime 失败；current 保持原版本。请安装 python3-venv 或按错误检查后重试。"
  prepare_runtime_pip_wheel
  bootstrap_runtime_pip "${runtime_dir}" "${RUNTIME_PIP_WHEEL_PATH}" || \
    fail "在隔离 runtime 中引导 Pip ${RUNTIME_PIP_VERSION} 失败；current 未切换。"
  install_runtime_packages "${runtime_dir}" || \
    fail "隔离 runtime 安装 ${ANSIBLE_CORE_PIP_SPEC} 失败；current 未切换，可修复 pip/网络问题后重试。"
  printf '%s\n' "${ANSIBLE_CORE_VERSION}" >"${runtime_dir}/.ready"
  validate_system_install_paths || fail "新建 runtime 权限不安全；current 未切换。"
  managed_runtime_valid "${runtime_dir}" || \
    fail "隔离 runtime 自检失败；current 未切换，可检查上方输出后重试。"
  managed_runtime_pip_valid "${runtime_dir}" || \
    fail "隔离 runtime 安装 ansible-core 后 Pip 版本不再是 ${RUNTIME_PIP_VERSION}；current 未切换。"
  chmod -R a+rX "${runtime_dir}"
  validate_system_install_paths || fail "发布后的 runtime 权限不安全；current 未切换。"
  rm -f "${runtime_dir}/.install-runtime-owner"
  RUNTIME_CREATED_DIR=""
  info "隔离 runtime 已就绪：${runtime_dir}"
}

install_system_dependencies() {
  apt_get_available || \
    fail "系统模式只能在支持 apt-get 的 Ubuntu/WSL 自动安装依赖。"
  info "安装系统依赖"
  run_apt_get update
  DEBIAN_FRONTEND=noninteractive run_apt_get install -y \
    python3 python3-venv git curl ca-certificates openssl sshpass
}

ensure_dependencies() {
  local missing
  missing="$(missing_core_commands)"
  if [[ "${INSTALL_MODE}" == "system" && -n "${missing}" ]]; then
    install_system_dependencies
    missing="$(missing_core_commands)"
  fi
  if [[ -n "${missing}" ]]; then
    printf '缺少命令：\n%s\n' "${missing}" >&2
    if [[ "${INSTALL_MODE}" == "user" ]]; then
      printf '普通用户安装不会提权。请让管理员安装 Python 3.12–3.14（含 venv）、git、curl 和 openssl。\n' >&2
    fi
    exit 1
  fi
  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    fail "找不到 sha256sum 或 shasum。"
  fi
}

download_base_url() {
  if [[ -n "${DEVOPS_TOOLKIT_DOWNLOAD_BASE:-}" ]]; then
    printf '%s\n' "${DEVOPS_TOOLKIT_DOWNLOAD_BASE%/}"
  elif [[ -n "${REQUESTED_VERSION}" ]]; then
    printf 'https://github.com/%s/releases/download/%s\n' "${REPOSITORY}" "${REQUESTED_VERSION}"
  else
    printf 'https://github.com/%s/releases/latest/download\n' "${REPOSITORY}"
  fi
}

# 从 GitHub 拉产物时，中国大陆网络常见 TLS 连接被重置（curl 56 unexpected eof）。
# 对远程 URL 加有限重试 + 退避；--retry-all-errors 让连接类错误也参与重试。
# 本地 file://（测试用例）没有瞬时错误，跳过重试以免拖慢失败路径。
curl_download() {
  local url="$1" output="$2"
  if [[ "${url}" == file://* ]]; then
    curl --fail --silent --show-error --location \
      --max-filesize "${MAX_DOWNLOAD_BYTES}" \
      "${url}" --output "${output}"
  else
    # --speed-limit/--speed-time：传输速率低于 1KB/s 持续 30s 就中止本次尝试，
    # 避免连上后数据流卡死导致无限挂起；配合 --retry 让停滞的尝试自动重来。
    curl --fail --silent --show-error --location \
      --retry 5 --retry-delay 2 --retry-all-errors \
      --max-filesize "${MAX_DOWNLOAD_BYTES}" \
      --connect-timeout 30 --speed-limit 1024 --speed-time 30 \
      "${url}" --output "${output}"
  fi
}

download_assets() {
  local base_url="$1"
  info "下载 DevOpsToolkit Release"
  curl_download "${base_url}/${ARCHIVE_NAME}" "${TEMP_DIR}/${ARCHIVE_NAME}"
  curl_download "${base_url}/${CHECKSUM_NAME}" "${TEMP_DIR}/${CHECKSUM_NAME}"
  curl_download "${base_url}/${BUNDLE_NAME}" "${TEMP_DIR}/${BUNDLE_NAME}"
  chmod 0600 \
    "${TEMP_DIR}/${ARCHIVE_NAME}" \
    "${TEMP_DIR}/${CHECKSUM_NAME}" \
    "${TEMP_DIR}/${BUNDLE_NAME}"
}

calculate_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

toolkit_base_dir() {
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    printf '%s\n' "${DEVOPS_TOOLKIT_INSTALL_BASE:-/opt/devops-toolkit}"
  else
    printf '%s\n' "${DEVOPS_TOOLKIT_INSTALL_BASE:-${HOME}/.local/share/devops-toolkit}"
  fi
}

ensure_install_root() {
  local base_dir
  base_dir="$(toolkit_base_dir)"
  [[ "${base_dir}" == /* ]] || fail "安装根必须是绝对路径：${base_dir}"
  if [[ "${base_dir}" == */../* || "${base_dir}" == */.. ]]; then
    fail "安装根不能包含 '..'：${base_dir}"
  fi
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    validate_system_install_paths || \
      fail "系统安装根或已有路径不是 root 持有、或可由普通用户写入。"
  fi
  if [[ -L "${base_dir}" ]]; then
    fail "安装根不能是符号链接：${base_dir}"
  fi
  if [[ -e "${base_dir}" && ! -d "${base_dir}" ]]; then
    fail "安装根不是目录：${base_dir}"
  fi
  mkdir -p "${base_dir}"
  chmod 0755 "${base_dir}"
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    validate_system_install_paths || \
      fail "创建后的系统安装根不可信；安装未继续。"
  fi
}

acquire_install_lock() {
  local base_dir lock_dir owner_file
  base_dir="$(toolkit_base_dir)"
  ensure_install_root
  lock_dir="${base_dir}/.install.lock"
  owner_file="${lock_dir}/owner"
  if [[ -L "${lock_dir}" ]]; then
    fail "安装锁路径不能是符号链接：${lock_dir}"
  fi
  if ! mkdir -m 0700 "${lock_dir}" 2>/dev/null; then
    local detail=""
    if [[ -f "${owner_file}" && ! -L "${owner_file}" ]]; then
      detail="$(cat "${owner_file}")"
    fi
    printf '错误：同一安装根已有安装或状态变更正在运行。\n' >&2
    if [[ -n "${detail}" ]]; then
      printf '锁信息：\n%s\n' "${detail}" >&2
    fi
    printf '%s\n' \
      "安装器不会自动删除未知锁。请先用 ps -p <PID> 核实进程状态；" \
      "确认已退出后，人工把 ${lock_dir} 移到单独的恢复目录，再重试。" \
      "如果当前版本仍可用，无需清理当前 release/runtime。" >&2
    exit 1
  fi
  INSTALL_LOCK_OWNED=true
  INSTALL_LOCK_TOKEN="$$-${RANDOM:-0}-${SECONDS}"
  {
    printf 'pid=%s\n' "$$"
    printf 'token=%s\n' "${INSTALL_LOCK_TOKEN}"
    printf 'lifecycle_protocol=%s\n' "${LIFECYCLE_PROTOCOL}"
    printf 'install_base=%s\n' "${base_dir}"
    printf 'command=install.sh %s\n' "$*"
  } >"${owner_file}"
  chmod 0600 "${owner_file}"
}

verify_checksum() {
  local expected actual expected_lower actual_lower
  expected="$(awk 'NR == 1 {print $1}' "${TEMP_DIR}/${CHECKSUM_NAME}")"
  [[ "${expected}" =~ ^[0-9a-fA-F]{64}$ ]] || fail "Release checksum 文件格式无效。"
  actual="$(calculate_sha256 "${TEMP_DIR}/${ARCHIVE_NAME}")"
  expected_lower="$(printf '%s' "${expected}" | tr '[:upper:]' '[:lower:]')"
  actual_lower="$(printf '%s' "${actual}" | tr '[:upper:]' '[:lower:]')"
  [[ "${actual_lower}" == "${expected_lower}" ]] || fail "Release SHA256 校验失败。"
  printf '%s\n' "${actual_lower}" >"${TEMP_DIR}/verified.sha256"
  info "SHA256 校验通过"
}

cosign_asset_name() {
  local operating_system architecture
  operating_system="$(uname -s | tr '[:upper:]' '[:lower:]')"
  architecture="$(uname -m)"
  case "${operating_system}" in
    linux|darwin) ;;
    *) fail "Cosign 暂不支持当前系统：${operating_system}。" ;;
  esac
  case "${architecture}" in
    x86_64|amd64) architecture="amd64" ;;
    arm64|aarch64) architecture="arm64" ;;
    *) fail "Cosign 暂不支持当前架构：${architecture}。" ;;
  esac
  printf 'cosign-%s-%s\n' "${operating_system}" "${architecture}"
}

cosign_expected_sha256() {
  case "$1" in
    cosign-darwin-amd64) printf '%s\n' '14d2678dfbfde18798151e86fbd91ebdadbb7424b18412a42a155dd8a2df4c7a' ;;
    cosign-darwin-arm64) printf '%s\n' '94b42a9e697be95675f6160ab031a9a5f1ec1e646d6f648d7b2f5cd59ececbc5' ;;
    cosign-linux-amd64) printf '%s\n' 'ae1ecd212663f3693ad9edf8b1a183900c9a52d3155ba6e354237f9a0f6463fc' ;;
    cosign-linux-arm64) printf '%s\n' '2ec865872e331c32fd12b08dae15332d3f92c0aa029219589684a4903ca85d11' ;;
    *) fail "没有 $1 的 Cosign 校验值。" ;;
  esac
}

cosign_download_base() {
  # DEVOPS_TOOLKIT_COSIGN_BASE 允许墙内用户把 cosign 二进制指向可达镜像；
  # SHA256 仍会强校验，镜像不影响安全性。基址需包含到版本目录，形如
  # https://<mirror>/https://github.com/sigstore/cosign/releases/download/vX.Y.Z
  if [[ -n "${DEVOPS_TOOLKIT_COSIGN_BASE:-}" ]]; then
    printf '%s\n' "${DEVOPS_TOOLKIT_COSIGN_BASE%/}"
  else
    printf 'https://github.com/sigstore/cosign/releases/download/%s\n' "${COSIGN_VERSION}"
  fi
}

prepare_cosign() {
  local asset_name expected_sha actual_sha download_base cache_dir cached_cosign cache_tmp
  asset_name="$(cosign_asset_name)"
  expected_sha="$(cosign_expected_sha256 "${asset_name}")"
  download_base="$(cosign_download_base)"

  cache_dir="$(toolkit_base_dir)/tools"
  cached_cosign="${cache_dir}/cosign-${COSIGN_VERSION}-${asset_name}"
  if [[ -f "${cached_cosign}" && \
        "$(calculate_sha256 "${cached_cosign}")" == "${expected_sha}" ]]; then
    info "复用已校验的 Cosign ${COSIGN_VERSION}"
    printf '%s\n' "${cached_cosign}"
    return 0
  fi

  info "下载并校验 Cosign ${COSIGN_VERSION}"
  curl_download "${download_base}/${asset_name}" "${TEMP_DIR}/cosign"
  chmod 0700 "${TEMP_DIR}/cosign"
  actual_sha="$(calculate_sha256 "${TEMP_DIR}/cosign")"
  [[ "${actual_sha}" == "${expected_sha}" ]] || fail "Cosign SHA256 校验失败。"
  mkdir -p "${cache_dir}"
  chmod 0755 "$(toolkit_base_dir)" "${cache_dir}"
  cache_tmp="${cache_dir}/.cosign-$$"
  cp "${TEMP_DIR}/cosign" "${cache_tmp}"
  chmod 0755 "${cache_tmp}"
  "${CONTROLLER_PYTHON}" -I - "${cache_tmp}" "${cached_cosign}" <<'PY'
import os
import sys

os.replace(sys.argv[1], sys.argv[2])
PY
  printf '%s\n' "${cached_cosign}"
}

verify_sigstore_signature() {
  local release_version="$1" cosign identity workflow_ref
  cosign="$(prepare_cosign | tail -n 1)"
  identity="https://github.com/${REPOSITORY}/.github/workflows/release.yml@refs/tags/${release_version}"
  workflow_ref="refs/tags/${release_version}"
  info "验证 Sigstore 签名与 GitHub Actions 身份"
  "${cosign}" verify-blob \
    --timeout 2m \
    --bundle "${TEMP_DIR}/${BUNDLE_NAME}" \
    --certificate-identity "${identity}" \
    --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' \
    --certificate-github-workflow-repository "${REPOSITORY}" \
    --certificate-github-workflow-ref "${workflow_ref}" \
    --certificate-github-workflow-trigger push \
    "${TEMP_DIR}/${ARCHIVE_NAME}" >/dev/null || \
      fail "Sigstore 签名验证失败，拒绝安装。"
  info "Sigstore 身份验证通过"
}

read_archive_version() {
  "${CONTROLLER_PYTHON}" -I - "${TEMP_DIR}/${ARCHIVE_NAME}" "${MAX_ARCHIVE_MEMBERS}" "${MAX_EXTRACT_BYTES}" <<'PY'
import sys
import tarfile

archive, max_members, max_bytes = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
total = 0
with tarfile.open(archive, "r|gz") as package:
    for count, member in enumerate(package, 1):
        if count > max_members:
            raise SystemExit("release archive has too many entries")
        total += member.size if member.isfile() else 0
        if total > max_bytes:
            raise SystemExit("release archive exceeds uncompressed size limit")
        if member.name != "devops-toolkit/VERSION":
            continue
        if not member.isfile() or not 1 <= member.size <= 64:
            raise SystemExit("invalid release VERSION entry")
        handle = package.extractfile(member)
        if handle is None:
            raise SystemExit("cannot read release VERSION entry")
        print(handle.read(65).decode("ascii").strip())
        break
    else:
        raise SystemExit("release archive is missing VERSION")
PY
}

extract_archive_safely() {
  mkdir -m 0700 "${TEMP_DIR}/extracted"
  "${CONTROLLER_PYTHON}" -I - "${TEMP_DIR}/${ARCHIVE_NAME}" "${TEMP_DIR}/extracted" \
    "${MAX_ARCHIVE_MEMBERS}" "${MAX_EXTRACT_BYTES}" <<'PY'
import os
import sys
import tarfile
from pathlib import PurePosixPath

archive, destination = sys.argv[1:3]
max_members, max_bytes = map(int, sys.argv[3:])
with tarfile.open(archive, "r:gz") as package:
    members = package.getmembers()
    if not members or len(members) > max_members:
        raise SystemExit("empty release archive or too many entries")
    seen = set()
    total = 0
    for member in members:
        if member.name in seen:
            raise SystemExit(f"duplicate archive path: {member.name}")
        seen.add(member.name)
        total += member.size if member.isfile() else 0
        if total > max_bytes:
            raise SystemExit("release archive exceeds uncompressed size limit")
        path = PurePosixPath(member.name)
        if path.is_absolute() or ".." in path.parts:
            raise SystemExit(f"unsafe archive path: {member.name}")
        if not path.parts or path.parts[0] != "devops-toolkit":
            raise SystemExit(f"unexpected archive root: {member.name}")
        if not (member.isfile() or member.isdir()):
            raise SystemExit(f"unsupported archive entry: {member.name}")
        # Release archives are built on a CI runner whose numeric UID/GID must
        # never become the owner of a root-installed executable directory.
        member.uid = os.geteuid()
        member.gid = os.getegid()
        member.uname = ""
        member.gname = ""
        member.mode = (member.mode & 0o755) | (0o700 if member.isdir() else 0o600)
    package.extractall(destination)
PY
}

read_release_version() {
  local source_dir="${TEMP_DIR}/extracted/devops-toolkit"
  [[ -f "${source_dir}/VERSION" ]] || fail "Release 缺少 VERSION。"
  [[ -x "${source_dir}/bin/devops-toolkit" ]] || fail "Release 缺少可执行入口。"
  [[ -f "${source_dir}/ansible/requirements.yml" ]] || fail "Release 缺少 Ansible requirements。"
  local release_version
  release_version="$(tr -d '[:space:]' <"${source_dir}/VERSION")"
  [[ "${release_version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([._+-][A-Za-z0-9.-]+)?$ ]] || \
    fail "Release VERSION 格式无效。"
  if [[ -n "${REQUESTED_VERSION}" && "${release_version}" != "${REQUESTED_VERSION}" ]]; then
    fail "请求 ${REQUESTED_VERSION}，但 Release 内容为 ${release_version}。"
  fi
  printf '%s\n' "${release_version}"
}

bundled_collections_valid() {
  local collection_dir="$1"
  local lock_file="$2"
  "${CONTROLLER_PYTHON}" -I - "${collection_dir}" "${lock_file}" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
lock_path = Path(sys.argv[2])
marker = root / ".bundled-collections"
try:
    marker_lines = marker.read_text(encoding="utf-8").splitlines()
    if marker_lines and marker_lines[0].startswith("lock-sha256="):
        lock_bytes = lock_path.read_bytes()
        lock_digest = hashlib.sha256(lock_bytes).hexdigest()
        if marker_lines[0] != f"lock-sha256={lock_digest}":
            raise ValueError("collection lock digest mismatch")
        lock = json.loads(lock_bytes)["collections"]
        expected = {str(item["name"]): str(item["version"]) for item in lock}
        expected_lines = [f"{name}={version}" for name, version in sorted(expected.items())]
        if marker_lines[1:] != expected_lines:
            raise ValueError("collection marker mismatch")
    else:
        # Historical signed bundles predate collections.lock.json. Preserve
        # compatibility by requiring their marker and manifests to agree exactly.
        expected = dict(line.split("=", 1) for line in marker_lines)
        if not expected:
            raise ValueError("empty historical collection marker")
    actual = {}
    for manifest in root.glob("ansible_collections/*/*/MANIFEST.json"):
        info = json.loads(manifest.read_text(encoding="utf-8"))["collection_info"]
        actual[f"{info['namespace']}.{info['name']}"] = str(info["version"])
except (KeyError, OSError, ValueError, json.JSONDecodeError):
    raise SystemExit(1)
raise SystemExit(0 if actual == expected else 1)
PY
}

validate_install_receipt() {
  local release_root="$1" release_version="$2" verified_sha="$3"
  "${CONTROLLER_PYTHON}" -I - \
    "${release_root}" "${release_version}" "${verified_sha}" <<'PY'
import hashlib
import json
import os
import re
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1])
version = sys.argv[2]
archive_sha = sys.argv[3]
receipt_path = root / ".install-receipt.json"
entry = receipt_path.lstat()
if stat.S_ISLNK(entry.st_mode) or not stat.S_ISREG(entry.st_mode):
    raise SystemExit("install receipt is not a regular file")
if entry.st_size > 32 * 1024 * 1024:
    raise SystemExit("install receipt exceeds the 32 MiB limit")
try:
    receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
except (OSError, UnicodeError, json.JSONDecodeError) as exc:
    raise SystemExit(f"invalid install receipt: {exc}")
if receipt.get("schema") != 1:
    raise SystemExit("unsupported install receipt schema")
if receipt.get("version") != version or receipt.get("archive_sha256") != archive_sha:
    raise SystemExit("install receipt identity mismatch")
if receipt.get("install_mode") not in {"user", "system"}:
    raise SystemExit("invalid install receipt mode")
records = receipt.get("files")
if not isinstance(records, list):
    raise SystemExit("invalid install receipt file list")

expected = {}
for record in records:
    if not isinstance(record, dict) or not isinstance(record.get("path"), str):
        raise SystemExit("invalid install receipt record")
    relative = record["path"]
    if (
        relative.startswith("/")
        or ".." in Path(relative).parts
        or relative == ".install-receipt.json"
        or relative in expected
    ):
        raise SystemExit("unsafe install receipt path")
    expected[relative] = record

actual = {}
for directory, directories, filenames in os.walk(root, followlinks=False):
    directory_path = Path(directory)
    for name in directories:
        path = directory_path / name
        if path.is_symlink():
            raise SystemExit(f"release contains symlink: {path}")
    if "__pycache__" in directories:
        directories.remove("__pycache__")
    for name in filenames:
        path = directory_path / name
        if path == receipt_path:
            continue
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode):
            raise SystemExit(f"release contains unsupported file: {path}")
        relative = path.relative_to(root).as_posix()
        with path.open("rb") as handle:
            digest = hashlib.file_digest(handle, "sha256").hexdigest()
        actual[relative] = {
            "sha256": digest,
            "size": info.st_size,
            "mode": stat.S_IMODE(info.st_mode),
        }

if set(actual) != set(expected):
    missing = sorted(set(expected) - set(actual))
    unknown = sorted(set(actual) - set(expected))
    raise SystemExit(f"install receipt file set mismatch: missing={missing}, unknown={unknown}")
for relative, record in expected.items():
    metadata = actual[relative]
    if (
        record.get("sha256") != metadata["sha256"]
        or record.get("size") != metadata["size"]
        or record.get("mode") != metadata["mode"]
    ):
        raise SystemExit(f"install receipt file mismatch: {relative}")
PY
}

write_install_receipt() {
  local release_root="$1" release_version="$2" verified_sha="$3"
  "${CONTROLLER_PYTHON}" -I - \
    "${release_root}" "${release_version}" "${verified_sha}" "${INSTALL_MODE}" \
    "${ANSIBLE_CORE_VERSION}" <<'PY'
import hashlib
import json
import os
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1])
version, archive_sha, install_mode, ansible_core = sys.argv[2:]
receipt_path = root / ".install-receipt.json"
if receipt_path.exists() or receipt_path.is_symlink():
    raise SystemExit("refusing to overwrite an existing install receipt")
records = []
for directory, directories, filenames in os.walk(root, followlinks=False):
    directory_path = Path(directory)
    for name in directories:
        path = directory_path / name
        if path.is_symlink():
            raise SystemExit(f"release contains symlink: {path}")
    if "__pycache__" in directories:
        directories.remove("__pycache__")
    for name in sorted(filenames):
        path = directory_path / name
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode):
            raise SystemExit(f"release contains unsupported file: {path}")
        relative = path.relative_to(root).as_posix()
        if relative == ".install-receipt.json":
            continue
        with path.open("rb") as handle:
            digest = hashlib.file_digest(handle, "sha256").hexdigest()
        records.append(
            {
                "path": relative,
                "sha256": digest,
                "size": info.st_size,
                "mode": stat.S_IMODE(info.st_mode),
            }
        )
receipt = {
    "schema": 1,
    "version": version,
    "install_mode": install_mode,
    "archive_sha256": archive_sha,
    "ansible_core": ansible_core,
    "verification_scope": (
        "installed regular-file SHA-256 manifest; source authenticity is "
        "established only by the installer's Sigstore verification"
    ),
    "files": sorted(records, key=lambda item: item["path"]),
}
temporary = receipt_path.with_name(f".{receipt_path.name}.{os.getpid()}.tmp")
with temporary.open("x", encoding="utf-8") as handle:
    json.dump(receipt, handle, ensure_ascii=False, indent=2, sort_keys=True)
    handle.write("\n")
temporary.chmod(0o600)
os.replace(temporary, receipt_path)
PY
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    chmod 0644 "${release_root}/.install-receipt.json"
  else
    chmod 0600 "${release_root}/.install-receipt.json"
  fi
}

allows_legacy_galaxy_fallback() {
  # Only these already-published, signed Releases predate bundled collections.
  # A future tag without a bundle must fail closed, even if its VERSION is valid.
  case "$1" in
    v0.1.2|v0.1.3|v0.1.4|v0.1.5|v0.1.7) return 0 ;;
    *) return 1 ;;
  esac
}

system_release_tree_valid() {
  local release_root="$1"
  "${CONTROLLER_PYTHON}" -I - "${release_root}" <<'PY'
import os
import stat
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve(strict=True)
for path in (root, *root.rglob("*")):
    entry = path.lstat()
    if entry.st_uid != 0 or entry.st_gid != 0:
        raise SystemExit(f"non-root owner: {path}")
    if stat.S_ISLNK(entry.st_mode):
        raise SystemExit(f"release symlink is not allowed: {path}")
    if entry.st_mode & 0o022 or not (stat.S_ISDIR(entry.st_mode) or stat.S_ISREG(entry.st_mode)):
        raise SystemExit(f"unsafe mode or file type: {path}")
PY
}

install_release() {
  local release_version="$1" verified_sha source_dir base_dir bin_dir
  source_dir="${TEMP_DIR}/extracted/devops-toolkit"
  verified_sha="$(cat "${TEMP_DIR}/verified.sha256")"
  if [[ -e "${source_dir}/.install-receipt.json" || \
        -L "${source_dir}/.install-receipt.json" ]]; then
    fail "Release 归档不得夹带 .install-receipt.json；安装完整性清单必须由安装器现场生成。"
  fi
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    base_dir="$(toolkit_base_dir)"
    bin_dir="${DEVOPS_TOOLKIT_BIN_DIR:-/usr/local/bin}"
  else
    base_dir="$(toolkit_base_dir)"
    bin_dir="${DEVOPS_TOOLKIT_BIN_DIR:-${HOME}/.local/bin}"
  fi

  local releases_dir target_dir current_link launcher_link
  releases_dir="${base_dir}/releases"
  target_dir="${releases_dir}/${release_version}"
  current_link="${base_dir}/current"
  launcher_link="${bin_dir}/devops-toolkit"
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    [[ ! -L "${base_dir}" && ! -L "${releases_dir}" ]] || \
      fail "系统安装根目录或 releases 目录不能是符号链接。"
  fi
  mkdir -p "${releases_dir}"
  chmod 0755 "${base_dir}" "${releases_dir}"
  if [[ "${INSTALL_MODE}" == "system" ]]; then
    local unsafe_root
    unsafe_root="$(find "${base_dir}" "${releases_dir}" -maxdepth 0 \
      \( ! -uid 0 -o ! -gid 0 -o -perm -020 -o -perm -002 \) -print -quit)"
    [[ -z "${unsafe_root}" ]] || \
      fail "系统安装目录必须由 root 持有且不可由组/其他用户写入：${unsafe_root}。"
  fi
  if [[ ! -d "${bin_dir}" ]]; then
    mkdir -p "${bin_dir}"
    chmod 0755 "${bin_dir}"
  fi
  validate_system_bin_dir "${bin_dir}" || \
    fail "系统 launcher 目录不是 root 持有或不可由普通用户写入：${bin_dir}"

  if [[ -e "${current_link}" && ! -L "${current_link}" ]]; then
    fail "${current_link} 已存在且不是符号链接，拒绝覆盖。"
  fi
  if [[ -L "${current_link}" ]]; then
    local current_target
    current_target="$(readlink "${current_link}")"
    [[ "${current_target}" =~ ^releases/v[0-9]+\.[0-9]+\.[0-9]+([._+-][A-Za-z0-9.-]+)?$ ]] || \
      fail "current 指向不受支持的路径，拒绝覆盖：${current_target}"
  fi
  if [[ -e "${launcher_link}" && ! -L "${launcher_link}" ]]; then
    fail "${launcher_link} 已存在且不是符号链接，拒绝覆盖。"
  fi
  if [[ -L "${launcher_link}" && \
        "$(readlink "${launcher_link}")" != "${current_link}/bin/devops-toolkit" ]]; then
    fail "launcher 没有指向 current 入口，拒绝替换：${launcher_link}"
  fi

  local collection_root new_release=false
  if [[ -e "${target_dir}" || -L "${target_dir}" ]]; then
    [[ ! -L "${target_dir}" && -d "${target_dir}" ]] || \
      fail "版本目录不能是符号链接或非目录：${target_dir}。"
    if [[ "${INSTALL_MODE}" == "system" ]]; then
      # Establish the whole existing release boundary before reading metadata
      # from it. A valid-looking checksum marker cannot bless an unsafe tree.
      system_release_tree_valid "${target_dir}" || \
        fail "已有系统版本存在不安全所有权、权限、类型或符号链接，拒绝复用；请先从可信 Release 重建该版本。"
    fi
    [[ -f "${target_dir}/.release-sha256" && \
       ! -L "${target_dir}/.release-sha256" ]] || \
      fail "版本目录 ${target_dir} 已存在但缺少校验记录，拒绝覆盖。"
    [[ "$(cat "${target_dir}/.release-sha256")" == "${verified_sha}" ]] || \
      fail "版本 ${release_version} 的 Release 内容已变化，拒绝覆盖不可变版本。"
    if [[ -e "${target_dir}/.install-receipt.json" || \
          -L "${target_dir}/.install-receipt.json" ]]; then
      validate_install_receipt "${target_dir}" "${release_version}" "${verified_sha}" || \
        fail "版本 ${release_version} 的安装完整性清单校验失败；安装器不会覆盖该 release。"
    fi
    if [[ ! -f "${target_dir}/.collections-ready" || \
          -L "${target_dir}/.collections-ready" ]]; then
      fail "已有版本 ${release_version} 的 .collections-ready 缺失、不是普通文件或为符号链接；安装器不会修改旧 release，current 未切换。"
    fi
    if [[ "$(cat "${target_dir}/.collections-ready")" != "${verified_sha}" ]]; then
      fail "已有版本 ${release_version} 的 .collections-ready 与本次已验 archive SHA 不一致；安装器不会修改旧 release，current 未切换。"
    fi
    info "版本 ${release_version} 已安装，复用现有文件"
    collection_root="${target_dir}"
  else
    RELEASE_STAGING_DIR="$(mktemp -d "${releases_dir}/.install-${release_version}.XXXXXX")"
    RELEASE_STAGING_MARKER="${RELEASE_STAGING_DIR}.owner"
    {
      printf 'pid=%s\n' "$$"
      printf 'token=%s\n' "${INSTALL_LOCK_TOKEN}"
      printf 'stage=%s\n' "${RELEASE_STAGING_DIR}"
    } >"${RELEASE_STAGING_MARKER}"
    chmod 0600 "${RELEASE_STAGING_MARKER}"
    chmod 0700 "${RELEASE_STAGING_DIR}"
    cp -a "${source_dir}/." "${RELEASE_STAGING_DIR}/"
    if [[ "${INSTALL_MODE}" == "system" ]]; then
      chown -R 0:0 "${RELEASE_STAGING_DIR}"
    fi
    chmod 0755 "${RELEASE_STAGING_DIR}"
    printf '%s\n' "${verified_sha}" >"${RELEASE_STAGING_DIR}/.release-sha256"
    chmod 0755 "${RELEASE_STAGING_DIR}/bin/devops-toolkit"
    collection_root="${RELEASE_STAGING_DIR}"
    new_release=true
  fi

  local bundle_marker="${collection_root}/collections/.bundled-collections"
  if [[ -f "${bundle_marker}" ]]; then
    if ! bundled_collections_valid \
      "${collection_root}/collections" \
      "${collection_root}/ansible/collections.lock.json"; then
      fail "Release 内置 Ansible collections 不完整，current 未切换。"
    fi
  elif ! allows_legacy_galaxy_fallback "${release_version}"; then
    fail "版本 ${release_version} 缺少内置 Ansible collections 标记，拒绝回退到 Galaxy。"
  fi

  if [[ -f "${collection_root}/.collections-ready" ]]; then
    info "Ansible collections 已就绪，跳过安装"
  elif [[ -f "${bundle_marker}" ]]; then
    info "使用 Release 内置 Ansible collections"
    printf '%s\n' "${verified_sha}" >"${collection_root}/.collections-ready"
  else
    info "旧版 Release 未内置 collections，使用 Ansible Galaxy 兼容安装"
    mkdir -p "${collection_root}/collections"
    if ! ANSIBLE_COLLECTIONS_PATH="${collection_root}/collections" \
      ANSIBLE_COLLECTIONS_PATHS="${collection_root}/collections" \
      "$(managed_ansible_command ansible-galaxy)" collection install \
        --requirements-file "${collection_root}/ansible/requirements.yml" \
        --collections-path "${collection_root}/collections"; then
      fail "Ansible collections 安装失败，current 未切换。"
    fi
    printf '%s\n' "${verified_sha}" >"${collection_root}/.collections-ready"
  fi

  if [[ "${new_release}" == true ]]; then
    find "${collection_root}" -type d -exec chmod a+rx,go-w {} +
    find "${collection_root}" -type f -exec chmod a+r,go-w {} +
    if [[ "${INSTALL_MODE}" == "system" ]]; then
      chmod 0644 \
        "${collection_root}/.release-sha256" \
        "${collection_root}/.collections-ready"
    else
      chmod 0600 \
        "${collection_root}/.release-sha256" \
        "${collection_root}/.collections-ready"
    fi
    if [[ -f "${bundle_marker}" && \
          ! -e "${collection_root}/.install-receipt.json" && \
          ! -L "${collection_root}/.install-receipt.json" ]]; then
      write_install_receipt "${collection_root}" "${release_version}" "${verified_sha}" || \
        fail "生成安装完整性清单失败；current 未切换。"
    fi
  fi

  if [[ "${INSTALL_MODE}" == "system" ]]; then
    system_release_tree_valid "${collection_root}" || \
      fail "系统版本权限验证失败，current 未切换。"
  fi
  release_entry_smoke "${collection_root}/bin/devops-toolkit" "${release_version}" || \
    fail "Release 的 CLI 入口自检失败，current 未切换；可修复 Release 或本地 Python 环境后重试。"

  if [[ "${collection_root}" == "${RELEASE_STAGING_DIR}" ]]; then
    [[ ! -e "${target_dir}" && ! -L "${target_dir}" ]] || \
      fail "目标版本目录在安装期间出现；拒绝覆盖，current 未切换。"
    mv "${RELEASE_STAGING_DIR}" "${target_dir}"
    RELEASE_STAGING_DIR=""
    rm -f "${RELEASE_STAGING_MARKER}"
    RELEASE_STAGING_MARKER=""
  fi

  local current_tmp launcher_tmp
  current_tmp="${base_dir}/.current-$$"
  launcher_tmp="${bin_dir}/.devops-toolkit-$$"
  # macOS applies umask to symlink modes. Keep private download files under the
  # process-wide 077 umask, but make public launcher links traversable by the
  # non-root user that invokes an installation performed through sudo.
  if [[ ! -e "${launcher_link}" && ! -L "${launcher_link}" ]]; then
    (umask 022; ln -s "${current_link}/bin/devops-toolkit" "${launcher_tmp}")
    "${CONTROLLER_PYTHON}" -I - "${launcher_tmp}" "${launcher_link}" <<'PY'
import os
import sys

launcher_tmp, launcher_link = sys.argv[1:]
os.replace(launcher_tmp, launcher_link)
PY
  fi
  if [[ ! -L "${current_link}" || \
        "$(readlink "${current_link}")" != "releases/${release_version}" ]]; then
    (umask 022; ln -s "releases/${release_version}" "${current_tmp}")
    "${CONTROLLER_PYTHON}" -I - "${current_tmp}" "${current_link}" <<'PY'
import os
import sys

current_tmp, current_link = sys.argv[1:]
os.replace(current_tmp, current_link)
PY
  fi

  INSTALLED_LAUNCHER="${launcher_link}"
}

main() {
  parse_args "$@"
  check_controller_platform || return 1
  check_controller_python
  validate_system_install_paths || fail "系统安装路径或已有 runtime 权限不安全。"
  trap cleanup EXIT
  trap 'on_signal 129' HUP
  trap 'on_signal 130' INT
  trap 'on_signal 143' TERM
  trap 'on_signal 131' QUIT
  acquire_install_lock "$@"
  ensure_dependencies
  umask 077
  TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/devops-toolkit-install.XXXXXX")"
  chmod 0700 "${TEMP_DIR}"

  local base_url release_version launcher
  base_url="$(download_base_url)"
  download_assets "${base_url}"
  verify_checksum
  release_version="$(read_archive_version)"
  [[ "${release_version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([._+-][A-Za-z0-9.-]+)?$ ]] || \
    fail "Release VERSION 格式无效。"
  if [[ -n "${REQUESTED_VERSION}" && "${release_version}" != "${REQUESTED_VERSION}" ]]; then
    fail "请求 ${REQUESTED_VERSION}，但 Release 内容为 ${release_version}。"
  fi
  verify_sigstore_signature "${release_version}"
  extract_archive_safely
  [[ "$(read_release_version)" == "${release_version}" ]] || \
    fail "Release 归档中的 VERSION 不一致；current 未切换，可修复输入或重新下载后重试。"
  ensure_managed_runtime
  install_release "${release_version}"
  launcher="${INSTALLED_LAUNCHER}"

  info "DevOpsToolkit ${release_version} 已安装：${launcher}"
  if [[ "${INSTALL_MODE}" == "user" && ":${PATH}:" != *":$(dirname "${launcher}"):"* ]]; then
    printf '提示：请将 %s 加入 PATH。\n' "$(dirname "${launcher}")"
  fi
  if [[ "${RUN_AFTER_INSTALL}" == true && -t 0 && -t 1 ]]; then
    cleanup
    trap - EXIT HUP INT TERM QUIT
    exec "${launcher}"
  fi
  if [[ "${RUN_AFTER_INSTALL}" == true ]]; then
    info "当前不是交互终端，已跳过启动向导；稍后运行 devops-toolkit。"
  fi
}

# 通过 `bash -c "$(curl ... install.sh)"` 运行时 BASH_SOURCE 为空，set -u 会因未绑定变量报错。
# 用 ${BASH_SOURCE[0]:-$0} 兜底：直接执行或管道执行都运行 main，仅在被 source 时不运行。
if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then
  main "$@"
fi
