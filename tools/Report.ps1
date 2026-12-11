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
$jobs = if ($JobsPath) { @(Get-Content -LiteralPath $JobsPath -Raw | ConvertFrom-Json) }
else {
    try { @(Get-RunJobs $env:GITHUB_REPOSITORY $env:GITHUB_RUN_ID) }
    catch {
        # Without job results nothing can be correlated, so every matrix result is reported as unconfirmed.
        Write-Warning "Job results are unavailable: $_"
        @([pscustomobject]@{ name = 'Job results could not be read'; messages = @("$_") })
    }
}

$lines = switch ($Kind) {
    'Native' {
        Format-NativeReport -Plan $plan -Needs $results -Jobs $jobs -NativeRecords (Read-RecordSet $RecordsDir '.native.json') -Revision $Revision
    }
    'Release' {
        Format-ReleaseReport -Plan $plan -Needs $results -Jobs $jobs -NativeRecords (Read-RecordSet $RecordsDir '.native.json') `
            -ReleaseRecords (Read-RecordSet $RecordsDir '.release.json') -Tag $Tag -Revision $Revision
    }
    'Deployment' {
        Format-DeploymentReport -Plan $plan -Needs $results -Jobs $jobs -Verifications (Read-RecordSet $RecordsDir '.verification.json') `
            -Promotions (Read-RecordSet $RecordsDir '.promotion.json') -Tag $Tag -Revision $results['resolve'].outputs.revision
    }
}
Write-StepSummary $lines $OutputPath
