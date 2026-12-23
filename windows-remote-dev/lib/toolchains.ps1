function Get-DevVersion([string]$Text) {
    if ($Text -match '(?<!\d)(\d+\.\d+(?:\.\d+){0,2})(?!\d)') { return $Matches[1] }
    return $null
}

function Get-DevVersionObject([string]$Version) {
    $parts = @($Version.Split('.'))
    while ($parts.Count -lt 4) { $parts += '0' }
    return [version]($parts -join '.')
}

function Get-DevVsPaths {
    $programFiles32 = [Environment]::GetFolderPath('ProgramFilesX86')
    $locator = Join-Path $programFiles32 'Microsoft Visual Studio\Installer\vswhere.exe'
    if ([IO.File]::Exists($locator)) {
        try {
            $result = Invoke-DevProcess $locator @('-products', '*', '-property', 'installationPath')
            if ($result.ExitCode -eq 0) { return ($result.Output -split '\r?\n' | Where-Object { $_ }) }
        }
        catch { return }
    }
}

function Get-DevMsvcPaths([string[]]$Installations) {
    foreach ($installation in $Installations) {
        $tools = Join-Path $installation 'VC\Tools\MSVC'
        foreach ($versionDirectory in (Get-ChildItem -LiteralPath $tools -Directory -ErrorAction SilentlyContinue)) {
            foreach ($hostDirectory in (Get-ChildItem -LiteralPath (Join-Path $versionDirectory.FullName 'bin') -Directory -ErrorAction SilentlyContinue)) {
                foreach ($archDirectory in (Get-ChildItem -LiteralPath $hostDirectory.FullName -Directory -ErrorAction SilentlyContinue)) {
                    Join-Path $archDirectory.FullName 'cl.exe'
                }
            }
        }
    }
}

function Get-DevSdkPaths {
    $roots = @((Join-Path ([Environment]::GetFolderPath('ProgramFilesX86')) 'Windows Kits\10'))
    $registry = @('HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots')
    foreach ($key in $registry) {
        $entry = Get-ItemProperty -LiteralPath $key -Name KitsRoot10 -ErrorAction SilentlyContinue
        if ($entry) { $roots += $entry.KitsRoot10 }
    }
    foreach ($sdkRoot in ($roots | Select-Object -Unique)) {
        foreach ($item in (Get-ChildItem -LiteralPath (Join-Path $sdkRoot 'Include') -Directory -ErrorAction SilentlyContinue)) {
            if ((Get-DevVersion $item.Name) -and [IO.File]::Exists((Join-Path $item.FullName 'um\Windows.h')) -and
                [IO.Directory]::Exists((Join-Path $sdkRoot ('Lib\' + $item.Name + '\um')))) { $item.FullName }
        }
    }
}

function Get-DevToolVersion([string]$Name, [string]$Path) {
    if ($Name -eq 'WindowsSDK') { return Get-DevVersion (Split-Path -Leaf $Path) }
    if ($Name -eq 'MSVC') {
        if ($Path -match '\\MSVC\\(\d+(?:\.\d+){1,3})\\') { return $Matches[1] }
        return Get-DevVersion ([Diagnostics.FileVersionInfo]::GetVersionInfo($Path).ProductVersion)
    }
    if ($Name -eq 'DotNet') {
        $versions = foreach ($directory in (Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent $Path) 'sdk') -Directory -ErrorAction SilentlyContinue)) {
            $version = Get-DevVersion $directory.Name
            if ($version) { $version }
        }
        return $versions | Sort-Object { Get-DevVersionObject $_ } -Descending | Select-Object -First 1
    }
    $arguments = if ($Name -eq 'Python') { @('-I', '-S', '--version') } else { @('--version') }
    $environment = @{ NODE_OPTIONS = $null; PYTHONSTARTUP = $null }
    try {
        $result = Invoke-DevProcess $Path $arguments -Environment $environment -TimeoutSeconds 5
        if ($result.ExitCode -eq 0) { return Get-DevVersion $result.Output }
    }
    catch { return $null }
}

function Get-DevTools($Local) {
    $programFiles = [Environment]::GetFolderPath('ProgramFiles')
    $localPrograms = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs'
    $vs = @(Get-DevVsPaths)
    $python = @(Get-ChildItem -LiteralPath (Join-Path $localPrograms 'Python') -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'python.exe' })
    $tools = [ordered]@{
        Git = @{ command = 'git.exe'; paths = @((Join-Path $programFiles 'Git\cmd\git.exe'), (Join-Path $localPrograms 'Git\cmd\git.exe')) }
        MSVC = @{ command = 'cl.exe'; paths = @(Get-DevMsvcPaths $vs) }
        WindowsSDK = @{ command = ''; paths = @(Get-DevSdkPaths) }
        CMake = @{ command = 'cmake.exe'; paths = @((Join-Path $programFiles 'CMake\bin\cmake.exe')) + @($vs | ForEach-Object { Join-Path $_ 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe' }) }
        Ninja = @{ command = 'ninja.exe'; paths = @($vs | ForEach-Object { Join-Path $_ 'Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja\ninja.exe' }) }
        Node = @{ command = 'node.exe'; paths = @((Join-Path $programFiles 'nodejs\node.exe')) }
        Python = @{ command = 'python.exe'; paths = $python }
        DotNet = @{ command = 'dotnet.exe'; paths = @((Join-Path $programFiles 'dotnet\dotnet.exe')) }
    }
    $minimums = Get-DevField $Local 'minimumVersions'
    $overrides = Get-DevField $Local 'toolPaths'
    foreach ($name in $tools.Keys) {
        $tool = $tools[$name]
        $minimum = Get-DevField $minimums $name
        if ($minimum -and $minimum -notmatch '^\d+\.\d+(?:\.\d+){0,2}$') { Stop-Dev 2 "Invalid minimum version for $name." }
        $onPath = @()
        if ($tool.command) {
            $onPath = @(Get-Command $tool.command -All -CommandType Application -ErrorAction SilentlyContinue |
                Where-Object { $_.Source -notmatch '\\Microsoft\\WindowsApps\\' } | ForEach-Object Source)
        }
        $candidates = @($onPath) + @((Get-DevField $overrides $name)) + @($tool.paths)
        $discovered = @(foreach ($candidate in ($candidates | Where-Object { $_ } | Select-Object -Unique)) {
            $path = Get-DevAbsolutePath $candidate
            $exists = if ($name -eq 'WindowsSDK') { [IO.Directory]::Exists($path) } else { [IO.File]::Exists($path) }
            if (!$exists) { continue }
            $version = Get-DevToolVersion $name $path
            $compatible = $null
            if ($version) { $compatible = !$minimum -or (Get-DevVersionObject $version) -ge (Get-DevVersionObject $minimum) }
            [pscustomobject]@{ path = $path; version = $version; onPath = ($onPath -contains $path); compatible = $compatible }
        })
        $primary = if ($onPath.Count) { $discovered | Where-Object onPath | Select-Object -First 1 }
        else { $discovered | Sort-Object { if ($_.version) { Get-DevVersionObject $_.version } } -Descending | Select-Object -First 1 }
        $status = if (!$primary) { 'missing' }
        elseif (!$primary.version) { 'version-unknown' }
        elseif (!$primary.compatible) { 'incompatible' }
        elseif ($tool.command -and !$primary.onPath) { 'not-on-path' }
        else { 'ready' }
        [ordered]@{ name = $name; state = $status; minimumVersion = $minimum; selected = $primary; locations = $discovered }
    }
}

function Get-DevCaches([string]$Root, $Local) {
    $directory = Join-Path $Root 'cache'
    $cacheRoot = Get-DevItem $directory
    if ($cacheRoot -and $cacheRoot.PSIsContainer -and !(Test-DevReparse $cacheRoot)) {
        foreach ($cache in (Get-ChildItem -LiteralPath $directory -Directory -Force)) {
            $versions = @()
            if (!(Test-DevReparse $cache)) {
                $versions = @(Get-ChildItem -LiteralPath $cache.FullName -Directory -Force | Where-Object { $_.Name -match '^v?\d+(?:\.\d+)+' } | ForEach-Object {
                    [ordered]@{ path = $_.FullName; version = $_.Name; link = [bool](Test-DevReparse $_) }
                })
            }
            [ordered]@{ path = $cache.FullName; name = $cache.Name; exists = $true; link = [bool](Test-DevReparse $cache); versions = $versions }
        }
    }
    foreach ($cache in (Get-DevField $Local 'cachePaths')) {
        $version = $null
        if ($cache -is [string]) { $path = Get-DevAbsolutePath $cache }
        else {
            $path = Get-DevAbsolutePath (Get-DevField $cache 'path')
            $version = Get-DevField $cache 'version'
        }
        $item = Get-DevItem $path
        [ordered]@{ path = $path; name = Split-Path -Leaf $path; exists = [bool]$item; link = [bool](Test-DevReparse $item); version = $version }
    }
}
