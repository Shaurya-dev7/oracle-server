#requires -Version 7.0
<#
.SYNOPSIS
    Pester mocked test suite (Pester 3.4.0 compatible) for the 3-script OCI coordinator.

.DESCRIPTION
    Tests all 20 required coordination, locking, reconciliation, fail-closed discovery,
    timeout recovery, and concurrency scenarios using mocked OCI responses only.
    Zero OCI cloud commands are executed.
#>

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Path $PSScriptRoot -Parent
. (Join-Path $projectRoot 'orbit-common.ps1')
. (Join-Path $projectRoot 'orbit-runner.ps1')

function New-MockTestConfig {
    param([string]$TempDir)

    $logsDir = Join-Path $TempDir 'logs'
    New-Item -ItemType Directory -Path $logsDir -Force | Out-Null

    return @{
        oci = @{
            executablePath     = 'C:\mock\oci.exe'
            configFilePath     = 'C:\mock\config'
            profile            = 'ORACLE'
            region             = 'ap-mumbai-1'
            regionName         = 'Mumbai, India'
            tenancyId          = 'ocid1.tenancy.mock'
            compartmentId      = 'ocid1.tenancy.mock'
            userId             = 'ocid1.user.mock'
            availabilityDomain = 'ArBu:AP-MUMBAI-1-AD-1'
        }
        network = @{
            vcnId              = 'ocid1.vcn.mock'
            subnetId           = 'ocid1.subnet.mock'
            expectedSubnetName = 'public subnet-orbit-vcn'
            subnetCidr         = '10.0.0.0/24'
            securityListId     = 'ocid1.sl.mock'
            routeTableId       = 'ocid1.rt.mock'
            dhcpOptionsId      = 'ocid1.dhcp.mock'
            assignPublicIp     = $true
        }
        compute = @{
            shape                = 'VM.Standard.A1.Flex'
            imageId              = 'ocid1.image.mock'
            operatingSystem      = 'Ubuntu 24.04 Minimal ARM64'
            sshPublicKeyPath     = (Join-Path $projectRoot 'ssh-key-2027-01-01.key_public.pub')
            launchMaxWaitSeconds = 1200
        }
        limits = @{
            shape          = 'VM.Standard.A1.Flex'
            maxOcpus       = 2
            maxMemoryInGBs = 12
        }
        instances = @{
            preferred = @{ displayName = 'orbit-prod'; ocpus = 2; memoryInGBs = 12; logFileName = 'orbit-12gb.log' }
            sixGbA    = @{ displayName = 'orbit-6gb-A'; ocpus = 1; memoryInGBs = 6; logFileName = 'orbit-6gb-A.log' }
            sixGbB    = @{ displayName = 'orbit-6gb-B'; ocpus = 1; memoryInGBs = 6; logFileName = 'orbit-6gb-B.log' }
        }
        automation = @{
            retryIntervalSeconds      = 2
            retryCheckIntervalSeconds = 1
            logsDirectory             = $logsDir
            coordinatorLogFilePath    = (Join-Path $logsDir 'deployment-coordinator.log')
            lockFilePath              = (Join-Path $logsDir '.orbit-deploy.lock')
            stateFilePath             = (Join-Path $logsDir 'deployment-state.json')
            stateLockFilePath         = (Join-Path $logsDir 'deployment-state.lock')
            lockWaitSeconds           = 2
            lockTtlSeconds            = 1500
            lockPollMilliseconds      = 50
            tenancyDiscoveryRequired  = $true
        }
        _baseDir            = $TempDir
        _logsDir            = $logsDir
        _coordinatorLogPath = (Join-Path $logsDir 'deployment-coordinator.log')
        _lockPath           = (Join-Path $logsDir '.orbit-deploy.lock')
        _statePath          = (Join-Path $logsDir 'deployment-state.json')
        _stateLockPath      = (Join-Path $logsDir 'deployment-state.lock')
    }
}

function New-MockA1Instance {
    param(
        [string]$Id,
        [string]$Name,
        [double]$Ocpus,
        [double]$MemoryGb,
        [string]$State = 'RUNNING',
        [string]$Shape = 'VM.Standard.A1.Flex'
    )
    return @{
        id                = $Id
        'display-name'    = $Name
        shape             = $Shape
        'lifecycle-state' = $State
        'time-created'    = '2027-01-01T12:00:00Z'
        'shape-config'    = @{
            ocpus           = $Ocpus
            'memory-in-gbs' = $MemoryGb
        }
    }
}

function Test-Throws {
    param([Parameter(Mandatory)][scriptblock]$ScriptBlock)
    try {
        & $ScriptBlock | Out-Null
        return $false
    } catch {
        return $true
    }
}

Describe 'Oracle Orbit 3-Script Coordinator (Mocked Pester Suite)' {

    It 'Static safety: AST parses cleanly and contains zero terminate/stop/delete OCI calls' {
        foreach ($f in @('orbit-common.ps1', 'orbit-6gb-A.ps1', 'orbit-6gb-B.ps1', 'orbit-12gb.ps1')) {
            $path = Join-Path $projectRoot $f
            $tokens = $null; $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            $errors.Count | Should Be 0
            $raw = Get-Content -LiteralPath $path -Raw
            ($raw -match "'terminate'|'delete-boot-volume'|terminate-instance|delete-volume|'action'.*'STOP'") | Should Be $false
        }
    }

    It 'Scenario 1: 12 GB VM wins first -> SINGLE_12GB stops both 6 GB scripts' {
        $tmp = Join-Path $env:TEMP "orbit-t1-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $script:MockInstances = @()
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = $script:MockInstances } }
            if ($Arguments[2] -eq 'list-vnics') { return @{ data = @(@{ 'public-ip' = '1.1.1.1' }) } }
            if ($Arguments[2] -eq 'launch') {
                $script:LaunchCount++
                $idx = [array]::IndexOf($Arguments, '--display-name') + 1
                $nm = $Arguments[$idx]
                $inst = New-MockA1Instance -Id 'ocid1.inst.12gb' -Name $nm -Ocpus 2 -MemoryGb 12 -State 'RUNNING'
                $script:MockInstances = @($inst)
                return @{ data = $inst }
            }
            return @{ data = @() }
        }

        try {
            $r12 = Invoke-OrbitCompetitor -Config $cfg -Role 'preferred' -SkipPreflight
            $rA  = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight
            $rB  = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbB' -SkipPreflight
            $st  = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'

            $r12 | Should Be 'LAUNCHED'
            $rA  | Should Be 'STOPPED_BY_WINNER'
            $rB  | Should Be 'STOPPED_BY_WINNER'
            $st['mode'] | Should Be 'SINGLE_12GB'
            $st['winner'] | Should Be 'orbit-prod'
            $st['deploymentComplete'] | Should Be $true
            $script:LaunchCount | Should Be 1
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 2, 3 & 4: First 6 GB wins (DUAL_6GB_PENDING stops 12 GB), second 6 GB wins (DUAL_6GB_COMPLETE stops all)' {
        $tmp = Join-Path $env:TEMP "orbit-t2-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $script:MockInstances = @()
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = $script:MockInstances } }
            if ($Arguments[2] -eq 'list-vnics') { return @{ data = @(@{ 'public-ip' = '2.2.2.2' }) } }
            if ($Arguments[2] -eq 'launch') {
                $script:LaunchCount++
                $nm = $Arguments[([array]::IndexOf($Arguments, '--display-name') + 1)]
                $inst = New-MockA1Instance -Id "ocid1.inst.$nm" -Name $nm -Ocpus 1 -MemoryGb 6 -State 'RUNNING'
                $script:MockInstances = @($script:MockInstances) + @($inst)
                return @{ data = $inst }
            }
            return @{ data = @() }
        }

        try {
            $rA = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight
            $st1 = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'
            $r12 = Invoke-OrbitCompetitor -Config $cfg -Role 'preferred' -SkipPreflight

            $rA | Should Be 'LAUNCHED'
            $st1['mode'] | Should Be 'DUAL_6GB_PENDING'
            $st1['winner'] | Should Be 'orbit-6gb-A'
            $st1['deploymentComplete'] | Should Be $false
            $r12 | Should Be 'STOPPED_BY_WINNER'

            $rB = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbB' -SkipPreflight
            $st2 = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'

            $rB | Should Be 'LAUNCHED'
            $st2['mode'] | Should Be 'DUAL_6GB_COMPLETE'
            $st2['deploymentComplete'] | Should Be $true
            $st2['allocatedOcpus'] | Should Be 2
            $st2['allocatedMemoryInGBs'] | Should Be 12
            $script:LaunchCount | Should Be 2
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 5: Existing 12 GB VM blocks all additional launches' {
        $tmp = Join-Path $env:TEMP "orbit-t5-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $existing12 = New-MockA1Instance -Id 'ocid1.existing.12' -Name 'manual-12gb' -Ocpus 2 -MemoryGb 12 -State 'RUNNING'
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = @($existing12) } }
            if ($Arguments[2] -eq 'launch') { $script:LaunchCount++; throw 'Must not launch!' }
            return @{ data = @() }
        }

        try {
            $rA = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight
            $rB = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbB' -SkipPreflight
            $r12 = Invoke-OrbitCompetitor -Config $cfg -Role 'preferred' -SkipPreflight
            $rA | Should Be 'Single12GbWon'
            $rB | Should Be 'STOPPED_BY_WINNER'
            $r12 | Should Be 'STOPPED_BY_WINNER'
            $script:LaunchCount | Should Be 0
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 6 & 20: Existing external 6 GB VM (missing from state) is reconciled and allows at most one more 6 GB VM' {
        $tmp = Join-Path $env:TEMP "orbit-t6-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $ext6 = New-MockA1Instance -Id 'ocid1.ext.6' -Name 'manual-6gb' -Ocpus 1 -MemoryGb 6 -State 'STOPPED'
        $script:MockInstances = @($ext6)
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = $script:MockInstances } }
            if ($Arguments[2] -eq 'list-vnics') { return @{ data = @() } }
            if ($Arguments[2] -eq 'launch') {
                $script:LaunchCount++
                $nm = $Arguments[([array]::IndexOf($Arguments, '--display-name') + 1)]
                $inst = New-MockA1Instance -Id "ocid1.inst.$nm" -Name $nm -Ocpus 1 -MemoryGb 6 -State 'PROVISIONING'
                $script:MockInstances = @($script:MockInstances) + @($inst)
                return @{ data = $inst }
            }
            return @{ data = @() }
        }

        try {
            $r12 = Invoke-OrbitCompetitor -Config $cfg -Role 'preferred' -SkipPreflight
            $r12 | Should Be 'SixGbAlreadyWon'
            $st1 = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'
            $st1['instances']['manual-6gb']['source'] | Should Be 'discovered-external'
            $st1['allocatedOcpus'] | Should Be 1
            $st1['allocatedMemoryInGBs'] | Should Be 6

            $rA = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight
            $rA | Should Be 'LAUNCHED'

            $rB = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbB' -SkipPreflight
            $rB | Should Be 'STOPPED_BY_WINNER'
            $script:LaunchCount | Should Be 1
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 7: Two existing 6 GB VMs (including PROVISIONING) block all additional launches' {
        $tmp = Join-Path $env:TEMP "orbit-t7-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $i1 = New-MockA1Instance -Id 'ocid1.1' -Name 'orbit-6gb-A' -Ocpus 1 -MemoryGb 6 -State 'RUNNING'
        $i2 = New-MockA1Instance -Id 'ocid1.2' -Name 'orbit-6gb-B' -Ocpus 1 -MemoryGb 6 -State 'PROVISIONING'
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = @($i1, $i2) } }
            if ($Arguments[2] -eq 'launch') { $script:LaunchCount++; throw 'Must not launch!' }
            return @{ data = @() }
        }

        try {
            $rA = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight
            $rB = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbB' -SkipPreflight
            $r12 = Invoke-OrbitCompetitor -Config $cfg -Role 'preferred' -SkipPreflight
            $rA | Should Be 'Dual6GbComplete'
            $rB | Should Be 'STOPPED_BY_WINNER'
            $r12 | Should Be 'STOPPED_BY_WINNER'
            $script:LaunchCount | Should Be 0
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 8: Simultaneous 3-process execution respects cross-process locks and never exceeds 2 OCPU / 12 GB' {
        $tmp = Join-Path $env:TEMP "orbit-t8-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $sharedDb = Join-Path $tmp 'mock-oci-db.json'
        '[]' | Set-Content -LiteralPath $sharedDb -Encoding utf8
        $pwsh = (Get-Process -Id $PID).Path

        $jobScript = {
            param($CommonPath, $CfgJson, $SharedDbPath, $RoleName)
            $ErrorActionPreference = 'Stop'
            . $CommonPath
            $cfgLocal = $CfgJson | ConvertFrom-Json -AsHashtable -Depth 20
            $cfgLocal['automation']['lockWaitSeconds'] = 15
            $cfgLocal['automation']['retryIntervalSeconds'] = 1

            function Invoke-OciCli {
                param([hashtable]$Config, [string[]]$Arguments, [switch]$AllowEmptyJson)
                $mtx = [System.Threading.Mutex]::new($false, 'Local\OracleOrbitMockDbMutex')
                $has = $false
                try {
                    try { $has = $mtx.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $has = $true }
                    if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
                    $raw = Get-Content -LiteralPath $SharedDbPath -Raw -Encoding utf8
                    $arr = @($raw | ConvertFrom-Json -AsHashtable -Depth 20)
                    if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = $arr } }
                    if ($Arguments[2] -eq 'list-vnics') { return @{ data = @(@{ 'public-ip' = '8.8.8.8' }) } }
                    if ($Arguments[2] -eq 'launch') {
                        Start-Sleep -Milliseconds 150
                        $nm = $Arguments[([array]::IndexOf($Arguments, '--display-name') + 1)]
                        $scRaw = $Arguments[([array]::IndexOf($Arguments, '--shape-config') + 1)] | ConvertFrom-Json -AsHashtable
                        $newInst = @{
                            id                = "ocid1.race.$nm"
                            'display-name'    = $nm
                            shape             = 'VM.Standard.A1.Flex'
                            'lifecycle-state' = 'RUNNING'
                            'time-created'    = (Get-Date).ToUniversalTime().ToString('o')
                            'shape-config'    = @{ ocpus = $scRaw['ocpus']; 'memory-in-gbs' = $scRaw['memoryInGBs'] }
                        }
                        $arr = @($arr) + @($newInst)
                        ConvertTo-Json -InputObject @($arr) -Depth 20 | Set-Content -LiteralPath $SharedDbPath -Encoding utf8
                        return @{ data = $newInst }
                    }
                    return @{ data = @() }
                } finally {
                    if ($has) { try { $mtx.ReleaseMutex() } catch {} }
                    $mtx.Dispose()
                }
            }

            return (Invoke-OrbitCompetitor -Config $cfgLocal -Role $RoleName -SkipPreflight -MaxAttempts 10)
        }

        try {
            $cfgJson = $cfg | ConvertTo-Json -Depth 20
            $commonPath = Join-Path $projectRoot 'orbit-common.ps1'
            $jA = Start-Job -ScriptBlock $jobScript -ArgumentList $commonPath, $cfgJson, $sharedDb, 'sixGbA'
            $jB = Start-Job -ScriptBlock $jobScript -ArgumentList $commonPath, $cfgJson, $sharedDb, 'sixGbB'
            $j12 = Start-Job -ScriptBlock $jobScript -ArgumentList $commonPath, $cfgJson, $sharedDb, 'preferred'
            Wait-Job -Job @($jA, $jB, $j12) -Timeout 30 | Out-Null
            $null = Receive-Job -Job @($jA, $jB, $j12) -ErrorAction Stop
            Remove-Job -Job @($jA, $jB, $j12) -Force

            $finalArr = @(Get-Content -LiteralPath $sharedDb -Raw | ConvertFrom-Json -AsHashtable -Depth 20)
            $totalOcpu = 0.0; $totalMem = 0.0
            foreach ($i in $finalArr) {
                $totalOcpu += [double]$i['shape-config']['ocpus']
                $totalMem  += [double]$i['shape-config']['memory-in-gbs']
            }
            ($totalOcpu -le 2) | Should Be $true
            ($totalMem -le 12) | Should Be $true
            ($totalOcpu -ge 1) | Should Be $true
            (Test-Path -LiteralPath $cfg['_lockPath']) | Should Be $false
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 9, 10, 11, 12 & 13: Fail-closed discovery errors never launch' {
        $tmp = Join-Path $env:TEMP "orbit-t9-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp

        # 9. Empty output
        (Test-Throws { ConvertFrom-OciJson -RawOutput '' }) | Should Be $true
        # 10. Invalid JSON
        (Test-Throws { ConvertFrom-OciJson -RawOutput '{"data":[BROKEN' }) | Should Be $true

        # 11. Missing data property
        Mock Invoke-OciCli { return @{ 'opc-next-page' = 'xyz' } }
        (Test-Throws { Get-OrbitInstances -Config $cfg }) | Should Be $true

        # Non-array data property
        Mock Invoke-OciCli { return @{ data = @{ notAnArray = $true } } }
        (Test-Throws { Get-OrbitInstances -Config $cfg }) | Should Be $true

        # Valid empty {"data":[]} succeeds!
        Mock Invoke-OciCli { return (ConvertFrom-OciJson -RawOutput '{"data":[]}') }
        $emptyRes = Get-OrbitInstances -Config $cfg
        $emptyRes.Count | Should Be 0

        # 12. Auth failure stops immediately
        Mock Invoke-OciCli { throw '{"code":"NotAuthenticated","message":"401"}' }
        (Test-Throws { Get-OrbitTenancyInstances -Config $cfg }) | Should Be $true

        # 13. Discovery timeout stops immediately
        Mock Invoke-OciCli { throw 'Request timed out' }
        (Test-Throws { Get-OrbitTenancyInstances -Config $cfg }) | Should Be $true

        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'Scenario 14: Launch timeout but instance actually exists -> reconciles and stops without duplicate' {
        $tmp = Join-Path $env:TEMP "orbit-t14-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $script:ListCalls = 0
        $script:LaunchCalls = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') {
                $script:ListCalls++
                if ($script:ListCalls -eq 1) { return @{ data = @() } }
                return @{ data = @(New-MockA1Instance -Id 'ocid1.timeout.created' -Name 'orbit-prod' -Ocpus 2 -MemoryGb 12 -State 'PROVISIONING') }
            }
            if ($Arguments[2] -eq 'launch') {
                $script:LaunchCalls++
                throw 'Command timed out after max-wait-seconds'
            }
            return @{ data = @() }
        }

        try {
            $res = Invoke-OrbitCompetitor -Config $cfg -Role 'preferred' -SkipPreflight
            $st = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'
            $res | Should Be 'RECONCILED_CREATED'
            $script:LaunchCalls | Should Be 1
            $st['mode'] | Should Be 'SINGLE_12GB'
            $st['instances']['orbit-prod']['ocid'] | Should Be 'ocid1.timeout.created'
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 15 & 16: Alive owner with expired TTL is NOT stale; dead crashed owner IS recovered' {
        $tmp = Join-Path $env:TEMP "orbit-t15-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp

        try {
            # Alive owner with expired TTL
            $aliveMeta = @{
                owner           = 'orbit-prod'
                role            = 'preferred'
                pid             = $PID
                processStartUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
                host            = $env:COMPUTERNAME
                acquiredAtUtc   = (Get-Date).ToUniversalTime().AddHours(-3).ToString('o')
                expiresAtUtc    = (Get-Date).ToUniversalTime().AddHours(-2).ToString('o')
                token           = 'tok-alive'
            } | ConvertTo-Json -Compress
            Set-Content -LiteralPath $cfg['_lockPath'] -Value $aliveMeta -Encoding utf8
            $stAlive = Get-OrbitLockState -LockPath $cfg['_lockPath']
            $stAlive['Stale'] | Should Be $false
            $stAlive['Reason'] | Should Be 'owner-alive'
            $blocked = Acquire-OrbitLock -Config $cfg -OwnerName 'orbit-6gb-A' -Role 'sixGbA'
            $blocked | Should Be $null

            # Crashed dead PID owner
            $deadMeta = @{
                owner         = 'orbit-prod'
                role          = 'preferred'
                pid           = 99999999
                host          = $env:COMPUTERNAME
                acquiredAtUtc = (Get-Date).ToUniversalTime().AddMinutes(-5).ToString('o')
                expiresAtUtc  = (Get-Date).ToUniversalTime().AddHours(1).ToString('o')
                token         = 'tok-dead'
            } | ConvertTo-Json -Compress
            Set-Content -LiteralPath $cfg['_lockPath'] -Value $deadMeta -Encoding utf8
            $rec = Acquire-OrbitLock -Config $cfg -OwnerName 'orbit-6gb-A' -Role 'sixGbA'
            $rec | Should Not BeNullOrEmpty
            ($rec['RecoveredReason'] -match 'owner-pid-dead') | Should Be $true
            Release-OrbitLock -Lock $rec
            (Test-Path -LiteralPath $cfg['_lockPath']) | Should Be $false
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 17: Corrupted state file throws and is NEVER silently reset' {
        $tmp = Join-Path $env:TEMP "orbit-t17-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $corrupt = '{invalid json!!!'
        Set-Content -LiteralPath $cfg['_statePath'] -Value $corrupt -Encoding utf8

        try {
            (Test-Throws { Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test' }) | Should Be $true
            (Get-Content -LiteralPath $cfg['_statePath'] -Raw).Trim() | Should Be $corrupt
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 18: Duplicate instance detection blocks relaunch' {
        $tmp = Join-Path $env:TEMP "orbit-t18-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $dup = New-MockA1Instance -Id 'ocid1.dup.a' -Name 'orbit-6gb-A' -Ocpus 1 -MemoryGb 6 -State 'RUNNING'
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = @($dup) } }
            if ($Arguments[2] -eq 'launch') { $script:LaunchCount++; throw 'Must not duplicate!' }
            return @{ data = @() }
        }

        try {
            $res = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight
            $res | Should Be 'DuplicateInstance'
            $script:LaunchCount | Should Be 0
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Scenario 19: Another script wins during retry wait -> Wait-OrbitRetryInterruptible exits early' {
        $tmp = Join-Path $env:TEMP "orbit-t19-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        try {
            Update-OrbitState -Config $cfg -OwnerName 'orbit-prod' -Role 'preferred' -Mutator {
                param($s)
                $s['mode'] = 'SINGLE_12GB'
                $s['winner'] = 'orbit-prod'
                $s['deploymentComplete'] = $true
                return $s
            } | Out-Null

            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $stopped = Wait-OrbitRetryInterruptible -Config $cfg -Role 'sixGbA' -DisplayName 'orbit-6gb-A' `
                -LogFileName 'orbit-6gb-A.log' -TotalSeconds 60 -CheckIntervalSeconds 1
            $sw.Stop()

            $stopped | Should Be $true
            ($sw.Elapsed.TotalSeconds -lt 5) | Should Be $true
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Uses --access-level ANY and fails closed if any compartment is inaccessible' {
        $tmp = Join-Path $env:TEMP "orbit-tany-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $script:SawAccessLevelAny = $false
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') {
                $idx = [array]::IndexOf($Arguments, '--access-level') + 1
                if ($Arguments[$idx] -eq 'ANY') { $script:SawAccessLevelAny = $true }
                return @{ data = @(
                    @{ id = 'ocid1.comp.secret'; 'lifecycle-state' = 'ACTIVE' }
                ) }
            }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') {
                return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) }
            }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') {
                $compIdx = [array]::IndexOf($Arguments, '--compartment-id') + 1
                if ($Arguments[$compIdx] -eq 'ocid1.comp.secret') {
                    throw '{"code":"NotAuthorizedOrNotFound","message":"404 compartment inaccessible"}'
                }
                return @{ data = @() }
            }
            if ($Arguments[2] -eq 'launch') { $script:LaunchCount++; throw 'Must not launch!' }
            return @{ data = @() }
        }

        try {
            (Test-Throws { Invoke-OrbitCompetitor -Config $cfg -Role 'preferred' -SkipPreflight }) | Should Be $true
            $script:SawAccessLevelAny | Should Be $true
            $script:LaunchCount | Should Be 0
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Detects existing A1 instance in another subscribed region and blocks over-allocation' {
        $tmp = Join-Path $env:TEMP "orbit-treg-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') {
                return @{ data = @(
                    @{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' },
                    @{ 'region-name' = 'ap-hyderabad-1'; 'is-home-region' = $false; status = 'READY' }
                ) }
            }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') {
                $regIdx = [array]::IndexOf($Arguments, '--region') + 1
                if ($Arguments[$regIdx] -eq 'ap-hyderabad-1') {
                    return @{ data = @(New-MockA1Instance -Id 'ocid1.hyd.12gb' -Name 'other-region-a1' -Ocpus 2 -MemoryGb 12 -State 'RUNNING') }
                }
                return @{ data = @() }
            }
            if ($Arguments[2] -eq 'launch') { $script:LaunchCount++; throw 'Must not launch!' }
            return @{ data = @() }
        }

        try {
            $res = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight
            $st  = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'
            $res | Should Be 'Single12GbWon'
            $st['mode'] | Should Be 'SINGLE_12GB'
            $st['allocatedOcpus'] | Should Be 2
            $st['allocatedMemoryInGBs'] | Should Be 12
            $script:LaunchCount | Should Be 0
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Fails closed when subscribed region discovery fails' {
        $tmp = Join-Path $env:TEMP "orbit-tregfail-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') {
                throw '{"code":"NotAuthorized","message":"403"}'
            }
            return @{ data = @() }
        }

        try {
            (Test-Throws { Get-OrbitTenancyInstances -Config $cfg }) | Should Be $true
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Home region check: configured region matches exactly one READY home region' {
        $tmp = Join-Path $env:TEMP "orbit-thome-ok-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        Mock Invoke-OciCli {
            return @{ data = @(
                @{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' },
                @{ 'region-name' = 'ap-hyderabad-1'; 'is-home-region' = $false; status = 'READY' }
            ) }
        }
        try {
            $res = Get-OrbitSubscribedRegions -Config $cfg
            $res['HomeRegion'] | Should Be 'ap-mumbai-1'
            $res['Regions'].Count | Should Be 2
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Home region check: stops when configured region differs from home region' {
        $tmp = Join-Path $env:TEMP "orbit-thome-diff-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $script:LaunchCount = 0
        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') {
                return @{ data = @(
                    @{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $false; status = 'READY' },
                    @{ 'region-name' = 'us-ashburn-1'; 'is-home-region' = $true; status = 'READY' }
                ) }
            }
            if ($Arguments[2] -eq 'launch') { $script:LaunchCount++; throw 'Must not launch!' }
            return @{ data = @() }
        }
        try {
            (Test-Throws { Get-OrbitSubscribedRegions -Config $cfg }) | Should Be $true
            # Even with tenancyDiscoveryRequired = false, home-region check must NOT be bypassed.
            $cfg['automation']['tenancyDiscoveryRequired'] = $false
            (Test-Throws { Invoke-OrbitCompetitor -Config $cfg -Role 'preferred' -SkipPreflight }) | Should Be $true
            $script:LaunchCount | Should Be 0
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Home region check: rejects missing is-home-region field, no home region, multiple home regions, and malformed response' {
        $tmp = Join-Path $env:TEMP "orbit-thome-bad-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        try {
            # Missing is-home-region field
            Mock Invoke-OciCli { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; status = 'READY' }) } }
            (Test-Throws { Get-OrbitSubscribedRegions -Config $cfg }) | Should Be $true

            # Zero home regions
            Mock Invoke-OciCli { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $false; status = 'READY' }) } }
            (Test-Throws { Get-OrbitSubscribedRegions -Config $cfg }) | Should Be $true

            # Multiple home regions
            Mock Invoke-OciCli { return @{ data = @(
                @{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' },
                @{ 'region-name' = 'us-ashburn-1'; 'is-home-region' = $true; status = 'READY' }
            ) } }
            (Test-Throws { Get-OrbitSubscribedRegions -Config $cfg }) | Should Be $true

            # Malformed region subscription response (missing status, non-bool is-home-region, non-array data, null)
            Mock Invoke-OciCli { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true }) } }
            (Test-Throws { Get-OrbitSubscribedRegions -Config $cfg }) | Should Be $true

            Mock Invoke-OciCli { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = 'true'; status = 'READY' }) } }
            (Test-Throws { Get-OrbitSubscribedRegions -Config $cfg }) | Should Be $true

            Mock Invoke-OciCli { return @{ data = @{ bad = $true } } }
            (Test-Throws { Get-OrbitSubscribedRegions -Config $cfg }) | Should Be $true

            Mock Invoke-OciCli { return $null }
            (Test-Throws { Get-OrbitSubscribedRegions -Config $cfg }) | Should Be $true
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Discovery: valid empty {"data":[]} succeeds; failure in one region/compartment pair fails closed' {
        $tmp = Join-Path $env:TEMP "orbit-tregpair-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $script:LaunchCount = 0

        # Valid empty instance list across 2 regions succeeds.
        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') {
                return @{ data = @(
                    @{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' },
                    @{ 'region-name' = 'ap-hyderabad-1'; 'is-home-region' = $false; status = 'READY' }
                ) }
            }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') {
                return (ConvertFrom-OciJson -RawOutput '{"data":[]}')
            }
            return @{ data = @() }
        }
        try {
            $ok = Get-OrbitTenancyInstances -Config $cfg
            $ok['Instances'].Count | Should Be 0
            $ok['RegionsChecked'] | Should Be 2
            $ok['HomeRegion'] | Should Be 'ap-mumbai-1'

            # Failure in second region/compartment pair fails closed.
            Mock Invoke-OciCli {
                if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
                if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') {
                    return @{ data = @(
                        @{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' },
                        @{ 'region-name' = 'ap-hyderabad-1'; 'is-home-region' = $false; status = 'READY' }
                    ) }
                }
                if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') {
                    $regIdx = [array]::IndexOf($Arguments, '--region') + 1
                    if ($Arguments[$regIdx] -eq 'ap-hyderabad-1') {
                        throw 'Request timed out in ap-hyderabad-1'
                    }
                    return (ConvertFrom-OciJson -RawOutput '{"data":[]}')
                }
                if ($Arguments[2] -eq 'launch') { $script:LaunchCount++; throw 'Must not launch!' }
                return @{ data = @() }
            }
            (Test-Throws { Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight }) | Should Be $true
            $script:LaunchCount | Should Be 0
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Empty compute list cross-verifies via structured-search and fails closed on mismatch or failure' {
        $tmp = Join-Path $env:TEMP "orbit-tsearch-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        try {
            # Empty compute list + structured-search confirms items=[] => valid empty array
            Mock Invoke-OciCli {
                if ($Arguments[0] -eq 'compute' -and $Arguments[1] -eq 'instance') {
                    return (ConvertFrom-OciJson -RawOutput '')
                }
                if ($Arguments[0] -eq 'search' -and $Arguments[1] -eq 'resource') {
                    return @{ data = @{ items = @() } }
                }
                return @{ data = @() }
            }
            $emptyOk = Get-OrbitInstances -Config $cfg
            $emptyOk.Count | Should Be 0

            # Empty compute list + structured-search reports 1 instance => MUST throw!
            Mock Invoke-OciCli {
                if ($Arguments[0] -eq 'compute' -and $Arguments[1] -eq 'instance') {
                    return (ConvertFrom-OciJson -RawOutput '')
                }
                if ($Arguments[0] -eq 'search' -and $Arguments[1] -eq 'resource') {
                    return @{ data = @{ items = @(@{ identifier = 'ocid1.hidden' }) } }
                }
                return @{ data = @() }
            }
            (Test-Throws { Get-OrbitInstances -Config $cfg }) | Should Be $true

            # Empty compute list + structured-search also fails => MUST throw!
            Mock Invoke-OciCli {
                return (ConvertFrom-OciJson -RawOutput '')
            }
            (Test-Throws { Get-OrbitInstances -Config $cfg }) | Should Be $true
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Single-shot -Once mode returns CAPACITY_UNAVAILABLE immediately with zero sleep, and orbit-runner.ps1 obeys DryRun & winner rules' {
        $tmp = Join-Path $env:TEMP "orbit-tonce-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $script:MockInstances = @()
        $script:LaunchAttempts = @()

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') {
                return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) }
            }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = $script:MockInstances } }
            if ($Arguments[2] -eq 'list-vnics') { return @{ data = @(@{ 'public-ip' = '3.3.3.3' }) } }
            if ($Arguments[2] -eq 'launch') {
                $nm = $Arguments[([array]::IndexOf($Arguments, '--display-name') + 1)]
                $script:LaunchAttempts += $nm
                if ($nm -eq 'orbit-prod') {
                    throw 'OCI CLI failed: Out of host capacity.'
                }
                $inst = New-MockA1Instance -Id "ocid1.once.$nm" -Name $nm -Ocpus 1 -MemoryGb 6 -State 'RUNNING'
                $script:MockInstances = @($script:MockInstances) + @($inst)
                return @{ data = $inst }
            }
            return @{ data = @() }
        }

        try {
            # DryRun never launches!
            $dry = Invoke-OrbitSingleShot -Config $cfg -Role 'auto' -DryRun -SkipPreflight
            $dry['Result'] | Should Be 'DRY_RUN_ELIGIBLE'
            $script:LaunchAttempts.Count | Should Be 0

            # Auto in OPEN mode: strictly 1 launch attempt per tick (alternates via GITHUB_RUN_NUMBER)
            $env:GITHUB_RUN_NUMBER = '1'
            $rOpen1 = Invoke-OrbitSingleShot -Config $cfg -Role 'auto' -SkipPreflight
            $rOpen1['Result'] | Should Be 'CAPACITY_UNAVAILABLE'
            $rOpen1['RoleAttempted'] | Should Be 'preferred'
            $script:LaunchAttempts.Count | Should Be 1

            # Next tick (even): attempts orbit-6gb-A (succeeds -> DUAL_6GB_PENDING)
            $env:GITHUB_RUN_NUMBER = '2'
            $r1 = Invoke-OrbitSingleShot -Config $cfg -Role 'auto' -SkipPreflight
            $r1['Result'] | Should Be 'LAUNCHED'
            $r1['RoleAttempted'] | Should Be 'sixGbA'
            $st1 = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'
            $st1['mode'] | Should Be 'DUAL_6GB_PENDING'
            Remove-Item Env:GITHUB_RUN_NUMBER -ErrorAction SilentlyContinue

            # Auto in DUAL_6GB_PENDING: skips orbit-prod permanently and launches orbit-6gb-B -> DUAL_6GB_COMPLETE
            $r2 = Invoke-OrbitSingleShot -Config $cfg -Role 'auto' -SkipPreflight
            $r2['Result'] | Should Be 'LAUNCHED'
            $r2['RoleAttempted'] | Should Be 'sixGbB'
            $st2 = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'
            $st2['mode'] | Should Be 'DUAL_6GB_COMPLETE'

            # Auto in DUAL_6GB_COMPLETE: exits cleanly with zero launches
            $prevCount = $script:LaunchAttempts.Count
            $r3 = Invoke-OrbitSingleShot -Config $cfg -Role 'auto' -SkipPreflight
            $r3['Result'] | Should Be 'DUAL_6GB_COMPLETE'
            $script:LaunchAttempts.Count | Should Be $prevCount
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Unknown A1 allocation triggers MANUAL_REVIEW_REQUIRED and blocks launches' {
        $tmp = Join-Path $env:TEMP "orbit-tunk-$([guid]::NewGuid().ToString('N'))"
        $cfg = New-MockTestConfig -TempDir $tmp
        $weird = @{
            id                = 'ocid1.weird.1'
            'display-name'    = 'mystery-a1'
            shape             = 'VM.Standard.A1.Flex'
            'lifecycle-state' = 'RUNNING'
            'shape-config'    = @{}
        }
        $script:LaunchCount = 0

        Mock Invoke-OciCli {
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'compartment') { return @{ data = @() } }
            if ($Arguments[0] -eq 'iam' -and $Arguments[1] -eq 'region-subscription') { return @{ data = @(@{ 'region-name' = 'ap-mumbai-1'; 'is-home-region' = $true; status = 'READY' }) } }
            if ($Arguments[1] -eq 'instance' -and $Arguments[2] -eq 'list') { return @{ data = @($weird) } }
            if ($Arguments[2] -eq 'launch') { $script:LaunchCount++; throw 'Must not launch!' }
            return @{ data = @() }
        }

        try {
            $res = Invoke-OrbitCompetitor -Config $cfg -Role 'sixGbA' -SkipPreflight
            $st = Read-OrbitState -Config $cfg -OwnerName 'test' -Role 'test'
            $res | Should Be 'UnknownAllocation'
            $st['mode'] | Should Be 'MANUAL_REVIEW_REQUIRED'
            $script:LaunchCount | Should Be 0
        } finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
