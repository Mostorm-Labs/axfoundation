# Windows 远程开发设备

连接后先读取本文件和 `.dev-environment.json`。通过其中的 `toolVersion` 找到 `tools\axfoundation\<version>` 下的工具和说明。运行 `doctor.ps1` 和 `status.ps1`，核对设备、账号、空间、会话、任务及运行路径。运行业务构建前再读仓库的 `AGENTS.md`。

- `repos\<project>` 是主源码。使用 `worktrees\<project>\<task>` 隔离并行任务。每次重连沿用原任务 ID。
- 将可再生输出放在 `build\<project>\<task>` 下的目标、平台、架构和配置目录。工具与下载放 `tools` 和 `cache`，每个工作区单独维护中间产物和依赖安装目录。
- 在工作区写锁内修改或构建。部署包进入 `runtime\<project>\releases\<version>`。在授权交互会话中取得项目部署锁和设备前台锁后验证切换，保留当前和上一可用版本。
- 将日志和临时文件分别放在 `logs\<project>\<task>` 和 `temp\<project>\<task>`。预览清理并确认归属和占用。兼容目录联接保持原位，扫描和清理跳过联接。
- 设备专用设置写入 `.dev-environment.json` 的 `local`。共享规则见当前工具版本附带的文档。升级和回退使用已审核的包和独立的 SHA-256。
