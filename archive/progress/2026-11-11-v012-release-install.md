# v0.1.12 签名发布与 ARM64 安装验收

日期：2026-11-11。本文是脱敏历史摘要，只保留可复核的版本、提交、资产摘要和验收边界；
原始报告、命令日志和临时环境标识保留在受控发布记录中，不写入公开绝对路径。

## 发布事实

- [PR #28](https://github.com/sunpcm/DevOpsToolkit/pull/28) 集成 SSH、依赖 pin 和验证工具链改动；
  [PR #29](https://github.com/sunpcm/DevOpsToolkit/pull/29) 修复 Linux 系统安装对可信 venv 链接的判断。
- 最终来源提交：`9ef2afacadc60057d00df0be37ceb1cc72f530cb`。
- [v0.1.12](https://github.com/sunpcm/DevOpsToolkit/releases/tag/v0.1.12) 为非草稿、非预发布、
  不可变的正式 Release；三个固定名资产齐全。
- tarball SHA256：
  `0fb24d072b3e3b1c0abdeada384af0a56a4dd53a010a186f78977e27be0e182e`。
- Release 工作流五项 job 成功；使用配置的维护者完成受保护 Environment 审批，未修改保护规则，
  也未启用管理员绕过。
- 最终 VM 报告为 `result=passed`、`source_sha=9ef2afacadc60057d00df0be37ceb1cc72f530cb`、
  `source_dirty=false`，报告 SHA256 为
  `cd8274b4660913fad500389690afae64daad02c7f2094431c31aa0bd1ef0393e`；
  Release 审批回执记录了同一版本、SHA、报告摘要和 `APPROVED` 决定。

## 验证结果

- 发布前在精确来源提交 `9ef2afacadc60057d00df0be37ceb1cc72f530cb` 上，于一次性
  Ubuntu 22.04/24.04 ARM64 VM 完成源码门禁：`ansible-core 2.21.4`、故障恢复、
  uv 下载校验、二次幂等、新端口登录、禁用 root 后普通用户管理和清理均通过。
- `v0.1.11` 的普通用户安装通过；Linux `--system` 在切换 `current` 前因
  `lib64 -> lib` 链接自身权限误判而安全中止，没有替换当前版本。`v0.1.11` 标签和资产保持原样。
- `v0.1.12` 在 Ubuntu 24.04 ARM64 上完成三种正式签名安装：
  `user-upgrade`（从 `v0.1.11` 升级）、`user-fresh`、`system`。
- 三种模式均再次执行安装；已存在的 release、runtime 和 `.ready` 的 inode/mtime 保持不变，
  每次仍经过 SHA256 与 Sigstore 身份校验。
- Release tarball 及三种安装场景均核对为 3,728 个文件；全新正常 HOME 的普通用户补验
  无不可遍历工作目录告警，系统 launcher 可由普通用户执行，`doctor --no-network`
  的非网络检查通过。
- 2026-11-11 对脚本声明覆盖的 17 个依赖目标完成 OSV 查询，结果为 0 匹配、0 未完成。
  该结果不覆盖 Ansible collections、预编译二进制、apt/Homebrew、二进制 SBOM 和未登记传递依赖。

## 未覆盖范围

本轮没有验证真实 WSL2、amd64、macOS 系统模式、由已安装签名包执行完整 Playbook，以及
`v0.1.12` 的真实回滚/前滚。没有对生产服务器执行配置变更；安装只在专用可销毁 VM 中完成，
验收后实例已销毁。

2026-11-26 后续新增了限定范围的 ARM64 Multipass VM 和 x86_64 Docker 容器验收，不改变
本页记录的 2026-11-11 历史边界；详见
[2026-11-26 ARM64 真实 VM 记录](2026-11-26-v012-arm64-vm.md)和
[2026-11-26 x86_64 容器记录](2026-11-26-v012-amd64-container.md)。
