function Get-DevRepositoryId([string]$Repository) {
    if ($Repository -match '^[a-zA-Z]:[\\/]') { return 'file:' + (Get-DevAbsolutePath $Repository).ToLowerInvariant() }
    if ($Repository -match '^(?:https://|ssh://(?:git@)?|git@)(?<host>[a-z0-9.-]+)(?<separator>[:/])(?<path>[a-z0-9._-]+(?:/[a-z0-9._-]+)+?)(?:\.git)?/?$') {
        $transportOk = ($Repository.StartsWith('git@') -and $Matches.separator -eq ':') -or (!$Repository.StartsWith('git@') -and $Matches.separator -eq '/')
        if ($transportOk -and ($Matches.path -split '/') -notcontains '..' -and ($Matches.path -split '/') -notcontains '.') {
            $serverName = $Matches.host.ToLowerInvariant()
            $repositoryPath = $Matches.path
            if ($serverName -eq 'github.com') { $repositoryPath = $repositoryPath.ToLowerInvariant() }
            return "$serverName/$repositoryPath"
        }
    }
    Stop-Dev 2 'Use a credential-free HTTPS, Git SSH or absolute local repository path.'
}

function Invoke-DevGit([string]$Directory, [string[]]$Arguments, [switch]$AllowFailure, [int]$TimeoutSeconds = 30) {
    $git = Get-Command git.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (!$git) { Stop-Dev 2 'git.exe is missing from PATH. Run doctor and use the existing Git installation.' }
    $gitArguments = @('-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=NUL')
    if ($Directory) { $gitArguments += @('-C', $Directory) }
    $gitArguments += $Arguments
    $result = Invoke-DevProcess $git.Source $gitArguments $Directory $TimeoutSeconds @{ GIT_OPTIONAL_LOCKS = '0'; GIT_TERMINAL_PROMPT = '0' }
    if ($result.ExitCode -ne 0 -and !$AllowFailure) {
        Stop-Dev 3 "Git $($Arguments[0]) exited $($result.ExitCode). Check repository access, branch and worktree ownership."
    }
    return $result
}

function Get-DevGitWorkspace([string]$Path, [switch]$AllowCompatibilityLink) {
    $loc = Assert-DevPath $Path -AllowFinalLink:$AllowCompatibilityLink
    $item = Get-DevItem $loc
    if (!$item -or !$item.PSIsContainer) { Stop-Dev 2 "Workspace directory is missing at $loc. Use Ensure to create a new task workspace." }
    $source = $loc
    if (Test-DevReparse $item) {
        $target = @($item.Target)
        if ($target.Count -ne 1) { Stop-Dev 4 'Compatibility entry must have one absolute physical target.' }
        $source = Assert-DevDirectory $target[0]
    }
    $top = (Invoke-DevGit $source @('rev-parse', '--show-toplevel')).Output
    if ((Get-DevAbsolutePath $top) -ne $source) { Stop-Dev 3 'Expected a Git repository at the exact workspace path.' }
    $origin = (Invoke-DevGit $source @('config', '--get', 'remote.origin.url')).Output
    $head = (Invoke-DevGit $source @('rev-parse', '--verify', 'HEAD')).Output
    $branch = Invoke-DevGit $source @('symbolic-ref', '--quiet', '--short', 'HEAD') -AllowFailure
    $dirty = (Invoke-DevGit $source @('status', '--porcelain=v1', '--untracked-files=normal')).Output
    return [ordered]@{
        path = $loc; source = $source; compatibilityLink = [bool](Test-DevReparse $item)
        repository = Get-DevRepositoryId $origin; commit = $head; branch = $branch.Output; dirty = [bool]$dirty
    }
}

function Get-DevWorkspacePath([string]$Root, [string]$Project, [string]$Task) {
    if ($Task -eq 'main') { return Join-Path $Root "repos\$Project" }
    return Join-Path $Root "worktrees\$Project\$Task"
}

function Get-DevWorkspaceRecord([string]$Root, [string]$Project, [string]$Task) {
    $path = Get-DevStatePath $Root "workspaces\$Project\$Task.json"
    $record = Read-DevJson $path
    if ($record -and ($record.schemaVersion -ne 1 -or $record.project -ne $Project -or $record.task -ne $Task -or
            $record.path -ne (Get-DevWorkspacePath $Root $Project $Task))) {
        Stop-Dev 2 'Workspace registration differs from the requested task and path.'
    }
    return $record
}

function Assert-DevGitWorkspace($Workspace, $Record, [string]$RepositoryId, [string]$Branch, [string]$Commit) {
    if ($Workspace.repository -cne $RepositoryId -or ($Branch -and $Workspace.branch -cne $Branch) -or ($Commit -and $Workspace.commit -ne $Commit)) {
        Stop-Dev 3 "Workspace identity differs at $($Workspace.path). Observed repository $($Workspace.repository), branch $($Workspace.branch), commit $($Workspace.commit), dirty $($Workspace.dirty). Inspect the task or choose a different task ID."
    }
    if ($Record -and ($Record.repository -cne $Workspace.repository -or $Record.branch -cne $Workspace.branch -or $Record.source -ne $Workspace.source)) {
        Stop-Dev 3 'The recorded repository, branch or physical source changed. Verify the existing task before reusing it.'
    }
}

function New-DevGitWorkspace([string]$Root, [string]$Project, [string]$Task, [string]$Repository, [string]$RepositoryId, [string]$Branch, [string]$Commit) {
    if (!$Repository -or !$Branch -or $Branch.StartsWith('-')) { Stop-Dev 2 'Creating a workspace requires -Repository and -Branch.' }
    [void](Invoke-DevGit $null @('check-ref-format', "refs/heads/$Branch"))
    $path = Get-DevWorkspacePath $Root $Project $Task
    [void](New-DevDirectory (Split-Path -Parent $path))
    if ($Task -eq 'main') {
        $cloneArgs = @('clone', '--no-local', '--no-recurse-submodules', '--branch', $Branch, '--', $Repository, $path)
        [void](Invoke-DevGit $null $cloneArgs -TimeoutSeconds 900)
        return
    }
    $main = Get-DevWorkspacePath $Root $Project 'main'
    $mainRepo = Get-DevGitWorkspace $main -AllowCompatibilityLink
    Assert-DevGitWorkspace $mainRepo (Get-DevWorkspaceRecord $Root $Project 'main') $RepositoryId $null $null
    if ($mainRepo.compatibilityLink) {
        # A linked Git worktree would write into the legacy repository's common Git directory.
        $cloneArgs = @('clone', '--no-local', '--no-recurse-submodules', '--no-checkout', '--', $Repository, $path)
        [void](Invoke-DevGit $null $cloneArgs -TimeoutSeconds 900)
        $start = if ($Commit) { $Commit } else { $mainRepo.commit }
        [void](Invoke-DevGit $path @('checkout', '-B', $Branch, $start, '--'))
        return
    }
    $branchRef = "refs/heads/$Branch"
    $existing = Invoke-DevGit $main @('show-ref', '--verify', '--hash', $branchRef) -AllowFailure
    if ($existing.ExitCode -eq 0) {
        if ($Commit -and $existing.Output -ne $Commit) { Stop-Dev 3 'Existing branch points at a different commit. Choose its commit or another branch.' }
        [void](Invoke-DevGit $main @('worktree', 'add', '--', $path, $Branch) -TimeoutSeconds 900)
    }
    else {
        $start = if ($Commit) { $Commit } else { $mainRepo.commit }
        [void](Invoke-DevGit $main @('worktree', 'add', '-b', $Branch, '--', $path, $start) -TimeoutSeconds 900)
    }
}

function Write-DevWorkspaceRecord([string]$Root, [string]$Project, [string]$Task, $Workspace, $Record) {
    $recordPath = Get-DevStatePath $Root "workspaces\$Project\$Task.json"
    $created = Get-DevUtc
    $scratch = [ordered]@{}
    foreach ($kind in 'temp', 'logs') {
        $dir = Assert-DevDirectory (Join-Path $Root "$kind\$Project\$Task")
        $owned = if ($Record) { [bool](Get-DevField $Record.scratch $kind) } else { !(Get-DevItem $dir) }
        $scratch[$kind] = $owned
        if ($owned) { [void](New-DevDirectory $dir) }
    }
    if ($Record) { $created = $Record.createdUtc }
    $registration = [ordered]@{
        schemaVersion = 1; project = $Project; task = $Task; path = $Workspace.path; source = $Workspace.source
        repository = $Workspace.repository; branch = $Workspace.branch; commit = $Workspace.commit
        compatibilityLink = $Workspace.compatibilityLink; scratch = $scratch; createdUtc = $created; lastUsedUtc = Get-DevUtc
    }
    [void](New-DevDirectory (Split-Path -Parent $recordPath))
    Write-DevJson $recordPath $registration
    return $registration
}

function Assert-DevCMakeCache([string]$Path, [string]$Source, [string]$Generator, [string]$Architecture, [string]$ToolchainFile) {
    $cachePath = Assert-DevPath (Join-Path $Path 'CMakeCache.txt')
    if (![IO.File]::Exists($cachePath)) { return }
    $cache = @{}
    foreach ($line in [IO.File]::ReadLines($cachePath)) {
        if ($line -match '^(CMAKE_HOME_DIRECTORY|CMAKE_GENERATOR|CMAKE_GENERATOR_PLATFORM|CMAKE_TOOLCHAIN_FILE):[^=]+=(.*)$') {
            $cache[$Matches[1]] = $Matches[2]
        }
    }
    if (!$cache['CMAKE_HOME_DIRECTORY'] -or (Get-DevAbsolutePath $cache['CMAKE_HOME_DIRECTORY']) -ne $Source -or $cache['CMAKE_GENERATOR'] -cne $Generator) {
        Stop-Dev 3 'CMakeCache source or generator differs. Choose a new build tuple after inspecting the existing cache.'
    }
    $cachedPlatform = $cache['CMAKE_GENERATOR_PLATFORM']
    if ($cachedPlatform -eq 'Win32') { $cachedPlatform = 'x86' }
    if ($cachedPlatform -and $cachedPlatform -ne $Architecture) { Stop-Dev 3 'CMakeCache generator platform differs from the build architecture.' }
    if ($ToolchainFile -or $cache['CMAKE_TOOLCHAIN_FILE']) {
        if (!$ToolchainFile -or !$cache['CMAKE_TOOLCHAIN_FILE'] -or (Get-DevAbsolutePath $cache['CMAKE_TOOLCHAIN_FILE']) -ne $ToolchainFile) {
            Stop-Dev 3 'CMakeCache toolchain file differs from the requested toolchain.'
        }
    }
}

function Register-DevBuild([string]$Root, [string]$Project, [string]$Task, $Workspace, $Build) {
    $tuple = "$($Build.target)\$($Build.platform)\$($Build.architecture)\$($Build.configuration)"
    $metadata = Get-DevStatePath $Root "builds\$Project\$Task\$tuple.json"
    $record = Read-DevJson $metadata
    if ($Build.inPlace) {
        if (($Build.output -split '[\\/]') -contains '.git') { Stop-Dev 4 'Git metadata is protected from build output.' }
        $path = Get-DevChildPath $Workspace.source $Build.output
        $registered = Get-DevStatePath $Root "builds\$Project\$Task"
        if (Get-DevItem $registered) {
            foreach ($item in (Get-DevTree $registered)) {
                if ($item.PSIsContainer -or $item.Extension -ne '.json' -or $item.FullName -eq $metadata) { continue }
                $other = Read-DevJson $item.FullName
                if ($other.path -eq $path) { Stop-Dev 3 'This in-place output already belongs to another build tuple.' }
            }
        }
    }
    else { $path = Join-Path $Root "build\$Project\$Task\$tuple" }
    $path = Assert-DevDirectory $path
    $source = $Workspace.source
    if ($Build.source) {
        if (($Build.source -split '[\\/]') -contains '.git') { Stop-Dev 4 'Select a source directory outside Git metadata.' }
        $source = Assert-DevDirectory (Get-DevChildPath $source $Build.source)
    }
    if (![IO.Directory]::Exists($source)) { Stop-Dev 2 'The selected build source directory does not exist.' }
    $toolchainHash = $null
    if ($Build.toolchainFile) {
        $Build.toolchainFile = Assert-DevPath $Build.toolchainFile
        $toolchainHash = (Get-FileHash -LiteralPath $Build.toolchainFile -Algorithm SHA256).Hash
    }
    Assert-DevCMakeCache $path $source $Build.generator $Build.architecture $Build.toolchainFile
    $data = [ordered]@{
        schemaVersion = 1; project = $Project; task = $Task; target = $Build.target; platform = $Build.platform
        architecture = $Build.architecture; configuration = $Build.configuration; path = $path; inPlace = $Build.inPlace
        source = $source; generator = $Build.generator; toolchain = $Build.toolchain
        toolchainFile = $Build.toolchainFile; toolchainSha256 = $toolchainHash; commit = $Workspace.commit; lastUsedUtc = Get-DevUtc
    }
    if ($record) {
        foreach ($property in 'schemaVersion', 'project', 'task', 'path', 'source', 'inPlace', 'generator', 'toolchain', 'toolchainFile', 'toolchainSha256') {
            if ((Get-DevField $record $property) -cne $data[$property]) { Stop-Dev 3 "Build reuse differs in $property. Choose a new tuple or inspect the registered build." }
        }
    }
    elseif (!$Build.inPlace -and (Get-DevItem $path)) {
        Stop-Dev 3 'An unregistered output directory already exists. Preserve it and choose another build tuple.'
    }
    # Keep the reservation if directory creation is interrupted. The same request can resume.
    [void](New-DevDirectory (Split-Path -Parent $metadata))
    Write-DevJson $metadata $data
    [void](New-DevDirectory $path)
    return $data
}
