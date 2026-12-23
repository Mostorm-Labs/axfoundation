function Test-DevWithin([string]$Path, [string]$Parent) {
    return $Path -eq $Parent -or $Path.StartsWith($Parent.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-DevCleanupRoots([string]$Root, [string]$Project, [string]$Task) {
    $record = Get-DevWorkspaceRecord $Root $Project $Task
    if ($record) {
        [ordered]@{ kind = 'workspace'; path = $record.path; lastUsedUtc = $record.lastUsedUtc; ageDays = 14; reason = 'source-workspace' }
        foreach ($kind in 'temp', 'logs') {
            $age = if ($kind -eq 'logs') { 30 } else { 0 }
            $reason = if (!(Get-DevField $record.scratch $kind)) { 'unowned-directory' }
            [ordered]@{ kind = $kind; path = (Join-Path $Root "$kind\$Project\$Task"); lastUsedUtc = $record.lastUsedUtc; ageDays = $age; reason = $reason }
        }
    }
    foreach ($build in (Get-DevMetadata $Root "builds\$Project\$Task")) {
        $target = Get-DevPathPart $build.target
        $platform = Get-DevPathPart $build.platform
        $architecture = Get-DevPathPart $build.architecture
        $configuration = Get-DevPathPart $build.configuration
        $expected = Join-Path $Root "build\$Project\$Task\$target\$platform\$architecture\$configuration"
        if ($build.schemaVersion -ne 1 -or $build.project -ne $Project -or $build.task -ne $Task -or (!$build.inPlace -and $build.path -ne $expected)) {
            Stop-Dev 4 'A build record escapes its registered task output. Inspect the registration before cleanup.'
        }
        $reason = if ($build.inPlace) { 'in-place-build' }
        [ordered]@{ kind = 'build'; path = $build.path; lastUsedUtc = $build.lastUsedUtc; ageDays = 7; reason = $reason }
    }
}

function Get-DevCleanupSelections($Roots, [string[]]$Path, [switch]$Apply) {
    if (!$Path) { return $Roots | ForEach-Object { [ordered]@{ root = $_; path = $_.path } } }
    $seen = @()
    foreach ($requested in $Path) {
        $absolute = Get-DevAbsolutePath $requested
        $owner = $Roots | Where-Object { (Test-DevWithin $absolute $_.path) -and $_.kind -ne 'workspace' -and $_.reason -ne 'in-place-build' } | Select-Object -First 1
        if (!$owner) { Stop-Dev 4 'Cleanup path is outside the registered task outputs. Source, runtime and unknown paths are protected.' }
        if ($Apply -and ($seen | Where-Object { (Test-DevWithin $_ $absolute) -or (Test-DevWithin $absolute $_) })) {
            Stop-Dev 2 'Pass each cleanup path once and avoid overlapping selections.'
        }
        $seen += $absolute
        [ordered]@{ root = $owner; path = $absolute }
    }
}

function Get-DevCleanupInspection($Selection, $WorkspaceLease, $DeployLease, [switch]$AuthorizeHistory) {
    $owner = $Selection.root
    $path = $Selection.path
    $lastUsed = [datetimeoffset]::Parse($owner.lastUsedUtc).UtcDateTime
    $bytes = 0L
    $entries = @()
    $reasons = @()
    $occupancy = @()
    $skipped = @()
    if ($owner.reason) { $reasons += $owner.reason }
    if ($owner.kind -ne 'workspace' -and $owner.reason -ne 'in-place-build') {
        try { [void](Assert-DevPath $path -AllowFinalLink) }
        catch { $reasons += 'unsafe-path' }
        if ($reasons -notcontains 'unsafe-path') {
            $item = Get-DevItem $path
            if (!$item) { $reasons += 'missing' }
            else {
                $tree = @($item)
                if ($item.PSIsContainer -and !(Test-DevReparse $item)) { $tree += @(Get-DevTree $path) }
                foreach ($child in $tree) {
                    if (Test-DevReparse $child) {
                        $reasons += 'reparse-point'
                        $skipped += [ordered]@{ path = $child.FullName; reason = 'reparse-point' }
                        continue
                    }
                    if (!$child.PSIsContainer) { $bytes += $child.Length }
                    if ($child.LastWriteTimeUtc -gt $lastUsed) { $lastUsed = $child.LastWriteTimeUtc }
                    $entries += [ordered]@{ path = $child.FullName; directory = $child.PSIsContainer }
                    $access = [AxFoundation.WindowsDev.Native]::TestOrDelete($child.FullName, $child.PSIsContainer, $false)
                    if ($access -ne 0) { $occupancy += [ordered]@{ path = $child.FullName; nativeCode = $access } }
                }
            }
        }
    }
    if ($WorkspaceLease) { $reasons += 'workspace-locked' }
    if ($DeployLease -and $owner.kind -eq 'logs') { $reasons += 'project-deployment-locked' }
    if ($occupancy.Count) { $reasons += 'in-use-or-inaccessible' }
    if ($owner.kind -eq 'logs' -and !$AuthorizeHistory) { $reasons += 'history-authorization-required' }
    $age = ([datetime]::UtcNow - $lastUsed).TotalDays
    return [ordered]@{
        path = $path; ownedRoot = $owner.path; kind = $owner.kind; bytes = $bytes; lastUsedUtc = $lastUsed.ToString('o')
        idleDays = [math]::Round([math]::Max(0, $age), 2); suggestedAfterDays = $owner.ageDays; ageCandidate = $age -ge $owner.ageDays
        eligible = $reasons.Count -eq 0; skipReasons = @($reasons | Select-Object -Unique); occupied = $occupancy; skipped = $skipped; entries = $entries
    }
}

function Remove-DevCleanupEntry($Entry) {
    $full = Assert-DevPath $Entry.path
    $parent = Split-Path -Parent $full
    $drive = [IO.Path]::GetPathRoot($parent)
    $pins = [Collections.Generic.List[Microsoft.Win32.SafeHandles.SafeFileHandle]]::new()
    try {
        $pins.Add([AxFoundation.WindowsDev.Native]::PinDirectory($drive))
        $cursor = $drive
        foreach ($part in ($parent.Substring($drive.Length) -split '\\' | Where-Object { $_ })) {
            $cursor = [IO.Path]::Combine($cursor, $part)
            $pins.Add([AxFoundation.WindowsDev.Native]::PinDirectory($cursor))
        }
        $result = [AxFoundation.WindowsDev.Native]::TestOrDelete($full, $Entry.directory, $true)
        if ($result -ne 0) { Stop-Dev 3 "Cleanup stopped because a path changed or became busy (Windows error $result). Preview again." }
    }
    finally {
        for ($index = $pins.Count - 1; $index -ge 0; $index--) { $pins[$index].Dispose() }
    }
}
