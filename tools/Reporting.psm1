#requires -Version 7.4
# GitHub Actions Job Summaries for Test Environments, following the DocFX Write-ReleaseSummary layout.
# Outcomes come from the workflow's job results. A result is "Passed" only when the latest execution of its job
# succeeded and the evidence record that execution wrote (or reused) is present for this run and revision.

$ErrorActionPreference = 'Stop'
$architectures = 'amd64', 'arm64'
$invariant = [cultureinfo]::InvariantCulture
$nativeStep = 'Build and verify the exact native OCI export'
$packStep = 'Verify the originating workflow signature and package the archive'
$restoreStep = 'Reconstruct and verify the exact release archive and originating signature'
$promoteStep = 'Authenticate, promote without rebuild, and verify anonymous consumption'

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

function Get-RunJobs([string]$Repository, [string]$RunId) {
    # The latest execution of every job in the run, with step results, and error annotations for jobs that did not succeed.
    $pages = (& gh api --paginate --slurp "repos/$Repository/actions/runs/$RunId/jobs?filter=latest&per_page=100") -join "`n" | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'Unable to read workflow job results.' }
    foreach ($job in @($pages | ForEach-Object { $_.jobs })) {
        $steps = [ordered]@{}
        foreach ($step in @($job.steps)) { $steps[$step.name] = $step.conclusion }
        $failed = @($job.steps | Where-Object { $_.conclusion -in 'failure', 'cancelled', 'timed_out' }) | Select-Object -First 1
        $messages = @()
        if ($job.conclusion -in 'failure', 'cancelled', 'timed_out') {
            $annotations = (& gh api "repos/$Repository/check-runs/$($job.id)/annotations") -join "`n"
            if ($LASTEXITCODE -eq 0 -and $annotations) {
                $messages = @($annotations | ConvertFrom-Json | Where-Object {
                        $_.annotation_level -eq 'failure' -and $_.message -notmatch '^Process completed with exit code \d+\.?$'
                    } | ForEach-Object message | Select-Object -First 3)
            }
        }
        [pscustomobject]@{ name = $job.name; conclusion = $job.conclusion; attempt = [int]$job.run_attempt; steps = $steps
            step = $failed.name; url = $job.html_url; messages = $messages }
    }
}

function Find-Job($Jobs, [string]$Name) {
    @($Jobs | Where-Object { $_.name -and ($_.name -ceq $Name -or $_.name.EndsWith(" / $Name", [StringComparison]::Ordinal)) }) | Select-Object -First 1
}

function Get-EvidenceState {
    # Correlate an evidence record with the latest execution of the job that produces it.
    # passed: the job succeeded and its record belongs to this run and to the execution that wrote or reused it.
    # failed, cancelled, skipped: the job's own result, whatever records exist.
    # unconfirmed: the job succeeded (or its result is unknown) but matching evidence is missing.
    param($Jobs, [string]$Name, $Record, [string]$Step, [string]$Revision)
    $job = Find-Job $Jobs $Name
    $state = if ($job) { $job.conclusion } else { $null }
    switch ($state) {
        { $_ -in 'failure', 'timed_out' } { return 'failed' }
        'cancelled' { return 'cancelled' }
        'skipped' { return 'skipped' }
        'success' { }
        default { return 'unconfirmed' }
    }
    if (-not $Record -or "$(Get-Field $Record 'runId')" -cne "$env:GITHUB_RUN_ID") { return 'unconfirmed' }
    if ($Revision -and (Get-Field $Record 'revision') -cne $Revision) { return 'unconfirmed' }
    $attempt = [int](Get-Field $Record 'runAttempt')
    # A skipped producing step means the job reused evidence written by an earlier attempt of this run.
    $reused = (Get-Field $job.steps $Step) -eq 'skipped'
    if (($reused -and $attempt -le $job.attempt -and $attempt -ge 1) -or (-not $reused -and $attempt -eq $job.attempt)) { 'passed' } else { 'unconfirmed' }
}

function Format-State([string]$State, [string]$Passed = 'Passed') {
    switch ($State) {
        'passed' { $Passed }
        'failed' { '**Failed**' }
        'cancelled' { '**Cancelled**' }
        'skipped' { 'Skipped' }
        default { '**Unconfirmed** (evidence missing)' }
    }
}

function Format-Count($States) {
    $parts = foreach ($name in 'passed', 'failed', 'cancelled', 'skipped', 'unconfirmed') {
        $count = @($States | Where-Object { $_ -eq $name }).Count
        if ($count) { "$count $name" }
    }
    $parts -join ', '
}

function Format-Diagnostics($Jobs, [string[]]$Recovery) {
    $failed = @($Jobs | Where-Object { $_ -and (-not $_.conclusion -and $_.messages -or $_.conclusion -in 'failure', 'cancelled', 'timed_out') })
    $Recovery = @($Recovery | Where-Object { $_ })
    $lines = [Collections.Generic.List[string]]::new()
    if ($failed.Count) {
        $lines.Add('#### Diagnostics')
        $lines.Add('')
        foreach ($job in $failed) {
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

function Get-NativeStates($Plan, $Jobs, $NativeRecords, $Revision) {
    $states = @{}
    foreach ($image in $Plan) {
        foreach ($cpu in $architectures) {
            $key = "$($image.variant)-$cpu"
            $states[$key] = Get-EvidenceState $Jobs "Native SDK $($image.variant) ($cpu)" $NativeRecords[$key] $nativeStep $Revision
        }
    }
    $states
}

function Format-NativeTable($Plan, $States, $NativeRecords) {
    '| Variant | .NET SDKs | linux/amd64 | linux/arm64 |'
    '|---|---|---|---|'
    foreach ($image in $Plan) {
        $cells = foreach ($cpu in $architectures) {
            $key = "$($image.variant)-$cpu"
            Format-State $States[$key] "Passed · $(Format-Size (Get-Field $NativeRecords[$key] 'layerBytes'))"
        }
        "| $($image.variant) | $(@($image.versions) -join ', ') | $($cells[0]) | $($cells[1]) |"
    }
    ''
    'Sizes are the compressed layers of each platform image. A result is passed only when the latest execution of its native job succeeded and recorded the workload verification for this run and revision.'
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

function Get-EvidenceNote($States) {
    $missing = @($States | Where-Object { $_ -eq 'unconfirmed' }).Count
    if ($missing) { " Evidence is missing for $missing $(if ($missing -eq 1) { 'result' } else { 'results' }), shown as unconfirmed below." } else { '' }
}

function Format-NativeReport {
    param($Plan, $Needs, $Jobs, $NativeRecords, $Revision)
    $Plan = @($Plan | Where-Object { $_ })
    $states = Get-NativeStates $Plan $Jobs $NativeRecords $Revision
    $gate = $Needs['plan'].result -eq 'success' -and $Needs['native'].result -eq 'success'
    $outcome = if ($gate) {
        if (@($states.Values | Where-Object { $_ -ne 'passed' }).Count) { "The native quality gate passed.$(Get-EvidenceNote $states.Values)" }
        else { "The native quality gate passed. All $($states.Count) native verifications passed." }
    }
    elseif (-not $Plan) { 'The native quality gate failed. The SDK image matrix could not be planned, so no native verification ran.' }
    else { "The native quality gate failed. Native verifications: $(Format-Count $states.Values)." }
    '### Test Environments Native Verification'
    ''
    "- Outcome: $outcome"
    "- Source revision: $Revision"
    "- Workflow run: $(Get-RunLink)"
    ''
    if ($Plan) { Format-NativeTable $Plan $states $NativeRecords }
    $recovery = if (-not $gate) {
        'Fix the cause reported above and push a new commit.'
        'For a runner or network fault, use **Re-run failed jobs**. Pull request runs build and verify again.'
    }
    Format-Diagnostics $Jobs $recovery
}

function Format-ReleaseReport {
    param($Plan, $Needs, $Jobs, $NativeRecords, $ReleaseRecords, $Tag, $Revision)
    $Plan = @($Plan | Where-Object { $_ })
    $nativeStates = Get-NativeStates $Plan $Jobs $NativeRecords $Revision
    $packStates = @{}
    foreach ($image in $Plan) {
        $packStates["$($image.variant)"] = Get-EvidenceState $Jobs "Assemble and verify OCI index (SDK $($image.variant))" $ReleaseRecords["$($image.variant)"] $packStep $Revision
    }
    $total = $Plan.Count
    $drafted = $Needs['draft'].result -eq 'success'
    $outcome = if ($drafted) {
        $note = Get-EvidenceNote (@($nativeStates.Values) + @($packStates.Values))
        if ($Needs['cleanup'].result -ne 'success') { $note += ' Transient artifact cleanup did not complete; the artifacts expire within 7 days.' }
        "Draft release $Tag is ready for review. Every image variant passed native verification, integrity and provenance checks.$note"
    }
    elseif (-not $total) { 'Release not started. The release tag or its contracts failed validation; nothing was built.' }
    elseif ($Needs['draft'].result -eq 'failure') { "Release incomplete. The draft release attachments were not verified. Packaging: $(Format-Count $packStates.Values)." }
    else { "Release incomplete; no draft release was created. Packaging: $(Format-Count $packStates.Values)." }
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
        Format-NativeTable $Plan $nativeStates $NativeRecords
        '#### Durable OCI release artifacts'
        ''
        '| Variant | OCI archive | Verified OCI index | Integrity | Provenance | Docker Hub tags after approval |'
        '|---|---|---|---|---|---|'
        foreach ($image in $Plan) {
            $record = $ReleaseRecords["$($image.variant)"]
            $state = $packStates["$($image.variant)"]
            if ($state -ne 'passed') {
                $cell = Format-State $state
                "| $($image.variant) | $cell | $cell | $cell | $cell | $(Format-Code $image.tags) |"
                continue
            }
            $parts = @($record.parts).Count
            $integrity = if ((Get-Field $record 'integrityVerified') -eq $true) { 'Passed' } else { Format-State 'unconfirmed' }
            $provenance = if ((Get-Field $record 'provenanceVerified') -eq $true) { 'Passed' } else { Format-State 'unconfirmed' }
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
            'If a verified native export was not preserved, the run refuses to rebuild it. No release exists yet, so delete the tag and push it again to start a new release run.'
        }
    }
    elseif ($Needs['cleanup'].result -ne 'success') { 'Optionally re-run **Remove transient workflow artifacts**. The draft release is already complete.' }
    Format-Diagnostics $Jobs $recovery
}

function Format-Alias($Alias) {
    switch ($Alias.state) {
        'published' { "``$($Alias.tag)`` published" }
        'absent' { "``$($Alias.tag)`` not published" }
        'other' { "``$($Alias.tag)`` still on an earlier digest" }
        default { "``$($Alias.tag)`` unknown" }
    }
}

function Format-DeploymentReport {
    param($Plan, $Needs, $Jobs, $Verifications, $Promotions, $Tag, $Revision)
    $Plan = @($Plan | Where-Object { $_ })
    $total = $Plan.Count
    $verifyStates = @{}; $promoteStates = @{}
    foreach ($image in $Plan) {
        $variant = "$($image.variant)"
        $verifyStates[$variant] = Get-EvidenceState $Jobs "Verify durable OCI release artifacts (SDK $variant)" $Verifications[$variant] $restoreStep $Revision
        $promoteStates[$variant] = Get-EvidenceState $Jobs "Promote verified OCI images to Docker Hub (SDK $variant)" $Promotions[$variant] $promoteStep $Revision
        # A failed promotion still leaves evidence of the aliases it reached, written by that same execution.
        $job = Find-Job $Jobs "Promote verified OCI images to Docker Hub (SDK $variant)"
        $record = $Promotions[$variant]
        if (-not $job -or -not $record -or "$(Get-Field $record 'runId')" -cne "$env:GITHUB_RUN_ID" -or [int](Get-Field $record 'runAttempt') -ne $job.attempt) {
            $Promotions.Remove($variant)
        }
        elseif ($promoteStates[$variant] -eq 'passed' -and (Get-Field $record 'complete') -ne $true) { $promoteStates[$variant] = 'unconfirmed' }
    }
    $published = @($Promotions.Values | Where-Object { @($_.aliases | Where-Object state -EQ 'published').Count }).Count
    $outcome = if ($Needs['resolve'].result -eq 'skipped') { 'Not deployed. Deployment runs only for a published stable release or a recovery dispatched from `main`.' }
    elseif (-not $total) { "Not deployed. Release $Tag could not be resolved as the approved published release; nothing was promoted." }
    elseif ($Needs['promote'].result -eq 'success') {
        "Deployed. All $total image variants were promoted to Docker Hub by digest, and anonymous consumption passed.$(Get-EvidenceNote (@($verifyStates.Values) + @($promoteStates.Values)))"
    }
    elseif ($Needs['verify'].result -ne 'success') { "Not deployed. Verification did not pass ($(Format-Count $verifyStates.Values)); promotion did not run, so nothing was pushed." }
    elseif ($published) { "Partially deployed. Promotion did not complete ($(Format-Count $promoteStates.Values)); $published of $total image variants have at least one alias on the verified digest." }
    else { "Not deployed. Promotion did not complete ($(Format-Count $promoteStates.Values)); no alias is confirmed on the verified digest." }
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
            $variant = "$($image.variant)"
            $versions = @($image.versions) -join ', '
            if ($verifyStates[$variant] -ne 'passed') {
                $cell = Format-State $verifyStates[$variant]
                "| $variant | $versions | $cell | $cell | $cell | $cell | $cell |"
                continue
            }
            $record = $Verifications[$variant]
            $platforms = @($record.platforms)
            $sizes = ($platforms | ForEach-Object { "$($_.platform.Substring(6)) $(Format-Size $_.layerBytes)" }) -join ' · '
            $native = if (@($platforms | Where-Object { (Get-Field $_ 'nativeVerified') -eq $true }).Count -eq $architectures.Count) { 'Passed (amd64, arm64)' }
            else { 'Not recorded in this release' }
            "| $variant | $versions | $(Format-Size $record.archive.size) | $sizes | $native | Passed | Passed |"
        }
        ''
        '#### Docker Hub promotion'
        ''
        '| Variant | Verified OCI index | Docker Hub aliases | Anonymous consumption |'
        '|---|---|---|---|'
        foreach ($image in $Plan) {
            $variant = "$($image.variant)"
            $state = $promoteStates[$variant]
            $promotion = $Promotions[$variant]
            $verification = $Verifications[$variant]
            $digest = if ($promotion) { "``$($promotion.indexDigest)``" } elseif ($verifyStates[$variant] -eq 'passed') { "``$($verification.indexDigest)``" } else { Format-State $verifyStates[$variant] }
            if ($state -eq 'passed') {
                $platforms = (@($promotion.anonymousPlatforms) | ForEach-Object { $_.Substring(6) }) -join ', '
                "| $variant | $digest | $(Format-Code $promotion.tags) | Passed ($(@($promotion.anonymousTags).Count) tags · $platforms) |"
                continue
            }
            $aliases = if ($promotion -and @($promotion.aliases | Where-Object { $_ }).Count) { (@($promotion.aliases | Where-Object { $_ }) | ForEach-Object { Format-Alias $_ }) -join ' · ' }
            else { "$(Format-State $state) (planned: $(Format-Code $image.tags))" }
            $anonymous = switch ($state) {
                'skipped' { 'Not run (promotion skipped)' }
                'unconfirmed' { Format-State 'unconfirmed' }
                default {
                    $checked = if ($promotion) { @($promotion.anonymousTags | Where-Object { $_ }).Count } else { 0 }
                    "**Not confirmed** (promotion $((Format-Result $(if ($state -eq 'failed') { 'failure' } else { $state })).ToLowerInvariant()); $checked of $(@($image.tags).Count) tags checked)"
                }
            }
            "| $variant | $digest | $aliases | $anonymous |"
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
        'Promotion is idempotent. Aliases already on the verified digest are left unchanged, the remaining aliases are promoted, and a conflicting version tag is never overwritten.'
    }
    Format-Diagnostics $Jobs $recovery
}

function Write-StepSummary([string[]]$Lines, [string]$Path = $env:GITHUB_STEP_SUMMARY) {
    $markdown = ($Lines -join "`n").TrimEnd() + "`n"
    if ($Path) { Add-Content -LiteralPath $Path -Value $markdown -Encoding utf8NoBOM }
    else { $markdown }
}

Export-ModuleMember -Function Format-Size, Save-NativeRecord, Read-RecordSet, Get-RunJobs, Get-EvidenceState, Format-NativeReport, Format-ReleaseReport, Format-DeploymentReport, Write-StepSummary
