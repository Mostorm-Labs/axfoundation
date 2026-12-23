[CmdletBinding()]
param(
    [string]$Project,
    [string]$Task,
    [string]$Root,
    [string]$RegistrationDirectory,
    [switch]$Discover,
    [switch]$Json
)

. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\windows.ps1"
. "$PSScriptRoot\lib\leases.ps1"
. "$PSScriptRoot\lib\workspaces.ps1"
. "$PSScriptRoot\lib\runtime.ps1"
. "$PSScriptRoot\lib\inventory.ps1"

Invoke-DevCommand {
    $deviceRoot = Get-DevRoot $Root $RegistrationDirectory
    $config = Get-DevConfig $deviceRoot -AllowOtherToolVersion:$Discover
    $report = [ordered]@{
        schemaVersion = 1; device = $config.device; user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        root = $deviceRoot; policyVersion = $config.policyVersion; toolVersion = $config.toolVersion
        toolsPath = Assert-DevDirectory (Join-Path $deviceRoot "tools\axfoundation\$($config.toolVersion)")
        previousToolVersion = $config.previousToolVersion; registration = Get-DevRegistration $RegistrationDirectory
    }
    if (![IO.Directory]::Exists($report.toolsPath)) { Stop-Dev 2 'The active tool directory is missing. Reinstall the same verified version or recover from the previous version.' }
    if (!$Discover) {
        if ($Project) { $Project = Get-DevPathPart $Project }
        if ($Task) { $Task = Get-DevPathPart $Task }
        $report.disk = Get-DevDisk $deviceRoot $config.local
        $report.workspaces = @(Get-DevWorkspaceInventory $deviceRoot $Project $Task)
        $report.builds = @(Get-DevBuildInventory $deviceRoot $Project $Task)
        $report.locks = @(Get-DevLeases $deviceRoot | Where-Object { (!$Project -or $_.lock.project -eq $Project) -and (!$Task -or $_.lock.task -eq $Task) })
        $report.runtime = @(Get-DevRuntimeInventory $deviceRoot $Project)
        $report.backgroundTasks = @($report.runtime | Where-Object { $_.state.mode -eq 'Background' -and $_.processState -eq 'running' })
        $report.sessions = @(Get-DevSessions)
        $logScope = 'logs'
        if ($Project) { $logScope = Join-Path $logScope $Project }
        if ($Project -and $Task) { $logScope = Join-Path $logScope $Task }
        [void](Assert-DevPath (Join-Path $deviceRoot $logScope))
        $report.logs = @(Get-DevDirectoryEntries $deviceRoot $logScope 2)
    }
    if ($Json) { ConvertTo-Json -InputObject $report -Depth 20 }
    else {
        "$($report.device)  $($report.user)  $($report.root)  Tools $($report.toolVersion)"
        "Installed at $($report.toolsPath)"
        if (!$Discover) {
            "Free $([math]::Round($report.disk.freeBytes / 1GB, 1)) GiB ($($report.disk.level))"
            foreach ($item in $report.workspaces) {
                $commit = if ($item.observed) { $item.observed.commit } else { $item.registration.commit }
                "Workspace $($item.registration.project)/$($item.registration.task) $commit $($item.state) $($item.registration.path)"
            }
            foreach ($item in $report.builds) { "Build $($item.target)/$($item.platform)/$($item.architecture)/$($item.configuration) $($item.path)" }
            foreach ($item in $report.runtime) {
                $current = Get-DevField $item.state 'current'
                "Runtime $($item.state.project) $($item.processState) $(Get-DevField $current 'path') previous $($item.state.previous)"
            }
            foreach ($item in $report.locks) { "Lock $($item.lock.scope) $($item.lock.project)/$($item.lock.task) PID $($item.lock.owner.pid) $($item.processState)" }
            foreach ($item in $report.logs) { "Log $($item.path)" }
        }
    }
}
