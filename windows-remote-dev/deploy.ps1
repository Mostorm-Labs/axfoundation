[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Task,
    [Parameter(Mandatory)][string]$Version,
    [string]$PackagePath,
    [string]$ManifestSha256,
    [switch]$Activate,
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
    $projectId = Get-DevPathPart $Project
    $taskId = Get-DevPathPart $Task
    $versionId = Get-DevPathPart $Version
    if ($Activate -and !$AuthorizeSwitch) { Stop-Dev 2 'Activation requires explicit authorization via -AuthorizeSwitch.' }
    if (!$Activate -and !$PackagePath) { Stop-Dev 2 'Provide -PackagePath and -ManifestSha256 to stage a release.' }
    $result = Invoke-WithDevLease $deviceRoot Deploy $projectId $taskId {
        $release = if ($PackagePath) { Install-DevRuntimeRelease $deviceRoot $projectId $versionId $PackagePath $ManifestSha256 }
        else { Get-DevRuntimeReleaseRecord $deviceRoot $projectId $versionId }
        $state = if ($Activate) {
            Invoke-DevRuntimeSwitch $deviceRoot $projectId $taskId $versionId $Mode $SessionId $HealthTimeoutSeconds 'Deploy' $ForegroundLeaseId
        }
        else { Get-DevRuntimeState $deviceRoot $projectId }
        [ordered]@{ release = $release; runtime = $state }
    } $LeaseId
    if ($Json) { ConvertTo-Json -InputObject $result -Depth 16 }
    else { $result }
}
