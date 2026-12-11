# Renders every Job Summary from representative job results and records, and checks that only correlated evidence is reported as passed.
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
$variants = $plan.variant
$planJson = ConvertTo-Json -InputObject $plan -Depth 4 -Compress
# Compressed layer sizes and archive sizes measured by the v1.0.0 release.
$layers = @{ '10-amd64' = 412845613; '10-arm64' = 399908257; '11-amd64' = 381398800; '11-arm64' = 368244194; '10-11-amd64' = 623316914; '10-11-arm64' = 602667146 }
$archives = @{ '10' = 838696960; '11' = 772689920; '10-11' = 1261967360 }
$digest = @{
    '10' = 'sha256:3f1c9e0d4a7b2c5e8f6a1b3d5c7e9f0a2b4c6d8e0f1a3b5c7d9e1f3a5b7c9d0e'
    '11' = 'sha256:7a2d4f6b8c0e1a3c5e7f9b1d3f5a7c9e1b3d5f7a9c1e3b5d7f9a1c3e5b7d9f1a'
    '10-11' = 'sha256:588b6ae5cc1cc3a41b855cf0294cbbf33826fc220839337516d5ca48bd464005'
}
$steps = @{
    native = 'Build and verify the exact native OCI export'; assemble = 'Verify the originating workflow signature and package the archive'
    verify = 'Reconstruct and verify the exact release archive and originating signature'; promote = 'Authenticate, promote without rebuild, and verify anonymous consumption'
}

function New-Needs([hashtable]$Results, [string]$PlanJob, [hashtable]$Outputs = @{}) {
    $needs = [ordered]@{}
    foreach ($key in $Results.Keys) { $needs[$key] = @{ result = $Results[$key]; outputs = @{} } }
    if ($needs.Contains($PlanJob) -and $Results[$PlanJob] -eq 'success') { $needs[$PlanJob].outputs = @{ images = $planJson } + $Outputs }
    ConvertTo-Json -InputObject $needs -Depth 6 -Compress
}

# Latest execution of each matrix job. Overrides: name => @{ conclusion; attempt; step (producing step conclusion); messages }.
function New-Jobs([string]$Name, [string[]]$Kinds, [hashtable]$Overrides = @{}) {
    $jobs = foreach ($kind in $Kinds) {
        foreach ($variant in $variants) {
            $names = switch ($kind) {
                'native' { "containers / Native SDK $variant (amd64)"; "containers / Native SDK $variant (arm64)" }
                'assemble' { "Assemble and verify OCI index (SDK $variant)" }
                'verify' { "Verify durable OCI release artifacts (SDK $variant)" }
                'promote' { "Promote verified OCI images to Docker Hub (SDK $variant)" }
            }
            foreach ($job in $names) {
                $o = $Overrides[$job] ?? @{}
                $conclusion = $o.conclusion ?? 'success'
                $stepState = if ($o.Contains('step')) { $o.step } elseif ($conclusion -eq 'success') { 'success' } elseif ($conclusion -eq 'skipped') { $null } else { 'failure' }
                [ordered]@{ name = $job; conclusion = $conclusion; attempt = $o.attempt ?? 1; steps = @{ $steps[$kind] = $stepState }
                    step = $(if ($conclusion -in 'failure', 'cancelled') { $steps[$kind] }); messages = @($o.messages | Where-Object { $_ }) }
            }
        }
    }
    $path = Join-Path $workspace "$Name.jobs.json"
    ConvertTo-Json -InputObject @($jobs) -Depth 5 | Set-Content -LiteralPath $path
    $path
}

function Save-Json($Value, $Path) { ConvertTo-Json -InputObject $Value -Depth 6 | Set-Content -LiteralPath $Path }

# Records written by each producing job. Attempts: key => run attempt that wrote the record.
function New-Records([string]$Name, [string[]]$Native = @(), [string[]]$Release = @(), [string[]]$Verified = @(), [hashtable]$Promoted = @{},
    [hashtable]$Attempts = @{}, [switch]$LegacyRelease) {
    $dir = Join-Path $workspace $Name
    New-Item -ItemType Directory -Path $dir | Out-Null
    $run = @{ runId = $env:GITHUB_RUN_ID }
    foreach ($image in $plan) {
        $variant = $image.variant
        foreach ($cpu in 'amd64', 'arm64') {
            $key = "$variant-$cpu"
            if ($key -cnotin $Native) { continue }
            Save-Json (@{ variant = $variant; platform = "linux/$cpu"; versions = $image.versions; revision = $revision; runAttempt = $Attempts[$key] ?? 1
                    manifestDigest = 'sha256:' + ('a' * 64); layerBytes = $layers[$key]; nativeVerified = $true } + $run) "$dir/$key.native.json"
        }
        $platforms = foreach ($cpu in 'amd64', 'arm64') {
            @{ platform = "linux/$cpu"; manifestDigest = 'sha256:' + ('a' * 64); layerBytes = $layers["$variant-$cpu"]; nativeVerified = -not $LegacyRelease }
        }
        $archive = @{ name = "$variant.oci.tar"; size = $archives[$variant]; digest = 'sha256:' + ('b' * 64) }
        if ($variant -cin $Release) {
            Save-Json (@{ tag = 'v1.0.1'; revision = $revision; variant = $variant; tags = $image.tags; runAttempt = $Attempts["release-$variant"] ?? 1
                    indexDigest = $digest[$variant]; archive = $archive; parts = @($archive); versions = $image.versions
                    platforms = $platforms; integrityVerified = $true; provenanceVerified = $true } + $run) "$dir/$variant.release.json"
        }
        if ($variant -cin $Verified) {
            Save-Json (@{ variant = $variant; tag = 'v1.0.1'; revision = $revision; releaseRunId = '48800000001'; indexDigest = $digest[$variant]
                    runAttempt = $Attempts["verify-$variant"] ?? 1; versions = $image.versions; archive = $archive; parts = 1; platforms = $platforms
                    integrityVerified = $true; provenanceVerified = $true } + $run) "$dir/$variant.verification.json"
        }
        if ($Promoted.Contains($variant)) {
            # 'complete', or the alias states reached before promotion stopped.
            $states = $Promoted[$variant]
            $complete = $states -is [string]
            $aliases = for ($i = 0; $i -lt $image.tags.Count; $i++) {
                @{ tag = $image.tags[$i]; state = $(if ($complete) { 'published' } else { $states[$i] }) }
            }
            Save-Json (@{ variant = $variant; revision = $revision; repository = 'docker.io/codebeltnet/ubuntu-testrunner'; indexDigest = $digest[$variant]
                    tags = $image.tags; runAttempt = $Attempts["promote-$variant"] ?? 1; complete = $complete; aliases = @($aliases)
                    anonymousTags = $(if ($complete) { $image.tags } else { @() }); anonymousPlatforms = $(if ($complete) { @('linux/amd64', 'linux/arm64') } else { @() })
                } + $run) "$dir/$variant.promotion.json"
        }
    }
    $dir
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

function Get-NativeJob([string]$Key) { "containers / Native SDK $($Key -replace '-(amd64|arm64)$', ' ($1)')" }

$allNative = foreach ($variant in $variants) { "$variant-amd64"; "$variant-arm64" }
try {
    $nativeOk = @{ plan = 'success'; native = 'success' }
    $nativeFailed = @{ plan = 'success'; native = 'failure' }
    $failedArm = 'containers / Native SDK 10-11 (arm64)'
    $failure = @{ $failedArm = @{ conclusion = 'failure'; messages = @('Workload test failed: dotnet test exited with code 1 for net11.0 on linux/arm64.') } }

    # Pull request: every native verification passes.
    $markdown = Invoke-Report 'pr-success' Native (New-Needs $nativeOk 'plan') (New-Records 'pr-success' -Native $allNative) (New-Jobs 'pr-success' native) 'PR Flow'
    Assert-Contains $markdown @('### Test Environments Native Verification', 'The native quality gate passed. All 6 native verifications passed.', "Source revision: $revision",
        '| 10-11 | 10.0.405, 11.0.101 | Passed · 594.4 MiB | Passed · 574.7 MiB |') @('Unconfirmed', 'Failed', '#### Recovery')

    # Pull request: one native job fails, so its cell and the outcome report a failure.
    $markdown = Invoke-Report 'pr-failed' Native (New-Needs $nativeFailed 'plan') (New-Records 'pr-failed' -Native ($allNative -cne '10-11-arm64')) (New-Jobs 'pr-failed' native $failure) 'PR Flow'
    Assert-Contains $markdown @('The native quality gate failed. Native verifications: 5 passed, 1 failed.', $failedArm, $steps.native, 'Workload test failed', '#### Recovery')
    Assert-Row $markdown '10-11' @('Passed · 594.4 MiB', '**Failed**')

    # Failed rerun: attempt 2 failed but attempt 1 left a successful record. The stale record must not hide the failure.
    $rerun = @{ $failedArm = @{ conclusion = 'failure'; attempt = 2; messages = @('Runner lost communication with the server.') } }
    $markdown = Invoke-Report 'pr-failed-rerun' Native (New-Needs $nativeFailed 'plan') (New-Records 'pr-failed-rerun' -Native $allNative) (New-Jobs 'pr-failed-rerun' native $rerun) 'PR Flow'
    Assert-Contains $markdown @('5 passed, 1 failed') @('All 6')
    Assert-Row $markdown '10-11' @('**Failed**')

    # Rebuilt in attempt 2, but only the attempt-1 record survived: the result is unconfirmed, not passed.
    $rebuilt = @{ $failedArm = @{ attempt = 2 } }
    $markdown = Invoke-Report 'pr-unconfirmed' Native (New-Needs $nativeOk 'plan') (New-Records 'pr-unconfirmed' -Native $allNative) (New-Jobs 'pr-unconfirmed' native $rebuilt) 'PR Flow'
    Assert-Contains $markdown @('The native quality gate passed. Evidence is missing for 1 result, shown as unconfirmed below.') @('Failed', '#### Recovery')
    Assert-Row $markdown '10-11' @('**Unconfirmed** (evidence missing)')

    # A record for another revision or run is not evidence for this one.
    $stale = New-Records 'pr-stale' -Native $allNative
    $record = Get-Content -LiteralPath "$stale/10-amd64.native.json" -Raw | ConvertFrom-Json
    $record.revision = '0' * 40
    Save-Json $record "$stale/10-amd64.native.json"
    $record = Get-Content -LiteralPath "$stale/11-arm64.native.json" -Raw | ConvertFrom-Json
    $record.runId = '48899999999'
    Save-Json $record "$stale/11-arm64.native.json"
    $markdown = Invoke-Report 'pr-stale' Native (New-Needs $nativeOk 'plan') $stale (New-Jobs 'pr-stale' native) 'PR Flow'
    Assert-Contains $markdown @('Evidence is missing for 2 results')
    Assert-Row $markdown '10' @('**Unconfirmed**')
    Assert-Row $markdown '11' @('**Unconfirmed**')

    # The gate passed but no summary record was uploaded: reporting evidence is missing, the gate did not fail.
    $markdown = Invoke-Report 'pr-no-evidence' Native (New-Needs $nativeOk 'plan') (New-Records 'pr-no-evidence') (New-Jobs 'pr-no-evidence' native) 'PR Flow'
    Assert-Contains $markdown @('The native quality gate passed. Evidence is missing for 6 results') @('gate failed', 'Passed ·')

    # Pull request: planning fails before any native job runs.
    $markdown = Invoke-Report 'pr-plan-failed' Native (New-Needs @{ plan = 'failure'; native = 'skipped' } 'plan') (New-Records 'pr-plan') (New-Jobs 'pr-plan' @()) 'PR Flow'
    Assert-Contains $markdown @('could not be planned, so no native verification ran.') @('| Variant |')

    # Release: every stage succeeds and the draft is ready.
    $release = @{ 'release-source' = 'success'; containers = 'success'; assemble = 'success'; draft = 'success'; cleanup = 'success' }
    $markdown = Invoke-Report 'release-success' Release (New-Needs $release 'release-source') (New-Records 'release-success' -Native $allNative -Release $variants) (New-Jobs 'release-success' native, assemble) 'Release Flow'
    Assert-Contains $markdown @('### Test Environments Release v1.0.1', 'Draft release v1.0.1 is ready for review.', '#### Durable OCI release artifacts',
        "``$($digest['10-11'])``", '1.18 GiB (1 part)', '`10.0.405-11.0.101`, `10.0-11.0`, `10-11`', '| Create draft release | Succeeded |') @('Unconfirmed', 'Evidence is missing', '#### Recovery')

    # Release rerun: native exports and one packaged variant were reused from attempt 1, so their attempt-1 records stay valid evidence.
    $reused = @{}
    foreach ($key in $allNative) { $reused[(Get-NativeJob $key)] = @{ attempt = 2; step = 'skipped' } }
    $reused['Assemble and verify OCI index (SDK 10)'] = @{ attempt = 2; step = 'skipped' }
    $reused['Assemble and verify OCI index (SDK 11)'] = @{ attempt = 2 }
    $markdown = Invoke-Report 'release-rerun' Release (New-Needs $release 'release-source') (New-Records 'release-rerun' -Native $allNative -Release $variants -Attempts @{ 'release-11' = 2 }) (New-Jobs 'release-rerun' native, assemble $reused) 'Release Flow'
    Assert-Contains $markdown @('Draft release v1.0.1 is ready for review.') @('Unconfirmed', 'Evidence is missing')

    # Release: the draft succeeded but a summary record was lost. The outcome follows the workflow result; the cell is unconfirmed.
    $markdown = Invoke-Report 'release-missing-record' Release (New-Needs $release 'release-source') (New-Records 'release-missing' -Native $allNative -Release '10', '11') (New-Jobs 'release-missing' native, assemble) 'Release Flow'
    Assert-Contains $markdown @('Draft release v1.0.1 is ready for review.', 'Evidence is missing for 1 result') @('no draft release was created')
    Assert-Row $markdown '10-11' @('**Unconfirmed** (evidence missing)')

    # Release: one native job fails, so its variant is never assembled and no draft exists.
    $partial = @{ 'release-source' = 'success'; containers = 'failure'; assemble = 'skipped'; draft = 'skipped'; cleanup = 'skipped' }
    $noAssembly = @{}; foreach ($variant in $variants) { $noAssembly["Assemble and verify OCI index (SDK $variant)"] = @{ conclusion = 'skipped' } }
    $markdown = Invoke-Report 'release-native-failed' Release (New-Needs $partial 'release-source') (New-Records 'release-native' -Native ($allNative -cne '10-11-arm64')) (New-Jobs 'release-native' native, assemble ($failure + $noAssembly)) 'Release Flow'
    Assert-Contains $markdown @('Release incomplete; no draft release was created. Packaging: 3 skipped.', '| Native verification | Failed |',
        '| Create draft release | Skipped |', 'Re-run failed jobs', 'never rebuilt') @('is ready', 'Draft release: [')
    Assert-Row $markdown '10-11' @('**Failed**', 'Skipped')

    # Release: two variants were packaged before the third failed in assembly.
    $partial = @{ 'release-source' = 'success'; containers = 'success'; assemble = 'failure'; draft = 'skipped'; cleanup = 'skipped' }
    $assembly = @{ 'Assemble and verify OCI index (SDK 10-11)' = @{ conclusion = 'failure'; messages = @('Signed release provenance did not bind sha256:588b to release run 48900000001.') } }
    $markdown = Invoke-Report 'release-partial' Release (New-Needs $partial 'release-source') (New-Records 'release-partial' -Native $allNative -Release '10', '11') (New-Jobs 'release-partial' native, assemble $assembly) 'Release Flow'
    Assert-Contains $markdown @('Release incomplete; no draft release was created. Packaging: 2 passed, 1 failed.', 'Signed release provenance did not bind',
        '| Assemble and verify OCI indexes | Failed |') @('is ready')
    Assert-Row $markdown '10-11' @('| 10-11 | **Failed** | **Failed** | **Failed** | **Failed** |')
    Assert-Row $markdown '11' @('Passed')

    # Release: a verified export was lost after an upload failure. The run refuses to rebuild it and says how to recover.
    $partial = @{ 'release-source' = 'success'; containers = 'failure'; assemble = 'skipped'; draft = 'skipped'; cleanup = 'skipped' }
    $lost = @{ 'containers / Native SDK 11 (amd64)' = @{ conclusion = 'failure'; attempt = 2; step = $null
            messages = @('An earlier attempt verified this export, but its artifact was not preserved. Refusing to rebuild it.') } }
    $markdown = Invoke-Report 'release-export-lost' Release (New-Needs $partial 'release-source') (New-Records 'release-lost' -Native $allNative) (New-Jobs 'release-lost' native, assemble ($lost + $noAssembly)) 'Release Flow'
    Assert-Contains $markdown @('Refusing to rebuild it.', 'delete the tag and push it again')
    Assert-Row $markdown '11' @('**Failed**')

    # Release: the tag is rejected before planning.
    $rejected = @{ 'release-source' = 'failure'; containers = 'skipped'; assemble = 'skipped'; draft = 'skipped'; cleanup = 'skipped' }
    $jobs = Join-Path $workspace 'tag.jobs.json'
    Save-Json @(@{ name = 'Validate release tag and contracts'; conclusion = 'failure'; attempt = 1; step = 'Require a stable product tag in main history'
            messages = @('v1.0.1-rc.1 is not a stable vMAJOR.MINOR.PATCH product tag.') }) $jobs
    $markdown = Invoke-Report 'release-tag-rejected' Release (New-Needs $rejected 'release-source') (New-Records 'release-tag') $jobs 'Release Flow'
    Assert-Contains $markdown @('Release not started. The release tag or its contracts failed validation', 'do not reuse a published version') @('#### Native verification')

    # Deployment: every variant is verified, promoted and pulled anonymously.
    $deployOutputs = @{ revision = $revision; version = '1.0.1' }
    $deploy = @{ resolve = 'success'; verify = 'success'; promote = 'success' }
    $complete = @{ '10' = 'complete'; '11' = 'complete'; '10-11' = 'complete' }
    $markdown = Invoke-Report 'deploy-success' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-success' -Verified $variants -Promoted $complete) (New-Jobs 'deploy-success' verify, promote) 'Deploy Docker Hub images'
    Assert-Contains $markdown @('### Test Environments Deployment v1.0.1', 'Deployed. All 3 image variants were promoted', 'Originating release workflow: [Release Flow run 48800000001]',
        'amd64 393.7 MiB · arm64 381.4 MiB', 'Passed (amd64, arm64)', 'Passed (3 tags · amd64, arm64)', "| 10 | ``$($digest['10'])`` | ``10.0.405``, ``10.0``, ``10`` |") @('Unconfirmed', 'Not confirmed', '#### Recovery')

    # Deployment: promotion succeeded but the evidence record for one variant was lost. Deployed, with that result unconfirmed.
    $markdown = Invoke-Report 'deploy-missing-record' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-missing' -Verified $variants -Promoted @{ '10' = 'complete'; '11' = 'complete' }) (New-Jobs 'deploy-missing' verify, promote) 'Deploy Docker Hub images'
    Assert-Contains $markdown @('Deployed. All 3 image variants were promoted', 'Evidence is missing for 1 result') @('Not run', 'Not deployed')
    Assert-Row $markdown '10-11' @('**Unconfirmed** (evidence missing) (planned:')

    # Deployment: promotion stops after publishing the first alias of one variant. Partial aliases and idempotent recovery are reported.
    $deploy = @{ resolve = 'success'; verify = 'success'; promote = 'failure' }
    $stopped = @{ 'Promote verified OCI images to Docker Hub (SDK 10-11)' = @{ conclusion = 'failure'; messages = @('Digest-preserving promotion failed for docker://docker.io/codebeltnet/ubuntu-testrunner:10.0-11.0.') } }
    $promoted = @{ '10' = 'complete'; '11' = 'complete'; '10-11' = @('published', 'absent', 'other') }
    $markdown = Invoke-Report 'deploy-partial' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-partial' -Verified $variants -Promoted $promoted) (New-Jobs 'deploy-partial' verify, promote $stopped) 'Deploy Docker Hub images'
    Assert-Contains $markdown @('Partially deployed. Promotion did not complete (2 passed, 1 failed); 3 of 3 image variants have at least one alias on the verified digest.',
        'Digest-preserving promotion failed', 'Promotion is idempotent') @('All 3')
    Assert-Row $markdown '10-11' @('`10.0.405-11.0.101` published · `10.0-11.0` not published · `10-11` still on an earlier digest', '**Not confirmed** (promotion failed; 0 of 3 tags checked)') @('Not run')

    # Deployment: a promotion record from a failed earlier attempt is not evidence for the latest attempt.
    $staleAttempt = @{ 'Promote verified OCI images to Docker Hub (SDK 10-11)' = @{ conclusion = 'failure'; attempt = 2 } }
    $markdown = Invoke-Report 'deploy-stale-promotion' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-stale' -Verified $variants -Promoted $promoted) (New-Jobs 'deploy-stale' verify, promote $staleAttempt) 'Deploy Docker Hub images'
    Assert-Row $markdown '10-11' @('**Failed** (planned:', '**Not confirmed** (promotion failed; 0 of 3 tags checked)') @('published ·')

    # Deployment: verification fails, so nothing may be approved or promoted.
    $deploy = @{ resolve = 'success'; verify = 'failure'; promote = 'skipped' }
    $verifyFailed = @{ 'Verify durable OCI release artifacts (SDK 11)' = @{ conclusion = 'failure'; messages = @("OCI verifier digest 'sha256:7a2d' does not match the expected digest 'sha256:9c1e'.") } }
    foreach ($variant in $variants) { $verifyFailed["Promote verified OCI images to Docker Hub (SDK $variant)"] = @{ conclusion = 'skipped' } }
    $markdown = Invoke-Report 'deploy-verify-failed' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-verify' -Verified '10', '10-11') (New-Jobs 'deploy-verify' verify, promote $verifyFailed) 'Deploy Docker Hub images'
    Assert-Contains $markdown @('Not deployed. Verification did not pass (2 passed, 1 failed); promotion did not run, so nothing was pushed.', 'Do not approve', 'Do not rebuild or replace', 'does not match the expected digest')
    Assert-Row $markdown '11' @('**Failed**', 'Not run (promotion skipped)') @('Passed')

    # Deployment recovery for a v1.0.0-style release record without native verification fields reports them as not recorded.
    $deploy = @{ resolve = 'success'; verify = 'success'; promote = 'success' }
    $markdown = Invoke-Report 'deploy-legacy' Deployment (New-Needs $deploy 'resolve' $deployOutputs) (New-Records 'deploy-legacy' -Verified $variants -Promoted $complete -LegacyRelease) (New-Jobs 'deploy-legacy' verify, promote) 'Deploy Docker Hub images'
    Assert-Contains $markdown @('Not recorded in this release') @('Passed (amd64, arm64)')

    # Deployment: resolution fails before any variant is known.
    $deploy = @{ resolve = 'failure'; verify = 'skipped'; promote = 'skipped' }
    $markdown = Invoke-Report 'deploy-resolve-failed' Deployment (New-Needs $deploy 'resolve') (New-Records 'deploy-resolve') (New-Jobs 'deploy-resolve' @()) 'Deploy Docker Hub images'
    Assert-Contains $markdown @('could not be resolved as the approved published release', 'Source revision: Not resolved', 'from `main` with tag `v1.0.1`')
}
finally {
    Remove-Item -LiteralPath $workspace -Recurse -Force
}
'Reporting tests passed.'
