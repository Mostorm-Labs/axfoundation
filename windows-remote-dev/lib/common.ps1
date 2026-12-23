Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:DevToolSource = Split-Path -Parent $PSScriptRoot

function Stop-Dev([int]$Code, [string]$Message) {
    $errorDetail = [InvalidOperationException]::new($Message)
    $errorDetail.Data['DevExitCode'] = $Code
    throw $errorDetail
}

function Invoke-DevCommand([scriptblock]$Command) {
    try { & $Command }
    catch {
        $errorDetail = $_.Exception
        while ($errorDetail) {
            if ($errorDetail.Data.Contains('DevExitCode')) {
                [Console]::Error.WriteLine($errorDetail.Message)
                exit $errorDetail.Data['DevExitCode']
            }
            $errorDetail = $errorDetail.InnerException
        }
        [Console]::Error.WriteLine("Operation failed ($($_.Exception.GetType().Name)). Check access and retry after inspecting the device state.")
        exit 1
    }
}

function Get-DevPathPart([string]$Name) {
    if ($Name -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,79}$' -or $Name.EndsWith('.') -or
        $Name -match '^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)') {
        Stop-Dev 4 'Invalid path identifier. Use 1-80 letters, digits, periods, underscores or hyphens.'
    }
    return $Name.ToLowerInvariant()
}

function Get-DevAbsolutePath([string]$Path) {
    if (!$Path -or $Path -notmatch '^[a-zA-Z]:[\\/]') { Stop-Dev 4 'Use an absolute Windows drive path.' }
    $trimmed = $Path.Replace('/', '\').TrimEnd('\')
    if ($trimmed.Length -eq 2) { return ($trimmed.ToUpperInvariant() + '\') }
    foreach ($part in ($trimmed.Substring(3) -split '\\')) {
        if (!$part -or $part.EndsWith('.') -or $part.EndsWith(' ') -or
            $part -match '[\x00-\x1f<>:"|?*]' -or $part -match '^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9\u00b9\u00b2\u00b3]|LPT[0-9\u00b9\u00b2\u00b3])(?:\.|$)') {
            Stop-Dev 4 'Path contains an unsafe Windows component.'
        }
    }
    return [IO.Path]::GetFullPath($trimmed)
}

function Get-DevChildPath([string]$Parent, [string]$Relative) {
    $parentPath = Get-DevAbsolutePath $Parent
    if (!$Relative -or [IO.Path]::IsPathRooted($Relative)) { Stop-Dev 4 'Expected a relative child path.' }
    $prefix = $parentPath.TrimEnd('\') + '\'
    $resolved = Get-DevAbsolutePath ($prefix + $Relative)
    if (!$resolved.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or $resolved -eq $parentPath) {
        Stop-Dev 4 'Path leaves its managed directory.'
    }
    return $resolved
}

function Get-DevItem([string]$Path) {
    try { return Get-Item -LiteralPath $Path -Force -ErrorAction Stop }
    catch [System.Management.Automation.ItemNotFoundException] { return $null }
}

function Test-DevReparse($Item) {
    return ($null -ne $Item -and [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint))
}

function Assert-DevPath([string]$Path, [switch]$AllowFinalLink) {
    $full = Get-DevAbsolutePath $Path
    $drive = [IO.Path]::GetPathRoot($full)
    $item = Get-DevItem $drive
    if (!$item -or (Test-DevReparse $item) -or [IO.DriveInfo]::new($drive).DriveType -eq [IO.DriveType]::Network) {
        Stop-Dev 4 'Managed path needs an accessible local drive.'
    }
    $cursor = $drive
    foreach ($part in ($full.Substring($drive.Length) -split '\\' | Where-Object { $_ })) {
        if ($item -and !$item.PSIsContainer) { Stop-Dev 2 "Expected directory at $cursor. Move the conflict or choose another root." }
        $cursor = [IO.Path]::Combine($cursor, $part)
        $item = Get-DevItem $cursor
        if ((Test-DevReparse $item) -and !($AllowFinalLink -and $cursor -eq $full)) {
            Stop-Dev 4 "Managed path crosses a reparse point at $cursor. Use a physical directory."
        }
    }
    return $full
}

function Assert-DevDirectory([string]$Path) {
    $full = Assert-DevPath $Path
    $item = Get-DevItem $full
    if ($item -and !$item.PSIsContainer) { Stop-Dev 2 "Expected directory at $full. Move the conflict or choose another root." }
    return $full
}

function New-DevDirectory([string]$Path) {
    return [IO.Directory]::CreateDirectory((Assert-DevDirectory $Path)).FullName
}

function Read-DevJson([string]$Path) {
    $full = Assert-DevPath $Path
    $item = Get-DevItem $full
    if (!$item) { return $null }
    if ($item.PSIsContainer) { Stop-Dev 2 "Expected a JSON file at $full." }
    try {
        $document = [IO.File]::ReadAllText($full) | ConvertFrom-Json -ErrorAction Stop
        if ($document -isnot [pscustomobject]) { Stop-Dev 2 'Expected a JSON object.' }
        return $document
    }
    catch { Stop-Dev 2 "Cannot read JSON at $full. Verify its format and permissions." }
}

function Get-DevField($Object, [string]$Name) {
    if ($Object -is [Collections.IDictionary]) { return ,$Object[$Name] }
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return ,$Object.$Name }
    return $null
}

function Write-DevFile([string]$Path, [string]$Content, [switch]$CreateOnly) {
    $full = Assert-DevPath $Path
    $parent = Assert-DevDirectory ([IO.Path]::GetDirectoryName($full))
    $temporary = Join-Path $parent ('.write-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temporary, $Content, [Text.UTF8Encoding]::new($false))
        if (!$CreateOnly -and [IO.File]::Exists($full)) {
            [IO.File]::Replace($temporary, $full, [NullString]::Value)
        }
        else { [IO.File]::Move($temporary, $full) }
    }
    finally { [IO.File]::Delete($temporary) }
}

function Write-DevJson([string]$Path, $Data, [switch]$CreateOnly) {
    Write-DevFile $Path (($Data | ConvertTo-Json -Depth 24) + "`n") -CreateOnly:$CreateOnly
}

function Get-DevUtc { return [datetime]::UtcNow.ToString('o') }

function Invoke-DevMutex([string]$Key, [scriptblock]$MutexBody, [int]$WaitMilliseconds = 10000) {
    $hashAlgorithm = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($hashAlgorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes($Key.ToLowerInvariant()))).Replace('-', '') }
    finally { $hashAlgorithm.Dispose() }
    $mutex = [Threading.Mutex]::new($false, "Global\AxFoundationWindowsDev-$hash")
    $entered = $false
    try {
        try { $entered = $mutex.WaitOne($WaitMilliseconds) }
        catch [Threading.AbandonedMutexException] { $entered = $true }
        if (!$entered) { Stop-Dev 3 'A concurrent tool operation holds the guard. Inspect status and retry.' }
        & $MutexBody
    }
    finally {
        if ($entered) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Get-DevRegistration([string]$RegistrationDirectory) {
    if (!$RegistrationDirectory) { $RegistrationDirectory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'axfoundation\windows-remote-dev' }
    return Get-DevChildPath (Assert-DevDirectory $RegistrationDirectory) 'device.json'
}

function Get-DevRegisteredRoot([string]$Registration) {
    $record = Read-DevJson $Registration
    if (!$record) { return $null }
    if ((Get-DevField $record 'schemaVersion') -ne 1 -or !(Get-DevField $record 'root')) {
        Stop-Dev 2 'Unknown device registration. Inspect device.json and use tools for its schema.'
    }
    return Assert-DevDirectory $record.root
}

function Get-DevRoot([string]$Root, [string]$RegistrationDirectory) {
    if (!$Root) { $Root = Get-DevRegisteredRoot (Get-DevRegistration $RegistrationDirectory) }
    if (!$Root) { $Root = 'C:\Dev' }
    $full = Assert-DevDirectory $Root
    if ($full -eq [IO.Path]::GetPathRoot($full)) { Stop-Dev 4 'Choose a managed directory below the drive root.' }
    return $full
}

function Get-DevConfig([string]$Root, [switch]$Optional, [switch]$AllowOtherToolVersion) {
    $config = Read-DevJson (Join-Path $Root '.dev-environment.json')
    if (!$config) {
        if ($Optional) { return $null }
        Stop-Dev 2 'Device environment is absent. Run the pinned bootstrap first.'
    }
    if ((Get-DevField $config 'schemaVersion') -ne 1 -or (Get-DevField $config 'policyVersion') -ne 1) {
        Stop-Dev 2 'Unknown configuration or policy version. Review it with a compatible bootstrap.'
    }
    if ((Get-DevField $config 'root') -ne $Root -or (Get-DevField $config 'device') -ne [Environment]::MachineName -or !(Get-DevField $config 'local')) {
        Stop-Dev 2 'Configuration root, device identity or local settings differ. Inspect .dev-environment.json before continuing.'
    }
    if ((Get-DevField $config 'toolVersion') -notmatch '^\d+\.\d+\.\d+$' -or
        ((Get-DevField $config 'previousToolVersion') -and $config.previousToolVersion -notmatch '^\d+\.\d+\.\d+$')) {
        Stop-Dev 2 'Configuration contains an unsupported tool version.'
    }
    if (!$AllowOtherToolVersion) {
        $runningVersion = Read-DevJson (Join-Path $script:DevToolSource 'version.json')
        if ($runningVersion.version -ne $config.toolVersion) {
            Stop-Dev 2 "Active tools are $($config.toolVersion). Invoke that version or run bootstrap to switch explicitly."
        }
    }
    return $config
}

function Get-DevStatePath([string]$Root, [string]$Relative) {
    return Assert-DevPath (Get-DevChildPath (Join-Path $Root '.axfoundation') $Relative)
}

function Get-DevTree([string]$Path) {
    $full = Assert-DevDirectory $Path
    foreach ($item in (Get-ChildItem -LiteralPath $full -Force -ErrorAction Stop)) {
        $item
        if ($item.PSIsContainer -and !(Test-DevReparse $item)) { Get-DevTree $item.FullName }
    }
}

function ConvertTo-DevArgument([string]$Argument) {
    $escaped = [regex]::Replace($Argument, '(\\*)"', { param($match) $match.Groups[1].Value + $match.Groups[1].Value + '\"' })
    $escaped = [regex]::Replace($escaped, '\\+$', { param($match) $match.Value + $match.Value })
    return '"' + $escaped + '"'
}

function New-DevProcessInfo([string]$Executable, [string[]]$Arguments, [string]$Directory) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Executable
    $start.Arguments = ($Arguments | ForEach-Object { ConvertTo-DevArgument $_ }) -join ' '
    if ($Directory) { $start.WorkingDirectory = $Directory }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    return $start
}

function Invoke-DevProcess([string]$Executable, [string[]]$Arguments, [string]$Directory, [int]$TimeoutSeconds = 30, [hashtable]$Environment = @{}, [switch]$DiscardOutput) {
    $start = New-DevProcessInfo $Executable $Arguments $Directory
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($name in $Environment.Keys) {
        if ($null -eq $Environment[$name]) { $start.EnvironmentVariables.Remove($name) }
        else { $start.EnvironmentVariables[$name] = $Environment[$name] }
    }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $errors = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        if ($DiscardOutput) { $output = $process.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null) }
        else { $output = $process.StandardOutput.ReadToEndAsync() }
        if (!$process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill()
            [void]$process.WaitForExit(2000)
            Stop-Dev 7 'A child process timed out. Inspect the task and retry as appropriate.'
        }
        if (!$output.Wait(2000) -or !$errors.Wait(2000)) { Stop-Dev 7 'A child process left its output streams open.' }
        $stdout = if (!$DiscardOutput) { $output.Result.TrimEnd() }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout }
    }
    finally { $process.Dispose() }
}

function Get-DevDisk([string]$Root, $Local) {
    $thresholds = Get-DevField $Local 'diskGiB'
    $warn = 30; $evaluate = 15; $defer = 5
    if ($thresholds) {
        try {
            $warn = [double]$thresholds.warn
            $evaluate = [double]$thresholds.evaluate
            $defer = [double]$thresholds.defer
            if ($defer -lt 0 -or $evaluate -lt $defer -or $warn -lt $evaluate -or [double]::IsNaN($warn)) { throw 'thresholds' }
        }
        catch { Stop-Dev 2 'Set local.diskGiB to numeric warn >= evaluate >= defer >= 0.' }
    }
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Root))
    $available = $drive.AvailableFreeSpace
    $level = 'ready'
    if ($available -lt $defer * 1GB) { $level = 'defer-large-builds' }
    elseif ($available -lt $evaluate * 1GB) { $level = 'evaluate-build-space' }
    elseif ($available -lt $warn * 1GB) { $level = 'warn' }
    return [ordered]@{ drive = $drive.Name; freeBytes = $available; totalBytes = $drive.TotalSize; level = $level; warnGiB = $warn; evaluateGiB = $evaluate; deferGiB = $defer }
}
