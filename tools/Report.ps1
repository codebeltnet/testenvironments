#requires -Version 7.4
# Writes the GitHub Actions Job Summary for a workflow from its job results and verification records.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Native', 'Release', 'Deployment')]
    [string]$Kind,
    [string]$Needs = $env:NEEDS_JSON,
    [string]$RecordsDir = 'records',
    [string]$JobsPath,
    [string]$Tag = $env:RELEASE_TAG,
    [string]$Revision = $env:GITHUB_SHA,
    [string]$OutputPath = $env:GITHUB_STEP_SUMMARY
)

$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/Reporting.psm1" -Force
$results = $Needs | ConvertFrom-Json -AsHashtable
$planJob = @{ Native = 'plan'; Release = 'release-source'; Deployment = 'resolve' }[$Kind]
$planJson = $results[$planJob].outputs.images
$plan = @(if ($planJson) { $planJson | ConvertFrom-Json })
$diagnostics = if ($JobsPath) { @(Get-Content -LiteralPath $JobsPath -Raw | ConvertFrom-Json) }
else {
    try { @(Get-RunDiagnostics $env:GITHUB_REPOSITORY $env:GITHUB_RUN_ID) }
    catch {
        Write-Warning "Job diagnostics are unavailable: $_"
        @([pscustomobject]@{ name = 'Job results could not be read'; messages = @("$_") })
    }
}

$lines = switch ($Kind) {
    'Native' {
        Format-NativeReport -Plan $plan -Needs $results -NativeRecords (Read-RecordSet $RecordsDir '.native.json') -Revision $Revision -Diagnostics $diagnostics
    }
    'Release' {
        Format-ReleaseReport -Plan $plan -Needs $results -NativeRecords (Read-RecordSet $RecordsDir '.native.json') `
            -ReleaseRecords (Read-RecordSet $RecordsDir '.release.json') -Tag $Tag -Revision $Revision -Diagnostics $diagnostics
    }
    'Deployment' {
        Format-DeploymentReport -Plan $plan -Needs $results -Verifications (Read-RecordSet $RecordsDir '.verification.json') `
            -Promotions (Read-RecordSet $RecordsDir '.promotion.json') -Tag $Tag -Revision $results['resolve'].outputs.revision -Diagnostics $diagnostics
    }
}
Write-StepSummary $lines $OutputPath
