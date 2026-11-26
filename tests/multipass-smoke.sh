#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_ID="$(date +%Y%m%d%H%M%S)-$$"
MANAGED_SSH_PORT="${MANAGED_SSH_PORT:-2222}"
TARGET_USER="${TARGET_USER:-devops_test}"
KEEP_INSTANCES=0
TEST_UV=0
TEST_FAULTS=0
TEST_PROXY="${MULTIPASS_TEST_PROXY:-}"
TEST_HOSTS="${MULTIPASS_TEST_HOSTS:-}"
MODE="run"
WORK_DIR=""
SSH_CONTROL_DIR=""
REPORT_FILE="${MULTIPASS_REPORT_FILE:-}"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SOURCE_SHA="unknown"
SOURCE_DIRTY="unknown"
ANSIBLE_CORE_VERSION="unknown"
HOST_SYSTEM="unknown"
HOST_ARCH="unknown"
CURRENT_STAGE="preflight"
declare -a REQUESTED_INSTANCES=()
declare -a ACTIVE_INSTANCES=()
declare -a CREATED_INSTANCES=()
declare -a GUEST_ARCHITECTURES=()

usage() {
  cat <<'EOF'
用法：
  ./tests/multipass-smoke.sh run [--instance NAME ...] [--keep] [--with-uv] [--with-faults] [--report PATH]
  ./tests/multipass-smoke.sh check [NAME ...]
  ./tests/multipass-smoke.sh cleanup NAME ...

说明：
  run      不传 --instance 时，为 Ubuntu 22.04/24.04 创建临时实例并在成功后清理；
           成功或失败均清理脚本创建的实例；只有明确传入 --keep 才保留现场。
           --instance 仅用于续跑已有的 *-test-* 临时实例，脚本不会删除外部实例。
           --with-uv 额外验证固定 uv 产物下载与 SHA256 校验，默认不启用。
           可通过 DEVOPS_TOOLKIT_UV_RELEASE_BASE_URL 指向 HTTPS 镜像的版本目录。
           --with-faults 在一次性实例中注入 SSH、UFW 和中断恢复故障。
           --report 写入不含凭据的机器可读验收报告；默认不写文件。
           宿主网络使用本地代理时，可用 MULTIPASS_TEST_PROXY 为 VM 设置临时 HTTP 代理。
           VM DNS 返回 Fake-IP 时，可用 MULTIPASS_TEST_HOSTS 临时覆盖受限的官方域名。
           镜像架构由 Multipass 和宿主决定；报告会记录宿主 uname 和每个 guest 的实际 uname。
  check    只检查实例状态、版本、架构、联网和 SSH 服务。
  cleanup  只删除由本脚本命名的 *-test-* 临时实例，先显示实例列表。

续跑临时实例示例：
  ./tests/multipass-smoke.sh run \
    --instance devops-toolkit-2204-test-YYYYMMDDhhmmss-PID
EOF
}

die() {
  echo "错误：$*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "找不到命令：$1"
}

validate_run_ansible_version() {
  local expected
  expected="$(sed -n 's/^readonly ANSIBLE_CORE_VERSION="\([0-9.]*\)"$/\1/p' "${ROOT_DIR}/install.sh")"
  [[ -n "${expected}" && "${ANSIBLE_CORE_VERSION}" == "${expected}" ]] || \
    die "VM 验收需要 ansible-core ${expected:-未知}，实际为 ${ANSIBLE_CORE_VERSION}；尚未创建实例。"
}

validate_test_hosts() {
  local entry host ip seen="," configured="${1:-${TEST_HOSTS}}"
  [[ -n "${configured}" ]] || return 0
  [[ "${configured}" != ,* && "${configured}" != *, && "${configured}" != *,,* ]] || \
    die "MULTIPASS_TEST_HOSTS 包含空映射"
  local -a entries
  IFS=',' read -r -a entries <<<"${configured}"
  ((${#entries[@]} > 0)) || die "MULTIPASS_TEST_HOSTS 不能为空列表"
  for entry in "${entries[@]}"; do
    [[ "${entry}" =~ ^(ports\.ubuntu\.com|download\.docker\.com)=([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || \
      die "MULTIPASS_TEST_HOSTS 只接受官方域名=IPv4，逗号分隔"
    host="${entry%%=*}"
    ip="${entry#*=}"
    [[ "${seen}" != *",${host},"* ]] || die "MULTIPASS_TEST_HOSTS 重复域名：${host}"
    seen="${seen}${host},"
    python3 -c 'import ipaddress, sys; assert ipaddress.IPv4Address(sys.argv[1]).is_global' \
      "${ip}" || die "MULTIPASS_TEST_HOSTS 只接受公网 IPv4：${ip}"
  done
}

read_ansible_core_version() {
  ansible-playbook --version | sed -n '1s/.*core \([0-9][0-9.]*\).*/\1/p'
}

instance_exists() {
  multipass list --format json | python3 -c '
import json
import sys

name = sys.argv[1]
data = json.load(sys.stdin)
raise SystemExit(0 if any(item["name"] == name for item in data["list"]) else 1)
' "$1"
}

is_disposable_name() {
  [[ "$1" =~ ^devops-toolkit-(2204|2404)-test-[0-9]{14}-[0-9]+$ ]]
}

check_instance() {
  local instance="$1"
  echo "==> 检查 ${instance}"
  multipass info "${instance}"
  # 单引号内的变量刻意在 VM 内展开，不在宿主机展开。
  # shellcheck disable=SC2016
  multipass exec "${instance}" -- sh -lc '
    set -eu
    . /etc/os-release
    printf "release=%s arch=" "$VERSION_ID"
    uname -m
    getent hosts github.com >/dev/null
    printf "internet=ok ssh="
    systemctl is-active ssh
  '
}

assert_instance_image() {
  local instance="$1" expected_version
  case "${instance}" in
    devops-toolkit-2204-test-*) expected_version=22.04 ;;
    devops-toolkit-2404-test-*) expected_version=24.04 ;;
    *) die "无法识别临时实例的 Ubuntu 版本：${instance}" ;;
  esac
  # Expand OS variables in the guest, not on the host.
  # shellcheck disable=SC2016
  multipass exec "${instance}" -- sh -eu -c '
    . /etc/os-release
    test "$ID" = ubuntu && test "$VERSION_ID" = "$1"
  ' sh "${expected_version}" ||
    die "${instance}: 实际系统不是 Ubuntu ${expected_version}"
}

record_guest_architecture() {
  local instance="$1" architecture normalized host_normalized previous
  local previous_architecture previous_normalized
  architecture="$(multipass exec "${instance}" -- uname -m)" || \
    die "${instance}: 无法读取 guest 实际架构"
  case "${architecture}" in
    x86_64|amd64) normalized="amd64" ;;
    aarch64|arm64) normalized="arm64" ;;
    *) die "${instance}: 不支持的 guest 架构：${architecture}" ;;
  esac
  case "${HOST_ARCH}" in
    x86_64|amd64) host_normalized="amd64" ;;
    aarch64|arm64) host_normalized="arm64" ;;
    *) die "不支持的宿主架构：${HOST_ARCH}" ;;
  esac
  [[ "${host_normalized}" == "${normalized}" ]] || \
    die "宿主/guest 架构不一致：host=${HOST_ARCH}，${instance}=${architecture}"
  if ((${#GUEST_ARCHITECTURES[@]} > 0)); then
    for previous in "${GUEST_ARCHITECTURES[@]}"; do
      previous_architecture="${previous#*=}"
      case "${previous_architecture}" in
        x86_64|amd64) previous_normalized="amd64" ;;
        aarch64|arm64) previous_normalized="arm64" ;;
        *) die "不支持的既有 guest 架构：${previous}" ;;
      esac
      [[ "${previous_normalized}" == "${normalized}" ]] || \
        die "Ubuntu 22.04/24.04 guest 架构不一致：${previous}, ${instance}=${architecture}"
    done
  fi
  GUEST_ARCHITECTURES+=("${instance}=${architecture}")
  echo "${instance}: guest 实际架构 ${architecture}（${normalized}）"
}

cleanup_instances() {
  local instance
  (($# > 0)) || die "cleanup 至少需要一个实例名"
  for instance in "$@"; do
    is_disposable_name "${instance}" || \
      die "拒绝删除非临时实例：${instance}"
    instance_exists "${instance}" || die "实例不存在：${instance}"
    multipass list
  done
  for instance in "$@"; do
    multipass stop --force "${instance}" || true
    multipass delete --purge "${instance}"
  done
}

cleanup_created_instances() {
  local instance cleanup_status=0
  ((${#CREATED_INSTANCES[@]} > 0)) || return 0
  multipass list --format json >/dev/null || return 1
  for instance in "${CREATED_INSTANCES[@]}"; do
    if ! is_disposable_name "${instance}"; then
      echo "错误：拒绝自动清理非临时实例：${instance}" >&2
      cleanup_status=1
      continue
    fi
    if instance_exists "${instance}"; then
      multipass stop --force "${instance}" || true
      if ! multipass delete --purge "${instance}"; then
        cleanup_status=1
      fi
    fi
  done
  return "${cleanup_status}"
}

write_report() {
  local result="$1" cleanup_status="$2" report_tmp instance_csv architecture_csv
  [[ -n "${REPORT_FILE}" ]] || return 0
  if ((${#ACTIVE_INSTANCES[@]} > 0)); then
    instance_csv="$(IFS=,; echo "${ACTIVE_INSTANCES[*]}")"
  else
    instance_csv="unknown"
  fi
  if ((${#GUEST_ARCHITECTURES[@]} > 0)); then
    architecture_csv="$(IFS=,; echo "${GUEST_ARCHITECTURES[*]}")"
  else
    architecture_csv="unknown"
  fi
  mkdir -p "$(dirname "${REPORT_FILE}")"
  report_tmp="${REPORT_FILE}.tmp.$$"
  umask 022
  cat >"${report_tmp}" <<EOF
schema=2
result=${result}
source_sha=${SOURCE_SHA}
source_dirty=${SOURCE_DIRTY}
started_at=${STARTED_AT}
finished_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
ansible_core=${ANSIBLE_CORE_VERSION}
host_system=${HOST_SYSTEM}
host_arch=${HOST_ARCH}
ubuntu_images=22.04,24.04
instances=${instance_csv}
guest_architectures=${architecture_csv}
managed_ssh_port=${MANAGED_SSH_PORT}
test_uv=${TEST_UV}
test_faults=${TEST_FAULTS}
test_hosts=${TEST_HOSTS}
last_stage=${CURRENT_STAGE}
cleanup_status=${cleanup_status}
EOF
  chmod 0644 "${report_tmp}"
  mv "${report_tmp}" "${REPORT_FILE}"
}

report_exit() {
  local status="$1" final_status cleanup_status result
  final_status="${status}"
  cleanup_status="not-owned"
  if ((${#CREATED_INSTANCES[@]} > 0)); then
    if ((KEEP_INSTANCES == 1)); then
      cleanup_status="skipped-by-request"
    elif cleanup_created_instances; then
      cleanup_status="passed"
    else
      cleanup_status="failed"
      final_status=1
    fi
  fi
  if [[ -n "${SSH_CONTROL_DIR}" && -d "${SSH_CONTROL_DIR}" ]]; then
    rm -rf -- "${SSH_CONTROL_DIR}"
  fi
  result="passed"
  ((final_status == 0)) || result="failed"
  if ! write_report "${result}" "${cleanup_status}"; then
    echo "错误：无法写入 Multipass 验收报告：${REPORT_FILE}" >&2
    final_status=1
  fi
  if ((KEEP_INSTANCES == 1)); then
    echo "测试工件保留在：${WORK_DIR}"
    printf '临时实例已按明确请求保留。确认后清理：%q cleanup' "$0"
    printf ' %q' "${CREATED_INSTANCES[@]}"
    printf '\n'
  elif [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
    rm -rf -- "${WORK_DIR}"
  fi
  trap - EXIT
  exit "${final_status}"
}

validate_transfer() {
  local instance="$1"
  local remote_marker="/tmp/devops-toolkit-${RUN_ID}-TODO.md"
  multipass transfer "${ROOT_DIR}/TODO.md" "${instance}:${remote_marker}"
  multipass exec "${instance}" -- sh -eu -c \
    "test -s '${remote_marker}'; rm -f '${remote_marker}'"
  echo "${instance}: 项目标记文件传输验证通过"
}

configure_test_proxy() {
  local instance="$1"
  [[ -n "${TEST_PROXY}" ]] || return 0
  [[ "${TEST_PROXY}" =~ ^http://[A-Za-z0-9.:-]+$ ]] || \
    die "MULTIPASS_TEST_PROXY 只接受不含凭据的 http://host:port"
  multipass exec "${instance}" -- sudo sh -eu -c "
    cat >/etc/apt/apt.conf.d/99-devops-toolkit-test-proxy <<'EOF'
Acquire::http::Proxy \"${TEST_PROXY}\";
Acquire::https::Proxy \"${TEST_PROXY}\";
EOF
    cat >/etc/environment <<'EOF'
http_proxy=\"${TEST_PROXY}\"
https_proxy=\"${TEST_PROXY}\"
HTTP_PROXY=\"${TEST_PROXY}\"
HTTPS_PROXY=\"${TEST_PROXY}\"
no_proxy=\"localhost,127.0.0.1,::1\"
NO_PROXY=\"localhost,127.0.0.1,::1\"
EOF
  "
  echo "${instance}: 已配置一次性 VM 测试代理 ${TEST_PROXY}"
}

configure_test_hosts() {
  local instance="$1" entry host ip
  [[ -n "${TEST_HOSTS}" ]] || return 0
  local -a entries
  IFS=',' read -r -a entries <<<"${TEST_HOSTS}"
  for entry in "${entries[@]}"; do
    host="${entry%%=*}"
    ip="${entry#*=}"
    multipass exec "${instance}" -- sudo sh -c \
      "grep -Fqx '${ip} ${host}' /etc/hosts || printf '%s\\n' '${ip} ${host}' >>/etc/hosts"
  done
  echo "${instance}: 已加入一次性 VM 测试 DNS 覆盖：${TEST_HOSTS}"
}

prepare_root_key() {
  local instance="$1"
  local public_key_file="$2"
  local remote_key="/tmp/devops-toolkit-${RUN_ID}.pub"
  multipass transfer "${public_key_file}" "${instance}:${remote_key}"
  multipass exec "${instance}" -- sudo sh -eu -c "
    install -d -m 0700 /root/.ssh
    touch /root/.ssh/authorized_keys
    chmod 0600 /root/.ssh/authorized_keys
    key=\$(cat '${remote_key}')
    grep -Fqx \"\${key}\" /root/.ssh/authorized_keys || printf '%s\\n' \"\${key}\" >>/root/.ssh/authorized_keys
    rm -f '${remote_key}'
  "
}

instance_ip() {
  multipass info "$1" --format json | \
    python3 -c 'import json,sys; d=json.load(sys.stdin); print(next(iter(d["info"].values()))["ipv4"][0])'
}

write_inventory() {
  local path="$1"
  local name="$2"
  local ip="$3"
  local port="$4"
  local key_file="$5"
  local known_hosts="$6"
  local user="${7:-root}"
  cat >"${path}" <<EOF
[ubuntu_servers]
${name} ansible_host=${ip} ansible_user=${user} ansible_port=${port} ansible_ssh_private_key_file=${key_file} ansible_ssh_common_args='-o UserKnownHostsFile=${known_hosts} -o IdentitiesOnly=yes'
EOF
}

assert_recap_clean() {
  local log_file="$1"
  local recap
  recap="$(grep -E 'changed=[0-9]+.*unreachable=[0-9]+.*failed=[0-9]+' "${log_file}" | tail -n 1 || true)"
  [[ -n "${recap}" ]] || die "无法识别 Ansible PLAY RECAP：${log_file}"
  if grep -Eq 'changed=[1-9][0-9]*|unreachable=[1-9][0-9]*|failed=[1-9][0-9]*' <<<"${recap}"; then
    die "第二次执行不是零变更：${recap}"
  fi
  echo "幂等验证通过：${recap}"
}

verify_result() {
  local instance="$1"
  local ip="$2"
  local key_file="$3"
  local known_hosts="$4"

  ssh -F /dev/null -i "${key_file}" -o IdentitiesOnly=yes \
    -o "UserKnownHostsFile=${known_hosts}" -p "${MANAGED_SSH_PORT}" \
    "${TARGET_USER}@${ip}" true
  ssh -F /dev/null -i "${key_file}" -o IdentitiesOnly=yes \
    -o "UserKnownHostsFile=${known_hosts}" -p "${MANAGED_SSH_PORT}" \
    "${TARGET_USER}@${ip}" sudo env \
    TARGET_USER="${TARGET_USER}" MANAGED_SSH_PORT="${MANAGED_SSH_PORT}" \
    TEST_UV="${TEST_UV}" sh -eu -s <<'EOF'
id "$TARGET_USER" >/dev/null
test -s "/home/$TARGET_USER/.ssh/authorized_keys"
sshd -T | grep -Eq "^port ${MANAGED_SSH_PORT}$"
sshd -T | grep -Eq '^passwordauthentication no$'
grep -Fxq 'PasswordAuthentication no' /etc/ssh/sshd_config.d/99-devops-toolkit.conf
grep -Fxq 'KbdInteractiveAuthentication no' /etc/ssh/sshd_config.d/99-devops-toolkit.conf
if [ "${MANAGED_SSH_PORT}" != 22 ]; then
  ! ss -H -ltn "sport = :22" | grep -q .
fi
ufw status | grep -Fq "Status: active"
# UFW converges through the managed application profile, so "ufw status" lists the
# profile name rather than the raw port. Assert the port via the profile itself.
ufw app info DevOpsToolkit | grep -Fq "${MANAGED_SSH_PORT}/tcp"
if [ "${MANAGED_SSH_PORT}" != 22 ]; then
  ! ufw app info DevOpsToolkit | grep -Eq '(^|[|,[:space:]])22/tcp([|,[:space:]]|$)'
fi
systemctl is-active --quiet docker
systemctl is-enabled --quiet docker
systemctl is-active --quiet nginx
systemctl is-enabled --quiet nginx
id -nG "$TARGET_USER" | tr " " "\n" | grep -Fxq docker
if [ "$TEST_UV" = 1 ]; then
  test -x "/home/$TARGET_USER/.local/bin/uv"
fi
EOF
  echo "${instance}: 用户、SSH、UFW、Docker、Nginx 验证通过"
}

ssh_as_target() {
  local ip="$1"
  local key_file="$2"
  local known_hosts="$3"
  shift 3
  ssh -F /dev/null -i "${key_file}" -o IdentitiesOnly=yes \
    -o "UserKnownHostsFile=${known_hosts}" -p "${MANAGED_SSH_PORT}" \
    "${TARGET_USER}@${ip}" "$@"
}

run_fault_injections() {
  local instance="$1"
  local ip="$2"
  local key_file="$3"
  local known_hosts="$4"
  local inventory="$5"
  local vars_file="$6"
  local work_dir="$7"
  local invalid_vars="${work_dir}/${instance}-invalid-ssh-vars.yml"
  local invalid_log="${work_dir}/${instance}-invalid-ssh.log"
  local recovery_log="${work_dir}/${instance}-fault-recovery.log"
  local firewall_log="${work_dir}/${instance}-firewall-recovery.log"
  local partial_playbook="${work_dir}/${instance}-partial-account.yml"
  local partial_log="${work_dir}/${instance}-partial-account.log"
  local resume_first_log="${work_dir}/${instance}-resume-first.log"
  local resume_log="${work_dir}/${instance}-resume-second.log"
  local occupied_playbook="${work_dir}/${instance}-occupied-port.yml"
  local occupied_log="${work_dir}/${instance}-occupied-port.log"
  local occupied_port=2223
  local resume_user="${TARGET_USER}_resume"

  [[ "${MANAGED_SSH_PORT}" != 2223 ]] || occupied_port=2224

  echo "==> ${instance}: 故障注入（无效 SSH 配置不得重启）"
  CURRENT_STAGE="${instance}:invalid-sshd"
  cp "${vars_file}" "${invalid_vars}"
  printf '\ndisable_root_login: true\n' >>"${invalid_vars}"
  printf 'DefinitelyInvalidDirective yes\n' | \
    ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
      sudo tee /etc/ssh/sshd_config.d/98-devops-toolkit-fault.conf >/dev/null
  if "${ROOT_DIR}/bin/ubuntu-bootstrap" "${inventory}" "${TARGET_USER}" \
      -e "@${invalid_vars}" >"${invalid_log}" 2>&1; then
    die "${instance}: 无效 SSH 配置没有阻止 Playbook"
  fi
  grep -Fq 'Validate the complete OpenSSH configuration before handlers run' \
    "${invalid_log}" || die "${instance}: SSH 故障没有在预重启校验任务中失败"
  ssh_as_target "${ip}" "${key_file}" "${known_hosts}" true
  ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
    sudo rm -f /etc/ssh/sshd_config.d/98-devops-toolkit-fault.conf
  if ! "${ROOT_DIR}/bin/ubuntu-bootstrap" "${inventory}" "${TARGET_USER}" \
      -e "@${vars_file}" >"${recovery_log}" 2>&1; then
    tail -n 60 "${recovery_log}" >&2
    die "${instance}: SSH 故障恢复重跑失败"
  fi
  echo "${instance}: SSH 预重启校验与恢复通过"

  echo "==> ${instance}: 故障注入（陈旧 UFW profile）"
  CURRENT_STAGE="${instance}:firewall-recovery"
  ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
    sudo sh -eu -s -- "${MANAGED_SSH_PORT}" <<'EOF'
managed_ssh_port="$1"
guest_arch="$(dpkg --print-architecture)"
ufw --force disable
ufw --force reset
cp /etc/apt/keyrings/docker.asc /etc/apt/keyrings/docker.gpg
printf '%s\n' \
  "deb [arch=${guest_arch} signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu jammy stable" \
  >/etc/apt/sources.list.d/docker-legacy-test.list
ufw allow "${managed_ssh_port}/tcp" comment 'Existing SSH rule'
ufw allow 80/tcp comment 'Existing HTTP rule'
ufw allow 443/tcp comment 'Existing HTTPS rule'
cat >/etc/ufw/applications.d/devopstoolkit <<'PROFILE'
[DevOpsToolkit]
title=Stale DevOpsToolkit profile
description=Fault injected by the disposable Multipass test
ports=65000/tcp
PROFILE
ufw allow DevOpsToolkit
EOF
  if ! "${ROOT_DIR}/bin/ubuntu-bootstrap" "${inventory}" "${TARGET_USER}" \
      -e "@${vars_file}" >"${firewall_log}" 2>&1; then
    tail -n 60 "${firewall_log}" >&2
    die "${instance}: UFW 故障恢复重跑失败"
  fi
  ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
    sudo ufw app info DevOpsToolkit | grep -Fq "${MANAGED_SSH_PORT}/tcp"
  if ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
      sudo grep -Fq 'download.docker.com/linux/ubuntu' \
      /etc/apt/sources.list.d/docker-legacy-test.list; then
    die "${instance}: 旧 Docker APT 源没有被受管 deb822 源收敛"
  fi
  ssh_as_target "${ip}" "${key_file}" "${known_hosts}" true
  echo "${instance}: UFW profile 与旧 Docker APT 源冲突恢复，SSH 仍可达"

  echo "==> ${instance}: 故障注入（新 SSH 端口被其他服务占用）"
  CURRENT_STAGE="${instance}:occupied-ssh-port"
  cat >"${occupied_playbook}" <<EOF
---
- name: Refuse an occupied desired SSH port
  hosts: ubuntu_servers
  gather_facts: true
  vars_files:
    - ${ROOT_DIR}/ansible/group_vars/all.yml
  roles:
    - role: ssh_security
EOF
  ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
    sudo systemd-run --unit=devops-toolkit-test-port --collect \
      /usr/bin/python3 -m http.server "${occupied_port}" >/dev/null
  local listen_attempt=0
  until ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
      sudo ss --tcp --listening --numeric "sport = :${occupied_port}" | \
      grep -Fq ":${occupied_port}"; do
    ((listen_attempt += 1))
    ((listen_attempt < 10)) || die "${instance}: 故障服务未监听 ${occupied_port}"
    sleep 1
  done
  if ansible-playbook -i "${inventory}" "${occupied_playbook}" \
      -e "@${vars_file}" -e "target_user=${TARGET_USER}" \
      -e "ssh_port=${occupied_port}" >"${occupied_log}" 2>&1; then
    die "${instance}: 被占用的新 SSH 端口没有阻止切换"
  fi
  grep -Fq "Refusing to move SSH to occupied port ${occupied_port}" "${occupied_log}" || \
    die "${instance}: 端口占用没有触发预期的安全拒绝"
  ssh_as_target "${ip}" "${key_file}" "${known_hosts}" true
  ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
    sudo systemctl stop devops-toolkit-test-port
  echo "${instance}: 被占用端口安全拒绝，原 SSH 连接仍可达"

  echo "==> ${instance}: 故障注入（部分账户状态后完整重跑）"
  CURRENT_STAGE="${instance}:interrupted-bootstrap"
  cat >"${partial_playbook}" <<EOF
---
- name: Create a controlled partial bootstrap state
  hosts: ubuntu_servers
  gather_facts: true
  vars_files:
    - ${ROOT_DIR}/ansible/group_vars/all.yml
  roles:
    - role: account_create
  post_tasks:
    - name: Simulate interruption after account creation
      ansible.builtin.fail:
        msg: Controlled interruption for idempotence testing
EOF
  if ansible-playbook -i "${inventory}" "${partial_playbook}" \
      -e "target_user=${resume_user}" -e "@${vars_file}" >"${partial_log}" 2>&1; then
    die "${instance}: 受控中断没有按预期失败"
  fi
  grep -Fq 'Controlled interruption for idempotence testing' "${partial_log}" || \
    die "${instance}: 未观察到受控中断标记"
  CURRENT_STAGE="${instance}:resume-bootstrap"
  if ! "${ROOT_DIR}/bin/ubuntu-bootstrap" "${inventory}" "${resume_user}" \
      -e "@${vars_file}" >"${resume_first_log}" 2>&1; then
    tail -n 60 "${resume_first_log}" >&2
    die "${instance}: 中断后的首次完整重跑失败"
  fi
  CURRENT_STAGE="${instance}:resume-idempotence"
  "${ROOT_DIR}/bin/ubuntu-bootstrap" "${inventory}" "${resume_user}" \
    -e "@${vars_file}" | tee "${resume_log}"
  assert_recap_clean "${resume_log}"
  ssh -F /dev/null -i "${key_file}" -o IdentitiesOnly=yes \
    -o "UserKnownHostsFile=${known_hosts}" -p "${MANAGED_SSH_PORT}" \
    "${resume_user}@${ip}" sudo true
  echo "${instance}: 中断后的完整重跑与二次幂等验证通过"
}

run_instance() {
  local instance="$1"
  local work_dir="$2"
  local key_file="$3"
  local public_key_file="${key_file}.pub"
  local known_hosts="${work_dir}/${instance}.known_hosts"
  local initial_inventory="${work_dir}/${instance}-initial.ini"
  local managed_inventory="${work_dir}/${instance}-managed.ini"
  local target_inventory="${work_dir}/${instance}-target.ini"
  local vars_file="${work_dir}/${instance}-vars.yml"
  local second_log="${work_dir}/${instance}-second.log"
  local unverified_log="${work_dir}/${instance}-unverified-key.log"
  local firewall_injection_log="${work_dir}/${instance}-finalize-firewall-injection.log"
  local wrong_key_file="${work_dir}/${instance}-wrong-key"
  local wrong_key_log="${work_dir}/${instance}-wrong-key.log"
  local root_disabled_log="${work_dir}/${instance}-root-disabled.log"
  local ip public_key initial_port

  check_instance "${instance}"
  assert_instance_image "${instance}"
  record_guest_architecture "${instance}"
  validate_transfer "${instance}"
  configure_test_proxy "${instance}"
  configure_test_hosts "${instance}"
  prepare_root_key "${instance}" "${public_key_file}"
  ip="$(instance_ip "${instance}")"
  public_key="$(cat "${public_key_file}")"
  cat >"${vars_file}" <<EOF
---
target_authorized_keys:
  - ${public_key}
ssh_port: ${MANAGED_SSH_PORT}
disable_password_auth: true
target_passwordless_sudo: true
install_docker: true
install_nginx: true
install_linuxbrew: false
configure_shell: false
configure_git: false
configure_node: false
configure_go: false
configure_homebrew_environment: false
configure_wsl_integration: false
configure_uv: $([[ "${TEST_UV}" == 1 ]] && echo true || echo false)
EOF

  initial_port=22
  if ! ssh-keyscan -T 3 -p "${initial_port}" -H "${ip}" >"${known_hosts}" 2>/dev/null; then
    initial_port="${MANAGED_SSH_PORT}"
    ssh-keyscan -T 3 -p "${initial_port}" -H "${ip}" >"${known_hosts}" 2>/dev/null || \
      die "${instance}: SSH 22 和 ${MANAGED_SSH_PORT} 均不可达"
  fi
  write_inventory "${initial_inventory}" "${instance}" "${ip}" \
    "${initial_port}" "${key_file}" "${known_hosts}"

  echo "==> ${instance}: 首次配置（SSH ${initial_port} -> ${MANAGED_SSH_PORT}）"
  CURRENT_STAGE="${instance}:initial-bootstrap"
  "${ROOT_DIR}/bin/ubuntu-bootstrap" "${initial_inventory}" "${TARGET_USER}" \
    -e "@${vars_file}"

  # Keep the trusted old-port entry until the negative finalize check has
  # proved that fallback SSH remains reachable.
  ssh-keyscan -p "${MANAGED_SSH_PORT}" -H "${ip}" >>"${known_hosts}" 2>/dev/null
  write_inventory "${target_inventory}" "${instance}" "${ip}" \
    "${MANAGED_SSH_PORT}" "${key_file}" "${known_hosts}" "${TARGET_USER}"
  if ((TEST_FAULTS == 1)); then
    echo "==> ${instance}: 故障注入（错误私钥不得登录目标用户）"
    CURRENT_STAGE="${instance}:wrong-target-key"
    ssh-keygen -q -t ed25519 -N '' -C "devops-toolkit-negative-${RUN_ID}" \
      -f "${wrong_key_file}"
    if ssh -F /dev/null -i "${wrong_key_file}" -o IdentitiesOnly=yes \
        -o BatchMode=yes -o PreferredAuthentications=publickey \
        -o PasswordAuthentication=no -o ConnectTimeout=5 \
        -o "UserKnownHostsFile=${known_hosts}" -p "${MANAGED_SSH_PORT}" \
        "${TARGET_USER}@${ip}" true >"${wrong_key_log}" 2>&1; then
      die "${instance}: 错误私钥竟可登录目标用户"
    fi
    grep -Fq 'Permission denied' "${wrong_key_log}" || {
      tail -n 10 "${wrong_key_log}" >&2
      die "${instance}: 错误私钥负例未证明是认证失败"
    }
    ssh -F /dev/null -i "${key_file}" -o IdentitiesOnly=yes \
      -o "UserKnownHostsFile=${known_hosts}" -p "${initial_port}" \
      "root@${ip}" true || die "${instance}: 错误私钥后旧 SSH 连接不可达"
    echo "==> ${instance}: 故障注入（未确认密钥不得关闭旧 SSH 端口）"
    CURRENT_STAGE="${instance}:unverified-key"
    if "${ROOT_DIR}/bin/ubuntu-ssh-finalize" "${target_inventory}" "${TARGET_USER}" \
        -e "@${vars_file}" -e ssh_finalize_key_verified=false \
        >"${unverified_log}" 2>&1; then
      die "${instance}: 未确认密钥仍允许 SSH finalize"
    fi
    grep -Fq 'ssh_finalize_key_verified=true' "${unverified_log}" || \
      die "${instance}: 未确认密钥没有触发预期的安全拒绝"
    ssh -F /dev/null -i "${key_file}" -o IdentitiesOnly=yes \
      -o "UserKnownHostsFile=${known_hosts}" -p "${initial_port}" \
      "root@${ip}" test ! -e \
      /etc/ufw/applications.d/devopstoolkitsshfinalizeguard || \
      die "${instance}: 未确认密钥时已创建临时 UFW guard"
    ssh -F /dev/null -i "${key_file}" -o IdentitiesOnly=yes \
      -o "UserKnownHostsFile=${known_hosts}" -p "${initial_port}" \
      "root@${ip}" true || die "${instance}: 密钥确认失败后旧 SSH 连接不可达"
    echo "==> ${instance}: 故障注入（SSH 已切换、UFW profile 尚未更新）"
    CURRENT_STAGE="${instance}:finalize-firewall-failure"
    if "${ROOT_DIR}/bin/ubuntu-ssh-finalize" "${target_inventory}" "${TARGET_USER}" \
        -e "@${vars_file}" -e ssh_finalize_key_verified=true \
        -e devops_toolkit_vm_inject_firewall_update_failure=true \
        >"${firewall_injection_log}" 2>&1; then
      die "${instance}: UFW 故障注入没有使 finalize 失败"
    fi
    grep -Fq 'Injected failure before UFW application profile update' \
      "${firewall_injection_log}" || {
        tail -n 60 "${firewall_injection_log}" >&2
        die "${instance}: 未观察到预期的 UFW 故障注入"
      }
    grep -Fq "Fresh target-user SSH on port ${MANAGED_SSH_PORT} is reachable" \
      "${firewall_injection_log}" || \
      die "${instance}: finalize 失败时未验证新端口可达并输出恢复指引"
    ssh_as_target "${ip}" "${key_file}" "${known_hosts}" sudo true || \
      die "${instance}: UFW 更新失败后新端口普通用户不可管理"
    ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
      sudo sh -eu -s -- "${MANAGED_SSH_PORT}" "${initial_port}" <<'EOF' || \
      die "${instance}: UFW 更新失败后的监听、认证或防火墙状态不符合预期"
new_port="$1"
old_port="$2"
ss -H -ltn "sport = :${new_port}" | grep -q .
if [ "${old_port}" != "${new_port}" ]; then
  ! ss -H -ltn "sport = :${old_port}" | grep -q .
fi
sshd -T | grep -Fxq 'passwordauthentication no'
ufw status | grep -Fq 'Status: active'
ufw app info DevOpsToolkit | grep -Fq "${old_port}/tcp"
ufw app info DevOpsToolkitSSHFinalizeGuard | grep -Fq "${new_port}/tcp"
ufw show added | grep -Fq 'DevOpsToolkitSSHFinalizeGuard'
EOF
  fi
  echo "==> ${instance}: 从普通用户新端口执行 SSH finalize"
  CURRENT_STAGE="${instance}:ssh-finalize"
  "${ROOT_DIR}/bin/ubuntu-ssh-finalize" "${target_inventory}" "${TARGET_USER}" \
    -e "@${vars_file}" -e ssh_finalize_key_verified=true
  if ((TEST_FAULTS == 1)); then
    ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
      sudo test ! -e /etc/ufw/applications.d/devopstoolkitsshfinalizeguard || \
      die "${instance}: finalize 成功后临时 UFW profile 未清理"
    if ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
        sudo ufw show added | grep -Fq 'DevOpsToolkitSSHFinalizeGuard'; then
      die "${instance}: finalize 成功后临时 UFW 规则未清理"
    fi
  fi

  write_inventory "${managed_inventory}" "${instance}" "${ip}" \
    "${MANAGED_SSH_PORT}" "${key_file}" "${known_hosts}"

  echo "==> ${instance}: 第二次配置（幂等性）"
  CURRENT_STAGE="${instance}:second-bootstrap"
  "${ROOT_DIR}/bin/ubuntu-bootstrap" "${managed_inventory}" "${TARGET_USER}" \
    -e "@${vars_file}" | tee "${second_log}"

  assert_recap_clean "${second_log}"
  CURRENT_STAGE="${instance}:service-verification"
  verify_result "${instance}" "${ip}" "${key_file}" "${known_hosts}"
  CURRENT_STAGE="${instance}:fault-injections"
  if ((TEST_FAULTS == 1)); then
    run_fault_injections "${instance}" "${ip}" "${key_file}" "${known_hosts}" \
      "${managed_inventory}" "${vars_file}" "${work_dir}"
    echo "==> ${instance}: 显式禁用 root 登录后验证普通用户仍可管理"
    CURRENT_STAGE="${instance}:root-hardening"
    "${ROOT_DIR}/bin/ubuntu-ssh-finalize" "${target_inventory}" "${TARGET_USER}" \
      -e "@${vars_file}" -e ssh_finalize_key_verified=true \
      -e disable_root_login=true >"${root_disabled_log}" 2>&1 || {
        tail -n 60 "${root_disabled_log}" >&2
        die "${instance}: 禁用 root 登录失败"
      }
    ssh_as_target "${ip}" "${key_file}" "${known_hosts}" \
      sudo sshd -T | grep -Fxq 'permitrootlogin no' || \
      die "${instance}: OpenSSH 有效配置仍允许 root 登录"
    if ssh -F /dev/null -i "${key_file}" -o IdentitiesOnly=yes \
        -o BatchMode=yes -o ConnectTimeout=5 \
        -o "UserKnownHostsFile=${known_hosts}" -p "${MANAGED_SSH_PORT}" \
        "root@${ip}" true >"${root_disabled_log}" 2>&1; then
      die "${instance}: 显式禁用后 root 仍可登录"
    fi
    grep -Fq 'Permission denied' "${root_disabled_log}" || {
      tail -n 10 "${root_disabled_log}" >&2
      die "${instance}: root 登录负例未证明是认证拒绝"
    }
    ssh_as_target "${ip}" "${key_file}" "${known_hosts}" sudo true
  fi
}

parse_args() {
  if (($# > 0)) && [[ "$1" != --* ]]; then
    MODE="$1"
    shift
  fi
  case "${MODE}" in
    run)
      while (($# > 0)); do
        case "$1" in
          --instance)
            (($# >= 2)) || die "--instance 缺少实例名"
            REQUESTED_INSTANCES+=("$2")
            shift 2
            ;;
          --keep)
            KEEP_INSTANCES=1
            shift
            ;;
          --with-uv)
            TEST_UV=1
            shift
            ;;
          --with-faults)
            TEST_FAULTS=1
            shift
            ;;
          --report)
            (($# >= 2)) || die "--report 缺少路径"
            REPORT_FILE="$2"
            shift 2
            ;;
          -h|--help)
            usage
            exit 0
            ;;
          *) die "未知参数：$1" ;;
        esac
      done
      ;;
    check|cleanup)
      REQUESTED_INSTANCES=("$@")
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *) die "未知模式：${MODE}" ;;
  esac
}

main() {
  local instance
  parse_args "$@"
  require_command multipass
  require_command ansible-playbook
  require_command ssh
  require_command ssh-keygen
  require_command ssh-keyscan
  require_command python3
  validate_test_hosts "${TEST_HOSTS}"
  HOST_SYSTEM="$(uname -s)"
  HOST_ARCH="$(uname -m)"
  SOURCE_SHA="$(git -C "${ROOT_DIR}" rev-parse HEAD)"
  if [[ -n "$(git -C "${ROOT_DIR}" status --porcelain)" ]]; then
    SOURCE_DIRTY=true
  else
    SOURCE_DIRTY=false
  fi
  ANSIBLE_CORE_VERSION="$(read_ansible_core_version)"
  [[ -n "${ANSIBLE_CORE_VERSION}" ]] || die "无法识别 ansible-core 版本"

  if [[ "${MODE}" == check ]]; then
    ((${#REQUESTED_INSTANCES[@]} > 0)) || die "check 至少需要一个实例名"
    for instance in "${REQUESTED_INSTANCES[@]}"; do check_instance "${instance}"; done
    exit 0
  fi
  if [[ "${MODE}" == cleanup ]]; then
    cleanup_instances "${REQUESTED_INSTANCES[@]}"
    exit 0
  fi

  validate_run_ansible_version
  WORK_DIR="$(mktemp -d)"
  trap 'report_exit "$?"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  SSH_CONTROL_DIR="$(mktemp -d /tmp/devops-ssh.XXXXXX)"
  ssh-keygen -q -t ed25519 -N '' -C "devops-toolkit-multipass-${RUN_ID}" \
    -f "${WORK_DIR}/id_ed25519"

  if ((${#REQUESTED_INSTANCES[@]} > 0)); then
    for instance in "${REQUESTED_INSTANCES[@]}"; do
      is_disposable_name "${instance}" || \
        die "拒绝在长期实例 ${instance} 上执行配置测试；请使用 *-test-* 临时实例"
    done
    ACTIVE_INSTANCES=("${REQUESTED_INSTANCES[@]}")
  else
    ACTIVE_INSTANCES=(
      "devops-toolkit-2204-test-${RUN_ID}"
      "devops-toolkit-2404-test-${RUN_ID}"
    )
    for instance in "${ACTIVE_INSTANCES[@]}"; do
      if instance_exists "${instance}"; then
        die "拒绝覆盖已存在的临时实例：${instance}"
      fi
    done
    CREATED_INSTANCES=("${ACTIVE_INSTANCES[@]}")
    write_report running pending
    multipass launch 22.04 --name "${ACTIVE_INSTANCES[0]}" --cpus 2 --memory 3G --disk 15G
    multipass launch 24.04 --name "${ACTIVE_INSTANCES[1]}" --cpus 2 --memory 3G --disk 15G
  fi

  export ANSIBLE_CONFIG="${ROOT_DIR}/ansible/ansible.cfg"
  export ANSIBLE_LOCAL_TEMP="${WORK_DIR}/ansible-local"
  export ANSIBLE_SSH_CONTROL_PATH_DIR="${SSH_CONTROL_DIR}"
  unset ANSIBLE_REMOTE_TEMP
  mkdir -p "${ANSIBLE_LOCAL_TEMP}"

  for instance in "${ACTIVE_INSTANCES[@]}"; do
    run_instance "${instance}" "${WORK_DIR}" "${WORK_DIR}/id_ed25519"
  done

  CURRENT_STAGE="complete"
  echo "请求的 Multipass Ubuntu 实例测试全部通过。"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
