$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../tools/ReleaseAssets.psm1"

$workspace = Join-Path ([IO.Path]::GetTempPath()) "release-assets-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path "$workspace/parts", "$workspace/restored" | Out-Null
try {
    $archive = "$workspace/fixture.oci.tar"
    [IO.File]::WriteAllBytes($archive, [byte[]](0..250))
    $record = @{ archive = Get-AssetRecord $archive; parts = @(Save-ArchiveParts $archive "$workspace/parts" -PartSize 100) }
    if (($record.parts.size -join ',') -cne '100,100,51') { throw 'Unexpected split sizes.' }
    $restored = "$workspace/restored/fixture.oci.tar"
    Restore-ArchiveParts $record "$workspace/parts" $restored
    Restore-ArchiveParts $record "$workspace/parts" $restored

    $part = "$workspace/parts/fixture.oci.tar.part001"
    $bytes = [IO.File]::ReadAllBytes($part)
    $bytes[0] = 0
    [IO.File]::WriteAllBytes($part, $bytes)
    try {
        Restore-ArchiveParts $record "$workspace/parts" $restored
        throw 'Expected same-size corruption to fail reconstruction.'
    }
    catch {
        if ($_ -notlike '*Conflicting or incomplete release attachment*') { throw }
    }

    function Assert-Throws([scriptblock]$Action, [string]$Expected) {
        $failed = $false
        try { $null = & $Action }
        catch {
            if ($_ -notlike "*$Expected*") { throw }
            $failed = $true
        }
        if (-not $failed) { throw "Expected a failure containing '$Expected'." }
    }

    # The OCI verifier digest must equal the digest in the release record.
    $digest = 'sha256:' + ('a' * 64)
    Assert-VerifierDigest $digest $digest
    Assert-Throws { Assert-VerifierDigest $digest ('sha256:' + ('b' * 64)) } 'does not match the expected digest'
    Assert-Throws { Assert-VerifierDigest $digest '' } 'does not match the expected digest'

    # Each platform of the assembled index must match the record written by its native verification job in this run.
    $revision = 'c' * 40
    $report = @{ Images = @{ amd64 = @{ Digest = 'sha256:' + ('1' * 64); LayerBytes = 10 }; arm64 = @{ Digest = 'sha256:' + ('2' * 64); LayerBytes = 20 } } }
    function Set-NativeRecords([hashtable]$Override = @{}) {
        foreach ($cpu in 'amd64', 'arm64') {
            $directory = New-Item -ItemType Directory -Force "$workspace/inputs/native-10-$cpu/records"
            $record = @{ variant = '10'; platform = "linux/$cpu"; revision = $revision; runId = '7'; runAttempt = '1'
                manifestDigest = $report.Images[$cpu].Digest; nativeVerified = $true }
            if ($cpu -eq 'arm64') { foreach ($key in $Override.Keys) { $record[$key] = $Override[$key] } }
            $record | ConvertTo-Json | Set-Content -LiteralPath "$directory/10-$cpu.native.json"
        }
    }
    Set-NativeRecords
    $platforms = @(Get-NativePlatforms $report "$workspace/inputs" '10' $revision '7')
    if (($platforms.layerBytes -join ',') -cne '10,20' -or @($platforms | Where-Object nativeVerified).Count -ne 2) { throw 'Unexpected native platforms.' }
    foreach ($case in @(
            @{ manifestDigest = 'sha256:' + ('3' * 64) }, @{ revision = 'd' * 40 }, @{ runId = '6' }, @{ nativeVerified = $false }, @{ variant = '10-11' })) {
        Set-NativeRecords $case
        Assert-Throws { Get-NativePlatforms $report "$workspace/inputs" '10' $revision '7' } 'does not match its native verification record'
    }
    Remove-Item -LiteralPath "$workspace/inputs/native-10-arm64/records" -Recurse
    Assert-Throws { Get-NativePlatforms $report "$workspace/inputs" '10' $revision '7' } 'has no native verification record'

    # Reruns reuse a preserved export, build one that was never verified, and refuse to rebuild a verified one that was lost.
    $job = 'Native SDK 10 (amd64)'
    $step = 'Build and verify the exact native OCI export'
    $artifacts = @(@{ artifacts = @(@{ name = 'native-10-amd64'; expired = $false }) })
    $none = @(@{ artifacts = @() })
    $verified = @(@{ jobs = @(@{ name = "containers / $job"; steps = @(@{ name = $step; conclusion = 'success' }) }) })
    $failed = @(@{ jobs = @(@{ name = "containers / $job"; steps = @(@{ name = $step; conclusion = 'failure' }) }) })
    $sibling = @(@{ jobs = @(@{ name = 'containers / Native SDK 10-11 (amd64)'; steps = @(@{ name = $step; conclusion = 'success' }) }) })
    $expectations = @(
        @($artifacts, $verified, 'reuse'),
        @(@(@{ artifacts = @(@{ name = 'native-10-amd64'; expired = $true }) }), $verified, 'refuse'),
        @($none, $verified, 'refuse'),
        @($none, $failed, 'build'),
        @($none, $sibling, 'build'),
        @(@(@{ artifacts = @(@{ name = 'native-record-10-amd64'; expired = $false }) }), $verified, 'refuse'))
    foreach ($expectation in $expectations) {
        $action = Get-RetainedAction $expectation[0] $expectation[1] 'native-10-amd64' $job $step
        if ($action -cne $expectation[2]) { throw "Expected retained action '$($expectation[2])', got '$action'." }
    }
}
finally {
    Remove-Item -LiteralPath $workspace -Recurse -Force
}
