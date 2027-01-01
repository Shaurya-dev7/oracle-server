#requires -Version 7.0
<#
.SYNOPSIS
    Shared coordinator and OCI automation library for three competing ARM scripts.

.DESCRIPTION
    Coordinates orbit-6gb-A.ps1, orbit-6gb-B.ps1, and orbit-12gb.ps1 under a
    strict Oracle Cloud Always Free A1 cap (2 OCPU / 12 GB RAM total).

    Safety guarantees:
      - Fail-closed tenancy-wide instance discovery (no -AllowEmptyJson).
      - Atomic cross-process locking (.orbit-deploy.lock + deployment-state.lock)
        protected by Windows named mutexes, ownership tokens, PID, and process start time.
      - Never treats a lock as stale solely because TTL expired while owner PID is alive.
      - Atomic deployment-state.json replacement with strict schema validation.
      - Never silently resets corrupted state.
      - Never terminates, stops, or deletes any OCI instance, boot volume, or network rule.
      - Never reads, logs, or exposes private SSH keys, API private keys, or tokens.
#>

Set-StrictMode -Version Latest

# Suppress OCI CLI's PowerShell Get-Acl warning (does NOT alter NTFS permissions).
$env:OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING = 'True'

$script:ValidDeploymentModes = @(
    'OPEN',
    'SINGLE_12GB',
    'DUAL_6GB_PENDING',
    'DUAL_6GB_COMPLETE',
    'MANUAL_REVIEW_REQUIRED'
)

$script:KnownLifecycleStates = @(
    'RUNNING',
    'PROVISIONING',
    'STARTING',
    'STOPPING',
    'STOPPED',
    'TERMINATING',
    'TERMINATED',
    'UNKNOWN'
)

$script:DeployLockMutexName     = 'Local\OracleOrbitDeployLockMutex'
$script:StateLockMutexName      = 'Local\OracleOrbitStateLockMutex'
$script:CoordinatorLogMutexName = 'Local\OracleOrbitCoordinatorLogMutex'

#region Config & Local Preflight

function Get-OrbitMachineName {
    [CmdletBinding()]
    param()
    if (-not [string]::IsNullOrWhiteSpace($env:COMPUTERNAME)) { return $env:COMPUTERNAME }
    if (-not [string]::IsNullOrWhiteSpace($env:HOSTNAME)) { return $env:HOSTNAME }
    return [System.Environment]::MachineName
}

function ConvertTo-PlatformPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PathText)
    if ($IsWindows) { return $PathText }
    return ($PathText -replace '\\', '/')
}

function Enter-OrbitProcessMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [int]$TimeoutMs = 1000
    )
    # Named cross-process Mutex is Windows-only in .NET; on Linux rely on
    # atomic O_CREAT|O_EXCL (FileMode::CreateNew) and workflow concurrency.
    if (-not $IsWindows) {
        return @{ Supported = $false; Acquired = $true; Mutex = $null }
    }
    $mutex = [System.Threading.Mutex]::new($false, $Name)
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne($TimeoutMs)
    } catch [System.Threading.AbandonedMutexException] {
        $acquired = $true
    }
    return @{ Supported = $true; Acquired = $acquired; Mutex = $mutex }
}

function Exit-OrbitProcessMutex {
    [CmdletBinding()]
    param([AllowNull()][hashtable]$Handle)
    if ($null -eq $Handle -or -not $Handle['Supported'] -or $null -eq $Handle['Mutex']) { return }
    if ($Handle['Acquired']) {
        try { $Handle['Mutex'].ReleaseMutex() } catch {}
    }
    $Handle['Mutex'].Dispose()
}

function Get-OrbitConfig {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json')
    )

    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "Configuration file not found: $ConfigPath"
    }

    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding utf8
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "Configuration file is empty: $ConfigPath"
    }

    $config = $raw | ConvertFrom-Json -AsHashtable -Depth 20

    foreach ($section in @('oci', 'network', 'compute', 'limits', 'instances', 'automation')) {
        if (-not $config.ContainsKey($section)) {
            throw "config.json is missing required section '$section'."
        }
    }

    foreach ($key in @('profile', 'region', 'tenancyId', 'compartmentId', 'availabilityDomain', 'executablePath')) {
        if (-not $config['oci'].ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string]$config['oci'][$key])) {
            throw "config.json missing required oci.$key"
        }
    }

    foreach ($key in @('subnetId', 'expectedSubnetName', 'securityListId', 'vcnId')) {
        if (-not $config['network'].ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string]$config['network'][$key])) {
            throw "config.json missing required network.$key"
        }
    }

    foreach ($key in @('shape', 'imageId', 'sshPublicKeyPath')) {
        if (-not $config['compute'].ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string]$config['compute'][$key])) {
            throw "config.json missing required compute.$key"
        }
    }

    foreach ($role in @('preferred', 'sixGbA', 'sixGbB')) {
        if (-not $config['instances'].ContainsKey($role)) {
            throw "config.json missing required instances.$role"
        }
    }

    $maxOcpus = [double]$config['limits']['maxOcpus']
    $maxMem   = [double]$config['limits']['maxMemoryInGBs']
    if ($maxOcpus -le 0 -or $maxMem -le 0) {
        throw 'config.json limits.maxOcpus and limits.maxMemoryInGBs must be positive.'
    }
    if ($maxOcpus -gt 2 -or $maxMem -gt 12) {
        throw "Safety guard: configured A1 limits ($maxOcpus OCPU / $maxMem GB) exceed the strict Always Free cap (2 OCPU / 12 GB)."
    }

    $baseDir = Split-Path -Path $ConfigPath -Parent
    $config['_baseDir'] = $baseDir

    # Optional cross-platform environment overrides (used by GitHub Actions on Linux).
    if (-not [string]::IsNullOrWhiteSpace($env:ORBIT_OCI_EXE_PATH)) {
        $config['oci']['executablePath'] = $env:ORBIT_OCI_EXE_PATH
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ORBIT_OCI_CONFIG_FILE)) {
        $config['oci']['configFilePath'] = $env:ORBIT_OCI_CONFIG_FILE
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ORBIT_SSH_PUBLIC_KEY_PATH)) {
        $config['compute']['sshPublicKeyPath'] = $env:ORBIT_SSH_PUBLIC_KEY_PATH
    }

    $resolvePath = {
        param([string]$RelOrAbs)
        $normalized = ConvertTo-PlatformPath -PathText $RelOrAbs
        if ([System.IO.Path]::IsPathRooted($normalized)) { return $normalized }
        return (Join-Path $baseDir $normalized)
    }

    if (-not [string]::IsNullOrWhiteSpace($env:ORBIT_STATE_DIR)) {
        $stateRoot = $env:ORBIT_STATE_DIR
        $config['_logsDir']            = Join-Path $stateRoot 'logs'
        $config['_coordinatorLogPath'] = Join-Path $config['_logsDir'] 'deployment-coordinator.log'
        $config['_lockPath']           = Join-Path $stateRoot '.orbit-deploy.lock'
        $config['_statePath']          = Join-Path $stateRoot 'deployment-state.json'
        $config['_stateLockPath']      = Join-Path $stateRoot 'deployment-state.lock'
    } else {
        $config['_logsDir']            = & $resolvePath ([string]$config['automation']['logsDirectory'])
        $config['_coordinatorLogPath'] = & $resolvePath ([string]$config['automation']['coordinatorLogFilePath'])
        $config['_lockPath']           = & $resolvePath ([string]$config['automation']['lockFilePath'])
        $config['_statePath']          = & $resolvePath ([string]$config['automation']['stateFilePath'])
        $config['_stateLockPath']      = & $resolvePath ([string]$config['automation']['stateLockFilePath'])
    }

    if (-not (Test-Path -LiteralPath $config['_logsDir'])) {
        New-Item -ItemType Directory -Path $config['_logsDir'] -Force | Out-Null
    }

    return $config
}

function Resolve-OciExecutable {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)

    $configured = [string]$Config['oci']['executablePath']
    if (-not [string]::IsNullOrWhiteSpace($configured) -and (Test-Path -LiteralPath $configured)) {
        return $configured
    }

    $cmd = Get-Command oci -ErrorAction SilentlyContinue
    if ($null -ne $cmd) {
        $resolved = if ($cmd.Source) { $cmd.Source } else { $cmd.Definition }
        if (-not [string]::IsNullOrWhiteSpace($resolved) -and (Test-Path -LiteralPath $resolved)) {
            return $resolved
        }
    }

    throw "Could not locate oci.exe. Checked '$configured' and PATH."
}

function Test-OrbitSshPublicKey {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PublicKeyPath)

    if (-not (Test-Path -LiteralPath $PublicKeyPath)) {
        throw "SSH public key file not found: $PublicKeyPath"
    }

    if ($PublicKeyPath -match '(?i)(_pvt|\.pvt|private|id_rsa$)') {
        throw "Refusing to use '$PublicKeyPath' because it appears to be a private key path."
    }

    $content = (Get-Content -LiteralPath $PublicKeyPath -Raw -Encoding utf8).Trim()
    if ([string]::IsNullOrWhiteSpace($content)) {
        throw "SSH public key file is empty: $PublicKeyPath"
    }
    if ($content -match 'PRIVATE KEY') {
        throw "Refusing to use '$PublicKeyPath': file content contains a private key header."
    }
    if ($content -notmatch '^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp\d+)\s+[A-Za-z0-9+/=]+') {
        throw "File '$PublicKeyPath' does not appear to contain a valid OpenSSH public key."
    }

    return $true
}

#endregion Config & Local Preflight

#region Logging

function Protect-OrbitLogText {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = $Text -replace '(?s)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----', '[REDACTED_PRIVATE_KEY]'
    $clean = $clean -replace '(?i)(Bearer\s+)[A-Za-z0-9\-._~+/]+=*', '$1[REDACTED_TOKEN]'
    $clean = $clean -replace '(?i)(signature\s*[:=]\s*["'']?)[^"'',\s;]+', '$1[REDACTED_SIGNATURE]'
    $clean = $clean -replace '(?i)(password\s*[:=]\s*["'']?)[^"'',\s;]+', '$1[REDACTED_PASSWORD]'
    $clean = $clean -replace '(?i)(token\s*[:=]\s*["'']?)[^"'',\s;]+', '$1[REDACTED_TOKEN]'
    return $clean
}

function Write-OrbitLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ScriptName,
        [Parameter(Mandatory)][string]$LogFileName,
        [Parameter(Mandatory)][string]$Operation,
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'SUCCESS')]
        [string]$Level = 'INFO',
        [int]$Attempt = 0,
        [string]$ErrorCode = '',
        [string]$InstanceId = '',
        [string]$PublicIp = '',
        [string]$State = '',
        [string]$Allocation = '',
        [switch]$AlsoCoordinator
    )

    $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
    $sanitized = Protect-OrbitLogText -Text $Message

    $parts = @(
        "[$timestamp]",
        "[$Level]",
        "script=$ScriptName"
    )
    if ($Attempt -gt 0) { $parts += "attempt=$Attempt" }
    $parts += "op=$Operation"
    if (-not [string]::IsNullOrWhiteSpace($ErrorCode))  { $parts += "code=$ErrorCode" }
    if (-not [string]::IsNullOrWhiteSpace($Allocation)) { $parts += "alloc=$Allocation" }
    if (-not [string]::IsNullOrWhiteSpace($InstanceId)) { $parts += "ocid=$InstanceId" }
    if (-not [string]::IsNullOrWhiteSpace($PublicIp))   { $parts += "publicIp=$PublicIp" }
    if (-not [string]::IsNullOrWhiteSpace($State))      { $parts += "state=$State" }
    $parts += "msg=$sanitized"

    $line = ($parts -join ' | ')

    $color = switch ($Level) {
        'SUCCESS' { 'Green' }
        'WARN'    { 'Yellow' }
        'ERROR'   { 'Red' }
        default   { 'Cyan' }
    }
    Write-Host $line -ForegroundColor $color

    if (-not (Test-Path -LiteralPath $Config['_logsDir'])) {
        New-Item -ItemType Directory -Path $Config['_logsDir'] -Force | Out-Null
    }

    $logPath = Join-Path $Config['_logsDir'] $LogFileName
    try {
        Add-Content -LiteralPath $logPath -Value $line -Encoding utf8
    } catch {
        Write-Warning "Failed to append to log file '$logPath': $($_.Exception.Message)"
    }

    if ($AlsoCoordinator) {
        $coordPath = $Config['_coordinatorLogPath']
        $coordDir = Split-Path -Path $coordPath -Parent
        if (-not (Test-Path -LiteralPath $coordDir)) {
            New-Item -ItemType Directory -Path $coordDir -Force | Out-Null
        }
        $mtxHandle = Enter-OrbitProcessMutex -Name $script:CoordinatorLogMutexName -TimeoutMs 3000
        try {
            if ($mtxHandle['Acquired']) {
                Add-Content -LiteralPath $coordPath -Value $line -Encoding utf8
            }
        } catch {
            Write-Warning "Failed to append to coordinator log '$coordPath': $($_.Exception.Message)"
        } finally {
            Exit-OrbitProcessMutex -Handle $mtxHandle
        }
    }
}

#endregion Logging

#region JSON Parsing, Error Classification & OCI CLI

function ConvertFrom-OciJson {
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [string]$RawOutput,
        [switch]$AllowEmpty
    )

    if ([string]::IsNullOrWhiteSpace($RawOutput)) {
        if ($AllowEmpty) { return $null }
        throw 'OCI CLI returned an empty response where JSON was expected.'
    }

    # Filter out known harmless warning lines before extracting the JSON document.
    $lines = $RawOutput -split "`r?`n" | Where-Object {
        $_ -notmatch '^\s*(WARNING:|Permissions on the OCI config file are too open|Get-Acl command found|To suppress this warning|.*OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING)'
    }
    $cleaned = ($lines -join "`n").Trim()

    if ([string]::IsNullOrWhiteSpace($cleaned)) {
        if ($AllowEmpty) { return $null }
        throw 'OCI CLI returned only warning text and no JSON payload.'
    }

    $firstObj = $cleaned.IndexOf('{')
    $firstArr = $cleaned.IndexOf('[')
    $start = -1
    $end = -1

    if ($firstObj -ge 0 -and ($firstArr -lt 0 -or $firstObj -lt $firstArr)) {
        $start = $firstObj
        $end = $cleaned.LastIndexOf('}')
    } elseif ($firstArr -ge 0) {
        $start = $firstArr
        $end = $cleaned.LastIndexOf(']')
    }

    if ($start -lt 0 -or $end -lt $start) {
        throw "OCI CLI output did not contain valid JSON:`n$cleaned"
    }

    $jsonText = $cleaned.Substring($start, ($end - $start + 1))

    try {
        return ($jsonText | ConvertFrom-Json -AsHashtable -Depth 50)
    } catch {
        throw "Failed to parse OCI CLI JSON payload: $($_.Exception.Message)`nPayload:`n$jsonText"
    }
}

function Get-OciErrorCode {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Message)

    if ([string]::IsNullOrWhiteSpace($Message)) { return '' }
    if ($Message -match '"code"\s*:\s*"([^"]+)"') { return $Matches[1] }
    if ($Message -match "code['""]?\s*[:=]\s*['""]?([A-Za-z0-9_]+)") { return $Matches[1] }
    return ''
}

function Get-OciErrorClassification {
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Message)

    $code = Get-OciErrorCode -Message $Message
    $text = if ($null -eq $Message) { '' } else { $Message }

    # 1. Capacity errors (the ONLY class auto-retried every 600s).
    if ($text -match '(?i)(out of host capacity|out of capacity|capacity.{0,40}(unavailable|not available|insufficient)|insufficient.{0,40}capacity|not enough capacity)') {
        return @{ Category = 'Capacity'; Retryable = $true; Code = if ($code) { $code } else { 'OutOfHostCapacity' } }
    }

    # 2. Authentication / Authorization errors (never retry).
    if ($text -match '(?i)(NotAuthenticated|NotAuthorized|authentication failed|invalid signature|signature verification failed|401\b|403\b|unable to load.*key|could not load.*config|profile.*not found)') {
        return @{ Category = 'Auth'; Retryable = $false; Code = if ($code) { $code } else { 'AuthError' } }
    }

    # 3. Quota / Service Limit errors (never retry).
    if ($text -match '(?i)(QuotaExceeded|LimitExceeded|service limit|limit has been reached|exceeds.*limit|exceeded.*quota)') {
        return @{ Category = 'Quota'; Retryable = $false; Code = if ($code) { $code } else { 'QuotaOrLimitExceeded' } }
    }

    # 4. Configuration / Invalid Parameter errors (never retry).
    if ($text -match '(?i)(InvalidParameter|MissingParameter|CannotParseRequest|BadRequest|400\b|NotFound|does not exist|invalid.*ocid|prohibits public ip)') {
        return @{ Category = 'Config'; Retryable = $false; Code = if ($code) { $code } else { 'ConfigError' } }
    }

    # 5. Rate limiting (never hammer the API).
    if ($text -match '(?i)(TooManyRequests|429\b|rate limit)') {
        return @{ Category = 'RateLimit'; Retryable = $false; Code = if ($code) { $code } else { 'TooManyRequests' } }
    }

    # 6. Timeouts / Empty / Ambiguous results (MUST reconcile with OCI before any further action).
    if ($text -match '(?i)(timed? out|timeout|max-wait-seconds|connection reset|connection aborted|empty response|only warning text|did not contain valid JSON|failed to parse|no launch response|did not contain an instance OCID)') {
        return @{ Category = 'TimeoutOrAmbiguous'; Retryable = $false; Code = if ($code) { $code } else { 'TimeoutOrAmbiguous' } }
    }

    return @{ Category = 'Unknown'; Retryable = $false; Code = if ($code) { $code } else { 'UnknownError' } }
}

function Invoke-OciCli {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$AllowEmptyJson
    )

    $ociExe = Resolve-OciExecutable -Config $Config
    $env:OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING = 'True'

    $fullArgs = @()
    $fullArgs += $Arguments

    if ($fullArgs -notcontains '--profile') {
        $fullArgs += @('--profile', [string]$Config['oci']['profile'])
    }
    if ($fullArgs -notcontains '--region') {
        $fullArgs += @('--region', [string]$Config['oci']['region'])
    }
    if ($fullArgs -notcontains '--config-file' -and -not [string]::IsNullOrWhiteSpace([string]$Config['oci']['configFilePath'])) {
        $fullArgs += @('--config-file', [string]$Config['oci']['configFilePath'])
    }

    $outputLines = & $ociExe @fullArgs 2>&1
    $exitCode = $LASTEXITCODE
    $outputText = ($outputLines | ForEach-Object { $_.ToString() }) -join "`n"

    if ($exitCode -ne 0) {
        $errCode = Get-OciErrorCode -Message $outputText
        $detail = if ($errCode) { " (code=$errCode)" } else { '' }
        throw "OCI CLI failed with exit code $exitCode$detail`n$outputText"
    }

    return (ConvertFrom-OciJson -RawOutput $outputText -AllowEmpty:$AllowEmptyJson)
}

#endregion JSON Parsing, Error Classification & OCI CLI

#region Atomic Cross-Process Locking

function ConvertTo-UtcDateTimeSafe {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $str = [string]$Value
    if ([string]::IsNullOrWhiteSpace($str)) { return $null }
    return [datetimeoffset]::Parse(
        $str,
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::RoundtripKind
    ).UtcDateTime
}

function Get-OrbitLockState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LockPath,
        [int]$EmptyGraceSeconds = 60
    )

    if (-not (Test-Path -LiteralPath $LockPath)) {
        return @{ Exists = $false; Stale = $false; Reason = 'missing'; Token = ''; OwnerPid = 0; Owner = '' }
    }

    $item = Get-Item -LiteralPath $LockPath -ErrorAction SilentlyContinue
    if ($null -eq $item) {
        return @{ Exists = $false; Stale = $false; Reason = 'missing'; Token = ''; OwnerPid = 0; Owner = '' }
    }

    $ageSeconds = ((Get-Date).ToUniversalTime() - $item.LastWriteTimeUtc).TotalSeconds
    $raw = ''
    try {
        $fs = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8)
            $raw = $sr.ReadToEnd()
        } finally {
            $fs.Dispose()
        }
    } catch {
        $isStale = ($ageSeconds -gt $EmptyGraceSeconds)
        return @{ Exists = $true; Stale = $isStale; Reason = if ($isStale) { 'unreadable-aged' } else { 'unreadable-fresh' }; Token = ''; OwnerPid = 0; Owner = '' }
    }

    if ([string]::IsNullOrWhiteSpace($raw)) {
        $isStale = ($ageSeconds -gt $EmptyGraceSeconds)
        return @{ Exists = $true; Stale = $isStale; Reason = if ($isStale) { 'empty-aged' } else { 'empty-fresh' }; Token = ''; OwnerPid = 0; Owner = '' }
    }

    try {
        $meta = $raw | ConvertFrom-Json -AsHashtable
    } catch {
        $isStale = ($ageSeconds -gt $EmptyGraceSeconds)
        return @{ Exists = $true; Stale = $isStale; Reason = if ($isStale) { 'corrupt-aged' } else { 'corrupt-fresh' }; Token = ''; OwnerPid = 0; Owner = '' }
    }

    $token    = if ($meta.ContainsKey('token') -and $null -ne $meta['token']) { [string]$meta['token'] } else { '' }
    $owner    = if ($meta.ContainsKey('owner') -and $null -ne $meta['owner']) { [string]$meta['owner'] } else { '' }
    $lockHost = if ($meta.ContainsKey('host')  -and $null -ne $meta['host'])  { [string]$meta['host'] }  else { '' }
    $lockPid  = 0
    if ($meta.ContainsKey('pid') -and $null -ne $meta['pid']) {
        [void][int]::TryParse([string]$meta['pid'], [ref]$lockPid)
    }

    # RULE 1: Never treat a local lock as stale while its owning PID is alive
    # (even if TTL expired). Guard against PID reuse via processStartUtc.
    if ($lockHost -eq (Get-OrbitMachineName) -and $lockPid -gt 0) {
        $proc = Get-Process -Id $lockPid -ErrorAction SilentlyContinue
        if ($null -ne $proc) {
            $sameProcess = $true
            if ($meta.ContainsKey('processStartUtc') -and $null -ne $meta['processStartUtc']) {
                try {
                    $recordedStartUtc = ConvertTo-UtcDateTimeSafe -Value $meta['processStartUtc']
                    if ($null -ne $recordedStartUtc) {
                        $actualStartUtc = $proc.StartTime.ToUniversalTime()
                        if ([math]::Abs(($actualStartUtc - $recordedStartUtc).TotalSeconds) -gt 2) {
                            $sameProcess = $false
                        }
                    }
                } catch {
                    $sameProcess = $true
                }
            }
            if ($sameProcess) {
                return @{ Exists = $true; Stale = $false; Reason = 'owner-alive'; Token = $token; OwnerPid = $lockPid; Owner = $owner }
            }
            return @{ Exists = $true; Stale = $true; Reason = 'pid-reused'; Token = $token; OwnerPid = $lockPid; Owner = $owner }
        }
        return @{ Exists = $true; Stale = $true; Reason = 'owner-pid-dead'; Token = $token; OwnerPid = $lockPid; Owner = $owner }
    }

    # RULE 2: Only apply TTL expiry for non-local locks or locks missing PID metadata.
    if ($meta.ContainsKey('expiresAtUtc') -and $null -ne $meta['expiresAtUtc']) {
        try {
            $expiresUtc = ConvertTo-UtcDateTimeSafe -Value $meta['expiresAtUtc']
            if ($null -ne $expiresUtc -and (Get-Date).ToUniversalTime() -gt $expiresUtc) {
                return @{ Exists = $true; Stale = $true; Reason = 'ttl-expired-nonlocal'; Token = $token; OwnerPid = $lockPid; Owner = $owner }
            }
        } catch {
            # Malformed expiry without local PID => conservative aged check.
            $isStale = ($ageSeconds -gt $EmptyGraceSeconds)
            return @{ Exists = $true; Stale = $isStale; Reason = 'bad-expiry'; Token = $token; OwnerPid = $lockPid; Owner = $owner }
        }
    }

    return @{ Exists = $true; Stale = $false; Reason = 'active'; Token = $token; OwnerPid = $lockPid; Owner = $owner }
}

function Acquire-OrbitNamedLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LockPath,
        [Parameter(Mandatory)][string]$MutexName,
        [Parameter(Mandatory)][string]$OwnerName,
        [Parameter(Mandatory)][string]$Role,
        [int]$WaitSeconds = 45,
        [int]$TtlSeconds = 1500,
        [int]$PollMilliseconds = 250
    )

    $lockDir = Split-Path -Path $LockPath -Parent
    if (-not (Test-Path -LiteralPath $lockDir)) {
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    }

    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    $token = [guid]::NewGuid().ToString()
    $processStartUtc = ''
    try { $processStartUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o') } catch {}

    $machineName = Get-OrbitMachineName
    $recoveredReason = ''
    while ($true) {
        $mtxHandle = Enter-OrbitProcessMutex -Name $MutexName -TimeoutMs 1000
        try {
            if ($mtxHandle['Acquired']) {
                if (Test-Path -LiteralPath $LockPath) {
                    $state = Get-OrbitLockState -LockPath $LockPath
                    if ($state['Stale']) {
                        $recoveredReason = "$($state['Reason']) (prevOwner=$($state['Owner']), prevPid=$($state['OwnerPid']))"
                        Remove-Item -LiteralPath $LockPath -Force -ErrorAction SilentlyContinue
                    }
                }

                if (-not (Test-Path -LiteralPath $LockPath)) {
                    try {
                        $fs = [System.IO.File]::Open(
                            $LockPath,
                            [System.IO.FileMode]::CreateNew,
                            [System.IO.FileAccess]::Write,
                            [System.IO.FileShare]::None
                        )
                        try {
                            $nowUtc = (Get-Date).ToUniversalTime()
                            $payload = [ordered]@{
                                owner           = $OwnerName
                                role            = $Role
                                pid             = $PID
                                processStartUtc = $processStartUtc
                                host            = $machineName
                                acquiredAtUtc   = $nowUtc.ToString('o')
                                expiresAtUtc    = $nowUtc.AddSeconds($TtlSeconds).ToString('o')
                                token           = $token
                            } | ConvertTo-Json -Compress
                            $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
                            $fs.Write($bytes, 0, $bytes.Length)
                            $fs.Flush($true)
                        } finally {
                            $fs.Dispose()
                        }

                        return @{
                            Path            = $LockPath
                            MutexName       = $MutexName
                            Token           = $token
                            Owner           = $OwnerName
                            RecoveredReason = $recoveredReason
                        }
                    } catch [System.IO.IOException] {
                        # Another writer created it concurrently.
                    }
                }
            }
        } finally {
            Exit-OrbitProcessMutex -Handle $mtxHandle
        }

        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds $PollMilliseconds
    }

    return $null
}

function Release-OrbitNamedLock {
    [CmdletBinding()]
    param([AllowNull()][hashtable]$Lock)

    if ($null -eq $Lock -or [string]::IsNullOrWhiteSpace([string]$Lock['Path'])) { return }
    if (-not (Test-Path -LiteralPath $Lock['Path'])) { return }

    $mutexName = if ($Lock.ContainsKey('MutexName') -and -not [string]::IsNullOrWhiteSpace([string]$Lock['MutexName'])) {
        [string]$Lock['MutexName']
    } else {
        $script:DeployLockMutexName
    }

    $mtxHandle = Enter-OrbitProcessMutex -Name $mutexName -TimeoutMs 2000
    try {
        if (-not (Test-Path -LiteralPath $Lock['Path'])) { return }

        $raw = Get-Content -LiteralPath $Lock['Path'] -Raw -Encoding utf8 -ErrorAction Stop
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $meta = $raw | ConvertFrom-Json -AsHashtable
            if ($meta['token'] -ne $Lock['Token']) { return }
            if ($meta.ContainsKey('pid') -and [int]$meta['pid'] -ne $PID) { return }
        }
        Remove-Item -LiteralPath $Lock['Path'] -Force -ErrorAction SilentlyContinue
    } catch {
        # Best effort in finally block.
    } finally {
        Exit-OrbitProcessMutex -Handle $mtxHandle
    }
}

function Acquire-OrbitLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$OwnerName,
        [Parameter(Mandatory)][string]$Role
    )

    return (Acquire-OrbitNamedLock `
        -LockPath $Config['_lockPath'] `
        -MutexName $script:DeployLockMutexName `
        -OwnerName $OwnerName `
        -Role $Role `
        -WaitSeconds ([int]$Config['automation']['lockWaitSeconds']) `
        -TtlSeconds ([int]$Config['automation']['lockTtlSeconds']) `
        -PollMilliseconds ([int]$Config['automation']['lockPollMilliseconds']))
}

function Release-OrbitLock {
    [CmdletBinding()]
    param([AllowNull()][hashtable]$Lock)
    Release-OrbitNamedLock -Lock $Lock
}

function Acquire-OrbitStateLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$OwnerName,
        [Parameter(Mandatory)][string]$Role
    )

    return (Acquire-OrbitNamedLock `
        -LockPath $Config['_stateLockPath'] `
        -MutexName $script:StateLockMutexName `
        -OwnerName $OwnerName `
        -Role $Role `
        -WaitSeconds ([int]$Config['automation']['lockWaitSeconds']) `
        -TtlSeconds 300 `
        -PollMilliseconds 100)
}

function Release-OrbitStateLock {
    [CmdletBinding()]
    param([AllowNull()][hashtable]$Lock)
    Release-OrbitNamedLock -Lock $Lock
}

#endregion Atomic Cross-Process Locking

#region Deployment State Management

function New-InitialOrbitState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)

    return [ordered]@{
        schemaVersion              = 1
        mode                       = 'OPEN'
        winner                     = ''
        deploymentComplete         = $false
        maxOcpus                   = [double]$Config['limits']['maxOcpus']
        maxMemoryInGBs             = [double]$Config['limits']['maxMemoryInGBs']
        allocatedOcpus             = 0.0
        allocatedMemoryInGBs       = 0.0
        instances                  = [ordered]@{}
        lastSuccessfulDiscoveryUtc = ''
        lastUpdatedUtc             = (Get-Date).ToUniversalTime().ToString('o')
    }
}

function Test-OrbitStateValid {
    [CmdletBinding()]
    param([AllowNull()][object]$State)

    if ($null -eq $State -or -not ($State -is [System.Collections.IDictionary])) {
        throw 'Deployment state validation failed: state must be a JSON object.'
    }

    $requiredKeys = @(
        'schemaVersion',
        'mode',
        'winner',
        'deploymentComplete',
        'maxOcpus',
        'maxMemoryInGBs',
        'allocatedOcpus',
        'allocatedMemoryInGBs',
        'instances',
        'lastSuccessfulDiscoveryUtc',
        'lastUpdatedUtc'
    )
    foreach ($k in $requiredKeys) {
        if (-not $State.Contains($k)) {
            throw "Deployment state validation failed: missing required field '$k'."
        }
    }

    $mode = [string]$State['mode']
    if ($script:ValidDeploymentModes -notcontains $mode) {
        throw "Deployment state validation failed: invalid mode '$mode'."
    }

    if (-not ($State['instances'] -is [System.Collections.IDictionary])) {
        throw "Deployment state validation failed: 'instances' must be a JSON object."
    }

    if (-not ($State['deploymentComplete'] -is [bool])) {
        throw "Deployment state validation failed: 'deploymentComplete' must be a boolean."
    }

    foreach ($numKey in @('maxOcpus', 'maxMemoryInGBs', 'allocatedOcpus', 'allocatedMemoryInGBs')) {
        $val = 0.0
        if ($null -eq $State[$numKey] -or -not [double]::TryParse([string]$State[$numKey], [ref]$val) -or $val -lt 0) {
            throw "Deployment state validation failed: '$numKey' must be a non-negative number."
        }
    }

    return $true
}

function Read-OrbitState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$OwnerName,
        [Parameter(Mandatory)][string]$Role
    )

    $stateLock = $null
    try {
        $stateLock = Acquire-OrbitStateLock -Config $Config -OwnerName $OwnerName -Role $Role
        if ($null -eq $stateLock) {
            throw "Could not acquire state lock ($($Config['_stateLockPath'])) to read deployment state."
        }
        return (Read-OrbitStateUnsafe -Config $Config)
    } finally {
        Release-OrbitStateLock -Lock $stateLock
    }
}

function Read-OrbitStateUnsafe {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)

    $statePath = $Config['_statePath']
    if (-not (Test-Path -LiteralPath $statePath)) {
        return (New-InitialOrbitState -Config $Config)
    }

    $raw = Get-Content -LiteralPath $statePath -Raw -Encoding utf8
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "CORRUPTED STATE FILE: '$statePath' exists but is empty. Refusing to silently reset state. Inspect manually."
    }

    try {
        $parsed = $raw | ConvertFrom-Json -AsHashtable -Depth 20
    } catch {
        throw "CORRUPTED STATE FILE: '$statePath' is not valid JSON ($($_.Exception.Message)). Refusing to silently reset state. Inspect manually."
    }

    Test-OrbitStateValid -State $parsed | Out-Null

    # Normalize ISO timestamps back to string if PowerShell 7 converted them to DateTime.
    foreach ($tk in @('lastSuccessfulDiscoveryUtc', 'lastUpdatedUtc')) {
        if ($null -ne $parsed[$tk] -and -not ($parsed[$tk] -is [string])) {
            $parsed[$tk] = (ConvertTo-UtcDateTimeSafe -Value $parsed[$tk]).ToString('o')
        }
    }
    foreach ($instKey in @($parsed['instances'].Keys)) {
        $entry = $parsed['instances'][$instKey]
        if ($entry -is [System.Collections.IDictionary] -and $entry.Contains('launchTimestampUtc') -and $null -ne $entry['launchTimestampUtc'] -and -not ($entry['launchTimestampUtc'] -is [string])) {
            $entry['launchTimestampUtc'] = (ConvertTo-UtcDateTimeSafe -Value $entry['launchTimestampUtc']).ToString('o')
        }
    }

    return $parsed
}

function Write-OrbitStateAtomicUnsafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][System.Collections.IDictionary]$State
    )

    Test-OrbitStateValid -State $State | Out-Null

    $statePath = $Config['_statePath']
    $stateDir = Split-Path -Path $statePath -Parent
    if (-not (Test-Path -LiteralPath $stateDir)) {
        New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
    }

    $State['lastUpdatedUtc'] = (Get-Date).ToUniversalTime().ToString('o')
    $json = $State | ConvertTo-Json -Depth 20

    # Double-check serialized JSON parses back cleanly before replacing.
    $verify = $json | ConvertFrom-Json -AsHashtable -Depth 20
    Test-OrbitStateValid -State $verify | Out-Null

    $tmpPath = "$statePath.tmp.$PID.$([guid]::NewGuid().ToString('N'))"
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $fs = [System.IO.File]::Open($tmpPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush($true)
        } finally {
            $fs.Dispose()
        }

        if (Test-Path -LiteralPath $statePath) {
            if ($IsWindows) {
                # Use [NullString]::Value so PowerShell 7 passes a real C# null (not "").
                [System.IO.File]::Replace($tmpPath, $statePath, [NullString]::Value)
            } else {
                [System.IO.File]::Move($tmpPath, $statePath, $true)
            }
        } else {
            [System.IO.File]::Move($tmpPath, $statePath)
        }
    } finally {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Update-OrbitState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$OwnerName,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][scriptblock]$Mutator
    )

    $stateLock = $null
    try {
        $stateLock = Acquire-OrbitStateLock -Config $Config -OwnerName $OwnerName -Role $Role
        if ($null -eq $stateLock) {
            throw "Could not acquire state lock ($($Config['_stateLockPath'])) to update deployment state."
        }
        $state = Read-OrbitStateUnsafe -Config $Config
        $updated = & $Mutator $state
        if ($null -eq $updated) { $updated = $state }
        Write-OrbitStateAtomicUnsafe -Config $Config -State $updated
        return $updated
    } finally {
        Release-OrbitStateLock -Lock $stateLock
    }
}

#endregion Deployment State Management

#region Network & SSH Preflight

function Test-OrbitSubnetAndSsh {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ScriptName,
        [Parameter(Mandatory)][string]$LogFileName
    )

    $subnetId       = [string]$Config['network']['subnetId']
    $expectedName   = [string]$Config['network']['expectedSubnetName']
    $expectedVcn    = [string]$Config['network']['vcnId']
    $securityListId = [string]$Config['network']['securityListId']

    Write-OrbitLog -Config $Config -ScriptName $ScriptName -LogFileName $LogFileName `
        -Operation 'VerifySubnet' -Message "Verifying subnet '$expectedName' ($subnetId)..."

    $subnetResp = Invoke-OciCli -Config $Config -Arguments @(
        'network', 'subnet', 'get',
        '--subnet-id', $subnetId,
        '--output', 'json'
    )

    if ($null -eq $subnetResp -or -not ($subnetResp -is [System.Collections.IDictionary]) -or -not $subnetResp.ContainsKey('data') -or $null -eq $subnetResp['data']) {
        throw 'Subnet lookup returned unexpected structure (missing data field).'
    }

    $subnet = $subnetResp['data']
    if ($subnet['display-name'] -ne $expectedName) {
        throw "Subnet display-name mismatch: expected '$expectedName', got '$($subnet['display-name'])'."
    }
    if ($subnet['vcn-id'] -ne $expectedVcn) {
        throw "Subnet VCN mismatch: expected '$expectedVcn', got '$($subnet['vcn-id'])'."
    }
    if ($subnet['lifecycle-state'] -ne 'AVAILABLE') {
        throw "Subnet is not AVAILABLE (current state: $($subnet['lifecycle-state']))."
    }
    if ($subnet['prohibit-public-ip-on-vnic'] -eq $true) {
        throw "Subnet '$expectedName' prohibits public IP assignment (prohibit-public-ip-on-vnic=true)."
    }
    if ($subnet['prohibit-internet-ingress'] -eq $true) {
        throw "Subnet '$expectedName' prohibits internet ingress (prohibit-internet-ingress=true)."
    }

    Write-OrbitLog -Config $Config -ScriptName $ScriptName -LogFileName $LogFileName `
        -Operation 'VerifySubnet' -Level 'SUCCESS' `
        -Message "Verified subnet '$expectedName' (AVAILABLE, VCN matches, public IPs allowed, internet ingress allowed)."

    Write-OrbitLog -Config $Config -ScriptName $ScriptName -LogFileName $LogFileName `
        -Operation 'VerifySecurityList' -Message "Checking security list ($securityListId) for inbound TCP/22 (read-only)..."

    try {
        $slResp = Invoke-OciCli -Config $Config -Arguments @(
            'network', 'security-list', 'get',
            '--security-list-id', $securityListId,
            '--output', 'json'
        )
        $sl = if ($null -ne $slResp -and $slResp -is [System.Collections.IDictionary] -and $slResp.ContainsKey('data')) { $slResp['data'] } else { $null }
        $ingressRules = if ($null -ne $sl -and $sl.ContainsKey('ingress-security-rules') -and $null -ne $sl['ingress-security-rules']) { @($sl['ingress-security-rules']) } else { @() }

        $matchedSources = @()
        foreach ($rule in $ingressRules) {
            if ($null -eq $rule) { continue }
            $proto  = if ($rule.ContainsKey('protocol') -and $null -ne $rule['protocol']) { ([string]$rule['protocol']).Trim().ToLowerInvariant() } else { '' }
            $source = if ($rule.ContainsKey('source')   -and $null -ne $rule['source'])   { [string]$rule['source'] } else { 'unknown' }

            $allowsSsh = $false
            if ($proto -eq 'all') {
                $allowsSsh = $true
            } elseif ($proto -eq '6') {
                if (-not $rule.ContainsKey('tcp-options') -or $null -eq $rule['tcp-options']) {
                    $allowsSsh = $true
                } else {
                    $tcpOpts = $rule['tcp-options']
                    if (-not $tcpOpts.ContainsKey('destination-port-range') -or $null -eq $tcpOpts['destination-port-range']) {
                        $allowsSsh = $true
                    } else {
                        $dest = $tcpOpts['destination-port-range']
                        if ($dest.ContainsKey('min') -and $dest.ContainsKey('max') -and $null -ne $dest['min'] -and $null -ne $dest['max']) {
                            $minPort = [int]$dest['min']
                            $maxPort = [int]$dest['max']
                            if (22 -ge $minPort -and 22 -le $maxPort) {
                                $allowsSsh = $true
                            }
                        }
                    }
                }
            }

            if ($allowsSsh) { $matchedSources += $source }
        }

        if ($matchedSources.Count -gt 0) {
            $srcList = ($matchedSources | Sort-Object -Unique) -join ', '
            Write-OrbitLog -Config $Config -ScriptName $ScriptName -LogFileName $LogFileName `
                -Operation 'VerifySecurityList' -Level 'SUCCESS' `
                -Message "Security list allows inbound TCP/22 from: $srcList. (Verify NSGs manually if SSH fails.)"
        } else {
            Write-OrbitLog -Config $Config -ScriptName $ScriptName -LogFileName $LogFileName `
                -Operation 'VerifySecurityList' -Level 'WARN' `
                -Message 'No inbound TCP port 22 rule found in the configured security list. Script will NOT modify security rules. Verify NSG or security list manually.'
        }
    } catch {
        Write-OrbitLog -Config $Config -ScriptName $ScriptName -LogFileName $LogFileName `
            -Operation 'VerifySecurityList' -Level 'WARN' `
            -Message "Could not verify security list (read-only check): $($_.Exception.Message)"
    }
}

#endregion Network & SSH Preflight

#region Fail-Closed Tenancy-Wide Instance Discovery & Allocation

function Get-OrbitInstances {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter()][string]$CompartmentId = ([string]$Config['oci']['compartmentId']),
        [Parameter()][string]$Region = ([string]$Config['oci']['region'])
    )

    # Fail closed: NEVER pass -AllowEmptyJson for existing-instance discovery.
    # NOTE: OCI CLI 3.99.1 emits 0 bytes (exit 0) when a compartment has zero
    # compute instances. When that happens, cross-verify independently with
    # `oci search resource structured-search` (which returns explicit JSON
    # {"data":{"items":[]}}). Never trust bare empty output on its own.
    $resp = $null
    try {
        $resp = Invoke-OciCli -Config $Config -Arguments @(
            'compute', 'instance', 'list',
            '--compartment-id', $CompartmentId,
            '--region', $Region,
            '--all',
            '--output', 'json'
        )
    } catch {
        $errMsg = $_.Exception.Message
        if ($errMsg -match '^OCI CLI returned an empty response where JSON was expected\.$') {
            $searchResp = Invoke-OciCli -Config $Config -Arguments @(
                'search', 'resource', 'structured-search',
                '--query-text', "query instance resources where compartmentId = '$CompartmentId'",
                '--region', $Region,
                '--output', 'json'
            )
            if ($null -eq $searchResp -or -not ($searchResp -is [System.Collections.IDictionary]) -or
                -not $searchResp.ContainsKey('data') -or -not ($searchResp['data'] -is [System.Collections.IDictionary]) -or
                -not $searchResp['data'].ContainsKey('items') -or $null -eq $searchResp['data']['items'] -or
                -not ($searchResp['data']['items'] -is [System.Collections.IList]) -or ($searchResp['data']['items'] -is [string])) {
                throw "Instance discovery failed in region '$Region', compartment '$CompartmentId': compute list was empty and structured-search verification returned invalid JSON. Refusing to proceed."
            }
            $searchItems = @($searchResp['data']['items'])
            if ($searchItems.Count -eq 0) {
                return , @()
            }
            throw "Instance discovery conflict in region '$Region', compartment '$CompartmentId': compute list was empty, but structured-search found $($searchItems.Count) instance(s). Refusing to proceed."
        }
        throw
    }

    if ($null -eq $resp -or -not ($resp -is [System.Collections.IDictionary])) {
        throw "Instance discovery failed in region '$Region', compartment '$CompartmentId': OCI CLI returned null or a non-object response. Refusing to proceed."
    }

    if (-not $resp.ContainsKey('data') -or $null -eq $resp['data']) {
        throw "Instance discovery failed in region '$Region', compartment '$CompartmentId': JSON response is missing required 'data' property. Refusing to proceed."
    }

    $data = $resp['data']
    if (-not ($data -is [System.Collections.IList]) -or ($data -is [string])) {
        throw "Instance discovery failed in region '$Region', compartment '$CompartmentId': expected 'data' to be a JSON array, got $($data.GetType().FullName). Refusing to proceed."
    }

    return , @($data)
}

function Get-OrbitAllCompartments {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)

    $tenancyId = [string]$Config['oci']['tenancyId']
    # Use access-level ANY (verified supported by OCI CLI 3.99.1) with subtree=true
    # and include-root so EVERY compartment in the tenancy is enumerated, not just
    # those already accessible to the caller.
    $resp = Invoke-OciCli -Config $Config -Arguments @(
        'iam', 'compartment', 'list',
        '--compartment-id', $tenancyId,
        '--compartment-id-in-subtree', 'true',
        '--access-level', 'ANY',
        '--include-root',
        '--all',
        '--output', 'json'
    )

    if ($null -eq $resp -or -not ($resp -is [System.Collections.IDictionary])) {
        throw 'Tenancy-wide compartment discovery failed: OCI CLI returned null or a non-object response. Refusing to rely on partial compartment visibility. Stopping safely.'
    }

    if (-not $resp.ContainsKey('data') -or $null -eq $resp['data']) {
        throw "Tenancy-wide compartment discovery failed: missing required 'data' property. Stopping safely."
    }

    $data = $resp['data']
    if (-not ($data -is [System.Collections.IList]) -or ($data -is [string])) {
        throw "Tenancy-wide compartment discovery failed: expected 'data' array, got $($data.GetType().FullName). Stopping safely."
    }

    $ids = [System.Collections.Generic.List[string]]::new()
    $ids.Add($tenancyId)
    $configuredComp = [string]$Config['oci']['compartmentId']
    if (-not [string]::IsNullOrWhiteSpace($configuredComp) -and -not $ids.Contains($configuredComp)) {
        $ids.Add($configuredComp)
    }

    foreach ($comp in @($data)) {
        if ($null -eq $comp -or -not ($comp -is [System.Collections.IDictionary])) {
            throw 'Tenancy-wide compartment discovery failed: encountered malformed compartment entry. Stopping safely.'
        }
        $cState = if ($comp.ContainsKey('lifecycle-state') -and $null -ne $comp['lifecycle-state']) { ([string]$comp['lifecycle-state']).Trim().ToUpperInvariant() } else { 'UNKNOWN' }
        $cId    = if ($comp.ContainsKey('id') -and $null -ne $comp['id']) { [string]$comp['id'] } else { '' }
        if ([string]::IsNullOrWhiteSpace($cId)) {
            throw 'Tenancy-wide compartment discovery failed: compartment entry missing OCID. Stopping safely.'
        }
        # Only DELETED compartments cannot hold instances; include ACTIVE, CREATING, INACTIVE, DELETING, UNKNOWN conservatively.
        if ($cState -ne 'DELETED' -and -not $ids.Contains($cId)) {
            $ids.Add($cId)
        }
    }

    return , @($ids.ToArray())
}

function Get-OrbitSubscribedRegions {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)

    $tenancyId = [string]$Config['oci']['tenancyId']
    $configuredRegion = [string]$Config['oci']['region']

    $resp = Invoke-OciCli -Config $Config -Arguments @(
        'iam', 'region-subscription', 'list',
        '--tenancy-id', $tenancyId,
        '--all',
        '--output', 'json'
    )

    if ($null -eq $resp -or -not ($resp -is [System.Collections.IDictionary])) {
        throw 'Tenancy region-subscription discovery failed: OCI CLI returned null or a non-object response. Cannot verify home region or multi-region Always Free quota safety. Stopping safely.'
    }

    if (-not $resp.ContainsKey('data') -or $null -eq $resp['data']) {
        throw "Tenancy region-subscription discovery failed: missing required 'data' property. Stopping safely."
    }

    $data = $resp['data']
    if (-not ($data -is [System.Collections.IList]) -or ($data -is [string])) {
        throw "Tenancy region-subscription discovery failed: expected 'data' array, got $($data.GetType().FullName). Stopping safely."
    }

    $regions     = [System.Collections.Generic.List[string]]::new()
    $homeRegions = [System.Collections.Generic.List[string]]::new()
    $statuses    = @{}

    foreach ($sub in @($data)) {
        if ($null -eq $sub -or -not ($sub -is [System.Collections.IDictionary])) {
            throw 'Tenancy region-subscription discovery failed: encountered malformed region subscription entry. Stopping safely.'
        }

        if (-not $sub.ContainsKey('region-name') -or [string]::IsNullOrWhiteSpace([string]$sub['region-name'])) {
            throw "Tenancy region-subscription discovery failed: region entry missing required 'region-name' field. Stopping safely."
        }
        $rName = [string]$sub['region-name']

        if (-not $sub.ContainsKey('is-home-region') -or $null -eq $sub['is-home-region'] -or -not ($sub['is-home-region'] -is [bool])) {
            throw "Tenancy region-subscription discovery failed: region '$rName' is missing valid boolean 'is-home-region' field. Stopping safely."
        }
        $isHome = [bool]$sub['is-home-region']

        if (-not $sub.ContainsKey('status') -or [string]::IsNullOrWhiteSpace([string]$sub['status'])) {
            throw "Tenancy region-subscription discovery failed: region '$rName' is missing required 'status' field. Stopping safely."
        }
        $rStatus = ([string]$sub['status']).Trim().ToUpperInvariant()

        if (-not $regions.Contains($rName)) {
            $regions.Add($rName)
        }
        $statuses[$rName] = $rStatus

        if ($isHome -and -not $homeRegions.Contains($rName)) {
            $homeRegions.Add($rName)
        }
    }

    if ($homeRegions.Count -eq 0) {
        throw 'Tenancy region-subscription validation failed: no home region was reported (expected exactly 1). Stopping safely.'
    }
    if ($homeRegions.Count -gt 1) {
        throw "Tenancy region-subscription validation failed: multiple home regions reported ($($homeRegions -join ', ')); expected exactly 1. Stopping safely."
    }

    $homeRegion = $homeRegions[0]
    if ($statuses[$homeRegion] -ne 'READY') {
        throw "Tenancy region-subscription validation failed: home region '$homeRegion' status is '$($statuses[$homeRegion])' (expected 'READY'). Stopping safely."
    }

    if ($configuredRegion -ne $homeRegion) {
        throw "Deployment region mismatch: configured region '$configuredRegion' does not match tenancy home region '$homeRegion'. Always Free A1 instances must only be launched in the home region. Stopping safely."
    }

    return @{
        Regions    = @($regions.ToArray())
        HomeRegion = $homeRegion
        Statuses   = $statuses
    }
}

function Get-OrbitTenancyInstances {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)

    # Always validate subscribed regions and home region — never allow any config
    # flag to bypass the home-region check.
    try {
        $regionInfo = Get-OrbitSubscribedRegions -Config $Config
    } catch {
        throw "Tenancy-wide region/home-region validation failed ($($_.Exception.Message)). Refusing to proceed."
    }

    $regions    = @($regionInfo['Regions'])
    $homeRegion = [string]$regionInfo['HomeRegion']

    $compartments = @()
    if ($Config['automation']['tenancyDiscoveryRequired']) {
        try {
            $compartments = Get-OrbitAllCompartments -Config $Config
        } catch {
            throw "Tenancy-wide compartment discovery unavailable ($($_.Exception.Message)). Refusing to rely on partial compartment visibility for Always Free quota safety."
        }
    } else {
        $compartments = @([string]$Config['oci']['compartmentId'])
    }

    $seen = @{}
    $all = [System.Collections.Generic.List[object]]::new()

    # Fail closed if inspecting instances fails in EVEN ONE (region, compartment) pair.
    foreach ($regionName in $regions) {
        foreach ($compId in $compartments) {
            $items = Get-OrbitInstances -Config $Config -CompartmentId $compId -Region $regionName
            foreach ($inst in @($items)) {
                if ($null -eq $inst -or -not ($inst -is [System.Collections.IDictionary])) {
                    throw "Instance discovery failed in region '$regionName', compartment '$compId': encountered malformed instance entry."
                }
                $id = if ($inst.ContainsKey('id') -and $null -ne $inst['id']) { [string]$inst['id'] } else { '' }
                if ([string]::IsNullOrWhiteSpace($id)) {
                    throw "Instance discovery failed in region '$regionName', compartment '$compId': instance entry missing OCID 'id'."
                }
                if (-not $seen.ContainsKey($id)) {
                    $seen[$id] = $true
                    $all.Add($inst)
                }
            }
        }
    }

    return @{
        Instances           = @($all.ToArray())
        CompartmentsChecked = $compartments.Count
        CompartmentIds      = $compartments
        RegionsChecked      = $regions.Count
        Regions             = $regions
        HomeRegion          = $homeRegion
    }
}

function Get-OrbitInstanceLifecycleState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Instance)

    $rawState = if ($Instance.Contains('lifecycle-state') -and $null -ne $Instance['lifecycle-state']) {
        ([string]$Instance['lifecycle-state']).Trim().ToUpperInvariant()
    } else {
        'UNKNOWN'
    }
    if ($script:KnownLifecycleStates -contains $rawState) {
        return $rawState
    }
    return 'UNKNOWN'
}

function Get-OrbitA1Allocation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [AllowNull()][AllowEmptyCollection()][array]$Instances = @()
    )

    $targetShape = [string]$Config['limits']['shape']
    $maxOcpus    = [double]$Config['limits']['maxOcpus']
    $maxMem      = [double]$Config['limits']['maxMemoryInGBs']

    $usedOcpus = 0.0
    $usedMem   = 0.0
    $activeA1  = [System.Collections.Generic.List[hashtable]]::new()
    $allA1     = [System.Collections.Generic.List[hashtable]]::new()
    $unknown   = [System.Collections.Generic.List[string]]::new()

    if ($null -ne $Instances) {
        foreach ($inst in @($Instances)) {
            if ($null -eq $inst -or -not ($inst -is [System.Collections.IDictionary])) { continue }
            $shape = if ($inst.Contains('shape')) { [string]$inst['shape'] } else { '' }
            if ($shape -ne $targetShape) { continue }

            $id    = if ($inst.Contains('id')) { [string]$inst['id'] } else { '' }
            $name  = if ($inst.Contains('display-name')) { [string]$inst['display-name'] } else { $id }
            $state = Get-OrbitInstanceLifecycleState -Instance $inst

            $ocpus = $null
            $memGb = $null
            if ($inst.Contains('shape-config') -and $inst['shape-config'] -is [System.Collections.IDictionary]) {
                $sc = $inst['shape-config']
                $oVal = 0.0
                $mVal = 0.0
                if ($sc.Contains('ocpus') -and $null -ne $sc['ocpus'] -and [double]::TryParse([string]$sc['ocpus'], [ref]$oVal) -and $oVal -gt 0) {
                    $ocpus = $oVal
                }
                $memKey = if ($sc.Contains('memory-in-gbs')) { 'memory-in-gbs' } elseif ($sc.Contains('memoryInGBs')) { 'memoryInGBs' } else { '' }
                if (-not [string]::IsNullOrWhiteSpace($memKey) -and $null -ne $sc[$memKey] -and [double]::TryParse([string]$sc[$memKey], [ref]$mVal) -and $mVal -gt 0) {
                    $memGb = $mVal
                }
            }

            $summary = @{
                id             = $id
                displayName    = $name
                lifecycleState = $state
                ocpus          = $ocpus
                memoryInGBs    = $memGb
                shape          = $shape
                timeCreated    = if ($inst.Contains('time-created') -and $null -ne $inst['time-created']) { [string]$inst['time-created'] } else { '' }
            }
            $allA1.Add($summary)

            # Only TERMINATED releases quota. STOPPED, PROVISIONING, TERMINATING, UNKNOWN ALL count conservatively!
            if ($state -eq 'TERMINATED') { continue }

            if ($null -eq $ocpus -or $null -eq $memGb) {
                $unknown.Add("$name ($id, state=$state)")
            } else {
                $usedOcpus += $ocpus
                $usedMem   += $memGb
            }
            $activeA1.Add($summary)
        }
    }

    return @{
        UsedOcpus            = $usedOcpus
        UsedMemoryGBs        = $usedMem
        MaxOcpus             = $maxOcpus
        MaxMemoryInGBs       = $maxMem
        RemainingOcpus       = ($maxOcpus - $usedOcpus)
        RemainingMemoryGBs   = ($maxMem - $usedMem)
        ActiveCount          = $activeA1.Count
        ActiveInstances      = @($activeA1.ToArray())
        AllA1Instances       = @($allA1.ToArray())
        HasUnknownAllocation = ($unknown.Count -gt 0)
        UnknownInstances     = @($unknown.ToArray())
        Summary              = "${usedOcpus}/${maxOcpus} OCPU, ${usedMem}/${maxMem} GB ($($activeA1.Count) active A1)"
    }
}

#endregion Fail-Closed Tenancy-Wide Instance Discovery & Allocation

#region Reconciliation, Winner Rules & Launch Eligibility

function Get-RoleByDisplayName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$DisplayName
    )

    foreach ($r in @('preferred', 'sixGbA', 'sixGbB')) {
        if ([string]$Config['instances'][$r]['displayName'] -eq $DisplayName) {
            return $r
        }
    }
    return 'external'
}

function Sync-OrbitDeploymentState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$OwnerName,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][hashtable]$Allocation,
        [Parameter()][string]$JustLaunchedName = '',
        [Parameter()][string]$JustLaunchedOcid = ''
    )

    return (Update-OrbitState -Config $Config -OwnerName $OwnerName -Role $Role -Mutator {
        param($state)

        $nowUtc = (Get-Date).ToUniversalTime().ToString('o')
        $prevMode = [string]$state['mode']

        # Update all discovered A1 instances (active and terminated).
        foreach ($inst in @($Allocation['AllA1Instances'])) {
            $key = if (-not [string]::IsNullOrWhiteSpace($inst['displayName'])) { $inst['displayName'] } else { $inst['id'] }
            # If another distinct OCID already occupies the same displayName key, key by OCID to avoid clobbering.
            if ($state['instances'].Contains($key) -and $state['instances'][$key]['ocid'] -ne $inst['id'] -and $state['instances'][$key]['lifecycleState'] -ne 'TERMINATED') {
                $key = "$($inst['displayName'])__$($inst['id'])"
            }

            $existingEntry = if ($state['instances'].Contains($key)) { $state['instances'][$key] } else { $null }
            $source = if ($null -ne $existingEntry -and $existingEntry.Contains('source')) {
                [string]$existingEntry['source']
            } elseif ($inst['displayName'] -eq $JustLaunchedName -or $inst['id'] -eq $JustLaunchedOcid) {
                'script'
            } else {
                'discovered-external'
            }

            $launchTs = if ($null -ne $existingEntry -and $existingEntry.Contains('launchTimestampUtc') -and -not [string]::IsNullOrWhiteSpace([string]$existingEntry['launchTimestampUtc'])) {
                [string]$existingEntry['launchTimestampUtc']
            } elseif (-not [string]::IsNullOrWhiteSpace($inst['timeCreated'])) {
                [string]$inst['timeCreated']
            } elseif ($inst['displayName'] -eq $JustLaunchedName -or $inst['id'] -eq $JustLaunchedOcid) {
                $nowUtc
            } else {
                ''
            }

            $state['instances'][$key] = [ordered]@{
                displayName        = $inst['displayName']
                ocid               = $inst['id']
                lifecycleState     = $inst['lifecycleState']
                ocpus              = $inst['ocpus']
                memoryInGBs        = $inst['memoryInGBs']
                role               = (Get-RoleByDisplayName -Config $Config -DisplayName $inst['displayName'])
                launchTimestampUtc = $launchTs
                source             = $source
            }
        }

        $state['allocatedOcpus']             = [double]$Allocation['UsedOcpus']
        $state['allocatedMemoryInGBs']       = [double]$Allocation['UsedMemoryGBs']
        $state['lastSuccessfulDiscoveryUtc'] = $nowUtc

        $active = @($Allocation['ActiveInstances'])
        $maxOcpus = [double]$Config['limits']['maxOcpus']
        $maxMem   = [double]$Config['limits']['maxMemoryInGBs']

        if ($Allocation['HasUnknownAllocation']) {
            $state['mode'] = 'MANUAL_REVIEW_REQUIRED'
            $state['deploymentComplete'] = $false
            return $state
        }

        if ($Allocation['UsedOcpus'] -gt $maxOcpus -or $Allocation['UsedMemoryGBs'] -gt $maxMem) {
            $state['mode'] = 'MANUAL_REVIEW_REQUIRED'
            $state['deploymentComplete'] = $false
            return $state
        }

        $has12Gb = @($active | Where-Object { $_.ocpus -ge 2 -or $_.memoryInGBs -ge 12 }).Count -gt 0

        if ($active.Count -eq 0) {
            if ($prevMode -in @('SINGLE_12GB', 'DUAL_6GB_COMPLETE', 'DUAL_6GB_PENDING', 'MANUAL_REVIEW_REQUIRED')) {
                # Never silently reset a non-OPEN state back to OPEN when instances disappear.
                $state['mode'] = 'MANUAL_REVIEW_REQUIRED'
                $state['deploymentComplete'] = $false
            } else {
                $state['mode'] = 'OPEN'
                $state['deploymentComplete'] = $false
            }
        } elseif ($has12Gb) {
            if ($active.Count -gt 1 -or $prevMode -in @('DUAL_6GB_PENDING', 'DUAL_6GB_COMPLETE')) {
                $state['mode'] = 'MANUAL_REVIEW_REQUIRED'
                $state['deploymentComplete'] = $false
            } else {
                $w = $active[0]
                $state['mode'] = 'SINGLE_12GB'
                $state['deploymentComplete'] = $true
                if ([string]::IsNullOrWhiteSpace([string]$state['winner'])) {
                    $state['winner'] = $w['displayName']
                }
            }
        } elseif ($active.Count -ge 2) {
            if ($prevMode -eq 'SINGLE_12GB') {
                $state['mode'] = 'MANUAL_REVIEW_REQUIRED'
                $state['deploymentComplete'] = $false
            } else {
                $state['mode'] = 'DUAL_6GB_COMPLETE'
                $state['deploymentComplete'] = $true
                if ([string]::IsNullOrWhiteSpace([string]$state['winner'])) {
                    $state['winner'] = $active[0]['displayName']
                }
            }
        } elseif ($active.Count -eq 1) {
            if ($prevMode -eq 'SINGLE_12GB') {
                $state['mode'] = 'MANUAL_REVIEW_REQUIRED'
                $state['deploymentComplete'] = $false
            } else {
                $w = $active[0]
                $state['mode'] = 'DUAL_6GB_PENDING'
                $state['deploymentComplete'] = $false
                if ([string]::IsNullOrWhiteSpace([string]$state['winner'])) {
                    $state['winner'] = $w['displayName']
                }
            }
        }

        return $state
    })
}

function Test-OrbitLaunchEligibility {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][double]$Ocpus,
        [Parameter(Mandatory)][double]$MemoryGb,
        [Parameter(Mandatory)][System.Collections.IDictionary]$State,
        [Parameter(Mandatory)][hashtable]$Allocation
    )

    if ($Allocation['HasUnknownAllocation']) {
        return @{ Allow = $false; ReasonCode = 'UnknownAllocation'; Reason = "Unknown A1 resource allocation detected: $($Allocation['UnknownInstances'] -join ', '). Manual review required." }
    }

    $mode = [string]$State['mode']
    if ($mode -eq 'MANUAL_REVIEW_REQUIRED') {
        return @{ Allow = $false; ReasonCode = 'ManualReviewRequired'; Reason = 'Deployment state is MANUAL_REVIEW_REQUIRED. Stopping safely.' }
    }
    if ($mode -eq 'SINGLE_12GB') {
        return @{ Allow = $false; ReasonCode = 'Single12GbWon'; Reason = "12 GB instance already won (winner=$($State['winner'])). Exiting cleanly." }
    }
    if ($mode -eq 'DUAL_6GB_COMPLETE') {
        return @{ Allow = $false; ReasonCode = 'Dual6GbComplete'; Reason = "Both 6 GB slots are already filled (winner=$($State['winner'])). Exiting cleanly." }
    }

    $dupes = @($Allocation['ActiveInstances'] | Where-Object { $_['displayName'] -eq $DisplayName })
    if ($dupes.Count -gt 0) {
        return @{ Allow = $false; ReasonCode = 'DuplicateInstance'; Reason = "Active instance '$DisplayName' already exists (ocid=$($dupes[0]['id']), state=$($dupes[0]['lifecycleState']))." }
    }

    if ($Role -eq 'preferred') {
        if ($mode -eq 'DUAL_6GB_PENDING' -or $Allocation['ActiveCount'] -gt 0) {
            return @{ Allow = $false; ReasonCode = 'SixGbAlreadyWon'; Reason = "A 6 GB instance already exists/won ($($Allocation['Summary'])). Preferred 12 GB script stopping permanently." }
        }
    } else {
        if ($Allocation['ActiveCount'] -ge 2) {
            return @{ Allow = $false; ReasonCode = 'MaxInstancesReached'; Reason = "Already at 2 active A1 instances ($($Allocation['Summary']))." }
        }
    }

    $maxOcpus = [double]$Config['limits']['maxOcpus']
    $maxMem   = [double]$Config['limits']['maxMemoryInGBs']

    if (($Allocation['UsedOcpus'] + $Ocpus) -gt $maxOcpus -or ($Allocation['UsedMemoryGBs'] + $MemoryGb) -gt $maxMem) {
        return @{ Allow = $false; ReasonCode = 'WouldExceedFreeTierCap'; Reason = "Launching $DisplayName ($Ocpus OCPU / $MemoryGb GB) would exceed Always Free cap ($maxOcpus OCPU / $maxMem GB) with current usage $($Allocation['Summary'])." }
    }

    if ($Allocation['RemainingOcpus'] -lt $Ocpus -or $Allocation['RemainingMemoryGBs'] -lt $MemoryGb) {
        return @{ Allow = $false; ReasonCode = 'InsufficientRemainingQuota'; Reason = "Remaining allocation ($($Allocation['RemainingOcpus']) OCPU / $($Allocation['RemainingMemoryGBs']) GB) is insufficient for $Ocpus OCPU / $MemoryGb GB." }
    }

    return @{ Allow = $true; ReasonCode = 'Eligible'; Reason = "Eligible to launch $DisplayName ($Ocpus OCPU / $MemoryGb GB). Remaining before launch: $($Allocation['RemainingOcpus']) OCPU / $($Allocation['RemainingMemoryGBs']) GB." }
}

function Test-OrbitShouldStopFromState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][System.Collections.IDictionary]$State
    )

    $mode = [string]$State['mode']
    if ($mode -in @('SINGLE_12GB', 'DUAL_6GB_COMPLETE', 'MANUAL_REVIEW_REQUIRED')) {
        return @{ Stop = $true; Reason = "State transitioned to $mode (winner=$($State['winner']))." }
    }
    if ($Role -eq 'preferred' -and $mode -eq 'DUAL_6GB_PENDING') {
        return @{ Stop = $true; Reason = "6 GB instance already won (mode=DUAL_6GB_PENDING, winner=$($State['winner'])). Exiting 12 GB script permanently." }
    }
    return @{ Stop = $false; Reason = '' }
}

#endregion Reconciliation, Winner Rules & Launch Eligibility

#region Launch & Public IP Helpers

function Get-OrbitInstancePublicIp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$InstanceId
    )

    try {
        $resp = Invoke-OciCli -Config $Config -AllowEmptyJson -Arguments @(
            'compute', 'instance', 'list-vnics',
            '--instance-id', $InstanceId,
            '--output', 'json'
        )
        if ($null -ne $resp -and $resp -is [System.Collections.IDictionary] -and $resp.ContainsKey('data') -and $null -ne $resp['data']) {
            foreach ($vnic in @($resp['data'])) {
                if ($null -ne $vnic -and $vnic.ContainsKey('public-ip') -and -not [string]::IsNullOrWhiteSpace([string]$vnic['public-ip'])) {
                    return [string]$vnic['public-ip']
                }
            }
        }
    } catch {
        # Informational lookup only.
    }
    return ''
}

function New-OrbitInstance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$LogFileName,
        [Parameter(Mandatory)][double]$Ocpus,
        [Parameter(Mandatory)][double]$MemoryGb,
        [Parameter(Mandatory)][int]$Attempt,
        [Parameter()][string]$AllocationSummary = ''
    )

    $shapeConfigJson = "{`"ocpus`":$Ocpus,`"memoryInGBs`":$MemoryGb}"

    Write-OrbitLog -Config $Config -ScriptName $DisplayName -LogFileName $LogFileName `
        -Attempt $Attempt -Operation 'LaunchInstance' -Allocation $AllocationSummary -AlsoCoordinator `
        -Message "Requesting launch of '$DisplayName' ($Ocpus OCPU / $MemoryGb GB) in $($Config['oci']['availabilityDomain'])..."

    $launchArgs = @(
        'compute', 'instance', 'launch',
        '--availability-domain', [string]$Config['oci']['availabilityDomain'],
        '--compartment-id', [string]$Config['oci']['compartmentId'],
        '--display-name', $DisplayName,
        '--shape', [string]$Config['compute']['shape'],
        '--shape-config', $shapeConfigJson,
        '--image-id', [string]$Config['compute']['imageId'],
        '--subnet-id', [string]$Config['network']['subnetId'],
        '--assign-public-ip', ($(if ($Config['network']['assignPublicIp']) { 'true' } else { 'false' })),
        '--ssh-authorized-keys-file', [string]$Config['compute']['sshPublicKeyPath'],
        '--wait-for-state', 'RUNNING',
        '--max-wait-seconds', ([string]$Config['compute']['launchMaxWaitSeconds']),
        '--output', 'json'
    )

    $resp = Invoke-OciCli -Config $Config -Arguments $launchArgs

    if ($null -eq $resp -or -not ($resp -is [System.Collections.IDictionary]) -or -not $resp.ContainsKey('data') -or $null -eq $resp['data'] -or [string]::IsNullOrWhiteSpace([string]$resp['data']['id'])) {
        throw 'Launch response did not contain an instance OCID. Reconcile with OCI before retrying.'
    }

    $inst     = $resp['data']
    $id       = [string]$inst['id']
    $state    = Get-OrbitInstanceLifecycleState -Instance $inst
    $publicIp = Get-OrbitInstancePublicIp -Config $Config -InstanceId $id

    Write-OrbitLog -Config $Config -ScriptName $DisplayName -LogFileName $LogFileName `
        -Attempt $Attempt -Operation 'LaunchInstance' -Level 'SUCCESS' `
        -InstanceId $id -State $state -PublicIp $publicIp -AlsoCoordinator `
        -Message "Instance '$DisplayName' launched successfully ($Ocpus OCPU / $MemoryGb GB)."

    return @{
        Id       = $id
        State    = $state
        PublicIp = $publicIp
        Data     = $inst
    }
}

#endregion Launch & Public IP Helpers

#region Unified Competitor Loop

function Wait-OrbitRetryInterruptible {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$LogFileName,
        [int]$TotalSeconds = 600,
        [int]$CheckIntervalSeconds = 5
    )

    $elapsed = 0
    while ($elapsed -lt $TotalSeconds) {
        $slice = [math]::Min($CheckIntervalSeconds, ($TotalSeconds - $elapsed))
        Start-Sleep -Seconds $slice
        $elapsed += $slice

        $state = Read-OrbitState -Config $Config -OwnerName $DisplayName -Role $Role
        $stopCheck = Test-OrbitShouldStopFromState -Role $Role -State $state
        if ($stopCheck['Stop']) {
            Write-OrbitLog -Config $Config -ScriptName $DisplayName -LogFileName $LogFileName `
                -Operation 'WinnerDetectedDuringWait' -Level 'SUCCESS' -AlsoCoordinator `
                -Message "$($stopCheck['Reason']) Exiting retry wait early."
            return $true
        }
    }
    return $false
}

function Invoke-OrbitCompetitor {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][ValidateSet('preferred', 'sixGbA', 'sixGbB')][string]$Role,
        [switch]$SkipPreflight,
        [switch]$Once,
        [switch]$DryRun,
        [int]$MaxAttempts = 0
    )

    $spec         = $Config['instances'][$Role]
    $displayName  = [string]$spec['displayName']
    $ocpus        = [double]$spec['ocpus']
    $memoryGb     = [double]$spec['memoryInGBs']
    $logFileName  = [string]$spec['logFileName']
    $retrySeconds = [int]$Config['automation']['retryIntervalSeconds']
    $checkSeconds = [int]$Config['automation']['retryCheckIntervalSeconds']

    Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
        -Operation 'Startup' -AlsoCoordinator `
        -Message "Starting $displayName ($ocpus OCPU / $memoryGb GB, role=$Role, retry=${retrySeconds}s, cap=$($Config['limits']['maxOcpus']) OCPU / $($Config['limits']['maxMemoryInGBs']) GB)."

    if (-not $SkipPreflight) {
        Resolve-OciExecutable -Config $Config | Out-Null
        Test-OrbitSshPublicKey -PublicKeyPath ([string]$Config['compute']['sshPublicKeyPath']) | Out-Null
        Test-OrbitSubnetAndSsh -Config $Config -ScriptName $displayName -LogFileName $logFileName
    }

    $attempt = 0
    while ($true) {
        $attempt++
        if ($MaxAttempts -gt 0 -and $attempt -gt $MaxAttempts) {
            return 'MAX_ATTEMPTS_REACHED'
        }

        $lock = $null
        $shouldRetry = $false

        try {
            # Fast pre-lock check so losing scripts exit immediately.
            $preState = Read-OrbitState -Config $Config -OwnerName $displayName -Role $Role
            $preStop = Test-OrbitShouldStopFromState -Role $Role -State $preState
            if ($preStop['Stop']) {
                Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                    -Attempt $attempt -Operation 'PreLockCheck' -Level 'SUCCESS' -AlsoCoordinator `
                    -Message $preStop['Reason']
                return 'STOPPED_BY_WINNER'
            }

            $lock = Acquire-OrbitLock -Config $Config -OwnerName $displayName -Role $Role
            if ($null -eq $lock) {
                Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                    -Attempt $attempt -Operation 'AcquireLock' -Level 'WARN' `
                    -Message "Shared deployment lock is held by another live script."
                if ($Once) { return 'LOCK_BUSY' }
                $shouldRetry = $true
            } else {
                if (-not [string]::IsNullOrWhiteSpace([string]$lock['RecoveredReason'])) {
                    Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                        -Attempt $attempt -Operation 'StaleLockRecovered' -Level 'WARN' -AlsoCoordinator `
                        -Message "Recovered stale deployment lock: $($lock['RecoveredReason'])"
                }

                # Step 2: Read & validate shared state inside the deploy lock.
                $null = Read-OrbitState -Config $Config -OwnerName $displayName -Role $Role

                # Step 3 & 4: Fail-closed tenancy-wide OCI discovery.
                $discovery = Get-OrbitTenancyInstances -Config $Config
                $allocation = Get-OrbitA1Allocation -Config $Config -Instances $discovery['Instances']

                Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                    -Attempt $attempt -Operation 'Discovery' -Allocation $allocation['Summary'] `
                    -Message "Verified homeRegion=$($discovery['HomeRegion']); checked $($discovery['RegionsChecked']) region(s) x $($discovery['CompartmentsChecked']) compartment(s); found $($discovery['Instances'].Count) total instance(s), $($allocation['ActiveCount']) active A1."

                # Step 5 & 6: Reconcile authoritative OCI reality into deployment-state.json.
                $state = Sync-OrbitDeploymentState -Config $Config -OwnerName $displayName -Role $Role -Allocation $allocation

                # Step 7 & 8: Enforce winner rules & strict Always Free quota cap.
                $eligibility = Test-OrbitLaunchEligibility -Config $Config -Role $Role -DisplayName $displayName `
                    -Ocpus $ocpus -MemoryGb $memoryGb -State $state -Allocation $allocation

                if (-not $eligibility['Allow']) {
                    Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                        -Attempt $attempt -Operation 'EligibilityCheck' -Level 'WARN' `
                        -ErrorCode $eligibility['ReasonCode'] -Allocation $allocation['Summary'] -AlsoCoordinator `
                        -Message "Stopping without launch: $($eligibility['Reason'])"
                    return $eligibility['ReasonCode']
                }

                # Step 9: Dry-run stops here without launching any OCI resource.
                if ($DryRun) {
                    Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                        -Attempt $attempt -Operation 'DryRun' -Level 'SUCCESS' -Allocation $allocation['Summary'] -AlsoCoordinator `
                        -Message "DRY RUN OK: '$displayName' is eligible to launch ($ocpus OCPU / $memoryGb GB). No OCI launch executed."
                    return 'DRY_RUN_ELIGIBLE'
                }

                # Step 9: All checks passed — launch instance.
                try {
                    $launch = New-OrbitInstance -Config $Config -DisplayName $displayName -LogFileName $logFileName `
                        -Ocpus $ocpus -MemoryGb $memoryGb -Attempt $attempt -AllocationSummary $allocation['Summary']

                    # Step 10: Re-discover and record winner / mode atomically.
                    try {
                        $postDisc = Get-OrbitTenancyInstances -Config $Config
                        $postAlloc = Get-OrbitA1Allocation -Config $Config -Instances $postDisc['Instances']
                        $finalState = Sync-OrbitDeploymentState -Config $Config -OwnerName $displayName -Role $Role `
                            -Allocation $postAlloc -JustLaunchedName $displayName -JustLaunchedOcid $launch['Id']
                    } catch {
                        # Launch already returned an OCID; record it directly so state stays accurate.
                        $synthInst = @{
                            id             = $launch['Id']
                            displayName    = $displayName
                            lifecycleState = $launch['State']
                            ocpus          = $ocpus
                            memoryInGBs    = $memoryGb
                            shape          = [string]$Config['compute']['shape']
                            timeCreated    = (Get-Date).ToUniversalTime().ToString('o')
                        }
                        $synthAlloc = @{
                            UsedOcpus            = ($allocation['UsedOcpus'] + $ocpus)
                            UsedMemoryGBs        = ($allocation['UsedMemoryGBs'] + $memoryGb)
                            ActiveCount          = ($allocation['ActiveCount'] + 1)
                            ActiveInstances      = (@($allocation['ActiveInstances']) + @($synthInst))
                            AllA1Instances       = (@($allocation['AllA1Instances']) + @($synthInst))
                            HasUnknownAllocation = $false
                            UnknownInstances     = @()
                        }
                        $finalState = Sync-OrbitDeploymentState -Config $Config -OwnerName $displayName -Role $Role `
                            -Allocation $synthAlloc -JustLaunchedName $displayName -JustLaunchedOcid $launch['Id']
                    }

                    Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                        -Attempt $attempt -Operation 'WinnerRecorded' -Level 'SUCCESS' `
                        -InstanceId $launch['Id'] -State $launch['State'] -PublicIp $launch['PublicIp'] `
                        -Allocation "$($finalState['allocatedOcpus'])/$($finalState['maxOcpus']) OCPU, $($finalState['allocatedMemoryInGBs'])/$($finalState['maxMemoryInGBs']) GB" `
                        -AlsoCoordinator `
                        -Message "Deployment state updated: mode=$($finalState['mode']), winner=$($finalState['winner']), complete=$($finalState['deploymentComplete'])."
                    return 'LAUNCHED'
                } catch {
                    $errMsg = $_.Exception.Message
                    $class = Get-OciErrorClassification -Message $errMsg

                    Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                        -Attempt $attempt -Operation 'LaunchInstance' -Level 'ERROR' `
                        -ErrorCode $class['Code'] -Allocation $allocation['Summary'] -AlsoCoordinator `
                        -Message "Launch error classified as $($class['Category']): $errMsg"

                    if ($class['Category'] -eq 'Capacity') {
                        Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                            -Attempt $attempt -Operation 'CapacityWait' -Level 'WARN' `
                            -ErrorCode $class['Code'] -Allocation $allocation['Summary'] `
                            -Message "Insufficient host capacity in $($Config['oci']['availabilityDomain'])."
                        if ($Once) { return 'CAPACITY_UNAVAILABLE' }
                        $shouldRetry = $true
                    } elseif ($class['Category'] -eq 'TimeoutOrAmbiguous') {
                        Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                            -Attempt $attempt -Operation 'ReconcileAfterTimeout' -Level 'WARN' -AlsoCoordinator `
                            -Message 'Ambiguous/timeout launch result. Querying OCI to reconcile before stopping (will NOT blindly relaunch)...'
                        try {
                            $recDisc = Get-OrbitTenancyInstances -Config $Config
                            $recAlloc = Get-OrbitA1Allocation -Config $Config -Instances $recDisc['Instances']
                            $recState = Sync-OrbitDeploymentState -Config $Config -OwnerName $displayName -Role $Role `
                                -Allocation $recAlloc -JustLaunchedName $displayName
                            $found = @($recAlloc['ActiveInstances'] | Where-Object { $_['displayName'] -eq $displayName })
                            if ($found.Count -gt 0) {
                                $f = $found[0]
                                Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                                    -Attempt $attempt -Operation 'ReconcileAfterTimeout' -Level 'SUCCESS' `
                                    -InstanceId $f['id'] -State $f['lifecycleState'] -Allocation $recAlloc['Summary'] -AlsoCoordinator `
                                    -Message "Reconciled: '$displayName' WAS actually created! mode=$($recState['mode']), winner=$($recState['winner']). Stopping cleanly."
                                return 'RECONCILED_CREATED'
                            }
                            Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                                -Attempt $attempt -Operation 'ReconcileAfterTimeout' -Level 'ERROR' -AlsoCoordinator `
                                -Message "Instance '$displayName' not visible after timeout. Stopping safely — inspect OCI Console before rerunning."
                            return 'STOPPED_AMBIGUOUS_TIMEOUT'
                        } catch {
                            Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                                -Attempt $attempt -Operation 'ReconcileAfterTimeout' -Level 'ERROR' -AlsoCoordinator `
                                -Message "Post-timeout reconciliation failed: $($_.Exception.Message). Stopping safely."
                            return 'STOPPED_RECONCILE_FAILED'
                        }
                    } else {
                        Write-OrbitLog -Config $Config -ScriptName $displayName -LogFileName $logFileName `
                            -Attempt $attempt -Operation 'Stop' -Level 'ERROR' `
                            -ErrorCode $class['Code'] -AlsoCoordinator `
                            -Message "Non-retryable error ($($class['Category'])). Stopping script without further retries."
                        return "STOPPED_$($class['Category'].ToUpperInvariant())"
                    }
                }
            }
        } finally {
            Release-OrbitLock -Lock $lock
        }

        if ($shouldRetry) {
            if ($Once) { return 'CAPACITY_UNAVAILABLE' }
            Write-Host "Press Ctrl+C to stop safely. Next attempt in ${retrySeconds}s (watching shared state every ${checkSeconds}s)..." -ForegroundColor Yellow
            $winnerDuringWait = Wait-OrbitRetryInterruptible -Config $Config -Role $Role -DisplayName $displayName `
                -LogFileName $logFileName -TotalSeconds $retrySeconds -CheckIntervalSeconds $checkSeconds
            if ($winnerDuringWait) {
                return 'STOPPED_BY_WINNER'
            }
        }
    }
}

#endregion Unified Competitor Loop
