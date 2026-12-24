[CmdletBinding()]
param(
    [string]$Root,
    [string]$RegistrationDirectory,
    [switch]$RequireHealthy,
    [switch]$Json
)

. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\windows.ps1"
. "$PSScriptRoot\lib\inventory.ps1"
. "$PSScriptRoot\lib\toolchains.ps1"

Invoke-DevCommand {
    $deviceRoot = Get-DevRoot $Root $RegistrationDirectory
    $config = Get-DevConfig $deviceRoot -Optional -AllowOtherToolVersion
    $local = Get-DevField $config 'local'
    $caches = @(Get-DevCaches $deviceRoot $local)
    $report = [ordered]@{
        schemaVersion = 1; device = [Environment]::MachineName; user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        architecture = $env:PROCESSOR_ARCHITECTURE; nativeArchitecture = $env:PROCESSOR_ARCHITEW6432
        powershell = $PSVersionTable.PSVersion.ToString(); root = $deviceRoot; version = Get-DevField $config 'toolVersion'
        sessionId = (Get-Process -Id $PID).SessionId; sessions = @(Get-DevSessions); processes = @(Get-DevObservedProcesses)
        repositories = @(Get-DevDirectoryEntries $deviceRoot 'repos' 1); worktrees = @(Get-DevDirectoryEntries $deviceRoot 'worktrees' 2)
        tools = @(Get-DevTools $local); caches = $caches; disk = Get-DevDisk $deviceRoot $local
    }
    if ($Json) { ConvertTo-Json -InputObject $report -Depth 12 }
    else {
        "$($report.device) / $($report.user) / $($report.architecture) / PowerShell $($report.powershell)"
        "Root $($report.root)  Free $([math]::Round($report.disk.freeBytes / 1GB, 1)) GiB ($($report.disk.level))"
        $report.tools | ForEach-Object { '{0,-12} {1,-18} {2}' -f $_.name, $_.state, (Get-DevField $_.selected 'path') }
        foreach ($session in $report.sessions) { "Session $($session.Id) $($session.State) $($session.Station)" }
        foreach ($entry in ($report.repositories + $report.worktrees + $report.caches)) { "Directory $($entry.path)" }
        foreach ($process in $report.processes) { "PID $($process.pid) session $($process.sessionId) $($process.name) $($process.path)" }
    }
    if ($RequireHealthy -and ($report.disk.level -eq 'defer-large-builds' -or
            ($report.tools | Where-Object { $_.minimumVersion -and $_.state -ne 'ready' }))) {
        Stop-Dev 8 'The configured tool version or free-space requirement is unmet.'
    }
}
