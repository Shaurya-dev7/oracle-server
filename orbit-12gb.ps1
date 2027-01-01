#requires -Version 7.0
<#
.SYNOPSIS
    Competing deployment script C: orbit-prod (VM.Standard.A1.Flex, 2 OCPU / 12 GB RAM).

.DESCRIPTION
    Runs simultaneously with orbit-6gb-A.ps1 and orbit-6gb-B.ps1 using the shared
    coordinator in orbit-common.ps1. If a 6 GB VM wins first, exits permanently
    without launching or terminating anything. Never terminates or modifies existing VMs.

.EXAMPLE
    Set-ExecutionPolicy -Scope Process Bypass
    .\orbit-12gb.ps1
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'orbit-common.ps1')

$config = Get-OrbitConfig
$result = Invoke-OrbitCompetitor -Config $config -Role 'preferred'
Write-Host "orbit-12gb.ps1 finished with status: $result" -ForegroundColor Cyan
