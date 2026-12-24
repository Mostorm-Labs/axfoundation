# Windows 大屏远程开发

使用本仓库已审核的 axfoundation Windows Remote Dev 固定版本。接入时填写下面三个值并提交到仓库。

- 工具版本 `<exact-version>`
- 下载地址 `<exact-release-asset-url>`
- SHA-256 `<reviewed-64-hex-digest>`

发起 SSH 的 Agent 先查阅该版本的 README，核对主机身份并在发起端校验包后传输。重连沿用本仓库的项目 ID `<project-id>` 和任务 ID，想要新工作区时才选用新任务 ID。使用 `doctor.ps1` 与 `status.ps1` 核对工具、运行路径、占用及空间。

在工作区写锁内依照本仓库的构建说明运行 `<build-command>`。登记版本化工具链、目标、架构、平台和配置。业务包通过 `<package-command>` 生成完整发布目录及清单，由 `<health-script>` 验证真实进程及应用健康。设备所有者授权后才在指定交互会话切换。按该版本的文档预演回滚与清理。
