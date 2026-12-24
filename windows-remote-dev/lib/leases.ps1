function Get-DevOwner([int]$OwnerPid) {
    try { $process = [Diagnostics.Process]::GetProcessById($OwnerPid) }
    catch { Stop-Dev 3 'The nominated owner process could not be verified.' }
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $startTime = $process.StartTime.ToUniversalTime().ToString('o')
        if ($OwnerPid -ne $PID) {
            $instance = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$OwnerPid" -ErrorAction Stop
            if (!$instance) { Stop-Dev 3 'The nominated owner process exited.' }
            $owner = Invoke-CimMethod -InputObject $instance -MethodName GetOwnerSid -ErrorAction Stop
            if ($owner.ReturnValue -ne 0 -or $owner.Sid -ne $identity.User.Value) {
                Stop-Dev 3 'The nominated owner must be a verified process of the calling account.'
            }
        }
        return [ordered]@{
            account = $identity.Name; sid = $identity.User.Value; device = [Environment]::MachineName
            pid = $process.Id; processStartUtc = $startTime; sessionId = $process.SessionId
        }
    }
    finally { $process.Dispose() }
}

function Get-DevLeasePath([string]$Root, [string]$Scope, [string]$Project, [string]$Task) {
    switch ($Scope) {
        Workspace { return Get-DevStatePath $Root "locks\workspace\$Project\$Task.json" }
        Deploy { return Get-DevStatePath $Root "locks\deploy\$Project.json" }
        Foreground { return Get-DevStatePath $Root 'locks\foreground.json' }
        default { Stop-Dev 2 'Unknown lock scope.' }
    }
}

function Get-DevOwnerState($Owner) {
    if ($Owner.device -ne [Environment]::MachineName -or $Owner.pid -isnot [ValueType] -or $Owner.pid -le 0) { return 'unverified' }
    try { $process = [Diagnostics.Process]::GetProcessById($Owner.pid) }
    catch [ArgumentException] { return 'exited' }
    catch { return 'unverified' }
    try {
        if ($process.StartTime.ToUniversalTime().ToString('o') -ne $Owner.processStartUtc) { return 'pid-reused' }
        if ($process.SessionId -ne $Owner.sessionId) { return 'unverified' }
        return 'running'
    }
    catch { return 'unverified' }
    finally { $process.Dispose() }
}

function Get-DevLeaseReport($Lease) {
    $state = Get-DevOwnerState $Lease.owner
    $late = [datetimeoffset]::Parse($Lease.heartbeatUtc).UtcDateTime -lt [datetime]::UtcNow.AddMinutes(-15)
    return [ordered]@{ lock = $Lease; processState = $state; heartbeatLate = $late }
}

function Read-DevLease([string]$Path) {
    $lease = Read-DevJson $Path
    if ($lease -and ((Get-DevField $lease 'schemaVersion') -ne 1 -or !(Get-DevField $lease 'id') -or !(Get-DevField $lease 'owner'))) {
        Stop-Dev 2 'Lock record is unrecognized. Preserve it and verify its owner before making changes.'
    }
    return $lease
}

function Stop-DevLeaseConflict($Lease) {
    $state = Get-DevOwnerState $Lease.owner
    Stop-Dev 3 "$($Lease.scope) lock is held by $($Lease.project)/$($Lease.task), $($Lease.owner.account), PID $($Lease.owner.pid) ($state), heartbeat $($Lease.heartbeatUtc). Contact the owner or use Recover with the recorded lease ID after verifying exit."
}

function Assert-DevLease($Lease, [string]$LeaseId, [string]$Project, [string]$Task, [int]$OwnerPid) {
    if (!$Lease) { Stop-Dev 3 'The required lease is absent. Acquire it first.' }
    if (!$LeaseId -or $Lease.id -ne $LeaseId -or $Lease.project -ne $Project -or $Lease.task -ne $Task) { Stop-DevLeaseConflict $Lease }
    $owner = Get-DevOwner $OwnerPid
    if ($owner.pid -ne $Lease.owner.pid -or $owner.processStartUtc -ne $Lease.owner.processStartUtc -or $owner.sid -ne $Lease.owner.sid) {
        Stop-Dev 3 'The lease belongs to a different process or account. Inspect the lock and use the recorded owner.'
    }
}

function Set-DevLease([string]$Action, [string]$Root, [string]$Scope, [string]$Project, [string]$Task, [int]$OwnerPid, [string]$LeaseId) {
    $path = Get-DevLeasePath $Root $Scope $Project $Task
    return Invoke-DevMutex "lease:$path" {
        $lease = Read-DevLease $path
        switch ($Action) {
            Acquire {
                if ($lease) { Stop-DevLeaseConflict $lease }
                $now = Get-DevUtc
                $lease = [ordered]@{
                    schemaVersion = 1; id = [guid]::NewGuid().ToString(); scope = $Scope; project = $Project; task = $Task
                    owner = Get-DevOwner $OwnerPid; acquiredUtc = $now; heartbeatUtc = $now
                }
                [void](New-DevDirectory (Split-Path -Parent $path))
                Write-DevJson $path $lease -CreateOnly
                return $lease
            }
            Recover {
                if (!$lease) { Stop-Dev 3 'The lease has already been released.' }
                if ($lease.id -ne $LeaseId -or $lease.project -ne $Project -or $lease.task -ne $Task) { Stop-DevLeaseConflict $lease }
                if ((Get-DevOwnerState $lease.owner) -notin @('exited', 'pid-reused')) { Stop-DevLeaseConflict $lease }
                [IO.File]::Delete((Assert-DevPath $path))
                return $lease
            }
            default {
                Assert-DevLease $lease $LeaseId $Project $Task $OwnerPid
                if ($Action -eq 'Release') { [IO.File]::Delete((Assert-DevPath $path)) }
                elseif ($Action -eq 'Heartbeat') {
                    $lease.heartbeatUtc = Get-DevUtc
                    Write-DevJson $path $lease
                }
                return $lease
            }
        }
    }
}

function Invoke-WithDevLease([string]$Root, [string]$Scope, [string]$Project, [string]$Task, [scriptblock]$LeaseBody, [string]$LeaseId, [int]$OwnerPid = $PID) {
    $auto = !$LeaseId
    if ($auto) { $LeaseId = (Set-DevLease 'Acquire' $Root $Scope $Project $Task $OwnerPid).id }
    try {
        if (!$auto) { [void](Set-DevLease 'Heartbeat' $Root $Scope $Project $Task $OwnerPid $LeaseId) }
        & $LeaseBody
    }
    finally {
        if ($auto) { [void](Set-DevLease 'Release' $Root $Scope $Project $Task $OwnerPid $LeaseId) }
    }
}

function Get-DevLeases([string]$Root) {
    $directory = Get-DevStatePath $Root 'locks'
    if (!(Get-DevItem $directory)) { return }
    foreach ($item in (Get-DevTree $directory)) {
        if ($item.PSIsContainer -or $item.Extension -ne '.json' -or (Test-DevReparse $item)) { continue }
        $lease = Read-DevLease $item.FullName
        if ($lease) { Get-DevLeaseReport $lease }
    }
}
