[CmdletBinding()]
param(
    [ValidateSet('Install', 'Rollback')][string]$Action = 'Install',
    [string]$Root,
    [string]$RegistrationDirectory,
    [string]$ExpectedVersion,
    [switch]$Upgrade,
    [switch]$Json
)

. "$PSScriptRoot\lib\common.ps1"
. "$PSScriptRoot\lib\payload.ps1"
$bundleRoot = $PSScriptRoot

Invoke-DevCommand {
    $registration = Get-DevRegistration $RegistrationDirectory
    $payload = $null
    if ($Action -eq 'Install') {
        if ($ExpectedVersion -notmatch '^\d+\.\d+\.\d+$') { Stop-Dev 2 'Supply the reviewed release with -ExpectedVersion.' }
        $payload = Get-DevPayload $bundleRoot 'release.json'
        $version = Read-DevJson (Join-Path $bundleRoot 'version.json')
        if ($payload.Header.product -ne 'axfoundation-windows-remote-dev' -or $payload.Header.policyVersion -ne 1 -or
            $payload.Header.version -ne $ExpectedVersion -or $version.version -ne $ExpectedVersion -or $version.policyVersion -ne 1) {
            Stop-Dev 5 'Bundle identity, version or policy differs from the expected release.'
        }
    }
    $result = Invoke-DevMutex "registration:$registration" {
        $registered = Get-DevRegisteredRoot $registration
        $deviceRoot = Get-DevRoot $Root $RegistrationDirectory
        if ($registered -and $registered -ne $deviceRoot) {
            Stop-Dev 2 "Registered root is $registered, requested root is $deviceRoot. Use the registered root or a separate registration directory."
        }
        Invoke-DevMutex "bootstrap:$deviceRoot" {
            $configPath = Join-Path $deviceRoot '.dev-environment.json'
            $config = Get-DevConfig $deviceRoot -Optional -AllowOtherToolVersion
            $directories = 'repos', 'worktrees', 'build', 'tools', 'cache', 'runtime', 'logs', 'temp', '.axfoundation', 'tools\axfoundation'
            foreach ($directory in $directories) { [void](Assert-DevDirectory (Join-Path $deviceRoot $directory)) }
            $rules = Assert-DevPath (Join-Path $deviceRoot 'AGENTS.md')
            $rulesItem = Get-DevItem $rules
            if ($rulesItem -and $rulesItem.PSIsContainer) { Stop-Dev 2 "Expected a rules file at $rules. Resolve the directory conflict first." }
            if ($Action -eq 'Rollback') {
                if (!$config -or !(Get-DevField $config 'previousToolVersion')) { Stop-Dev 2 'There is no previous installed tool version.' }
                $nextVersion = $config.previousToolVersion
                $nextHash = Get-DevField $config 'previousToolSha256'
                if (!$nextHash) { Stop-Dev 5 'Previous tool manifest checksum is missing.' }
                [void](Get-DevPayload (Join-Path $deviceRoot "tools\axfoundation\$nextVersion") 'release.json' $nextHash)
            }
            else {
                $nextVersion = $ExpectedVersion
                $nextHash = $payload.Hash
                $target = Assert-DevDirectory (Join-Path $deviceRoot "tools\axfoundation\$nextVersion")
                if ($config -and $config.toolVersion -ne $nextVersion -and !$Upgrade) {
                    Stop-Dev 2 "Active tools are $($config.toolVersion), supplied tools are $nextVersion. Review local settings and pass -Upgrade to switch."
                }
                if ($config -and $config.toolVersion -eq $nextVersion -and (Get-DevField $config 'toolSha256') -ne $nextHash) {
                    Stop-Dev 5 'An existing version has a different manifest SHA-256. Keep released versions immutable.'
                }
                if (Get-DevItem $target) { [void](Get-DevPayload $target 'release.json' $nextHash) }
            }

            try {
                [void](New-DevDirectory $deviceRoot)
                if (!$registered) {
                    [void](New-DevDirectory (Split-Path -Parent $registration))
                    Write-DevJson $registration ([ordered]@{ schemaVersion = 1; root = $deviceRoot }) -CreateOnly
                }
                foreach ($directory in $directories) { [void](New-DevDirectory (Join-Path $deviceRoot $directory)) }
                if ($Action -eq 'Install') { [void](Publish-DevPayload $bundleRoot $target 'release.json' $payload) }
                if (!(Get-DevItem $rules)) {
                    $template = Join-Path $deviceRoot "tools\axfoundation\$nextVersion\templates\device\AGENTS.md"
                    Write-DevFile $rules ([IO.File]::ReadAllText($template)) -CreateOnly
                }
                if (!$config) {
                    $example = Read-DevJson (Join-Path $deviceRoot "tools\axfoundation\$nextVersion\templates\dev-environment.example.json")
                    $config = [ordered]@{
                        schemaVersion = 1; policyVersion = 1; device = [Environment]::MachineName; root = $deviceRoot
                        toolVersion = $nextVersion; toolSha256 = $nextHash; previousToolVersion = $null; previousToolSha256 = $null
                        createdUtc = Get-DevUtc; local = $example.local
                    }
                    Write-DevJson $configPath $config -CreateOnly
                }
                elseif ($config.toolVersion -ne $nextVersion) {
                    $config.previousToolVersion = $config.toolVersion
                    $config.previousToolSha256 = $config.toolSha256
                    $config.toolVersion = $nextVersion
                    $config.toolSha256 = $nextHash
                    Write-DevJson $configPath $config
                }
            }
            catch [UnauthorizedAccessException] { Stop-Dev 2 'Initialization needs write access to the root and registration directory. Use accessible paths or ask the device owner to grant access.' }
            [ordered]@{ root = $deviceRoot; version = $nextVersion; previous = $config.previousToolVersion; rules = $rules; existingRulesPreserved = [bool]$rulesItem; configuration = $configPath }
        }
    }
    if ($Json) { $result | ConvertTo-Json -Depth 8 }
    else { $result }
}
