[CmdletBinding()]
param(
    [ValidateSet('Inspect', 'Ensure', 'Build')][string]$Action = 'Inspect',
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Task,
    [string]$Repository,
    [string]$Branch,
    [string]$ExpectedCommit,
    [switch]$AllowCompatibilityLink,
    [switch]$AllowDirty,
    [string]$Target,
    [string]$Platform,
    [string]$Architecture,
    [string]$Configuration,
    [string]$Generator,
    [string]$Toolchain,
    [string]$ToolchainFile,
    [string]$SourceDirectory,
    [switch]$InPlace,
    [string]$OutputDirectory,
    [string]$LeaseId,
    [string]$Root,
    [string]$RegistrationDirectory,
    [switch]$Json
)

. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\leases.ps1"
. "$PSScriptRoot\lib\workspaces.ps1"

Invoke-DevCommand {
    $deviceRoot = Get-DevRoot $Root $RegistrationDirectory
    [void](Get-DevConfig $deviceRoot)
    $projectId = Get-DevPathPart $Project
    $taskId = Get-DevPathPart $Task
    $path = Get-DevWorkspacePath $deviceRoot $projectId $taskId
    if ($ExpectedCommit -and $ExpectedCommit -notmatch '^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$') { Stop-Dev 2 'Pass a full Git commit ID.' }
    if ($AllowCompatibilityLink -and $taskId -ne 'main') { Stop-Dev 4 'Compatibility links are supported only for the main repository.' }

    $operation = {
        $record = Get-DevWorkspaceRecord $deviceRoot $projectId $taskId
        $repositoryId = Get-DevField $record 'repository'
        if ($Repository) {
            $requested = Get-DevRepositoryId $Repository
            if ($repositoryId -and $requested -cne $repositoryId) { Stop-Dev 3 'The stable task ID belongs to another repository.' }
            $repositoryId = $requested
        }
        if (!$repositoryId) { Stop-Dev 2 'Supply -Repository to verify an unregistered workspace.' }
        $requestedBranch = if ($Branch) { $Branch } else { Get-DevField $record 'branch' }
        $linkAllowed = $AllowCompatibilityLink -or (Get-DevField $record 'compatibilityLink')
        [void](Assert-DevPath $path -AllowFinalLink:$linkAllowed)
        if ($Action -eq 'Ensure' -and !(Get-DevItem $path)) {
            if ($record) { Stop-Dev 3 'The registered workspace went missing. Restore its path or choose a new task ID.' }
            New-DevGitWorkspace $deviceRoot $projectId $taskId $Repository $repositoryId $requestedBranch $ExpectedCommit
        }
        $workspace = Get-DevGitWorkspace $path -AllowCompatibilityLink:$linkAllowed
        Assert-DevGitWorkspace $workspace $record $repositoryId $requestedBranch $ExpectedCommit
        if ($Action -eq 'Ensure') {
            if (!$workspace.branch) { Stop-Dev 3 'A stable task needs a named branch. Inspect the detached workspace before registering it.' }
            $record = Write-DevWorkspaceRecord $deviceRoot $projectId $taskId $workspace $record
        }
        $buildRecord = $null
        if ($Action -eq 'Build') {
            if (!$record) { Stop-Dev 2 'Run workspace Ensure before registering a build.' }
            if ($workspace.dirty -and !$AllowDirty) { Stop-Dev 3 'Workspace has local changes. Inspect them and pass -AllowDirty if intended.' }
            if ($Generator -notmatch '^[a-zA-Z0-9 ._+()-]{1,100}$' -or $Toolchain -notmatch '^[a-zA-Z0-9._+:-]{1,128}$') {
                Stop-Dev 2 'Supply -Generator and a versioned -Toolchain identity.'
            }
            if ([bool]$InPlace -ne [bool]$OutputDirectory) { Stop-Dev 2 'Use -InPlace with a relative -OutputDirectory inside the workspace.' }
            if ($InPlace -and $workspace.compatibilityLink) { Stop-Dev 4 'Use isolated output for a compatibility repository.' }
            $build = [ordered]@{
                target = Get-DevPathPart $Target; platform = Get-DevPathPart $Platform; architecture = Get-DevPathPart $Architecture
                configuration = Get-DevPathPart $Configuration; generator = $Generator; toolchain = $Toolchain; toolchainFile = $ToolchainFile
                inPlace = [bool]$InPlace; output = $OutputDirectory; source = $SourceDirectory
            }
            $buildRecord = Register-DevBuild $deviceRoot $projectId $taskId $workspace $build
            $record = Write-DevWorkspaceRecord $deviceRoot $projectId $taskId $workspace $record
        }
        [ordered]@{ project = $projectId; task = $taskId; workspace = $workspace; registration = $record; build = $buildRecord }
    }

    if ($Action -eq 'Inspect') { $result = & $operation }
    else {
        $result = Invoke-WithDevLease $deviceRoot Workspace $projectId $taskId {
            if ($Action -eq 'Ensure') { Invoke-DevMutex "worktrees:$deviceRoot/$projectId" $operation }
            else { & $operation }
        } $LeaseId
    }
    if ($Json) { ConvertTo-Json -InputObject $result -Depth 12 }
    else { $result }
}
