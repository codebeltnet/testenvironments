# Renders every Job Summary from representative records and checks that only verified results are reported as passed.
param([string]$PreviewDir)

$ErrorActionPreference = 'Stop'
$env:GITHUB_SERVER_URL = 'https://github.com'
$env:GITHUB_REPOSITORY = 'codebeltnet/testenvironments'
$env:GITHUB_RUN_ID = '48900000001'
$env:GITHUB_RUN_ATTEMPT = '1'
$revision = '84ed55ccb813ee047b2b47e581cdd591f70efed0'
$env:GITHUB_SHA = $revision

$workspace = Join-Path ([IO.Path]::GetTempPath()) "reporting-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $workspace | Out-Null
if ($PreviewDir) { New-Item -ItemType Directory -Force -Path $PreviewDir | Out-Null }

$plan = @(
    @{ variant = '10'; versions = @('10.0.405'); buildArgs = 'DOTNET_VERSIONS=10.0.405'; tags = @('10.0.405', '10.0', '10') }
    @{ variant = '11'; versions = @('11.0.101'); buildArgs = 'DOTNET_VERSIONS=11.0.101'; tags = @('11.0.101', '11.0', '11') }
    @{ variant = '10-11'; versions = @('10.0.405', '11.0.101'); buildArgs = 'DOTNET_VERSIONS=10.0.405 11.0.101'; tags = @('10.0.405-11.0.101', '10.0-11.0', '10-11') }
)
$planJson = ConvertTo-Json -InputObject $plan -Depth 4 -Compress
# Compressed layer sizes and archive sizes measured by the v1.0.0 release.
$layers = @{ '10-amd64' = 412845613; '10-arm64' = 399908257; '11-amd64' = 381398800; '11-arm64' = 368244194; '10-11-amd64' = 623316914; '10-11-arm64' = 602667146 }
$archives = @{ '10' = 838696960; '11' = 772689920; '10-11' = 1261967360 }
$digest = @{
    '10' = 'sha256:3f1c9e0d4a7b2c5e8f6a1b3d5c7e9f0a2b4c6d8e0f1a3b5c7d9e1f3a5b7c9d0e'
    '11' = 'sha256:7a2d4f6b8c0e1a3c5e7f9b1d3f5a7c9e1b3d5f7a9c1e3b5d7f9a1c3e5b7d9f1a'
    '10-11' = 'sha256:588b6ae5cc1cc3a41b855cf0294cbbf33826fc220839337516d5ca48bd464005'
}

function New-Needs([hashtable]$Results, [string]$PlanJob, [hashtable]$Outputs = @{}) {
    $needs = [ordered]@{}
    foreach ($key in $Results.Keys) { $needs[$key] = @{ result = $Results[$key]; outputs = @{} } }
    if ($needs.Contains($PlanJob) -and $Results[$PlanJob] -eq 'success') { $needs[$PlanJob].outputs = @{ images = $planJson } + $Outputs }
    ConvertTo-Json -InputObject $needs -Depth 6 -Compress
}

function New-Records([string]$Name, [string[]]$NativeSkip = @(), [string[]]$Release = @(), [string[]]$Verified = @(), [string[]]$Promoted = @(), [switch]$LegacyRelease) {
    $dir = Join-Path $workspace $Name
    New-Item -ItemType Directory -Path $dir | Out-Null
    foreach ($image in $plan) {
        foreach ($cpu in 'amd64', 'arm64') {
            $key = "$($image.variant)-$cpu"
            if ($key -cin $NativeSkip) { continue }
            @{ variant = $image.variant; platform = "linux/$cpu"; versions = $image.versions; revision = $revision
                manifestDigest = "sha256:$('{0:x2}' -f $key.Length)$('0' * 62)"; layerBytes = $layers[$key]; nativeVerified = $true
            } | ConvertTo-Json | Set-Content -LiteralPath "$dir/$key.native.json"
        }
        $platforms = foreach ($cpu in 'amd64', 'arm64') {
            @{ platform = "linux/$cpu"; manifestDigest = 'sha256:' + ('a' * 64); layerBytes = $layers["$($image.variant)-$cpu"]; nativeVerified = -not $LegacyRelease }
        }
        $archive = @{ name = "$($image.variant).oci.tar"; size = $archives[$image.variant]; digest = 'sha256:' + ('b' * 64) }
        if ($image.variant -cin $Release) {
            @{ tag = 'v1.0.1'; revision = $revision; variant = $image.variant; tags = $image.tags; runId = '48900000001'
                indexDigest = $digest[$image.variant]; archive = $archive; parts = @($archive); versions = $image.versions
                platforms = $platforms; integrityVerified = $true; provenanceVerified = $true
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$dir/$($image.variant).release.json"
        }
        if ($image.variant -cin $Verified) {
            @{ variant = $image.variant; tag = 'v1.0.1'; revision = $revision; releaseRunId = '48900000001'; indexDigest = $digest[$image.variant]
                versions = $image.versions; archive = $archive; parts = 1; platforms = $platforms; integrityVerified = $true; provenanceVerified = $true
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$dir/$($image.variant).verification.json"
        }
        if ($image.variant -cin $Promoted) {
            @{ variant = $image.variant; repository = 'docker.io/codebeltnet/ubuntu-testrunner'; indexDigest = $digest[$image.variant]
                tags = $image.tags; anonymousTags = $image.tags; anonymousPlatforms = @('linux/amd64', 'linux/arm64')
            } | ConvertTo-Json | Set-Content -LiteralPath "$dir/$($image.variant).promotion.json"
        }
    }
    $dir
}

function New-Jobs([string]$Name, [object[]]$Jobs) {
    $path = Join-Path $workspace "$Name.jobs.json"
    ConvertTo-Json -InputObject @($Jobs) -Depth 4 | Set-Content -LiteralPath $path
    $path
}

function Invoke-Report([string]$Name, [string]$Kind, [string]$Needs, [string]$Records, [string]$Jobs, [string]$Workflow) {
    $env:GITHUB_WORKFLOW = $Workflow
    $output = Join-Path $workspace "$Name.md"
    & "$PSScriptRoot/../tools/Report.ps1" -Kind $Kind -Needs $Needs -RecordsDir $Records -JobsPath $Jobs -Tag 'v1.0.1' -OutputPath $output
    $markdown = Get-Content -LiteralPath $output -Raw
    if ($PreviewDir) { Copy-Item -LiteralPath $output -Destination (Join-Path $PreviewDir "$Name.md") }
    $markdown
}

function Assert-Contains([string]$Markdown, [string[]]$Expected, [string[]]$Unexpected = @()) {
    foreach ($text in $Expected) { if (-not $Markdown.Contains($text)) { throw "Expected summary text '$text'.`n$Markdown" } }
    foreach ($text in $Unexpected) { if ($Markdown.Contains($text)) { throw "Unexpected summary text '$text'.`n$Markdown" } }
}

function Assert-Row([string]$Markdown, [string]$Variant, [string[]]$Expected, [string[]]$Unexpected = @()) {
    $rows = @($Markdown -split "`n" | Where-Object { $_.StartsWith("| $Variant |") })
    if (-not $rows) { throw "Missing table row for $Variant." }
    # A variant appears in several tables. Expected text may be in any of its rows; unexpected text in none.
    Assert-Contains ($rows -join "`n") $Expected $Unexpected
}

$none = New-Jobs 'none' @()
try {
    $native = 'containers / Native SDK 10-11 (arm64)'
    $failedNativeJobs = New-Jobs 'native-failed' @(@{ name = $native; conclusion = 'failure'; step = 'Build and verify the exact native OCI export'
            url = 'https://github.com/codebeltnet/testenvironments/actions/runs/48900000001/job/1'
            messages = @('Workload test failed: dotnet test exited with code 1 for net11.0 on linux/arm64.') })

    # Pull request: every native verification passes.
    $markdown = Invoke-Report 'pr-success' Native (New-Needs @{ plan = 'success'; native = 'success' } 'plan') (New-Records 'pr-success') $none 'PR Flow'
    Assert-Contains $markdown @('### Test Environments Native Verification', 'All 6 native verifications passed.', "Source revision: $revision",
        '| 10-11 | 10.0.405, 11.0.101 | Passed · 594.4 MiB | Passed · 574.7 MiB |') @('Not verified', '#### Recovery')

    # Pull request: one native job fails, so its cell and the outcome must not claim success.
    $markdown = Invoke-Report 'pr-failed' Native (New-Needs @{ plan = 'success'; native = 'failure' } 'plan') (New-Records 'pr-failed' -NativeSkip '10-11-arm64') $failedNativeJobs 'PR Flow'
    Assert-Contains $markdown @('5 of 6 native verifications passed. The native quality gate fails.', $native, 'Build and verify the exact native OCI export',
        'Workload test failed', '#### Recovery') @('All 6')
    Assert-Row $markdown '10-11' @('Passed · 594.4 MiB', '**Not verified**')

    # A record for a different revision is not evidence for this one.
    $stale = New-Records 'pr-stale'
    $record = Get-Content -LiteralPath "$stale/10-amd64.native.json" -Raw | ConvertFrom-Json
    $record.revision = '0' * 40
    $record | ConvertTo-Json | Set-Content -LiteralPath "$stale/10-amd64.native.json"
    $markdown = Invoke-Report 'pr-stale' Native (New-Needs @{ plan = 'success'; native = 'success' } 'plan') $stale $none 'PR Flow'
    Assert-Contains $markdown @('5 of 6 native verifications passed.')
    Assert-Row $markdown '10' @('**Not verified**')

    # Pull request: planning fails before any native job runs.
    $markdown = Invoke-Report 'pr-plan-failed' Native (New-Needs @{ plan = 'failure'; native = 'skipped' } 'plan') (New-Records 'pr-plan' -NativeSkip @($layers.Keys)) $none 'PR Flow'
    Assert-Contains $markdown @('could not be planned, so no native verification ran.') @('| Variant |')

    # Release: every stage succeeds and the draft is ready.
    $release = @{ 'release-source' = 'success'; containers = 'success'; assemble = 'success'; draft = 'success'; cleanup = 'success' }
    $markdown = Invoke-Report 'release-success' Release (New-Needs $release 'release-source') (New-Records 'release-success' -Release '10', '11', '10-11') $none 'Release Flow'
    Assert-Contains $markdown @('### Test Environments Release v1.0.1', 'Draft release v1.0.1 is ready for review.', '#### Durable OCI release artifacts',
        "``$($digest['10-11'])``", '1.18 GiB (1 part)', '`10.0.405-11.0.101`, `10.0-11.0`, `10-11`', '| Create draft release | Succeeded |') @('Not packaged', 'Not verified', '#### Recovery')

    # Release: one native job fails, so its variant is never assembled and no draft exists.
    $partial = @{ 'release-source' = 'success'; containers = 'failure'; assemble = 'skipped'; draft = 'skipped'; cleanup = 'skipped' }
    $markdown = Invoke-Report 'release-native-failed' Release (New-Needs $partial 'release-source') (New-Records 'release-native' -NativeSkip '10-11-arm64') $failedNativeJobs 'Release Flow'
    Assert-Contains $markdown @('Release incomplete. 0 of 3 image variants were packaged; no draft release was created.', '| Native verification | Failed |',
        '| Create draft release | Skipped |', 'Re-run failed jobs', 'never rebuilt') @('is ready', 'Draft release: [')
    Assert-Row $markdown '10-11' @('**Not verified**')

    # Release: two variants were packaged before the third failed in assembly.
    $partial = @{ 'release-source' = 'success'; containers = 'success'; assemble = 'failure'; draft = 'skipped'; cleanup = 'skipped' }
    $jobs = New-Jobs 'assemble-failed' @(@{ name = 'Assemble and verify OCI index (SDK 10-11)'; conclusion = 'failure'
            step = 'Verify the originating workflow signature and package the archive'; messages = @('Signed release provenance did not bind sha256:588b to release run 48900000001.') })
    $markdown = Invoke-Report 'release-partial' Release (New-Needs $partial 'release-source') (New-Records 'release-partial' -Release '10', '11') $jobs 'Release Flow'
    Assert-Contains $markdown @('Release incomplete. 2 of 3 image variants were packaged; no draft release was created.', 'Signed release provenance did not bind',
        '| Assemble and verify OCI indexes | Failed |') @('is ready')
    Assert-Row $markdown '10-11' @('| 10-11 | Not packaged | Not verified | Not verified | Not verified |')
    Assert-Row $markdown '11' @('Passed')

    # Release: the tag is rejected before planning.
    $rejected = @{ 'release-source' = 'failure'; containers = 'skipped'; assemble = 'skipped'; draft = 'skipped'; cleanup = 'skipped' }
    $jobs = New-Jobs 'tag-rejected' @(@{ name = 'Validate release tag and contracts'; conclusion = 'failure'; step = 'Require a stable product tag in main history'
            messages = @('v1.0.1-rc.1 is not a stable vMAJOR.MINOR.PATCH product tag.') })
    $markdown = Invoke-Report 'release-tag-rejected' Release (New-Needs $rejected 'release-source') (New-Records 'release-tag') $jobs 'Release Flow'
    Assert-Contains $markdown @('Release not started. The release tag or its contracts failed validation', 'do not reuse a published version') @('#### Native verification')

    # Deployment: every variant is verified, promoted and pulled anonymously.
    $deployOutputs = @{ revision = $revision; version = '1.0.1' }
    $deploy = @{ resolve = 'success'; verify = 'success'; promote = 'success' }
    $markdown = Invoke-Report 'deploy-success' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-success' -Verified '10', '11', '10-11' -Promoted '10', '11', '10-11') $none 'Deploy Docker Hub images'
    Assert-Contains $markdown @('### Test Environments Deployment v1.0.1', 'Deployed. All 3 image variants were promoted', 'Originating release workflow: [Release Flow run 48900000001]',
        'amd64 393.7 MiB · arm64 381.4 MiB', 'Passed (amd64, arm64)', 'Passed (3 tags · amd64, arm64)', "| 10 | ``$($digest['10'])`` | ``10.0.405``, ``10.0``, ``10`` |") @('Not confirmed', '#### Recovery')

    # Deployment: one promotion fails after two variants were published.
    $deploy = @{ resolve = 'success'; verify = 'success'; promote = 'failure' }
    $jobs = New-Jobs 'promote-failed' @(@{ name = 'Promote verified OCI images to Docker Hub (SDK 10-11)'; conclusion = 'failure'
            step = 'Authenticate, promote without rebuild, and verify anonymous consumption'; messages = @('Anonymous resolution of 10-11 failed.') })
    $markdown = Invoke-Report 'deploy-partial' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-partial' -Verified '10', '11', '10-11' -Promoted '10', '11') $jobs 'Deploy Docker Hub images'
    Assert-Contains $markdown @('Partially deployed. 2 of 3 image variants were promoted', 'Anonymous resolution of 10-11 failed.', 'Promotion is idempotent') @('All 3')
    Assert-Row $markdown '10-11' @('**Not confirmed** (planned:', 'Not run')

    # Deployment: verification fails, so nothing may be approved or promoted.
    $deploy = @{ resolve = 'success'; verify = 'failure'; promote = 'skipped' }
    $jobs = New-Jobs 'verify-failed' @(@{ name = 'Verify durable OCI release artifacts (SDK 11)'; conclusion = 'failure'
            step = 'Reconstruct and verify the exact release archive and originating signature'; messages = @("Conflicting or incomplete release attachment '11.oci.tar'.") })
    $markdown = Invoke-Report 'deploy-verify-failed' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-verify' -Verified '10', '10-11') $jobs 'Deploy Docker Hub images'
    Assert-Contains $markdown @('Not deployed. 2 of 3 image variants passed verification; nothing was promoted.', 'Do not approve', 'Do not rebuild or replace')
    Assert-Row $markdown '11' @('Not verified') @('Passed')

    # Deployment recovery for a release record without native verification fields reports them as not recorded.
    $deploy = @{ resolve = 'success'; verify = 'success'; promote = 'success' }
    $markdown = Invoke-Report 'deploy-legacy' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-legacy' -Verified '10', '11', '10-11' -Promoted '10', '11', '10-11' -LegacyRelease) $none 'Deploy Docker Hub images'
    Assert-Contains $markdown @('Not recorded in this release') @('Passed (amd64, arm64)')

    # Deployment: resolution fails before any variant is known.
    $deploy = @{ resolve = 'failure'; verify = 'skipped'; promote = 'skipped' }
    $markdown = Invoke-Report 'deploy-resolve-failed' Deployment (New-Needs $deploy 'resolve') (New-Records 'deploy-resolve') $none 'Deploy Docker Hub images'
    Assert-Contains $markdown @('could not be resolved as the approved published release', 'Source revision: Not resolved', 'from `main` with tag `v1.0.1`')
}
finally {
    Remove-Item -LiteralPath $workspace -Recurse -Force
}
Write-Host 'Reporting tests passed.'
