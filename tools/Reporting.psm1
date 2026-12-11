#requires -Version 7.4
# GitHub Actions Job Summaries for Test Environments, following the DocFX Write-ReleaseSummary layout.
# Every "Passed" comes from a record that a job writes only after its checks succeed.

$ErrorActionPreference = 'Stop'
$architectures = 'amd64', 'arm64'
$invariant = [cultureinfo]::InvariantCulture

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1GB) { return [string]::Format($invariant, '{0:0.00} GiB', $Bytes / 1GB) }
    [string]::Format($invariant, '{0:0.0} MiB', $Bytes / 1MB)
}

function Format-Result([string]$Result) {
    switch ($Result) {
        'success' { 'Succeeded' }
        'failure' { 'Failed' }
        'cancelled' { 'Cancelled' }
        'skipped' { 'Skipped' }
        'timed_out' { 'Timed out' }
        default { 'Not run' }
    }
}

function Format-Code([string[]]$Values) {
    (@($Values) | ForEach-Object { "``$_``" }) -join ', '
}

function Format-Text([string]$Text) {
    ($Text -replace '\s+', ' ' -replace '\|', '\|').Trim()
}

function Get-Field($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [Collections.IDictionary]) { return $Object[$Name] }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { $property.Value }
}

function Save-NativeRecord {
    param($Path, $Variant, $Architecture, [string[]]$Versions, $Revision, $Report)
    $image = $Report.Images[$Architecture]
    [ordered]@{
        variant = $Variant; platform = "linux/$Architecture"; versions = @($Versions); revision = $Revision
        manifestDigest = $image.Digest; layerBytes = [long]$image.LayerBytes; nativeVerified = $true
        runId = $env:GITHUB_RUN_ID; runAttempt = $env:GITHUB_RUN_ATTEMPT
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Path
}

function Read-RecordSet([string]$Directory, [string]$Suffix) {
    $records = @{}
    if ($Directory -and (Test-Path -LiteralPath $Directory -PathType Container)) {
        foreach ($file in Get-ChildItem -LiteralPath $Directory -Filter "*$Suffix" -File -Recurse) {
            $records[$file.Name.Substring(0, $file.Name.Length - $Suffix.Length)] = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
        }
    }
    $records
}

function Get-RunDiagnostics([string]$Repository, [string]$RunId) {
    # Report the latest execution of every finished job that did not succeed, with its failed step and error annotations.
    $pages = (& gh api --paginate --slurp "repos/$Repository/actions/runs/$RunId/jobs?filter=latest&per_page=100") -join "`n" | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'Unable to read workflow job results.' }
    foreach ($job in @($pages | ForEach-Object { $_.jobs })) {
        if ($job.conclusion -notin 'failure', 'cancelled', 'timed_out') { continue }
        $step = @($job.steps | Where-Object { $_.conclusion -in 'failure', 'cancelled', 'timed_out' }) | Select-Object -First 1
        $messages = @()
        $annotations = (& gh api "repos/$Repository/check-runs/$($job.id)/annotations") -join "`n"
        if ($LASTEXITCODE -eq 0 -and $annotations) {
            $messages = @($annotations | ConvertFrom-Json | Where-Object {
                    $_.annotation_level -eq 'failure' -and $_.message -notmatch '^Process completed with exit code \d+\.?$'
                } | ForEach-Object message | Select-Object -First 3)
        }
        [pscustomobject]@{ name = $job.name; conclusion = $job.conclusion; step = $step.name; url = $job.html_url; messages = $messages }
    }
}

function Format-Diagnostics($Diagnostics, [string[]]$Recovery) {
    $Diagnostics = @($Diagnostics | Where-Object { $_ })
    $Recovery = @($Recovery | Where-Object { $_ })
    $lines = [Collections.Generic.List[string]]::new()
    if ($Diagnostics.Count) {
        $lines.Add('#### Diagnostics')
        $lines.Add('')
        foreach ($job in $Diagnostics) {
            $where = if ($job.step) { " at step *$(Format-Text $job.step)*" } else { '' }
            $name = if ($job.url) { "[$($job.name)]($($job.url))" } else { $job.name }
            $state = if ($job.conclusion) { ": $((Format-Result $job.conclusion).ToLowerInvariant())$where" } else { '' }
            $lines.Add("- **$name**$state")
            foreach ($message in @($job.messages)) {
                $text = Format-Text $message
                if ($text.Length -gt 300) { $text = $text.Substring(0, 297) + '...' }
                $lines.Add("  - $text")
            }
        }
        $lines.Add('')
    }
    if ($Recovery.Count) {
        $lines.Add('#### Recovery')
        $lines.Add('')
        foreach ($step in $Recovery) { $lines.Add("- $step") }
        $lines.Add('')
    }
    $lines
}

function Test-NativeRecord($Record, $Revision) {
    $Record -and (Get-Field $Record 'nativeVerified') -eq $true -and (Get-Field $Record 'revision') -ceq $Revision
}

function Format-NativeTable($Plan, $NativeRecords, $Revision) {
    '| Variant | .NET SDKs | linux/amd64 | linux/arm64 |'
    '|---|---|---|---|'
    foreach ($image in $Plan) {
        $cells = foreach ($cpu in $architectures) {
            $record = $NativeRecords["$($image.variant)-$cpu"]
            if (Test-NativeRecord $record $Revision) { "Passed · $(Format-Size $record.layerBytes)" } else { '**Not verified**' }
        }
        "| $($image.variant) | $(@($image.versions) -join ', ') | $($cells[0]) | $($cells[1]) |"
    }
    ''
    'Sizes are the compressed layers of each platform image. A result is shown as passed only when the native job recorded a successful workload verification for this revision.'
    ''
}

function Format-Stages($Needs, [Collections.Specialized.OrderedDictionary]$Stages) {
    '| Stage | Result |'
    '|---|---|'
    foreach ($key in $Stages.Keys) { "| $($Stages[$key]) | $(Format-Result $Needs[$key].result) |" }
    ''
}

function Get-RunLink {
    "[$($env:GITHUB_WORKFLOW) run $($env:GITHUB_RUN_ID), attempt $($env:GITHUB_RUN_ATTEMPT)]($($env:GITHUB_SERVER_URL)/$($env:GITHUB_REPOSITORY)/actions/runs/$($env:GITHUB_RUN_ID))"
}

function Format-NativeReport {
    param($Plan, $Needs, $NativeRecords, $Revision, $Diagnostics)
    $Plan = @($Plan | Where-Object { $_ })
    $total = @($Plan).Count * $architectures.Count
    $passed = @($NativeRecords.Values | Where-Object { (Test-NativeRecord $_ $Revision) -and "$($_.variant)" -cin @($Plan.variant) }).Count
    $gate = $Needs['plan'].result -eq 'success' -and $Needs['native'].result -eq 'success'
    $outcome = if (-not $Plan) { 'Not verified. The SDK image matrix could not be planned, so no native verification ran.' }
    elseif ($gate -and $passed -eq $total) { "All $total native verifications passed." }
    else { "$passed of $total native verifications passed. The native quality gate fails." }
    '### Test Environments Native Verification'
    ''
    "- Outcome: $outcome"
    "- Source revision: $Revision"
    "- Workflow run: $(Get-RunLink)"
    ''
    if ($Plan) { Format-NativeTable $Plan $NativeRecords $Revision }
    $recovery = if (-not ($gate -and $passed -eq $total)) {
        'Fix the cause reported above and push a new commit.'
        'For a runner or network fault, use **Re-run failed jobs**. Pull request runs rebuild and verify again.'
    }
    Format-Diagnostics $Diagnostics $recovery
}

function Format-ReleaseReport {
    param($Plan, $Needs, $NativeRecords, $ReleaseRecords, $Tag, $Revision, $Diagnostics)
    $Plan = @($Plan | Where-Object { $_ })
    $packaged = @($Plan | Where-Object {
            $record = $ReleaseRecords["$($_.variant)"]
            $record -and (Get-Field $record 'integrityVerified') -eq $true -and (Get-Field $record 'provenanceVerified') -eq $true
        }).Count
    $total = @($Plan).Count
    $drafted = $Needs['draft'].result -eq 'success'
    $outcome = if ($drafted -and $packaged -eq $total -and $total) {
        $note = if ($Needs['cleanup'].result -ne 'success') { ' Transient artifact cleanup did not complete; the artifacts expire within 7 days.' } else { '' }
        "Draft release $Tag is ready for review. All $total image variants passed native verification, integrity and provenance checks.$note"
    }
    elseif (-not $total) { 'Release not started. The release tag or its contracts failed validation; nothing was built.' }
    elseif ($Needs['draft'].result -eq 'failure') { "Release incomplete. $packaged of $total image variants were packaged, but the draft release attachments were not verified." }
    else { "Release incomplete. $packaged of $total image variants were packaged; no draft release was created." }
    "### Test Environments Release $Tag"
    ''
    "- Outcome: $outcome"
    "- Source revision: $Revision"
    "- Release workflow: $(Get-RunLink)"
    if ($drafted) { "- Draft release: [$Tag]($($env:GITHUB_SERVER_URL)/$($env:GITHUB_REPOSITORY)/releases). Publish it to request approval for Docker Hub deployment." }
    ''
    if ($Plan) {
        '#### Native verification'
        ''
        Format-NativeTable $Plan $NativeRecords $Revision
        '#### Durable OCI release artifacts'
        ''
        '| Variant | OCI archive | Verified OCI index | Integrity | Provenance | Docker Hub tags after approval |'
        '|---|---|---|---|---|---|'
        foreach ($image in $Plan) {
            $record = $ReleaseRecords["$($image.variant)"]
            if (-not $record) {
                "| $($image.variant) | Not packaged | Not verified | Not verified | Not verified | $(Format-Code $image.tags) |"
                continue
            }
            $parts = @($record.parts).Count
            $integrity = if ((Get-Field $record 'integrityVerified') -eq $true) { 'Passed' } else { '**Not recorded**' }
            $provenance = if ((Get-Field $record 'provenanceVerified') -eq $true) { 'Passed' } else { '**Not recorded**' }
            "| $($image.variant) | $(Format-Size $record.archive.size) ($parts $(if ($parts -eq 1) { 'part' } else { 'parts' })) | ``$($record.indexDigest)`` | $integrity | $provenance | $(Format-Code $record.tags) |"
        }
        ''
    }
    '#### Release stages'
    ''
    Format-Stages $Needs ([ordered]@{
            'release-source' = 'Validate release tag and contracts'; containers = 'Native verification'
            assemble = 'Assemble and verify OCI indexes'; draft = 'Create draft release'; cleanup = 'Remove transient workflow artifacts'
        })
    $recovery = if (-not $drafted) {
        if ($Needs['release-source'].result -eq 'failure') {
            "Tag $Tag must be a stable ``vMAJOR.MINOR.PATCH`` tag on a commit in ``main`` history. Remove the tag and push a corrected one; do not reuse a published version."
        }
        else {
            'Use **Re-run failed jobs**. Verified native exports and packaged variants from earlier attempts are reused and never rebuilt.'
            'If a previously verified export has expired, the run refuses to rebuild it. Start a new patch release instead.'
        }
    }
    elseif ($Needs['cleanup'].result -ne 'success') { 'Optionally re-run **Remove transient workflow artifacts**. The draft release is already complete.' }
    Format-Diagnostics $Diagnostics $recovery
}

function Format-DeploymentReport {
    param($Plan, $Needs, $Verifications, $Promotions, $Tag, $Revision, $Diagnostics)
    $Plan = @($Plan | Where-Object { $_ })
    $total = @($Plan).Count
    $promoted = @($Plan | Where-Object { $Promotions["$($_.variant)"] }).Count
    $verified = @($Plan | Where-Object { $Verifications["$($_.variant)"] }).Count
    $outcome = if ($Needs['resolve'].result -eq 'skipped') { "Not deployed. Deployment runs only for a published stable release or a recovery dispatched from ``main``." }
    elseif (-not $Plan) { "Not deployed. Release $Tag could not be resolved as the approved published release; nothing was promoted." }
    elseif ($promoted -eq $total -and $Needs['promote'].result -eq 'success') { "Deployed. All $total image variants were promoted to Docker Hub by digest, and anonymous consumption passed." }
    elseif ($promoted) { "Partially deployed. $promoted of $total image variants were promoted to Docker Hub." }
    elseif ($verified -lt $total) { "Not deployed. $verified of $total image variants passed verification; nothing was promoted." }
    else { 'Not deployed. All image variants passed verification, but promotion did not complete.' }
    $registry = 'codebeltnet/ubuntu-testrunner'
    $origin = @($Verifications.Values | ForEach-Object { Get-Field $_ 'releaseRunId' } | Where-Object { $_ } | Select-Object -Unique)
    "### Test Environments Deployment $Tag"
    ''
    "- Outcome: $outcome"
    "- Source revision: $(if ($Revision) { $Revision } else { 'Not resolved' })"
    if ($origin.Count -eq 1) { "- Originating release workflow: [Release Flow run $($origin[0])]($($env:GITHUB_SERVER_URL)/$($env:GITHUB_REPOSITORY)/actions/runs/$($origin[0]))" }
    else { '- Originating release workflow: Not verified' }
    "- Deployment workflow: $(Get-RunLink)"
    "- Docker Hub repository: [$registry](https://hub.docker.com/r/$registry)"
    ''
    if ($Plan) {
        '#### Verified durable OCI release artifacts'
        ''
        '| Variant | .NET SDKs | OCI archive | Compressed image size | Native verification | Integrity | Provenance |'
        '|---|---|---|---|---|---|---|'
        foreach ($image in $Plan) {
            $record = $Verifications["$($image.variant)"]
            $versions = @($image.versions) -join ', '
            if (-not $record) {
                "| $($image.variant) | $versions | Not verified | Not measured | Not verified | Not verified | Not verified |"
                continue
            }
            $platforms = @($record.platforms)
            $sizes = ($platforms | ForEach-Object { "$($_.platform.Substring(6)) $(Format-Size $_.layerBytes)" }) -join ' · '
            $native = if (@($platforms | Where-Object { (Get-Field $_ 'nativeVerified') -eq $true }).Count -eq $architectures.Count) { 'Passed (amd64, arm64)' }
            else { 'Not recorded in this release' }
            $integrity = if ((Get-Field $record 'integrityVerified') -eq $true) { 'Passed' } else { '**Not verified**' }
            $provenance = if ((Get-Field $record 'provenanceVerified') -eq $true) { 'Passed' } else { '**Not verified**' }
            "| $($image.variant) | $versions | $(Format-Size $record.archive.size) | $sizes | $native | $integrity | $provenance |"
        }
        ''
        '#### Docker Hub promotion'
        ''
        '| Variant | Verified OCI index | Published tags | Anonymous consumption |'
        '|---|---|---|---|'
        foreach ($image in $Plan) {
            $verification = $Verifications["$($image.variant)"]
            $promotion = $Promotions["$($image.variant)"]
            $digest = if ($promotion) { "``$($promotion.indexDigest)``" } elseif ($verification) { "``$($verification.indexDigest)``" } else { 'Not verified' }
            if ($promotion) {
                "| $($image.variant) | $digest | $(Format-Code $promotion.tags) | Passed ($(@($promotion.anonymousTags).Count) tags · $((@($promotion.anonymousPlatforms) | ForEach-Object { $_.Substring(6) }) -join ', ')) |"
            }
            else { "| $($image.variant) | $digest | **Not confirmed** (planned: $(Format-Code $image.tags)) | Not run |" }
        }
        ''
    }
    '#### Deployment stages'
    ''
    Format-Stages $Needs ([ordered]@{
            resolve = 'Resolve approved published release'; verify = 'Verify durable OCI release artifacts'
            promote = 'Promote verified OCI images to Docker Hub'
        })
    $recovery = if ($Needs['resolve'].result -eq 'failure') {
        "Confirm $Tag is the highest published immutable stable release, its attachments are complete and Production requires a reviewer."
        "Then run **Deploy Docker Hub images** from ``main`` with tag ``$Tag``."
    }
    elseif ($Needs['verify'].result -in 'failure', 'cancelled') {
        'Do not approve the Production deployment. Nothing was promoted.'
        'For a transient download or network fault, use **Re-run failed jobs**. For an integrity or provenance failure, investigate the release. Do not rebuild or replace its assets.'
    }
    elseif ($Needs['promote'].result -in 'failure', 'cancelled') {
        "Use **Re-run failed jobs**, or run **Deploy Docker Hub images** from ``main`` with tag ``$Tag``."
        'Promotion is idempotent. Tags that already resolve to the verified digest are left unchanged, and a conflicting version tag is never overwritten.'
    }
    Format-Diagnostics $Diagnostics $recovery
}

function Write-StepSummary([string[]]$Lines, [string]$Path = $env:GITHUB_STEP_SUMMARY) {
    $markdown = ($Lines -join "`n").TrimEnd() + "`n"
    if ($Path) { Add-Content -LiteralPath $Path -Value $markdown -Encoding utf8NoBOM }
    else { $markdown }
}

Export-ModuleMember -Function Format-Size, Save-NativeRecord, Read-RecordSet, Get-RunDiagnostics, Format-NativeReport, Format-ReleaseReport, Format-DeploymentReport, Write-StepSummary
