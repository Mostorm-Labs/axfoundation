function Get-DevRuntimeStatePath([string]$Root, [string]$Project) {
    return Get-DevStatePath $Root "runtime\$Project\state.json"
}

function Get-DevRuntimeState([string]$Root, [string]$Project) {
    $state = Read-DevJson (Get-DevRuntimeStatePath $Root $Project)
    if (!$state) { return [pscustomobject]@{ schemaVersion = 1; project = $Project; mode = $null; current = $null; previous = $null; pending = $null } }
    if ($state.schemaVersion -ne 1 -or $state.project -ne $Project -or $state.mode -notin @('Background', 'Foreground')) {
        Stop-Dev 2 'Project runtime state has an unsupported schema, identity or mode.'
    }
    return $state
}

function Save-DevRuntimeState([string]$Root, [string]$Project, $State) {
    $path = Get-DevRuntimeStatePath $Root $Project
    [void](New-DevDirectory (Split-Path -Parent $path))
    Write-DevJson $path $State
}

function Get-DevRuntimeDirectory([string]$Root, [string]$Project, [string]$Version) {
    $versionId = Get-DevPathPart $Version
    return Assert-DevDirectory (Join-Path $Root "runtime\$Project\releases\$versionId")
}

function Get-DevRuntimePayload([string]$Directory, [string]$Digest, [string]$Project, [string]$Version) {
    if ($Digest -notmatch '^[a-fA-F0-9]{64}$') { Stop-Dev 5 'Pass the reviewed runtime manifest SHA-256.' }
    $payload = Get-DevPayload $Directory 'runtime-manifest.json' $Digest
    $manifest = $payload.Header
    if ((Get-DevField $manifest 'project') -ne $Project -or $manifest.version -ne $Version) { Stop-Dev 5 'Runtime package project or version differs.' }
    $entry = Get-DevChildPath $Directory (Get-DevField $manifest 'entrypoint')
    $health = Get-DevChildPath $Directory (Get-DevField $manifest 'healthCheck')
    if (!$payload.Files.ContainsKey($entry) -or [IO.Path]::GetExtension($entry) -ne '.exe' -or
        !$payload.Files.ContainsKey($health) -or [IO.Path]::GetExtension($health) -ne '.ps1') {
        Stop-Dev 5 'Package needs a listed executable entrypoint and PowerShell health check.'
    }
    $guard = $null
    $guardFile = Get-DevField $manifest 'guardCheck'
    if ($guardFile) {
        $guard = Get-DevChildPath $Directory $guardFile
        if (!$payload.Files.ContainsKey($guard) -or [IO.Path]::GetExtension($guard) -ne '.ps1') { Stop-Dev 5 'Package guard must be a listed PowerShell script.' }
    }
    $applicationArguments = Get-DevField $manifest 'arguments'
    foreach ($argument in $applicationArguments) {
        if ($argument -isnot [string] -or $argument.Contains([char]0)) { Stop-Dev 5 'Runtime arguments must be strings.' }
    }
    $paths = foreach ($relative in (Get-DevField $manifest 'pathEntries')) {
        if ($relative -isnot [string]) { Stop-Dev 5 'Runtime PATH entries must be relative directory names.' }
        $path = Assert-DevDirectory (Get-DevChildPath $Directory $relative)
        $prefix = $path + '\'
        if ($path.Contains(';') -or !($payload.Files.Keys | Where-Object { $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)) {
            Stop-Dev 5 'Runtime PATH entries need a directory containing verified package files.'
        }
        $path
    }
    return [pscustomobject]@{ Version = $Version; Directory = $Directory; Entry = $entry; Health = $health; Guard = $guard; Arguments = $applicationArguments; Paths = @($paths); Payload = $payload }
}

function Get-DevRuntimeReleaseRecord([string]$Root, [string]$Project, [string]$Version) {
    $versionId = Get-DevPathPart $Version
    $path = Get-DevStatePath $Root "runtime\$Project\releases\$versionId.json"
    $record = Read-DevJson $path
    if (!$record) { Stop-Dev 2 'Release is unregistered. Stage and verify the complete package first.' }
    if ($record.schemaVersion -ne 1 -or $record.version -ne $versionId -or $record.project -ne $Project) { Stop-Dev 2 'Release record differs from the requested project and version.' }
    return $record
}

function Install-DevRuntimeRelease([string]$Root, [string]$Project, [string]$Version, [string]$PackagePath, [string]$ManifestSha256) {
    $source = Assert-DevDirectory $PackagePath
    $checked = Get-DevRuntimePayload $source $ManifestSha256 $Project $Version
    $destination = Get-DevRuntimeDirectory $Root $Project $Version
    $recordPath = Get-DevStatePath $Root "runtime\$Project\releases\$Version.json"
    $existing = Read-DevJson $recordPath
    if ($existing -and $existing.sha256 -ne $checked.Payload.Hash) { Stop-Dev 5 'Release version is already pinned to a different manifest.' }
    [void](Publish-DevPayload $source $destination 'runtime-manifest.json' $checked.Payload)
    if (!$existing) {
        [void](New-DevDirectory (Split-Path -Parent $recordPath))
        $record = [ordered]@{
            schemaVersion = 1; project = $Project; version = $Version; sha256 = $checked.Payload.Hash
            path = $destination; entrypoint = $checked.Payload.Header.entrypoint; stagedUtc = Get-DevUtc
        }
        Write-DevJson $recordPath $record -CreateOnly
    }
    return Get-DevRuntimeReleaseRecord $Root $Project $Version
}

function Get-DevInstalledRuntime([string]$Root, [string]$Project, [string]$Version) {
    $record = Get-DevRuntimeReleaseRecord $Root $Project $Version
    $directory = Get-DevRuntimeDirectory $Root $Project $Version
    return Get-DevRuntimePayload $directory $record.sha256 $Project $Version
}

function Open-DevTrackedRuntime($Identity, [string]$EntryPath) {
    if (!$Identity) { return $null }
    if ($Identity.executable -ne $EntryPath -or $Identity.pid -le 0) { Stop-Dev 7 'Recorded process does not match the verified release entrypoint.' }
    try { $process = [Diagnostics.Process]::GetProcessById($Identity.pid) }
    catch [ArgumentException] { return $null }
    catch { Stop-Dev 7 'Unable to verify the recorded runtime process.' }
    try {
        [void]$process.Handle
        if ($process.HasExited -or $process.StartTime.ToUniversalTime().ToString('o') -ne $Identity.startedUtc) {
            $process.Dispose()
            return $null
        }
        if ($process.SessionId -ne $Identity.sessionId -or !$process.Path -or (Get-DevAbsolutePath $process.Path) -ne $EntryPath) {
            Stop-Dev 7 'Unable to verify the recorded runtime process and session. Inspect the process before recovering.'
        }
        return $process
    }
    catch {
        $process.Dispose()
        if (($_.Exception.Data['DevExitCode'])) { throw }
        Stop-Dev 7 'Unable to open the recorded runtime process. Verify its identity and permissions before recovering.'
    }
}

function Assert-DevEntryIdle([string]$Entry, [int]$SessionId) {
    $processName = [IO.Path]::GetFileNameWithoutExtension($Entry)
    foreach ($process in (Get-Process -Name $processName -ErrorAction SilentlyContinue)) {
        try {
            if ($process.SessionId -eq $SessionId -and (!$process.Path -or (Get-DevAbsolutePath $process.Path) -eq $Entry)) {
                Stop-Dev 7 'The entrypoint already has an untracked or unverifiable process. Check it before activating this release.'
            }
        }
        finally { $process.Dispose() }
    }
}

function Start-DevRuntime($Runtime, [string]$Mode, [int]$SessionId) {
    Assert-DevEntryIdle $Runtime.Entry $SessionId
    $start = New-DevProcessInfo $Runtime.Entry $Runtime.Arguments $Runtime.Directory
    $start.CreateNoWindow = $Mode -eq 'Background'
    if ($Runtime.Paths.Count) { $start.EnvironmentVariables['PATH'] = ($Runtime.Paths -join ';') + ';' + $env:PATH }
    Initialize-DevWindowsApi
    $process = [AxFoundation.WindowsDev.Native]::StartApplication($start)
    try {
        if ($process.HasExited) { Stop-Dev 6 'Entrypoint exited during launch.' }
        if ($process.SessionId -ne $SessionId) { Stop-Dev 7 'Entrypoint started in an unexpected session. Inspect it before proceeding.' }
        return [pscustomobject]@{ pid = $process.Id; startedUtc = $process.StartTime.ToUniversalTime().ToString('o'); sessionId = $process.SessionId; executable = $Runtime.Entry }
    }
    finally { $process.Dispose() }
}

function Stop-DevTrackedRuntime($Identity, $Runtime) {
    $process = Open-DevTrackedRuntime $Identity $Runtime.Entry
    if (!$process) { return }
    try {
        # Kill the one verified process using its open handle. Leave its neighbours alone.
        $process.Kill()
        if (!$process.WaitForExit(10000)) { Stop-Dev 7 'The verified runtime did not exit. Inspect it before recovering.' }
    }
    finally { $process.Dispose() }
}

function Invoke-DevRuntimeHook($Runtime, [string]$File, [int]$ProcessId, [int]$SessionId, [int]$TimeoutSeconds, [string]$Operation) {
    if (!$File) { return $true }
    $powershell = Join-Path $PSHOME 'powershell.exe'
    $hookArguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $File,
        '-ProcessId', "$ProcessId", '-RuntimePath', $Runtime.Directory, '-SessionId', "$SessionId")
    if ($Operation) { $hookArguments += @('-Operation', $Operation) }
    $environment = @{}
    if ($Runtime.Paths.Count) { $environment['PATH'] = ($Runtime.Paths -join ';') + ';' + $env:PATH }
    try {
        $result = Invoke-DevProcess $powershell $hookArguments $Runtime.Directory $TimeoutSeconds $environment -DiscardOutput
        return $result.ExitCode -eq 0
    }
    catch { return $false }
}

function Test-DevRuntimeHealth($Runtime, $Identity, [int]$TimeoutSeconds) {
    if (!(Invoke-DevRuntimeHook $Runtime $Runtime.Health $Identity.pid $Identity.sessionId $TimeoutSeconds)) { return $false }
    $process = Open-DevTrackedRuntime $Identity $Runtime.Entry
    if (!$process) { return $false }
    $process.Dispose()
    return $true
}

function Add-DevRuntimeLog([string]$Root, [string]$Project, [string]$Task, [string]$Version, [string]$Mode, [string]$Result) {
    try {
        $directory = New-DevDirectory (Join-Path $Root "logs\$Project\$Task")
        $file = Join-Path $directory ('runtime-' + [guid]::NewGuid().ToString('N') + '.json')
        Write-DevJson $file ([ordered]@{ utc = Get-DevUtc; project = $Project; task = $Task; version = $Version; mode = $Mode; result = $Result }) -CreateOnly
    }
    catch { [Console]::Error.WriteLine('The operation could not write its event log. Review the recorded runtime state.') }
}

function Assert-DevForegroundAvailable([string]$Root, [string]$Project) {
    $directory = Get-DevStatePath $Root 'runtime'
    if (!(Get-DevItem $directory)) { return }
    foreach ($item in (Get-ChildItem -LiteralPath $directory -Directory -Force)) {
        if ($item.Name -eq $Project) { continue }
        if (Test-DevReparse $item) { Stop-Dev 4 'Runtime state contains an unexpected link.' }
        $other = Get-DevRuntimeState $Root (Get-DevPathPart $item.Name)
        if ($other.mode -ne 'Foreground') { continue }
        if ($other.pending) { Stop-Dev 3 "Foreground switch for $($other.project) needs recovery before another project can take the device." }
        if (!$other.current) { continue }
        $release = Get-DevRuntimeReleaseRecord $Root $other.project $other.current.version
        $entry = Get-DevChildPath (Get-DevRuntimeDirectory $Root $other.project $other.current.version) $release.entrypoint
        $process = Open-DevTrackedRuntime $other.current.process $entry
        if ($process) {
            $process.Dispose()
            Stop-Dev 3 "Foreground is in use by $($other.project) $($other.current.version). Ask its owner to end the session."
        }
    }
}

function Restore-DevRuntime([string]$Root, [string]$Project, $State, [int]$TimeoutSeconds) {
    $pending = $State.pending
    $target = Get-DevInstalledRuntime $Root $Project $pending.target
    if ($pending.candidate) {
        $candidate = Open-DevTrackedRuntime $pending.candidate $target.Entry
        if ($candidate) {
            try {
                if (!(Invoke-DevRuntimeHook $target $target.Guard $pending.candidate.pid $pending.sessionId $TimeoutSeconds 'Recover')) {
                    Stop-Dev 7 'Candidate guard denied automatic recovery. Verify product activity before retrying.'
                }
            }
            finally { $candidate.Dispose() }
            Stop-DevTrackedRuntime $pending.candidate $target
        }
    }
    if (!$State.current -or $State.current.version -ne $pending.target) { Assert-DevEntryIdle $target.Entry $pending.sessionId }
    if ($State.current) {
        $original = Get-DevInstalledRuntime $Root $Project $State.current.version
        $identity = if ($pending.restored) { $pending.restored } else { $State.current.process }
        $process = Open-DevTrackedRuntime $identity $original.Entry
        if ($process) { $process.Dispose() }
        else {
            $identity = Start-DevRuntime $original $State.mode $pending.sessionId
            $pending.restored = $identity
            Save-DevRuntimeState $Root $Project $State
        }
        if (!(Test-DevRuntimeHealth $original $identity $TimeoutSeconds)) { Stop-Dev 7 'Previous release did not pass recovery health. Inspect it and retry recovery.' }
        $State.current.process = $identity
    }
    $State.pending = $null
    Save-DevRuntimeState $Root $Project $State
}

function Switch-DevRuntime([string]$Root, [string]$Project, [string]$Task, [string]$Version, [string]$Mode, [int]$SessionId, [int]$TimeoutSeconds, [string]$Operation) {
    $state = Get-DevRuntimeState $Root $Project
    if ($state.mode -and $state.mode -ne $Mode) { Stop-Dev 3 'The project is registered for another runtime mode.' }
    if ($Mode -eq 'Foreground') { Assert-DevForegroundAvailable $Root $Project }
    if ($Operation -eq 'Recover') {
        if (!$state.pending) { Stop-Dev 2 'No interrupted runtime switch was recorded.' }
        if ($state.pending.sessionId -ne $SessionId) { Stop-Dev 7 'Recover in the session recorded for the interrupted switch.' }
        Restore-DevRuntime $Root $Project $state $TimeoutSeconds
        return Get-DevRuntimeState $Root $Project
    }
    if ($state.pending) { Stop-Dev 7 'A switch is incomplete. Inspect status and run the authorized rollback Recover action first.' }
    if ($Operation -eq 'Rollback') {
        if (!$state.previous) { Stop-Dev 2 'No previous version is recorded for rollback.' }
        $Version = $state.previous
    }
    $target = Get-DevInstalledRuntime $Root $Project $Version
    $original = $null
    $oldPid = 0
    if ($state.current) {
        if ($state.current.process.sessionId -ne $SessionId) { Stop-Dev 3 'Current runtime belongs to a different session. Verify it in that session.' }
        $original = Get-DevInstalledRuntime $Root $Project $state.current.version
        $process = Open-DevTrackedRuntime $state.current.process $original.Entry
        if ($process) {
            $oldPid = $process.Id
            $process.Dispose()
            if ($state.current.version -eq $Version -and (Test-DevRuntimeHealth $target $state.current.process $TimeoutSeconds)) { return $state }
        }
    }
    $guardRuntime = if ($original -and $original.Guard) { $original } else { $target }
    if (!(Invoke-DevRuntimeHook $guardRuntime $guardRuntime.Guard $oldPid $SessionId $TimeoutSeconds $Operation)) {
        Stop-Dev 3 'Product guard denied the switch. Inspect product activity in the target session.'
    }
    if (!$oldPid -or $original.Entry -ne $target.Entry) { Assert-DevEntryIdle $target.Entry $SessionId }
    $state.mode = $Mode
    $state.pending = [pscustomobject]@{ task = $Task; target = $Version; operation = $Operation; startedUtc = Get-DevUtc; sessionId = $SessionId; candidate = $null; restored = $null }
    Save-DevRuntimeState $Root $Project $state
    try {
        if ($oldPid) { Stop-DevTrackedRuntime $state.current.process $original }
        $state.pending.candidate = Start-DevRuntime $target $Mode $SessionId
        Save-DevRuntimeState $Root $Project $state
        if (!(Test-DevRuntimeHealth $target $state.pending.candidate $TimeoutSeconds)) { Stop-Dev 6 'Candidate failed health verification.' }
        $previous = $state.previous
        if ($state.current -and $state.current.version -ne $Version) { $previous = $state.current.version }
        $committed = [ordered]@{
            schemaVersion = 1; project = $Project; mode = $Mode; previous = $previous; pending = $null
            current = [ordered]@{ version = $Version; path = $target.Directory; process = $state.pending.candidate; healthyUtc = Get-DevUtc }
        }
        Save-DevRuntimeState $Root $Project $committed
    }
    catch {
        try { Restore-DevRuntime $Root $Project $state $TimeoutSeconds }
        catch {
            Add-DevRuntimeLog $Root $Project $Task $Version $Mode 'recovery-required'
            Stop-Dev 7 'Switch failed and recovery needs attention. Inspect the pending state and verify the recorded processes before rollback Recover.'
        }
        Add-DevRuntimeLog $Root $Project $Task $Version $Mode 'switch-failed-restored'
        Stop-Dev 6 'Switch failed. The prior runtime state was restored.'
    }
    Add-DevRuntimeLog $Root $Project $Task $Version $Mode 'healthy'
    return $committed
}

function Invoke-DevRuntimeSwitch([string]$Root, [string]$Project, [string]$Task, [string]$Version, [string]$Mode, [int]$SessionId, [int]$TimeoutSeconds, [string]$Operation, [string]$ForegroundLeaseId) {
    if ($Mode -eq 'Foreground') {
        Assert-DevInteractiveSession $SessionId
        return Invoke-WithDevLease $Root Foreground $Project $Task {
            Switch-DevRuntime $Root $Project $Task $Version $Mode $SessionId $TimeoutSeconds $Operation
        } $ForegroundLeaseId
    }
    if ($ForegroundLeaseId) { Stop-Dev 2 'A foreground lease is used for foreground switches.' }
    $process = [Diagnostics.Process]::GetCurrentProcess()
    try { $session = $process.SessionId }
    finally { $process.Dispose() }
    return Switch-DevRuntime $Root $Project $Task $Version $Mode $session $TimeoutSeconds $Operation
}
