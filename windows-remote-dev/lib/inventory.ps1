function Get-DevObservedProcesses([switch]$AllSessions) {
    $sessionSet = if (!$AllSessions) { @((Get-Process -Id $PID).SessionId) + @(Get-DevSessions | Where-Object { $_.State -eq 'Active' } | ForEach-Object Id) }
    foreach ($instance in (Get-CimInstance -ClassName Win32_Process -Property Name,ProcessId,SessionId,ExecutablePath)) {
        if ($AllSessions -or $instance.SessionId -in $sessionSet) {
            [ordered]@{ pid = $instance.ProcessId; name = $instance.Name; sessionId = $instance.SessionId; path = $instance.ExecutablePath }
        }
    }
}

function Get-DevDirectoryEntries([string]$Root, [string]$Name, [int]$Levels = 2) {
    $directory = Join-Path $Root $Name
    $entry = Get-DevItem $directory
    if (!$entry -or !$entry.PSIsContainer) { return }
    if (Test-DevReparse $entry) {
        [ordered]@{ path = $directory; link = $true; updatedUtc = $entry.LastWriteTimeUtc.ToString('o') }
        return
    }
    foreach ($item in (Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop)) {
        [ordered]@{ path = $item.FullName; link = [bool](Test-DevReparse $item); updatedUtc = $item.LastWriteTimeUtc.ToString('o') }
        if ($Levels -gt 1 -and $item.PSIsContainer -and !(Test-DevReparse $item)) {
            Get-DevDirectoryEntries $directory $item.Name ($Levels - 1)
        }
    }
}

function Get-DevMetadata([string]$Root, [string]$Relative) {
    $directory = Get-DevStatePath $Root $Relative
    if (!(Get-DevItem $directory)) { return }
    foreach ($item in (Get-DevTree $directory)) {
        if (!$item.PSIsContainer -and $item.Extension -eq '.json' -and !(Test-DevReparse $item)) {
            $record = Read-DevJson $item.FullName
            if ($record) { $record }
        }
    }
}

function Get-DevBuildInventory([string]$Root, [string]$Project, [string]$Task) {
    foreach ($record in (Get-DevMetadata $Root 'builds')) {
        if (($Project -and $record.project -ne $Project) -or ($Task -and $record.task -ne $Task)) { continue }
        $exists = $false
        $artifacts = @()
        if (!$record.inPlace) {
            $expected = Join-Path $Root ('build\{0}\{1}\{2}\{3}\{4}\{5}' -f $record.project, $record.task, $record.target, $record.platform, $record.architecture, $record.configuration)
            if ((Get-DevAbsolutePath $expected) -ne $record.path) { Stop-Dev 4 'Build inventory contains an unexpected output path.' }
            [void](Assert-DevDirectory $expected)
            $exists = [IO.Directory]::Exists($expected)
            if ($exists) {
                $artifacts = @(Get-ChildItem -LiteralPath $expected -Force | Select-Object -First 50 | ForEach-Object {
                    [ordered]@{ path = $_.FullName; directory = $_.PSIsContainer; reparsePoint = [bool](Test-DevReparse $_) }
                })
            }
        }
        else {
            [void](Assert-DevDirectory $record.path)
            $exists = [IO.Directory]::Exists($record.path)
        }
        $record | Add-Member -NotePropertyName outputExists -NotePropertyValue $exists
        $record | Add-Member -NotePropertyName artifactEntries -NotePropertyValue $artifacts
        $record
    }
}

function Get-DevWorkspaceInventory([string]$Root, [string]$Project, [string]$Task) {
    foreach ($record in (Get-DevMetadata $Root 'workspaces')) {
        if (($Project -and $record.project -ne $Project) -or ($Task -and $record.task -ne $Task)) { continue }
        $observed = $null
        $state = 'available'
        try {
            $registered = Get-DevWorkspaceRecord $Root (Get-DevPathPart $record.project) (Get-DevPathPart $record.task)
            $observed = Get-DevGitWorkspace $registered.path -AllowCompatibilityLink:$registered.compatibilityLink
            Assert-DevGitWorkspace $observed $registered $registered.repository $registered.branch $null
        }
        catch { $state = 'inspect-workspace' }
        [ordered]@{ registration = $record; observed = $observed; state = $state }
    }
}

function Get-DevRuntimeInventory([string]$Root, [string]$Project) {
    $directory = Get-DevStatePath $Root 'runtime'
    if (!(Get-DevItem $directory)) { return }
    foreach ($item in (Get-ChildItem -LiteralPath $directory -Directory -Force)) {
        if ((Test-DevReparse $item) -or ($Project -and $item.Name -ne $Project)) { continue }
        $id = Get-DevPathPart $item.Name
        $state = Get-DevRuntimeState $Root $id
        $processState = 'stopped'
        if ($state.current) {
            try {
                $record = Get-DevRuntimeReleaseRecord $Root $id $state.current.version
                $entry = Get-DevChildPath (Get-DevRuntimeDirectory $Root $id $state.current.version) $record.entrypoint
                $process = Open-DevTrackedRuntime $state.current.process $entry
                if ($process) { $process.Dispose(); $processState = 'running' }
            }
            catch { $processState = 'unverified' }
        }
        [ordered]@{ state = $state; processState = $processState; releases = @(Get-DevMetadata $Root "runtime\$id\releases") }
    }
}
