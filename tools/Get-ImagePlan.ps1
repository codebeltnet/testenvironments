$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../BuildAndPublish.psm1" -Force
$plan = Get-Content "$PSScriptRoot/../.github/sdk-versions.json" -Raw | ConvertFrom-Json
$tags = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$variants = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$images = foreach ($entry in $plan) {
    if ($entry.variant -notmatch '^[a-z0-9]+(?:-[a-z0-9]+)*$' -or -not $variants.Add($entry.variant)) {
        throw "Invalid or duplicate variant: $($entry.variant)"
    }
    if ($entry.publish -isnot [bool]) { throw "Expected a Boolean publish setting for $($entry.variant)." }
    $build = BuildAndPublish -SdkVersion $entry.versions -WhatIf -PassThru
    foreach ($tag in $build.Tags) {
        if ($entry.publish -and -not $tags.Add($tag)) { throw "Duplicate release tag: $tag" }
    }
    @{
        variant = $entry.variant
        versions = @($build.SdkVersions)
        buildArgs = $build.BuildArgs
        tags = $build.Tags
        publish = $entry.publish
    }
}
$json = ConvertTo-Json -InputObject @($images) -Depth 4 -Compress
if ($env:GITHUB_OUTPUT) { "images=$json" >> $env:GITHUB_OUTPUT }
else { $json }
