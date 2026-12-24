[CmdletBinding()]
param(
    [ValidateSet('List', 'Acquire', 'Heartbeat', 'Release', 'Recover')][string]$Action = 'List',
    [ValidateSet('Workspace', 'Deploy', 'Foreground')][string]$Scope = 'Workspace',
    [string]$Project,
    [string]$Task,
    [string]$LeaseId,
    [int]$OwnerPid = $PID,
    [string]$Root,
    [string]$RegistrationDirectory,
    [switch]$Json
)

. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\leases.ps1"

Invoke-DevCommand {
    $deviceRoot = Get-DevRoot $Root $RegistrationDirectory
    [void](Get-DevConfig $deviceRoot)
    if ($Action -eq 'List') {
        $result = @(Get-DevLeases $deviceRoot)
        if ($Project) { $result = @($result | Where-Object { $_.lock.project -eq $Project }) }
        if ($Task) { $result = @($result | Where-Object { $_.lock.task -eq $Task }) }
    }
    else {
        $projectId = Get-DevPathPart $Project
        $taskId = Get-DevPathPart $Task
        if ($Action -ne 'Acquire' -and !$LeaseId) { Stop-Dev 2 'Pass the recorded -LeaseId.' }
        $result = Set-DevLease $Action $deviceRoot $Scope $projectId $taskId $OwnerPid $LeaseId
    }
    if ($Json) { ConvertTo-Json -InputObject $result -Depth 10 }
    else { $result }
}
