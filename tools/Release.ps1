#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Assemble', 'Pack', 'Draft', 'Resolve', 'Restore', 'Promote', 'Cleanup')]
    [string]$Command,
    [string]$Variant,
    [string]$Tag = $env:RELEASE_TAG,
    [string]$Revision = $env:RELEASE_REVISION,
    [string]$Bundle,
    [string]$ExpectedDigest,
    [string]$RunId = $env:GITHUB_RUN_ID
)

$ErrorActionPreference = 'Stop'
function Write-WorkflowError {
    # Workflow commands must reach the runner's stdout directly; pipeline output can be captured by callers.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Emits a GitHub Actions workflow command.')]
    param([string]$Title, [string]$Message)
    Write-Host "::error title=$Title::$($Message -replace '%', '%25' -replace '\r?\n', '%0A')"
}
# Surface the reason as an annotation so the workflow's Job Summary can report it.
trap { Write-WorkflowError "Release $Command failed" "$_"; break }
Import-Module "$PSScriptRoot/Oci.psm1"
Import-Module "$PSScriptRoot/ReleaseAssets.psm1"
$repository = $env:GITHUB_REPOSITORY
$registry = 'docker.io/codebeltnet/ubuntu-testrunner'
$stableTag = '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if ($Tag -cnotmatch $stableTag) { throw 'Expected a stable release tag.' }
if ($Variant -and $Variant -cnotmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$') { throw 'Invalid SDK variant.' }
$version = $Tag.Substring(1)
$archive = Join-Path (Get-Location) "out/$Variant.oci.tar"
$assets = Join-Path (Get-Location) 'assets'
$recordName = "$Variant.release.json"
$bundleName = "$Variant.provenance.jsonl"

function Get-GitHubJson([string[]]$Arguments) {
    (Invoke-Checked gh $Arguments) -join "`n" | ConvertFrom-Json -Depth 100
}

function Get-Releases {
    foreach ($page in (Get-GitHubJson @('api', '--paginate', '--slurp', "repos/$repository/releases?per_page=100"))) { $page }
}

function Get-ReleaseAssets($Release) {
    foreach ($page in (Get-GitHubJson @('api', '--paginate', '--slurp', "repos/$repository/releases/$($Release.id)/assets?per_page=100"))) { $page }
}

function Get-ApprovedRelease {
    $published = @(Get-Releases | Where-Object { -not $_.draft -and -not $_.prerelease -and $_.tag_name -cmatch $stableTag } |
        Sort-Object { [version]$_.tag_name.Substring(1) } -Descending)
    if (-not $published -or $published[0].tag_name -cne $Tag -or -not $published[0].immutable) {
        throw "$Tag must be the highest published stable product version and immutable."
    }
    $published[0]
}

function Get-ReleasePlan {
    $manifest = [IO.Path]::GetTempFileName()
    try {
        Invoke-Checked git @('show', "${Revision}:.github/sdk-versions.json") | Set-Content -LiteralPath $manifest
        & "$PSScriptRoot/Get-ImagePlan.ps1" -Manifest $manifest -AsJson | ConvertFrom-Json
    }
    finally { Remove-Item -LiteralPath $manifest }
}

function Assert-ReleaseRevision {
    $tagRevision = Invoke-Checked git @('rev-parse', "refs/tags/$Tag^{commit}")
    if ($tagRevision -cne $Revision) { throw "Release $Tag does not identify revision $Revision." }
    Invoke-Checked git @('merge-base', '--is-ancestor', $Revision, 'origin/main')
}

function Read-Record($Path, $Image) {
    $record = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    $name = "$($Image.variant).oci.tar"
    if ($record.tag -cne $Tag -or $record.revision -cne $Revision -or $record.variant -cne $Image.variant -or
        $record.runId -notmatch '^[1-9][0-9]*$' -or $record.indexDigest -cnotmatch '^sha256:[0-9a-f]{64}$' -or
        $record.archive.name -cne $name -or $record.bundle.name -cne "$($Image.variant).provenance.jsonl" -or
        -not $record.parts -or ($record.tags -join ',') -cne ($Image.tags -join ',') -or
        ($record.platforms -and ($record.platforms.platform -join ',') -cne 'linux/amd64,linux/arm64')) {
        throw "Invalid release record for $($Image.variant)."
    }
    for ($i = 0; $i -lt $record.parts.Count; $i++) {
        $part = $record.parts[$i]
        $expectedName = if ($record.parts.Count -eq 1) { $name } else { '{0}.part{1:D3}' -f $name, $i }
        if ($part.name -cne $expectedName -or $part.size -le 0 -or $part.size -ge 2GB) { throw "Invalid OCI archive part at position $i." }
    }
    $record
}

function Confirm-Provenance($Report, $Attestation, $OriginRun) {
    $results = Get-GitHubJson @('attestation', 'verify', $Report.Path, '--bundle', $Attestation, '--repo', $repository,
        '--signer-workflow', "$repository/.github/workflows/release.yml", '--source-ref', "refs/tags/$Tag",
        '--source-digest', $Revision, '--predicate-type', 'https://slsa.dev/provenance/v1',
        '--deny-self-hosted-runners', '--format', 'json')
    $runPrefix = [regex]::Escape("https://github.com/$repository/actions/runs/$OriginRun/attempts/")
    foreach ($result in $results) {
        $verification = $result.verificationResult
        if ($verification.signature.certificate.runInvocationURI -cmatch "^${runPrefix}[1-9][0-9]*$" -and
            ($verification.statement.subject | Where-Object { $_.name -ceq $registry -and
                "sha256:$($_.digest.sha256)" -ceq $Report.Digest })) { return }
    }
    throw "Signed release provenance did not bind $($Report.Digest) to release run $OriginRun."
}

function Save-ReleaseAsset($Name, $Path) {
    Invoke-Checked gh @('release', 'download', $Tag, '--repo', $repository, '--pattern', $Name, '--output', $Path, '--clobber')
}

function Write-OutputValue($Name, $Value) {
    if ($env:GITHUB_OUTPUT) { "$Name=$Value" >> $env:GITHUB_OUTPUT }
}

switch ($Command) {
    'Assemble' {
        New-Item -ItemType Directory -Force (Split-Path -Parent $archive) | Out-Null
        $report = Join-RunnerArchives "inputs/native-$Variant-amd64/image.tar" "inputs/native-$Variant-arm64/image.tar" $archive $version $Revision
        Write-OutputValue 'digest' $report.Digest
    }
    'Pack' {
        $report = Get-VerifiedIndex "$archive.layout" @('amd64', 'arm64') $Revision
        Assert-VerifierDigest $report.Digest $ExpectedDigest
        Confirm-Provenance $report $Bundle $RunId
        $image = Get-ReleasePlan | Where-Object variant -CEQ $Variant
        if (-not $image) { throw "Unknown release variant '$Variant'." }
        New-Item -ItemType Directory -Force $assets | Out-Null
        Copy-Item -LiteralPath $Bundle -Destination "$assets/$bundleName"
        $platforms = @(Get-NativePlatforms $report (Join-Path (Get-Location) 'inputs') $Variant $Revision $RunId)
        # Integrity and provenance are recorded as verified only after the checks above have passed.
        $record = [ordered]@{
            tag = $Tag; revision = $Revision; variant = $Variant; tags = $image.tags; runId = $RunId; runAttempt = $env:GITHUB_RUN_ATTEMPT
            indexDigest = $report.Digest; archive = Get-AssetRecord $archive
            bundle = Get-AssetRecord "$assets/$bundleName"; parts = @(Save-ArchiveParts $archive $assets)
            versions = @($image.versions); platforms = $platforms; integrityVerified = $true; provenanceVerified = $true
        }
        $record | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$assets/$recordName"
    }
    'Draft' {
        Assert-ReleaseRevision
        $files = foreach ($image in Get-ReleasePlan) {
            $path = "$assets/$($image.variant).release.json"
            $record = Read-Record $path $image
            if ($record.runId -cne $RunId) { throw "Wrong originating release run for $($image.variant)." }
            Get-AssetRecord $path
            foreach ($asset in @($record.parts) + $record.bundle) {
                $actual = Get-AssetRecord "$assets/$($asset.name)"
                Assert-AssetRecord $actual $asset
                $actual
            }
        }
        $release = Get-Releases | Where-Object tag_name -CEQ $Tag
        if (-not $release) {
            $release = Get-GitHubJson @('api', '--method', 'POST', "repos/$repository/releases",
                '-f', "tag_name=$Tag", '-f', "name=$Tag", '-F', 'draft=true', '-F', 'generate_release_notes=true')
        }
        if (@($release).Count -ne 1 -or -not $release.draft -or $release.prerelease) { throw "Expected one stable draft for $Tag." }
        $attached = @(Get-ReleaseAssets $release)
        foreach ($existing in $attached) {
            $expected = $files | Where-Object { $_.name -ceq $existing.name }
            if ($expected -and $existing.state -eq 'starter' -and $existing.size -eq 0) {
                # GitHub can leave this empty placeholder after a failed upload.
                Invoke-Checked gh @('api', '--method', 'DELETE', "repos/$repository/releases/assets/$($existing.id)")
                continue
            }
            Assert-AssetRecord $existing $expected
        }
        $attached = @(Get-ReleaseAssets $release)
        foreach ($file in $files) {
            if ($file.name -cin $attached.name) { continue }
            Invoke-Checked gh @('release', 'upload', $Tag, "$assets/$($file.name)", '--repo', $repository)
        }
        $attached = @(Get-ReleaseAssets $release)
        if ($attached.Count -ne $files.Count) { throw 'Unexpected draft release attachment count.' }
        foreach ($file in $files) { Assert-AssetRecord ($attached | Where-Object name -CEQ $file.name) $file }
        Write-Host "Draft $Tag has $($files.Count) verified attachments."
    }
    'Resolve' {
        $release = Get-ApprovedRelease
        $environment = Get-GitHubJson @('api', "repos/$repository/environments/Production")
        if (-not ($environment.protection_rules | Where-Object { $_.type -eq 'required_reviewers' -and $_.reviewers })) {
            throw 'The Production environment requires a reviewer protection rule.'
        }
        $Revision = Invoke-Checked git @('rev-parse', "refs/tags/$Tag^{commit}")
        Assert-ReleaseRevision
        $plan = @(Get-ReleasePlan)
        $attached = @(Get-ReleaseAssets $release)
        $expected = foreach ($image in $plan) {
            $path = [IO.Path]::GetTempFileName()
            try {
                $name = "$($image.variant).release.json"
                Save-ReleaseAsset $name $path
                $actual = Get-AssetRecord $path
                $actual.name = $name
                Assert-AssetRecord $actual ($attached | Where-Object name -CEQ $name)
                $record = Read-Record $path $image
                $name
                foreach ($asset in @($record.parts) + $record.bundle) {
                    Assert-AssetRecord ($attached | Where-Object name -CEQ $asset.name) $asset
                    $asset.name
                }
            }
            finally { Remove-Item -LiteralPath $path }
        }
        if ($attached.Count -ne $expected.Count) { throw 'Unexpected published release attachment count.' }
        Write-OutputValue 'images' (ConvertTo-Json -InputObject $plan -Depth 5 -Compress)
        Write-OutputValue 'revision' $Revision
        Write-OutputValue 'version' $version
        Write-OutputValue 'deployment-sha' (Invoke-Checked git @('rev-parse', 'HEAD'))
    }
    'Restore' {
        $null = Get-ApprovedRelease
        Assert-ReleaseRevision
        $image = Get-ReleasePlan | Where-Object variant -CEQ $Variant
        New-Item -ItemType Directory -Force $assets, (Split-Path -Parent $archive) | Out-Null
        Save-ReleaseAsset $recordName "$assets/$recordName"
        $record = Read-Record "$assets/$recordName" $image
        foreach ($asset in @($record.parts) + $record.bundle) { Save-ReleaseAsset $asset.name "$assets/$($asset.name)" }
        Assert-AssetRecord (Get-AssetRecord "$assets/$bundleName") $record.bundle
        Restore-ArchiveParts $record $assets $archive
        Expand-VerifiedOci $archive "$archive.layout"
        $report = Get-VerifiedIndex "$archive.layout" @('amd64', 'arm64') $Revision
        if ($report.Digest -cne $record.indexDigest) { throw 'Restored OCI index digest differs from the release record.' }
        Confirm-Provenance $report "$assets/$bundleName" $record.runId
        "$($record.archive.digest.Substring(7))  $([IO.Path]::GetFileName($archive))" | Set-Content -LiteralPath "$archive.sha256"
        [ordered]@{
            variant = $Variant; tag = $Tag; revision = $Revision; releaseRunId = $record.runId; indexDigest = $report.Digest
            runId = $RunId; runAttempt = $env:GITHUB_RUN_ATTEMPT
            versions = @($image.versions); archive = $record.archive; parts = @($record.parts).Count
            platforms = @(foreach ($cpu in 'amd64', 'arm64') {
                    [ordered]@{ platform = "linux/$cpu"; manifestDigest = $report.Images[$cpu].Digest; layerBytes = [long]$report.Images[$cpu].LayerBytes
                        nativeVerified = ($record.platforms | Where-Object platform -CEQ "linux/$cpu").nativeVerified -eq $true }
                })
            integrityVerified = $true; provenanceVerified = $true
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "out/$Variant.verification.json"
        Write-OutputValue 'digest' $report.Digest
    }
    'Promote' {
        $image = Get-ReleasePlan | Where-Object variant -CEQ $Variant
        # Record promotion evidence even when promotion stops part-way, so the summary shows which aliases were published.
        $evidence = [ordered]@{
            variant = $Variant; revision = $Revision; repository = $registry; indexDigest = $ExpectedDigest; tags = @($image.tags)
            runId = $RunId; runAttempt = $env:GITHUB_RUN_ATTEMPT; complete = $false; aliases = @(); anonymousTags = @(); anonymousPlatforms = @()
        }
        try {
            $record = Read-Record "$assets/$recordName" $image
            Assert-VerifierDigest $record.indexDigest $ExpectedDigest
            $promotion = @{ Archive = $archive; Reference = $version; Repository = $registry; Tags = $image.tags
                Digest = $ExpectedDigest; BeforeWrite = { $null = Get-ApprovedRelease } }
            Publish-RunnerAliases @promotion
            # Verify public manifest lookup and both platform layer pulls without credentials.
            foreach ($alias in $image.tags) {
                $raw = Join-Path $env:RUNNER_TEMP 'public-index.json'
                & skopeo inspect --no-creds --raw "docker://${registry}:$alias" > $raw
                if ($LASTEXITCODE -ne 0 -or "sha256:$(Get-Sha256 $raw)" -cne $ExpectedDigest) { throw "Anonymous resolution of $alias failed." }
                $evidence.anonymousTags += $alias
            }
            foreach ($cpu in 'amd64', 'arm64') {
                Invoke-Checked skopeo @('--override-arch', $cpu, 'copy', '--src-no-creds',
                    "docker://$registry@$ExpectedDigest", "dir:$env:RUNNER_TEMP/public-$cpu")
                $evidence.anonymousPlatforms += "linux/$cpu"
            }
            $evidence.complete = $true
        }
        finally {
            # Report what each alias resolves to now. Recovery is idempotent, so this is the state a rerun starts from.
            $evidence.aliases = @(foreach ($alias in $image.tags) {
                    $state = 'unknown'
                    try {
                        $raw = Join-Path $env:RUNNER_TEMP 'alias-index.json'
                        $errors = Join-Path $env:RUNNER_TEMP 'alias-error.txt'
                        & skopeo inspect --raw "docker://${registry}:$alias" > $raw 2> $errors
                        if ($LASTEXITCODE -eq 0) { $state = if ("sha256:$(Get-Sha256 $raw)" -ceq $ExpectedDigest) { 'published' } else { 'other' } }
                        elseif ((Get-Content -LiteralPath $errors -Raw) -match '(?i)manifest unknown|name unknown') { $state = 'absent' }
                    }
                    catch { $state = 'unknown' }
                    [ordered]@{ tag = $alias; state = $state }
                })
            $evidence | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "out/$Variant.promotion.json"
        }
    }
    'Cleanup' {
        foreach ($page in (Get-GitHubJson @('api', '--paginate', '--slurp', "repos/$repository/actions/runs/$RunId/artifacts?per_page=100"))) {
            foreach ($artifact in $page.artifacts | Where-Object name -Match '^(native-(?!record-)|release-assets-)') {
                Invoke-Checked gh @('api', '--method', 'DELETE', "repos/$repository/actions/artifacts/$($artifact.id)")
            }
        }
    }
}
