#requires -Version 7.0
<#
.SYNOPSIS
    Single-shot cross-platform runner for GitHub Actions (one execution per schedule tick).

.DESCRIPTION
    Preserves all Oracle Orbit Always Free allocation limits (2 OCPU / 12 GB RAM total),
    fail-closed multi-region + --access-level ANY tenancy discovery, home-region validation,
    and winner-selection rules without permanent background sleep loops.

    Roles:
      - auto (default):
          * If OPEN: tries preferred (2 OCPU / 12 GB) once; if CAPACITY_UNAVAILABLE,
            tries an open 6 GB slot (sixGbA) once.
          * If DUAL_6GB_PENDING: skips preferred permanently; tries the remaining
            6 GB slot once.
          * If SINGLE_12GB / DUAL_6GB_COMPLETE: exits 0 cleanly (no launch).
          * If MANUAL_REVIEW_REQUIRED: exits 1 loudly (no launch).
      - preferred / sixGbA / sixGbB: runs that single role once.

    Use -DryRun to run preflight + home-region + tenancy discovery with ZERO launches.
#>

[CmdletBinding()]
param(
    [ValidateSet('auto', 'preferred', 'sixGbA', 'sixGbB')]
    [string]$Role = 'auto',
    [switch]$DryRun,
    [switch]$SkipPreflight,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not (Get-Command Get-OrbitConfig -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'orbit-common.ps1')
}

function Invoke-OrbitSingleShot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [ValidateSet('auto', 'preferred', 'sixGbA', 'sixGbB')]
        [string]$Role = 'auto',
        [switch]$DryRun,
        [switch]$SkipPreflight
    )

    if ($Role -ne 'auto') {
        $res = Invoke-OrbitCompetitor -Config $Config -Role $Role -Once -DryRun:$DryRun -SkipPreflight:$SkipPreflight
        return @{ Result = $res; RoleAttempted = $Role }
    }

    # Check current local state first (never resets corrupted state).
    $state = Read-OrbitState -Config $Config -OwnerName 'orbit-runner' -Role 'coordinator'
    $mode = [string]$state['mode']

    if ($mode -in @('SINGLE_12GB', 'DUAL_6GB_COMPLETE')) {
        Write-Host "Deployment already complete (mode=$mode, winner=$($state['winner'])). No launch attempted." -ForegroundColor Green
        return @{ Result = $mode; RoleAttempted = 'none' }
    }
    if ($mode -eq 'MANUAL_REVIEW_REQUIRED') {
        Write-Host 'Deployment state is MANUAL_REVIEW_REQUIRED. Stopping safely without launch.' -ForegroundColor Red
        return @{ Result = 'MANUAL_REVIEW_REQUIRED'; RoleAttempted = 'none' }
    }

    if ($mode -eq 'DUAL_6GB_PENDING') {
        # Preferred 12 GB is permanently disqualified once a 6 GB VM exists.
        $nameA = [string]$Config['instances']['sixGbA']['displayName']
        $hasA = $false
        foreach ($k in @($state['instances'].Keys)) {
            $e = $state['instances'][$k]
            if ($e -is [System.Collections.IDictionary] -and $e['displayName'] -eq $nameA -and $e['lifecycleState'] -ne 'TERMINATED') {
                $hasA = $true
                break
            }
        }
        $nextRole = if ($hasA) { 'sixGbB' } else { 'sixGbA' }
        $res = Invoke-OrbitCompetitor -Config $Config -Role $nextRole -Once -DryRun:$DryRun -SkipPreflight:$SkipPreflight
        return @{ Result = $res; RoleAttempted = $nextRole }
    }

    # OPEN mode: strictly ONE launch attempt per scheduled tick to avoid OCI HTTP 429
    # (TooManyRequests). Alternate between preferred 12 GB and 6 GB slot A across ticks
    # so both sizes are actively hunted 24x7 without tripping launch rate limits.
    $runNum = 0
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_RUN_NUMBER)) {
        [void][int]::TryParse($env:GITHUB_RUN_NUMBER, [ref]$runNum)
    }
    $targetRole = if ($runNum -gt 0 -and ($runNum % 2 -eq 0)) { 'sixGbA' } else { 'preferred' }
    Write-Host "OPEN mode (tick #$runNum): attempting one launch for role '$targetRole'..." -ForegroundColor Cyan
    $res = Invoke-OrbitCompetitor -Config $Config -Role $targetRole -Once -DryRun:$DryRun -SkipPreflight:$SkipPreflight
    return @{ Result = $res; RoleAttempted = $targetRole }
}

# Only run entrypoint logic when invoked directly (not when dot-sourced by Pester tests).
if ($MyInvocation.InvocationName -ne '.') {
    $config = Get-OrbitConfig -ConfigPath $ConfigPath
    $outcome = Invoke-OrbitSingleShot -Config $config -Role $Role -DryRun:$DryRun -SkipPreflight:$SkipPreflight
    $status = [string]$outcome['Result']

    Write-Host "orbit-runner.ps1 finished: role=$($outcome['RoleAttempted']) status=$status" -ForegroundColor Cyan

    $successStatuses = @(
        'LAUNCHED',
        'RECONCILED_CREATED',
        'CAPACITY_UNAVAILABLE',
        'LOCK_BUSY',
        'STOPPED_RATELIMIT',
        'DRY_RUN_ELIGIBLE',
        'STOPPED_BY_WINNER',
        'SINGLE_12GB',
        'DUAL_6GB_COMPLETE',
        'Single12GbWon',
        'Dual6GbComplete',
        'DuplicateInstance',
        'SixGbAlreadyWon',
        'MaxInstancesReached'
    )

    if ($successStatuses -contains $status) {
        exit 0
    }
    exit 1
}
