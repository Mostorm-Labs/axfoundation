function Get-DevPayload([string]$Directory, [string]$ManifestName, [string]$ExpectedSha256) {
    $base = Assert-DevDirectory $Directory
    $manifestPath = Assert-DevPath (Join-Path $base $ManifestName)
    if ($ExpectedSha256 -and $ExpectedSha256 -notmatch '^[a-fA-F0-9]{64}$') { Stop-Dev 5 'Expected a 64-digit SHA-256.' }
    if (![IO.File]::Exists($manifestPath)) { Stop-Dev 5 "Payload lacks $ManifestName." }
    $manifestHash = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($ExpectedSha256 -and $manifestHash -ne $ExpectedSha256) { Stop-Dev 5 'Payload manifest SHA-256 differs from the pinned value.' }
    $manifest = Read-DevJson $manifestPath
    if ((Get-DevField $manifest 'schemaVersion') -ne 1 -or !(Get-DevField $manifest 'version') -or !(Get-DevField $manifest 'files')) {
        Stop-Dev 5 'Unknown or incomplete payload manifest.'
    }
    $expectedFiles = @{}
    foreach ($file in $manifest.files) {
        $relative = Get-DevField $file 'path'
        $path = Get-DevChildPath $base $relative
        if ($expectedFiles.ContainsKey($path) -or $path -eq $manifestPath -or $file.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or $file.bytes -isnot [ValueType] -or $file.bytes -lt 0) {
            Stop-Dev 5 'Payload manifest has an invalid or duplicate file entry.'
        }
        $expectedFiles[$path] = $file
    }
    $found = 0
    foreach ($item in (Get-DevTree $base)) {
        if (Test-DevReparse $item) { Stop-Dev 4 'Payload contains a junction or symbolic link.' }
        if ($item.PSIsContainer -or $item.FullName -eq $manifestPath) { continue }
        $entry = $expectedFiles[$item.FullName]
        if (!$entry -or $item.Length -ne $entry.bytes -or (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash -ne $entry.sha256) {
            Stop-Dev 5 'Payload contains an extra or modified file.'
        }
        $found++
    }
    if ($found -ne $expectedFiles.Count) { Stop-Dev 5 'Payload is missing a listed file.' }
    return [pscustomobject]@{ Header = $manifest; Hash = $manifestHash; Files = $expectedFiles }
}

function Publish-DevPayload([string]$Source, [string]$Destination, [string]$ManifestName, $Payload) {
    $target = Assert-DevDirectory $Destination
    if (Get-DevItem $target) {
        [void](Get-DevPayload $target $ManifestName $Payload.Hash)
        return $target
    }
    $parent = New-DevDirectory (Split-Path -Parent $target)
    $stage = New-DevDirectory (Join-Path $parent ('.incoming-' + [guid]::NewGuid().ToString('N')))
    try {
        foreach ($sourcePath in $Payload.Files.Keys) {
            $targetPath = Get-DevChildPath $stage $Payload.Files[$sourcePath].path
            [void](New-DevDirectory (Split-Path -Parent $targetPath))
            [IO.File]::Copy((Assert-DevPath $sourcePath), $targetPath, $false)
        }
        [IO.File]::Copy((Assert-DevPath (Join-Path $Source $ManifestName)), (Join-Path $stage $ManifestName), $false)
        [void](Get-DevPayload $stage $ManifestName $Payload.Hash)
        [IO.Directory]::Move($stage, (Assert-DevPath $target))
    }
    finally {
        if (Get-DevItem $stage) {
            # A failed transfer leaves an isolated incoming directory for inspection.
            [Console]::Error.WriteLine("Incomplete staging remains at $stage. Remove it after confirming no transfer is using it.")
        }
    }
    return $target
}
