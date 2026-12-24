[CmdletBinding()]
param(
    [ValidateSet('Rollback', 'Recover')][string]$Action = 'Rollback',
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Task,
    [switch]$AuthorizeSwitch,
    [ValidateSet('Foreground', 'Background')][string]$Mode = 'Foreground',
    [int]$SessionId,
    [ValidateRange(1, 600)][int]$HealthTimeoutSeconds = 30,
    [string]$LeaseId,
    [string]$ForegroundLeaseId,
    [string]$Root,
    [string]$RegistrationDirectory,
    [switch]$Json
)

. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\payload.ps1"
. "$PSScriptRoot\lib\leases.ps1"
. "$PSScriptRoot\lib\windows.ps1"
. "$PSScriptRoot\lib\runtime.ps1"

Invoke-DevCommand {
    $deviceRoot = Get-DevRoot $Root $RegistrationDirectory
    [void](Get-DevConfig $deviceRoot)
    if (!$AuthorizeSwitch) { Stop-Dev 2 'Rollback and recovery require explicit authorization via -AuthorizeSwitch.' }
    $projectId = Get-DevPathPart $Project
    $taskId = Get-DevPathPart $Task
    $result = Invoke-WithDevLease $deviceRoot Deploy $projectId $taskId {
        Invoke-DevRuntimeSwitch $deviceRoot $projectId $taskId $null $Mode $SessionId $HealthTimeoutSeconds $Action $ForegroundLeaseId
    } $LeaseId
    if ($Json) { ConvertTo-Json -InputObject $result -Depth 16 }
    else { $result }
}
