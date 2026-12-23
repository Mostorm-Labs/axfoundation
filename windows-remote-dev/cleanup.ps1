[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Task,
    [string[]]$Path,
    [switch]$Apply,
    [switch]$ConfirmRegenerable,
    [switch]$AuthorizeHistory,
    [string]$LeaseId,
    [string]$Root,
    [string]$RegistrationDirectory,
    [switch]$Json
)

. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\windows.ps1"
. "$PSScriptRoot\lib\workspaces.ps1"
. "$PSScriptRoot\lib\leases.ps1"
. "$PSScriptRoot\lib\inventory.ps1"
. "$PSScriptRoot\lib\cleanup.ps1"

Invoke-DevCommand {
    $deviceRoot = Get-DevRoot $Root $RegistrationDirectory
    $config = Get-DevConfig $deviceRoot
    $projectId = Get-DevPathPart $Project
    $taskId = Get-DevPathPart $Task
    if ($Apply -and (!$Path -or !$ConfirmRegenerable)) { Stop-Dev 2 'Apply requires explicit -Path selections and -ConfirmRegenerable.' }
    Initialize-DevWindowsApi
    $measure = {
        $roots = @(Get-DevCleanupRoots $deviceRoot $projectId $taskId)
        $selected = @(Get-DevCleanupSelections $roots $Path -Apply:$Apply)
        foreach ($selection in $selected) {
            Get-DevCleanupInspection $selection $occupiedWorkspace $occupiedDeploy -AuthorizeHistory:$AuthorizeHistory
        }
    }
    $removed = @()
    if ($Apply) {
        $result = Invoke-WithDevLease $deviceRoot Workspace $projectId $taskId {
            Invoke-WithDevLease $deviceRoot Deploy $projectId $taskId {
                $occupiedWorkspace = $null
                $occupiedDeploy = $null
                $inspection = @(& $measure)
                foreach ($item in $inspection) {
                    if (!$item.eligible) { Stop-Dev 3 "Cleanup declined for $($item.path) ($($item.skipReasons -join ', ')). Preview and inspect the blockers." }
                }
                $deleted = foreach ($item in $inspection) {
                    foreach ($entry in ($item.entries | Sort-Object { $_.path.Length } -Descending)) {
                        if ($entry.path -eq $item.ownedRoot) { continue }
                        Remove-DevCleanupEntry $entry
                        $entry.path
                    }
                }
                [pscustomobject]@{ Items = $inspection; Removed = @($deleted) }
            }
        } $LeaseId
        $items = $result.Items
        $removed = $result.Removed
    }
    else {
        $occupiedWorkspace = Read-DevLease (Get-DevLeasePath $deviceRoot Workspace $projectId $taskId)
        $occupiedDeploy = Read-DevLease (Get-DevLeasePath $deviceRoot Deploy $projectId $taskId)
        $items = @(& $measure)
    }
    foreach ($item in $items) { $item.Remove('entries') }
    $report = [ordered]@{ schemaVersion = 1; project = $projectId; task = $taskId; applied = [bool]$Apply; disk = Get-DevDisk $deviceRoot $config.local; paths = $items; removed = $removed }
    if ($Json) { ConvertTo-Json -InputObject $report -Depth 12 }
    else {
        $modeLabel = if ($Apply) { 'Applied' } else { 'Preview' }
        "$modeLabel for $projectId/$taskId. Free $([math]::Round($report.disk.freeBytes / 1GB, 1)) GiB ($($report.disk.level))."
        foreach ($item in $items) {
            "$($item.kind) $($item.bytes) bytes $($item.lastUsedUtc) $($item.path) $($item.skipReasons -join ', ')"
        }
        foreach ($deleted in $removed) { "Removed $deleted" }
    }
}
