#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# shellcheck source=tests/multipass-smoke.sh
source "${ROOT_DIR}/tests/multipass-smoke.sh"

ansible-playbook() { printf '%s\n' 'ansible-playbook [core 2.21.4]'; }
[[ "$(read_ansible_core_version)" == "2.21.4" ]]
ANSIBLE_CORE_VERSION=2.21.4
validate_run_ansible_version
REPORT_FILE="${TMP_DIR}/early-report.txt"
ACTIVE_INSTANCES=()
CREATED_INSTANCES=()
GUEST_ARCHITECTURES=()
write_report failed pending
grep -Fxq 'instances=unknown' "${REPORT_FILE}"
grep -Fxq 'guest_architectures=unknown' "${REPORT_FILE}"
ANSIBLE_CORE_VERSION=2.21.2
if (validate_run_ansible_version) >"${TMP_DIR}/wrong-version.log" 2>&1; then
  echo "错误：VM 验收接受了错误的 Ansible 版本。" >&2
  exit 1
fi
grep -q '尚未创建实例' "${TMP_DIR}/wrong-version.log"
ANSIBLE_CORE_VERSION=2.21.4
TEST_HOSTS='ports.ubuntu.com=91.189.92.19,download.docker.com=3.169.231.109'
validate_test_hosts "${TEST_HOSTS}"
if (validate_test_hosts 'example.com=127.0.0.1') >/dev/null 2>&1; then
  echo "错误：测试 DNS 覆盖接受了不在白名单的域名。" >&2
  exit 1
fi
if (validate_test_hosts 'ports.ubuntu.com=999.999.999.999') >/dev/null 2>&1; then
  echo "错误：测试 DNS 覆盖接受了非法 IPv4。" >&2
  exit 1
fi
if (validate_test_hosts 'ports.ubuntu.com=127.0.0.1') >/dev/null 2>&1; then
  echo "错误：测试 DNS 覆盖接受了非公网 IPv4。" >&2
  exit 1
fi

SOURCE_SHA="0123456789abcdef0123456789abcdef01234567"
SOURCE_DIRTY=false
ANSIBLE_CORE_VERSION=2.21.4
HOST_SYSTEM=Darwin
HOST_ARCH=arm64
TEST_FAULTS=1
ACTIVE_INSTANCES=(devops-toolkit-2204-test-20260922010101-123)
CREATED_INSTANCES=("${ACTIVE_INSTANCES[@]}")
GUEST_ARCHITECTURES=()
REPORT_FILE="${TMP_DIR}/success-report.txt"
WORK_DIR="${TMP_DIR}/success-work"
SSH_CONTROL_DIR="${TMP_DIR}/success-control"
mkdir -p "${WORK_DIR}" "${SSH_CONTROL_DIR}"

instance_exists() { return 0; }
multipass() {
  printf '%s\n' "$*" >>"${TMP_DIR}/multipass.log"
  if [[ "$1" == exec && "$*" == *"uname -m"* ]]; then
    printf '%s\n' "${MULTIPASS_GUEST_ARCH:-aarch64}"
    return 0
  fi
  if [[ "${MULTIPASS_IMAGE_MISMATCH:-0}" == 1 && "$1" == exec ]]; then
    return 1
  fi
  return 0
}
assert_instance_image devops-toolkit-2204-test-20260922010101-123
assert_instance_image devops-toolkit-2404-test-20260922010101-123
if (
  HOST_ARCH=x86_64
  MULTIPASS_GUEST_ARCH=aarch64
  record_guest_architecture devops-toolkit-2204-test-20260922010101-123
) >/dev/null 2>&1; then
  echo "错误：宿主与 guest 架构不一致时未拒绝验收。" >&2
  exit 1
fi
if (
  GUEST_ARCHITECTURES=(devops-toolkit-2204-test-20260922010101-123=aarch64)
  MULTIPASS_GUEST_ARCH=x86_64
  record_guest_architecture devops-toolkit-2404-test-20260922010101-123
) >/dev/null 2>&1; then
  echo "错误：Ubuntu 22.04/24.04 guest 架构不一致时未拒绝验收。" >&2
  exit 1
fi
GUEST_ARCHITECTURES=()
record_guest_architecture devops-toolkit-2204-test-20260922010101-123
record_guest_architecture devops-toolkit-2404-test-20260922010101-123
grep -Fq 'sh 22.04' "${TMP_DIR}/multipass.log"
grep -Fq 'sh 24.04' "${TMP_DIR}/multipass.log"
if (MULTIPASS_IMAGE_MISMATCH=1; assert_instance_image devops-toolkit-2404-test-20260922010101-123) >/dev/null 2>&1; then
  echo "错误：实际镜像版本不符时未拒绝验收。" >&2
  exit 1
fi
if (assert_instance_image production-server) >/dev/null 2>&1; then
  echo "错误：镜像版本检查接受了非临时实例名。" >&2
  exit 1
fi
configure_test_hosts "${ACTIVE_INSTANCES[0]}"
grep -Fq "sudo sh -c grep -Fqx '91.189.92.19 ports.ubuntu.com'" \
  "${TMP_DIR}/multipass.log"
grep -Fq "sudo sh -c grep -Fqx '3.169.231.109 download.docker.com'" \
  "${TMP_DIR}/multipass.log"

if ! (report_exit 0); then
  echo "错误：成功退出被错误标记为失败。" >&2
  exit 1
fi
grep -Fxq 'result=passed' "${REPORT_FILE}"
grep -Fxq 'schema=2' "${REPORT_FILE}"
grep -Fxq 'source_dirty=false' "${REPORT_FILE}"
grep -Fxq 'host_system=Darwin' "${REPORT_FILE}"
grep -Fxq 'host_arch=arm64' "${REPORT_FILE}"
grep -Fxq 'test_faults=1' "${REPORT_FILE}"
grep -Fxq 'last_stage=preflight' "${REPORT_FILE}"
grep -Fxq "test_hosts=${TEST_HOSTS}" "${REPORT_FILE}"
grep -Fxq 'cleanup_status=passed' "${REPORT_FILE}"
grep -Fq \
  'guest_architectures=devops-toolkit-2204-test-20260922010101-123=aarch64,devops-toolkit-2404-test-20260922010101-123=aarch64' \
  "${REPORT_FILE}"
[[ ! -e "${WORK_DIR}" && ! -e "${SSH_CONTROL_DIR}" ]]
grep -Fq 'delete --purge devops-toolkit-2204-test-20260922010101-123' \
  "${TMP_DIR}/multipass.log"

REPORT_FILE="${TMP_DIR}/failure-report.txt"
WORK_DIR="${TMP_DIR}/failure-work"
SSH_CONTROL_DIR="${TMP_DIR}/failure-control"
mkdir -p "${WORK_DIR}" "${SSH_CONTROL_DIR}"
set +e
(report_exit 7)
failure_status=$?
set -e
[[ "${failure_status}" == 7 ]]
grep -Fxq 'result=failed' "${REPORT_FILE}"
grep -Fxq 'cleanup_status=passed' "${REPORT_FILE}"
[[ ! -e "${WORK_DIR}" && ! -e "${SSH_CONTROL_DIR}" ]]

CREATED_INSTANCES=(production-server)
if cleanup_created_instances >/dev/null 2>&1; then
  echo "错误：自动清理接受了非临时实例名。" >&2
  exit 1
fi

echo "Multipass 报告与清理边界测试通过。"
