#requires -Version 7.0
<#
.SYNOPSIS
    Competing deployment script B: orbit-6gb-B (VM.Standard.A1.Flex, 1 OCPU / 6 GB RAM).

.DESCRIPTION
    Runs simultaneously with orbit-6gb-A.ps1 and orbit-12gb.ps1 using the shared
    coordinator in orbit-common.ps1. Never terminates or modifies existing VMs.

.EXAMPLE
    Set-ExecutionPolicy -Scope Process Bypass
    .\orbit-6gb-B.ps1
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'orbit-common.ps1')

$config = Get-OrbitConfig
$result = Invoke-OrbitCompetitor -Config $config -Role 'sixGbB'
Write-Host "orbit-6gb-B.ps1 finished with status: $result" -ForegroundColor Cyan
