#!/usr/bin/env bash
set -euo pipefail

scan_project_public_key_candidates() {
  local repo_root="${1}"
  # Keep the historical long-key rule and add the standard 51-byte Ed25519
  # wire form, whose fixed prefix plus 32-byte key encodes as 68 base64 chars.
  local public_key_pattern='(ssh-(rsa|ed25519)|ecdsa-sha2-[^[:space:]]+|sk-[^[:space:]]+)[[:space:]]+AAAA[A-Za-z0-9+/]{80,}|ssh-ed25519[[:space:]]+AAAAC3NzaC1lZDI1NTE5AAAA[A-Za-z0-9+/]{44}'
  local candidate_list
  local relative
  local path
  local grep_status
  local scan_result=0

  if ! command -v git >/dev/null 2>&1; then
    echo "错误：SSH 公钥候选源扫描需要 Git，但 git 命令不可用。" >&2
    return 2
  fi
  if ! candidate_list="$(mktemp "${TMPDIR:-/tmp}/devops-toolkit-public-key.XXXXXX")"; then
    echo "错误：无法创建 SSH 公钥候选源清单。" >&2
    return 2
  fi
  if ! git -C "${repo_root}" ls-files -z -c -o --exclude-standard -- . \
    >"${candidate_list}"; then
    rm -f "${candidate_list}"
    echo "错误：无法通过 Git 枚举 SSH 公钥候选源，拒绝静默跳过。" >&2
    return 2
  fi

  while IFS= read -r -d '' relative; do
    case "${relative##*/}" in
      *.md|verify-ansible.sh)
        continue
        ;;
    esac
    path="${repo_root}/${relative}"
    [[ -f "${path}" ]] || continue
    if grep -HnE -- "${public_key_pattern}" "${path}"; then
      scan_result=1
      break
    else
      grep_status=$?
    fi
    if [[ "${grep_status}" -ne 1 ]]; then
      echo "错误：无法读取 SSH 公钥候选源：${relative}" >&2
      scan_result=2
      break
    fi
  done <"${candidate_list}"

  rm -f "${candidate_list}"
  return "${scan_result}"
}

# Focused tests source this file to exercise the real guard function without
# running the complete gate.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

cat >"${TMP_DIR}/inventory.ini" <<'EOF'
[ubuntu_servers]
ubuntu-test ansible_host=192.0.2.10 ansible_user=root

[user_only]
user-test ansible_host=192.0.2.11 ansible_user=developer
EOF

export ANSIBLE_CONFIG="${ROOT_DIR}/ansible/ansible.cfg"
export ANSIBLE_LOCAL_TEMP="${TMP_DIR}/local"
export ANSIBLE_REMOTE_TEMP="/tmp/devops-toolkit-ansible"

ansible-playbook --syntax-check -i 'localhost,' "${ROOT_DIR}/ansible/playbooks/wsl-bootstrap.yml"
ansible-playbook --syntax-check -i "${TMP_DIR}/inventory.ini" \
  "${ROOT_DIR}/ansible/playbooks/ubuntu-bootstrap.yml"
ansible-playbook --syntax-check -i "${TMP_DIR}/inventory.ini" \
  "${ROOT_DIR}/ansible/playbooks/ubuntu-ssh-finalize.yml"
ansible-playbook --syntax-check -i "${TMP_DIR}/inventory.ini" \
  "${ROOT_DIR}/ansible/playbooks/user-only.yml"
ansible-playbook --syntax-check -i "${TMP_DIR}/inventory.ini" \
  "${ROOT_DIR}/ansible/playbooks/user-only-remove.yml"

bash -n \
  "${ROOT_DIR}/bin/ansible-playbook" \
  "${ROOT_DIR}/bin/wsl-bootstrap" \
  "${ROOT_DIR}/bin/ubuntu-bootstrap" \
  "${ROOT_DIR}/bin/ubuntu-ssh-finalize" \
  "${ROOT_DIR}/bin/user-only" \
  "${ROOT_DIR}/bin/user-only-remove" \
  "${ROOT_DIR}/install.sh" \
  "${ROOT_DIR}/scripts/build-release.sh" \
  "${ROOT_DIR}/tests/test-installer.sh" \
  "${ROOT_DIR}/tests/test-release.sh" \
  "${ROOT_DIR}/tests/test-multipass-report.sh" \
  "${ROOT_DIR}/tests/test-verify-ansible-source-boundary.sh" \
  "${ROOT_DIR}/tests/verify-idempotence.sh" \
  "${ROOT_DIR}/tests/multipass-smoke.sh" \
  "${ROOT_DIR}/AcmeConfig/acme-init.sh" \
  "${ROOT_DIR}/AcmeConfig/acme-check.sh" \
  "${ROOT_DIR}/AcmeConfig/acme-cleanup.sh" \
  "${ROOT_DIR}/AcmeConfig/tests/vm-smoke.sh" \
  "${ROOT_DIR}/AcmeConfig/tests/vm-logrotate-smoke.sh" \
  "${ROOT_DIR}/AcmeConfig/tests/test-log-permissions.sh" \
  "${ROOT_DIR}/AcmeConfig/tests/test-validate-email.sh" \
  "${ROOT_DIR}/AcmeConfig/bin/acme-add" \
  "${ROOT_DIR}/AcmeConfig/bin/acme-list" \
  "${ROOT_DIR}/AcmeConfig/bin/acme-revoke"

python3 -c 'import sys; from pathlib import Path; p=Path(sys.argv[1]); compile(p.read_text(), str(p), "exec")' \
  "${ROOT_DIR}/bin/devops-toolkit"
python3 -c 'import sys; from pathlib import Path; p=Path(sys.argv[1]); compile(p.read_text(), str(p), "exec")' \
  "${ROOT_DIR}/bin/devops-toolkit-doctor"
python3 -c 'import sys; from pathlib import Path; p=Path(sys.argv[1]); compile(p.read_text(), str(p), "exec")' \
  "${ROOT_DIR}/bin/devops-toolkit-lifecycle"
python3 -c 'import sys; from pathlib import Path; p=Path(sys.argv[1]); compile(p.read_text(), str(p), "exec")' \
  "${ROOT_DIR}/AcmeConfig/libexec/acme-manager"
python3 "${ROOT_DIR}/scripts/verify-collection-lock.py" \
  --lock "${ROOT_DIR}/ansible/collections.lock.json" \
  --requirements "${ROOT_DIR}/ansible/requirements.yml"
python3 "${ROOT_DIR}/scripts/dependency-audit.py" \
  --output "${TMP_DIR}/dependency-audit.md"
grep -Fq '# DevOpsToolkit 月度依赖审计' "${TMP_DIR}/dependency-audit.md"
python3 -c 'import runpy, stat, sys; from pathlib import Path; m=runpy.run_path(sys.argv[1]); p=Path(sys.argv[2]); m["secure_write"](p, "{}\n"); assert stat.S_IMODE(p.stat().st_mode) == 0o600' \
  "${ROOT_DIR}/bin/devops-toolkit" "${TMP_DIR}/sensitive-vars.json"
python3 "${ROOT_DIR}/tests/test-wizard.py"
python3 "${ROOT_DIR}/tests/test-capabilities.py"
python3 "${ROOT_DIR}/tests/test-doctor.py"
python3 "${ROOT_DIR}/tests/test-user-profile.py"
python3 "${ROOT_DIR}/tests/test-orchestration.py"
python3 "${ROOT_DIR}/tests/test-vm-evidence.py"
python3 "${ROOT_DIR}/tests/test-verify-collection-lock.py"
python3 "${ROOT_DIR}/tests/test-dependency-audit.py"
python3 "${ROOT_DIR}/tests/test-release-inventory.py"
python3 "${ROOT_DIR}/tests/test-lifecycle.py"
python3 "${ROOT_DIR}/tests/test-multipass-release-acceptance.py"
python3 "${ROOT_DIR}/tests/test-ssh-security.py"
python3 "${ROOT_DIR}/AcmeConfig/tests/test_acme_manager.py"
bash "${ROOT_DIR}/AcmeConfig/tests/test-log-permissions.sh"
bash "${ROOT_DIR}/AcmeConfig/tests/test-validate-email.sh"
bash "${ROOT_DIR}/tests/test-verify-dev.sh"
bash "${ROOT_DIR}/tests/test-verify-ansible-source-boundary.sh"
"${ROOT_DIR}/bin/devops-toolkit" --help >/dev/null
[[ "$("${ROOT_DIR}/bin/devops-toolkit" --version)" == "development" ]]
# 主推入口是 bash -c "$(curl ... install.sh)"，此时 BASH_SOURCE 为空；
# 确保 set -u 下仍能运行 main（--help 在任何安装动作前退出）。
bash -c "$(cat "${ROOT_DIR}/install.sh")" install-sh-entrypoint --help >/dev/null
"${ROOT_DIR}/tests/test-installer.sh"
"${ROOT_DIR}/tests/test-release.sh"
"${ROOT_DIR}/tests/test-multipass-report.sh"

if ! grep -Fq "(umask 022; ln -s \"releases/\${release_version}\"" \
  "${ROOT_DIR}/install.sh" || \
   ! grep -Fq "(umask 022; ln -s \"\${current_link}/bin/devops-toolkit\"" \
  "${ROOT_DIR}/install.sh"; then
  echo "错误：安装器符号链接没有覆盖 macOS 的私有 umask，sudo 安装后普通用户将无法解析命令。" >&2
  exit 1
fi

release_workflow="${ROOT_DIR}/.github/workflows/release.yml"
if ! grep -Fq 'uses: ./.github/workflows/env-check.yml' "${release_workflow}" || \
   ! grep -Fq 'needs: quality' "${release_workflow}" || \
   ! grep -Fq 'needs: validate' "${release_workflow}" || \
   ! grep -Fq 'environment: release' "${release_workflow}" || \
   ! grep -Fq "git merge-base --is-ancestor \"\${GITHUB_SHA}\" refs/remotes/origin/main" \
     "${release_workflow}" || \
   ! grep -Fq -- "--notes \"Source commit: \${GITHUB_SHA}\"" "${release_workflow}"; then
  echo "错误：Release 未对同一 SHA 执行完整质量门禁、main 祖先检查或记录来源 SHA。" >&2
  exit 1
fi
if [[ -e "${ROOT_DIR}/.github/workflows/vm-smoke.yml" ]] || \
   grep -Eq 'vm-evidence|vm-smoke.yml|self-hosted' "${release_workflow}"; then
  echo "错误：Release 仍依赖每周自托管 VM runner。" >&2
  exit 1
fi
if grep -Fq -- '--break-system-packages' "${ROOT_DIR}/install.sh" || \
   ! grep -Fq 'ANSIBLE_CORE_VERSION="2.21.4"' "${ROOT_DIR}/install.sh" || \
   ! grep -Fq 'ensure_managed_runtime' "${ROOT_DIR}/install.sh" || \
   ! grep -Fq 'community.library_inventory_filtering_v1' "${ROOT_DIR}/ansible/requirements.yml"; then
  echo "错误：隔离 Ansible 2.21.4 runtime 或 collection 依赖锁定发生回退。" >&2
  exit 1
fi
if ! grep -Fq 'actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02' \
  "${release_workflow}" || \
   ! grep -Fq 'actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093' \
     "${release_workflow}" || \
   ! grep -Fq 'DEVOPS_TOOLKIT_COLLECTIONS_SOURCE:' "${release_workflow}" || \
   ! grep -Fq 'DEVOPS_TOOLKIT_COLLECTION_ARTIFACTS:' "${release_workflow}"; then
  echo "错误：Release workflow 没有把 validate job 的固定 collections 传给隔离的签名 job。" >&2
  exit 1
fi
if ! grep -Fq 'DEVOPS_TOOLKIT_COLLECTIONS_SOURCE' \
  "${ROOT_DIR}/scripts/build-release.sh" || \
   ! grep -Fq 'DEVOPS_TOOLKIT_COLLECTION_ARTIFACTS' \
     "${ROOT_DIR}/scripts/build-release.sh" || \
   ! grep -Fq '.bundled-collections' "${ROOT_DIR}/scripts/build-release.sh"; then
  echo "错误：Release 构建器没有强制打包固定 Ansible collections。" >&2
  exit 1
fi
if ! grep -Fq 'cron: "17 6 1 * *"' \
  "${ROOT_DIR}/.github/workflows/dependency-audit.yml" || \
   grep -Eq 'pull_request:|gh pr|auto-merge' \
     "${ROOT_DIR}/.github/workflows/dependency-audit.yml"; then
  echo "错误：月度依赖审计不是只读报告，或存在自动 PR/合并路径。" >&2
  exit 1
fi
if ! grep -Fq '使用 Release 内置 Ansible collections' "${ROOT_DIR}/install.sh" || \
   ! grep -Fq '旧版 Release 未内置 collections' "${ROOT_DIR}/install.sh"; then
  echo "错误：安装器没有区分内置 collections 与旧版 Galaxy 兼容路径。" >&2
  exit 1
fi
for entrypoint in wsl-bootstrap ubuntu-bootstrap ubuntu-ssh-finalize user-only user-only-remove; do
  if ! grep -Fq 'ANSIBLE_COLLECTIONS_PATH=' "${ROOT_DIR}/bin/${entrypoint}" || \
     ! grep -Fq 'ANSIBLE_COLLECTIONS_PATHS=' "${ROOT_DIR}/bin/${entrypoint}"; then
    echo "错误：${entrypoint} 没有加载 Release 内置 Ansible collections。" >&2
    exit 1
  fi
done

if [[ "${REQUIRE_QUALITY_TOOLS:-0}" == "1" ]] && ! command -v shellcheck >/dev/null 2>&1; then
  echo "错误：REQUIRE_QUALITY_TOOLS=1，但 shellcheck 不可用。" >&2
  exit 1
fi

if command -v shellcheck >/dev/null 2>&1; then
  shellcheck \
    "${ROOT_DIR}/install.sh" \
    "${ROOT_DIR}/bin/ansible-playbook" \
    "${ROOT_DIR}/bin/ubuntu-ssh-finalize" \
    "${ROOT_DIR}/scripts/build-release.sh" \
    "${ROOT_DIR}/tests/verify-ansible.sh" \
    "${ROOT_DIR}/tests/test-verify-ansible-source-boundary.sh" \
    "${ROOT_DIR}/tests/test-installer.sh" \
    "${ROOT_DIR}/tests/test-release.sh" \
    "${ROOT_DIR}/AcmeConfig/acme-init.sh" \
    "${ROOT_DIR}/AcmeConfig/acme-check.sh" \
    "${ROOT_DIR}/AcmeConfig/acme-cleanup.sh" \
    "${ROOT_DIR}/AcmeConfig/tests/vm-smoke.sh" \
    "${ROOT_DIR}/AcmeConfig/tests/vm-logrotate-smoke.sh" \
    "${ROOT_DIR}/AcmeConfig/tests/test-log-permissions.sh" \
    "${ROOT_DIR}/AcmeConfig/tests/test-validate-email.sh" \
    "${ROOT_DIR}/AcmeConfig/bin/acme-add" \
    "${ROOT_DIR}/AcmeConfig/bin/acme-list" \
    "${ROOT_DIR}/AcmeConfig/bin/acme-revoke"
fi

acme_init="${ROOT_DIR}/AcmeConfig/acme-init.sh"
acme_manager="${ROOT_DIR}/AcmeConfig/libexec/acme-manager"
if ! grep -Fq '    su acme acme' "${ROOT_DIR}/AcmeConfig/logrotate/acme"; then
  echo "错误：ACME 日志在 acme 可写目录中轮替，logrotate 必须以 acme 身份运行。" >&2
  exit 1
fi
if grep -Fq 'get.acme.sh' "${acme_init}" || \
   ! grep -Fq 'ACME_SH_COMMIT="807da6498377ee5e0cf43a78091f46f12dc59a89"' "${acme_init}" || \
   ! grep -Fq 'ACME_SH_ARCHIVE_SHA256="ddbe1bcbd1a44a2623a2af167ebdc678669e6e2eb396742f2d1d28e02dc14220"' "${acme_init}"; then
  echo "错误：AcmeConfig 必须下载固定提交并校验归档 SHA256，不得执行 get.acme.sh。" >&2
  exit 1
fi
if ! grep -Fq "usermod --groups \"\${ACME_SECRETS_GROUP}\" \"\${ACME_USER}\"" "${acme_init}" || \
   grep -Fq 'acme 在 ssl-cert' "${ROOT_DIR}/AcmeConfig/acme-check.sh"; then
  echo "错误：ACME 续期账户与证书消费者组没有保持隔离。" >&2
  exit 1
fi
if grep -nE 'shell[[:space:]]*=[[:space:]]*True|os[.]system' "${acme_manager}"; then
  echo "错误：ACME 管理器不得通过 shell 或拼接命令执行外部输入。" >&2
  exit 1
fi
if ! grep -Fq 'User=acme' "${ROOT_DIR}/AcmeConfig/systemd/acme-renew.service" || \
   ! grep -Fq 'User=root' "${ROOT_DIR}/AcmeConfig/systemd/acme-deploy.service" || \
   ! grep -Fq 'ReadWritePaths=/var/lib/acme/certs /var/lib/acme/deploy-queue /var/lib/acme/deploy-failed' \
     "${ROOT_DIR}/AcmeConfig/systemd/acme-deploy.service"; then
  echo "错误：ACME 续期与证书发布的 systemd 权限边界不完整。" >&2
  exit 1
fi

if grep -R -nE 'apt_key:|apt_repository:' "${ROOT_DIR}/ansible"; then
  echo "错误：统一实现中仍有已弃用的 APT 仓库模块。" >&2
  exit 1
fi

if ! grep -Fq 'download[.]docker[.]com/linux/ubuntu' \
  "${ROOT_DIR}/ansible/roles/docker/tasks/repository-cleanup.yml"; then
  echo "错误：Docker 角色没有收敛会与 deb822 Signed-By 冲突的旧 .list 源。" >&2
  exit 1
fi
if ! grep -Fq 'tasks_from: repository-cleanup' \
  "${ROOT_DIR}/ansible/playbooks/ubuntu-bootstrap.yml"; then
  echo "错误：Ubuntu bootstrap 没有在任何 apt 任务前清理冲突的旧 Docker 源。" >&2
  exit 1
fi

if grep -R -nE 'curl[^|]*\|[[:space:]]*(sh|bash)' "${ROOT_DIR}/ansible"; then
  echo "错误：Ansible 实现中仍在执行 curl pipe shell。" >&2
  exit 1
fi

if ! grep -Eq 'checksum:[[:space:]]+"sha256:' \
  "${ROOT_DIR}/ansible/roles/user_profile/tasks/main.yml"; then
  echo "错误：uv 下载没有强制 SHA256 校验。" >&2
  exit 1
fi

if ! grep -Eq '^docker_apt_gpg_sha256: "[0-9a-f]{64}"$' \
  "${ROOT_DIR}/ansible/group_vars/all.yml" || \
   ! grep -Fq 'checksum: "sha256:{{ docker_apt_gpg_sha256 }}"' \
     "${ROOT_DIR}/ansible/roles/docker/tasks/main.yml"; then
  echo "错误：Docker APT 签名公钥没有固定到受校验的 SHA256。" >&2
  exit 1
fi

if ! grep -Fq 'DEVOPS_TOOLKIT_UV_RELEASE_BASE_URL' \
  "${ROOT_DIR}/ansible/group_vars/all.yml"; then
  echo "错误：uv 下载没有统一的受控镜像环境变量入口。" >&2
  exit 1
fi

if ! grep -Fq 'name: "{{ firewall_managed_profile_name }}"' \
  "${ROOT_DIR}/ansible/roles/firewall/tasks/main.yml"; then
  echo "错误：UFW 规则没有通过 DevOpsToolkit 托管 profile 收敛。" >&2
  exit 1
fi

firewall_tasks="${ROOT_DIR}/ansible/roles/firewall/tasks/main.yml"
firewall_detect_line="$(grep -n -m1 'Detect an existing DevOpsToolkit-managed allow rule' \
  "${firewall_tasks}" | cut -d: -f1)"
firewall_template_line="$(grep -n -m1 'Publish the DevOpsToolkit-owned UFW application profile' \
  "${firewall_tasks}" | cut -d: -f1)"
firewall_reconcile_line="$(grep -n -m1 'Reconcile an existing managed profile' \
  "${firewall_tasks}" | cut -d: -f1)"
firewall_allow_line="$(grep -n -m1 'Allow the managed application profile' \
  "${firewall_tasks}" | cut -d: -f1)"
if [[ -z "${firewall_detect_line}" || -z "${firewall_template_line}" || \
      -z "${firewall_reconcile_line}" || -z "${firewall_allow_line}" ]] || \
   ((firewall_detect_line >= firewall_template_line || \
      firewall_template_line >= firewall_reconcile_line || \
      firewall_reconcile_line >= firewall_allow_line)); then
  echo "错误：UFW 必须先检测旧受管规则，再发布并收敛 profile，最后才允许新 profile。" >&2
  exit 1
fi
if ! grep -Fq 'when: firewall_managed_allow_rule_exists | bool' "${firewall_tasks}" || \
   ! grep -Fq 'when: not (firewall_managed_allow_rule_exists | bool)' "${firewall_tasks}"; then
  echo "错误：UFW 旧受管规则必须原地 app update，不能重复 allow 多端口 profile。" >&2
  exit 1
fi

# 锁定 SSH 两阶段事务：prepare 必须保留可信旧端口，finalize 必须从普通用户新端口连接执行；
# Ubuntu 22.10+ 的 ssh.socket 与传统 ssh.service 必须使用同一端口集合。
ssh_security_role="${ROOT_DIR}/ansible/roles/ssh_security"
if ! grep -Eq 'ListenStream=.*port' \
  "${ssh_security_role}/templates/ssh.socket-override.conf.j2" 2>/dev/null; then
  echo "错误：ssh_security 未通过 ssh.socket 绑定两阶段端口集合。" >&2
  exit 1
fi
# Ubuntu vendor units inherit BindIPv6Only=ipv6-only; the override must bind the
# IPv4 and IPv6 families explicitly and gate [::] on kernel IPv6 availability,
# otherwise an IPv6-disabled host fails the whole socket unit. The behavioral
# regression (prefix ports, mixed listeners, single/dual-stack rendering) lives
# in tests/test-ssh-security.py, invoked above.
if ! grep -Eq 'ListenStream=0\.0\.0\.0:' \
  "${ssh_security_role}/templates/ssh.socket-override.conf.j2" 2>/dev/null || \
   ! grep -Fq 'ListenStream=[::]:' \
  "${ssh_security_role}/templates/ssh.socket-override.conf.j2" 2>/dev/null || \
   ! grep -Fq 'ssh_ipv6_available' \
  "${ssh_security_role}/templates/ssh.socket-override.conf.j2" 2>/dev/null || \
   ! grep -Fq 'BindIPv6Only=ipv6-only' \
  "${ssh_security_role}/templates/ssh.socket-override.conf.j2" 2>/dev/null; then
  echo "错误：ssh.socket 覆盖未显式绑定 IPv4/IPv6 双栈或缺失 IPv6 可用性门控。" >&2
  exit 1
fi
if ! grep -Fq 'ssh.socket-override.conf.j2' \
  "${ssh_security_role}/tasks/configure.yml" 2>/dev/null; then
  echo "错误：ssh_security 的任务未写入 ssh.socket 端口覆盖文件。" >&2
  exit 1
fi
if ! grep -Fq 'AF_INET6' \
  "${ssh_security_role}/tasks/configure.yml" 2>/dev/null || \
   ! grep -Fq 'socket.SOCK_STREAM' \
  "${ssh_security_role}/tasks/configure.yml" 2>/dev/null; then
  echo "错误：ssh.socket 的 IPv6 可用性未通过真实 AF_INET6 绑定能力探针校验。" >&2
  exit 1
fi
if ! grep -Fq '/proc/' \
  "${ssh_security_role}/tasks/main.yml" 2>/dev/null || \
   ! grep -Fq 'ssh_listener_exe_probe' \
  "${ssh_security_role}/tasks/main.yml" 2>/dev/null; then
  echo "错误：SSH 端口占用检查未通过 /proc/PID/exe 正向确认监听进程。" >&2
  exit 1
fi
if ! grep -Eq 'name:[[:space:]]*ssh\.socket' \
  "${ssh_security_role}/handlers/main.yml" 2>/dev/null; then
  echo "错误：ssh_security 的 handler 未重启 ssh.socket，端口变更不会生效。" >&2
  exit 1
fi
if ! grep -Fq 'ssh_transition_connection_port' \
  "${ssh_security_role}/tasks/main.yml" 2>/dev/null || \
   ! grep -Fq "ansible_facts['user_id'] == target_user" \
  "${ssh_security_role}/tasks/finalize.yml" 2>/dev/null || \
   ! grep -Fq 'ansible.builtin.include_role:' \
  "${ROOT_DIR}/ansible/playbooks/ubuntu-ssh-finalize.yml" 2>/dev/null || \
   ! grep -Fq 'tasks_from: finalize' \
  "${ROOT_DIR}/ansible/playbooks/ubuntu-ssh-finalize.yml" 2>/dev/null || \
   ! grep -Fq 'firewall_prepare_allowed_ports' \
  "${ROOT_DIR}/ansible/playbooks/ubuntu-bootstrap.yml" 2>/dev/null; then
  echo "错误：SSH prepare/finalize 事务或旧端口 UFW 回退边界发生回退。" >&2
  exit 1
fi

if grep -R -nE 'version:[[:space:]]*(master|main)$' \
  "${ROOT_DIR}/ansible/roles"; then
  echo "错误：统一实现中仍有跟随上游分支的 Git 安装。" >&2
  exit 1
fi

if ! grep -Eq '^ohmyzsh_version:[[:space:]]+[0-9a-f]{40}$' \
  "${ROOT_DIR}/ansible/group_vars/all.yml" || \
   ! grep -Eq '^linuxbrew_version:[[:space:]]+[0-9a-f]{40}$' \
  "${ROOT_DIR}/ansible/group_vars/all.yml" || \
   ! grep -Eq '^goenv_source_commit:[[:space:]]+[0-9a-f]{40}$' \
  "${ROOT_DIR}/ansible/group_vars/all.yml" || \
   ! grep -Eq '^nvm_version:[[:space:]]+[0-9a-f]{40}$' \
  "${ROOT_DIR}/ansible/group_vars/all.yml"; then
  echo "错误：Oh My Zsh、Linuxbrew、goenv 源码或 NVM 没有固定到不可变提交。" >&2
  exit 1
fi

if grep -nE 'host_key_checking[[:space:]]*=[[:space:]]*False|become[[:space:]]*=[[:space:]]*True' \
  "${ROOT_DIR}/ansible/ansible.cfg"; then
  echo "错误：统一配置重新启用了不安全的全局设置。" >&2
  exit 1
fi

public_key_scan_status=0
scan_project_public_key_candidates "${ROOT_DIR}" || public_key_scan_status=$?
if [[ "${public_key_scan_status}" -eq 1 ]]; then
  echo "错误：仓库中发现疑似真实 SSH 公钥；请改用占位符或环境专用加密变量。" >&2
  exit 1
elif [[ "${public_key_scan_status}" -ne 0 ]]; then
  echo "错误：SSH 公钥候选源扫描未能完成，拒绝静默跳过。" >&2
  exit 1
fi

legacy_active_paths=(
  playbook.yml
  setup_wsl.yml
  host.ini.examples
  .zshrc.server
  ubuntu-server/ansible.cfg
  ubuntu-server/bootstrap.sh
  ubuntu-server/host.ini.example
  ubuntu-server/update.sh
  ubuntu-server/ServerMaintainRules
  wsl-dev/Brewfile
  wsl-dev/bootstrap.sh
  wsl-dev/uninstall.sh
  wsl-dev/update.sh
  ubuntu-server/ansible
  wsl-dev/ansible
)
for legacy_path in "${legacy_active_paths[@]}"; do
  if [[ -e "${ROOT_DIR}/${legacy_path}" ]]; then
    echo "错误：已归档的旧入口或资产重新出现在活跃路径：${legacy_path}" >&2
    exit 1
  fi
done

echo "统一 Ansible 入口静态验证通过。"
