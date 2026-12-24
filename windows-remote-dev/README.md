# Windows 大屏远程开发

使用 Windows PowerShell 5.1 管理设备初始化、Git 工作区、构建目录和版本部署。业务仓库负责自己的构建、完整打包、产品守卫和健康检查。

## 发布包与版本固定

从已审核提交的仓库根目录执行以下命令。构建器需要 Python 3.9+，目标机运行工具只需要系统 PowerShell 5.1。

```powershell
$out = 'D:\axfoundation-release\0.1.0'
python windows-remote-dev/tools/build_release.py build --output $out
$asset = 'axfoundation-windows-remote-dev-0.1.0.zip'
$zip = Join-Path $out $asset
$sha256 = ((Get-Content -LiteralPath "$zip.sha256" -TotalCount 1) -split '\s+')[0]
python windows-remote-dev/tools/build_release.py verify $zip --sha256 $sha256
```

ZIP 使用固定条目顺序、未压缩数据、固定时间戳和权限。同一提交构建两次，SHA-256 应一致。包内 `release.json` 包含产品、精确版本、规范版本、配置结构版本及每个文件的长度和 SHA-256。发行时把 ZIP 及 `.zip.sha256` 附到 `windows-remote-dev-v0.1.0` 的 GitHub Release，并在可审阅的固定引用中记录完整提交和 ZIP SHA-256。下游调用前对照审核记录中的 SHA-256。私有仓库可在发起端用已登录的 `gh release download windows-remote-dev-v0.1.0 -R Mostorm-Labs/axfoundation --pattern '<asset-name>'` 下载。

## 从发起端首次连接

先向设备所有者核实 SSH 主机指纹、账号及目标盘符。使用已配置的 Windows OpenSSH 登录。以下命令中的 URL、SHA-256、SSH 账号和远端用户临时目录由部署方填写。示例把工具安装到 `D:\Dev`，第一次也可以省略 `-Root` 使用 `C:\Dev`。同一个账户的后续连接从 `%LOCALAPPDATA%\axfoundation\windows-remote-dev\device.json` 发现已登记路径。独立测试可传绝对 `-RegistrationDirectory`，并在该测试的所有命令里沿用它。

### macOS 发起端

```bash
device='dev-user@screen.example'
version='0.1.0'
asset="axfoundation-windows-remote-dev-$version.zip"
url="https://github.com/Mostorm-Labs/axfoundation/releases/download/windows-remote-dev-v$version/$asset"
sha256='<reviewed-64-hex-digest>'
local_stage=$(mktemp -d)
inbox="C:/Users/dev-user/AppData/Local/Temp/$(basename "$local_stage")"
root='D:\Dev'

curl --fail --location --output "$local_stage/$asset" "$url"
(cd "$local_stage" && printf '%s  %s\n' "$sha256" "$asset" | shasum -a 256 -c -) || exit 1
ssh "$device" hostname || exit 1

remote_ps() {
  local encoded
  encoded=$(printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n') || return 1
  ssh -n -T "$device" "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
}

remote_ps "\$ErrorActionPreference = 'Stop'; if (Test-Path -LiteralPath '$inbox') { exit 2 }; [void][IO.Directory]::CreateDirectory('$inbox')" || exit 1
scp "$local_stage/$asset" "${device}:$inbox/$asset" || exit 1
remote_ps "\$ErrorActionPreference = 'Stop'; \$ProgressPreference = 'SilentlyContinue'; if ((Get-FileHash -LiteralPath '$inbox/$asset').Hash -ne '$sha256') { exit 5 }; Expand-Archive -LiteralPath '$inbox/$asset' -DestinationPath '$inbox/bundle'; & '$inbox/bundle/bootstrap.ps1' -ExpectedVersion '$version' -Root '$root'; exit \$LASTEXITCODE"
```

如需 SFTP，把 `scp` 一行换成以下命令。`/C:/` 是 Windows SFTP 绝对路径写法。

```bash
printf 'put "%s" "/%s/%s"\n' "$local_stage/$asset" "$inbox" "$asset" | sftp -b - "$device" || exit 1
```

### Windows 发起端

```powershell
$ErrorActionPreference = 'Stop'
$device = 'dev-user@screen.example'
$sshClient = 'ssh.exe'
$version = '0.1.0'
$asset = "axfoundation-windows-remote-dev-$version.zip"
$url = "https://github.com/Mostorm-Labs/axfoundation/releases/download/windows-remote-dev-v$version/$asset"
$sha256 = '<reviewed-64-hex-digest>'
$upload = 'axfoundation-' + [guid]::NewGuid().ToString('N')
$inbox = "C:/Users/dev-user/AppData/Local/Temp/$upload"
$localStage = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) $upload)).FullName
$root = 'D:\Dev'
$zip = Join-Path $localStage $asset

Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $zip
if ((Get-FileHash -LiteralPath $zip).Hash -ne $sha256) { throw 'ZIP SHA-256 mismatch' }
& $sshClient $device hostname
if ($LASTEXITCODE) { throw 'SSH failed' }

function Invoke-RemotePowerShell([string]$Command) {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
    & $sshClient -n -T $device "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
    if ($LASTEXITCODE) { throw "Remote command exited $LASTEXITCODE" }
}

Invoke-RemotePowerShell "`$ErrorActionPreference = 'Stop'; if (Test-Path -LiteralPath '$inbox') { exit 2 }; [void][IO.Directory]::CreateDirectory('$inbox')"
scp.exe $zip "${device}:$inbox/$asset"
if ($LASTEXITCODE) { throw 'SCP failed' }
Invoke-RemotePowerShell "`$ErrorActionPreference = 'Stop'; `$ProgressPreference = 'SilentlyContinue'; if ((Get-FileHash -LiteralPath '$inbox/$asset').Hash -ne '$sha256') { exit 5 }; Expand-Archive -LiteralPath '$inbox/$asset' -DestinationPath '$inbox/bundle'; & '$inbox/bundle/bootstrap.ps1' -ExpectedVersion '$version' -Root '$root'; exit `$LASTEXITCODE"
```

如果内置 OpenSSH 已返回命令输出但连接仍未关闭，可以将 `$sshClient` 指向已安装的 Git for Windows OpenSSH，例如 `C:\Program Files\Git\usr\bin\ssh.exe`。

Windows 发起端也可以用 SFTP 替换传输步骤。

```powershell
$batch = Join-Path $localStage 'sftp.batch'
'put "{0}" "/{1}/{2}"' -f $zip.Replace('\', '/'), $inbox, $asset | Set-Content -LiteralPath $batch -Encoding Ascii
sftp.exe -b $batch $device
if ($LASTEXITCODE) { throw 'SFTP failed' }
```

命令中的执行策略只用于已校验包所在的 PowerShell 进程。初始化登记规范版本、实际根目录与 `local` 机器配置，保存设备已有的 `AGENTS.md`。将自定义阈值、工具路径、缓存路径和最低版本放在配置的 `local`。例如 `minimumVersions` 可设 `Git`、`MSVC`、`WindowsSDK`、`CMake`、`Ninja`、`Node`、`Python`、`DotNet`，`toolPaths` 用同样的名字配置已安装路径。`.NET` 检查 SDK 目录。`cachePaths` 可用绝对路径或 `{ "path": "D:\\Cache\\sdk", "version": "1.2.3" }` 登记已有缓存。磁盘默认阈值分别为 30、15、5 GiB。[设备模板](templates/device/AGENTS.md) · [配置示例](templates/dev-environment.example.json)

冲突时核对命令报告的根目录或路径，保留原配置、手工规则及联接。未知结构版本须用对应版本的工具检查。中断后用同一个固定包、账号和登记目录重试。发布目标目录只在完整校验后出现。异常退出可能留下独立的 `.incoming-*`，它不会作为已安装工具或运行版本使用。确认相关任务已退出后，由设备所有者检查并移除自己创建的残留目录。

## 重连、升级与工具回退

重连先查根目录。可以从已校验过的发起端留存包或已安装版本执行发现命令。

```powershell
$bundle = 'D:\Dev\tools\axfoundation\0.1.0' # 或已校验的上传 bundle
$location = & "$bundle\status.ps1" -Discover -Json | ConvertFrom-Json
if ($LASTEXITCODE) { throw 'Device registration must be checked' }
$tools = $location.toolsPath
& "$tools\doctor.ps1" -Json
& "$tools\status.ps1" -Json
```

升级时重复发起端下载、校验和传输流程，最后调用新上传目录的 `bootstrap.ps1 -ExpectedVersion <new-version> -Upgrade`。先审核目标版本和 `local` 配置。初始登记存在时可省略 `-Root`。旧版包和配置保留供回退。经授权运行 `bootstrap.ps1 -Action Rollback`，随后重新 `status.ps1 -Discover -Json` 取得生效目录。在切换工具版本前协调设备上的运行任务与持锁脚本。

## 工作区、构建与锁

`main` 对应 `repos\<project>`。其他稳定任务 ID 对应 `worktrees\<project>\<task>`。指定 `-ExpectedCommit` 可将本次检查固定到完整 Git 提交。注册后 `Inspect` 可以省略仓库和分支，仍会检查当前 Git 记录。兼容主仓库可用 `-AllowCompatibilityLink` 明确接入，工具读取目标仓库状态。并行任务不会在该兼容仓库内写入 Git worktree 元数据。私有仓库使用经授权的现有 SSH key、SSH agent 或 Git 凭据助手，URL 中使用普通仓库身份，便于状态和日志安全输出。

```powershell
$repo = 'git@github.com:Mostorm-Labs/your-repo.git'
& "$tools\workspace.ps1" -Action Ensure -Project sample -Task main -Repository $repo -Branch main
& "$tools\workspace.ps1" -Action Ensure -Project sample -Task task-42 -Repository $repo -Branch sample-task-42

$lock = "$tools\lock.ps1"
$workspace = "$tools\workspace.ps1"
$lease = & $lock -Action Acquire -Scope Workspace -Project sample -Task task-42 -Json | ConvertFrom-Json
if ($LASTEXITCODE) { throw 'Workspace is busy' }
try {
    $build = & $workspace -Action Build -Project sample -Task task-42 -LeaseId $lease.id `
        -Target demo -Platform windows -Architecture x64 -Configuration Release `
        -Generator Ninja -Toolchain 'msvc14.44-sdk10.0.26100-cmake3.31-ninja1.12' -Json | ConvertFrom-Json
    if ($LASTEXITCODE) { throw 'Build registration failed' }
    cmake -S $build.build.source -B $build.build.path -G Ninja -DCMAKE_BUILD_TYPE=Release
    if ($LASTEXITCODE) { throw 'CMake configuration failed' }
    cmake --build $build.build.path
    if ($LASTEXITCODE) { throw 'Build failed' }
} finally {
    & $lock -Action Release -Scope Workspace -Project sample -Task task-42 -LeaseId $lease.id
}
```

`-Toolchain` 应取自实际工具及 SDK 版本。可用 `-ToolchainFile` 登记所选文件及哈希，`-SourceDirectory` 指定仓库内相对源码目录。登记时检查路径、生成器、工具链及已有 CMakeCache。对于强制就地构建的项目，在工作区内用 `-InPlace -OutputDirectory <relative-path>` 记录实际输出。`Ensure` 和 `Inspect` 报告本地改动，`Build` 需要用 `-AllowDirty` 确认使用修改后的源码。可在同一个持锁 PowerShell 中首次 `Ensure`、登记并运行构建。每个工作区各自安装 `node_modules` 并维护可变产物，下载缓存和固定工具可共享。

工作区锁按项目和任务，部署锁按项目，前台锁由设备根目录内的全部项目共享。所有账号和自动化应使用该设备的同一管理根目录。`Acquire -Json` 返回 `id`、所有者进程和启动时间。直接从同一个长寿命 PowerShell 调用脚本可沿用当前 PID。独立的锁客户端可用 `-OwnerPid` 指定已确认的同账号长寿命进程，并在 `Heartbeat` 或 `Release` 时传相同 PID 和 `-LeaseId`。锁记录由 `lock.ps1 -Action List -Json` 或 `status.ps1` 查询。心跳超时用于诊断。重连后确认原进程已退出或 PID 已重用，才能用 `lock.ps1 -Action Recover -Scope <scope> -Project <project> -Task <task> -LeaseId <id>` 释放。

## 暂存、切换和回退

构建端准备完整可独立启动的版本目录和 `runtime-manifest.json`。使用以下结构。`bytes` 与 `sha256` 必须由每个真实文件计算。本清单之外的文件、重复成员和联接将拒绝。版本是不可变的路径标识。

```json
{
  "schemaVersion": 1,
  "project": "sample",
  "version": "1.2.3",
  "entrypoint": "Demo.exe",
  "arguments": [],
  "pathEntries": ["runtime/bin"],
  "guardCheck": "guard.ps1",
  "healthCheck": "health.ps1",
  "files": [
    { "path": "Demo.exe", "bytes": 0, "sha256": "<64-hex>" },
    { "path": "guard.ps1", "bytes": 0, "sha256": "<64-hex>" },
    { "path": "health.ps1", "bytes": 0, "sha256": "<64-hex>" },
    { "path": "runtime/bin/dependency.dll", "bytes": 0, "sha256": "<64-hex>" }
  ]
}
```

`entrypoint` 是实际长期运行的 EXE，工具只管理它自身进程。`pathEntries` 为可选的包内相对目录，校验后加入应用和钩子的子进程 PATH。将日志、用户数据和可变文件写入发布目录之外，使用仓库规定的参数或路径。健康钩子接受 `-ProcessId`、`-RuntimePath`、`-SessionId`，在同一 Windows 会话的隐藏 PowerShell 进程中验证业务就绪并以 0 表示通过。非零、超时或进程退出使切换失败。原始钩子输出不会进入工具日志，业务日志由项目控制。

可选的守卫另接收 `-Operation Deploy|Rollback|Recover`。切换前在项目部署锁及设备前台锁内调用当前包的守卫，首次或缺少该守卫时调用候选包的守卫。`RuntimePath` 是守卫所属的包，`ProcessId` 是核实的当前托管进程 PID，缺失时为 0。守卫遇到正在演示、投屏或归属未知应返回非零，前置守卫拒绝时流程保留原进程。一次切换提交后，其他项目无法在受管前台应用仍运行时切换。设备所有者须核实旧环境的演示或投屏是否可以结束。

```powershell
# 由 SSH 会话完成暂存，目标是 runtime\sample\releases\1.2.3
& "$tools\deploy.ps1" -Project sample -Task task-42 -Version 1.2.3 `
    -PackagePath 'D:\staging\sample-1.2.3' -ManifestSha256 '<reviewed-runtime-manifest-sha256>'

# 由获准的 Windows 桌面会话完成切换
$session = (Get-Process -Id $PID).SessionId
& "$tools\deploy.ps1" -Project sample -Task task-42 -Version 1.2.3 `
    -Activate -AuthorizeSwitch -Mode Foreground -SessionId $session
& "$tools\rollback.ps1" -Project sample -Task task-42 `
    -AuthorizeSwitch -Mode Foreground -SessionId $session
```

前台切换需要在指定的活动交互桌面中运行，SSH 会话可查询或暂存。团队已有经授权的交互式自动化入口时，可由其执行同一调用。暂存完成后保持文件版本独立。切换先验证入口和进程归属，再停止已登记进程，启动候选应用并检查健康，成功后原子更新 `current` 和 `previous`。失败时启动原可用版本并复用其健康检查。后台集成测试显式传 `-Mode Background`，使用同一事务和健康检查，不申请设备前台。

对于中断切换，先查看 `status.ps1` 的 `pending` 与运行进程，核实项目进程和会话，并按锁说明恢复已退出所有者的锁。再在原会话执行 `rollback.ps1 -Action Recover -AuthorizeSwitch` 及相同 `-Mode`。无法核实的进程或产品守卫拒绝时，保持待恢复状态供设备所有者处理。

## 状态和清理

`status.ps1 [-Project <project>] [-Task <task>] [-Json]` 展示设备、已生效版本、实际提交、已登记构建目录、可用版本、后台进程、锁、日志路径及磁盘空间。`doctor.ps1 -Json` 也能检查未初始化的根目录。它识别已安装但未加入 PATH、缺失、版本不可判定及低于设备约定版本的工具。`doctor.ps1 -RequireHealthy` 可以要求满足配置的最低版本和最低空间。报告保留本地账号和路径，分享实测记录时脱敏。

```powershell
& "$tools\cleanup.ps1" -Project sample -Task task-42
& "$tools\cleanup.ps1" -Project sample -Task task-42 -Apply -ConfirmRegenerable `
    -Path 'D:\Dev\temp\sample\task-42\regenerable-subfolder'
```

清理预览列出归属、大小、最近登记活动或文件写入时间、占用和跳过理由。构建、工作区、日志默认的候选年龄分别是 7、14、30 天。执行需要显式选中的绝对路径和可再生确认，历史日志额外需要 `-AuthorizeHistory`。执行时获取工作区锁和部署锁，重查各路径和文件是否可独占，遇到联接或占用跳过该选择。源码、就地输出、未知目录和所有已暂存运行包通过公共清理保持受保护。通用清理保留已登记输出根目录，便于同一任务后续复用。

| 退出码 | 含义 |
| --- | --- |
| 0 | 完成，或已输出预览 |
| 1 | 系统、I/O 或参数绑定错误 |
| 2 | 缺少必需设置，或配置、版本结构冲突 |
| 3 | 资源冲突或占用，产品守卫拒绝 |
| 4 | 路径或联接触及安全边界 |
| 5 | 文件或版本校验失败 |
| 6 | 切换失败，先前的运行状态已恢复 |
| 7 | 运行、子进程或恢复状态需要核验 |
| 8 | `doctor -RequireHealthy` 的版本或空间要求未满足 |

## 下游接入和验证

在业务仓库根 `AGENTS.md` 填写固定版本、下载地址和审核过的哈希。开发者在 SSH 发起端使用该引用。Axiom #207 可将 RN Windows 输出登记为就地构建，Semantic 和 Skia 使用兼容的固定 SDK 或下载缓存，并以 Demo EXE 和就绪探针验收独立部署。NearCast #211 可以给 Windows 收发端使用不同目标或任务，在前台守卫中调用自己的 `cast.getStatus`，仅在明确空闲且进程归属已核实时返回 0，回退包继续使用自己版本的启动和健康检查。[接入模板](templates/repository/AGENTS.md)

从仓库根运行测试，需要 Python 3.9+、Git、CMake 和 Ninja。`AXFOUNDATION_TEST_SCRATCH` 可指定已有的临时目录。SSH 测试需要系统 Win32 OpenSSH，以及启动独立监听实例所需的本机权限。

```powershell
python windows-remote-dev/tests/integration.py
python windows-remote-dev/tests/ssh_loopback.py
```

公开发布须经授权。在确认候选提交和自动化结果后，从该提交构建并核对 ZIP，创建对应 Git 标签/GitHub Release 并上传 ZIP 与 `.zip.sha256`。下载已发布文件重新校验，最后回填固定版本、校验信息和文档链接。[验收 Issue #3](https://github.com/Mostorm-Labs/axfoundation/issues/3)
