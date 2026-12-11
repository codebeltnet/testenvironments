function Resolve-DotNetSdkTagSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SdkVersion
    )

    $trimmedVersion = $SdkVersion.Trim()
    $match = [regex]::Match($trimmedVersion, '^(?<Major>[0-9]+)\.(?<Minor>[0-9]+)\.(?<Feature>[0-9]+)(?<Suffix>-[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*)?$')

    if (-not $match.Success) {
        throw "Unsupported .NET SDK version '$SdkVersion'. Expected forms like '8.0.425' or '11.0.100-rc.1.26425.128'."
    }

    $major = $match.Groups['Major'].Value
    $minor = $match.Groups['Minor'].Value
    $feature = $match.Groups['Feature'].Value
    $suffix = $match.Groups['Suffix'].Value

    $coreVersion = '{0}.{1}.{2}' -f $major, $minor, $feature
    $publishTag = $trimmedVersion

    if ($suffix) {
        $suffixSegments = $suffix.TrimStart('-').Split('.')
        $hasBuildSuffix = $suffixSegments.Count -ge 4 -and
            [regex]::IsMatch($suffixSegments[-1], '^\d+$') -and
            [regex]::IsMatch($suffixSegments[-2], '^\d+$')

        if ($hasBuildSuffix) {
            $publishTag = '{0}-{1}' -f $coreVersion, ($suffixSegments[0..($suffixSegments.Count - 3)] -join '.')
        }
    }

    [pscustomobject]@{
        FullVersion   = $trimmedVersion
        MajorTag      = $major
        MajorMinorTag = '{0}.{1}' -f $major, $minor
        PublishTag    = $publishTag
    }
}

function Assert-UniqueResolvedTags {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$ResolvedVersion
    )

    $duplicateChecks = @{
        MajorTag      = 'major'
        MajorMinorTag = 'major.minor'
        PublishTag    = 'publish'
    }

    foreach ($entry in $duplicateChecks.GetEnumerator()) {
        $duplicates = $ResolvedVersion |
            Group-Object -Property $entry.Key |
            Where-Object Count -gt 1 |
            Select-Object -ExpandProperty Name

        if ($duplicates) {
            throw "Each SDK version must resolve to a unique $($entry.Value) tag. Duplicates: $($duplicates -join ', ')."
        }
    }
}

function BuildAndPublish {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0, ValueFromRemainingArguments = $true)]
        [string[]]$SdkVersion,

        [string]$ImageName = 'ubuntu-testrunner',

        [string]$Repository = 'docker.io/codebeltnet/',

        [string]$Dockerfile = '.\Dockerfile',

        [switch]$PassThru
    )

    $resolvedVersions = foreach ($version in $SdkVersion) {
        Resolve-DotNetSdkTagSet -SdkVersion $version
    }

    Assert-UniqueResolvedTags -ResolvedVersion $resolvedVersions

    # Preserve the caller's combination order and the legacy prerelease publish tag.
    # Scope every floating alias for prerelease combinations.
    $majorTags = $resolvedVersions.MajorTag -join '-'
    $majorMinorTags = $resolvedVersions.MajorMinorTag -join '-'
    $publishTags = $resolvedVersions.PublishTag -join '-'
    if ($resolvedVersions.FullVersion -match '-') {
        $majorTags += '-prerelease'
        $majorMinorTags += '-prerelease'
    }
    $tags = @($publishTags, $majorMinorTags, $majorTags)
    if ($tags.Where({ $_.Length -gt 128 })) {
        throw 'Docker tags cannot exceed 128 characters.'
    }
    $buildArgs = 'DOTNET_VERSIONS={0}' -f ($resolvedVersions.FullVersion -join ' ')
    $platforms = @('linux/amd64', 'linux/arm64')

    $invocation = [pscustomobject]@{
        ImageName      = $ImageName
        Repository     = $Repository
        Dockerfile     = $Dockerfile
        SdkVersions    = $resolvedVersions.FullVersion
        MajorTags      = $majorTags
        MajorMinorTags = $majorMinorTags
        PublishTags    = $publishTags
        BuildArgs      = $buildArgs
        Tags           = $tags
        Platforms      = $platforms
    }

    $registryPrefix = if ($Repository) { $Repository.TrimEnd('/') + '/' } else { '' }
    $targetImage = '{0}{1}:{2}' -f $registryPrefix, $ImageName, $publishTags

    if ($PSCmdlet.ShouldProcess($targetImage, 'Build and push Docker image')) {
        $ErrorActionPreference = 'Stop'
        $destination = "$registryPrefix$ImageName"
        if ($destination -match '^(?:(?:docker\.io|index\.docker\.io|registry-1\.docker\.io)(?::443)?/)?codebeltnet/ubuntu-testrunner$') {
            throw 'The Codebelt production repository is published through the approved GitHub Release workflow. Supply a development repository.'
        }
        Import-Module "$PSScriptRoot/tools/Oci.psm1"
        $builder = "testenvironments-$([guid]::NewGuid().ToString('N'))"
        $candidate = "${builder}:candidate"
        $workspace = Join-Path ([IO.Path]::GetTempPath()) $builder
        $archive = Join-Path $workspace 'image.tar'
        $recipe = if ($Dockerfile -eq '.\Dockerfile') { 'Dockerfile' } else { $Dockerfile }
        $revision = Invoke-Checked git @('-C', $PSScriptRoot, 'rev-parse', 'HEAD')
        New-Item -ItemType Directory -Path $workspace | Out-Null
        try {
            New-RunnerBuilder $builder | Out-Host
            New-RunnerArchive $archive $builder $candidate $platforms $recipe $buildArgs $revision
            $report = Test-RunnerArchive $archive $candidate @('amd64', 'arm64') $resolvedVersions.FullVersion $revision
            if ($destination -match '^(localhost|127\.0\.0\.1):\d+/') {
                Publish-RunnerAliases -Archive $archive -Reference candidate -Repository $destination -Tags $tags -Digest $report.Digest -Loopback
            }
            else {
                foreach ($tag in $tags) {
                    $alias = "${destination}:$tag"
                    Invoke-Checked docker @('tag', $candidate, $alias)
                    Invoke-Checked docker @('push', $alias) | Out-Host
                    $digest = Invoke-Checked docker @('buildx', 'imagetools', 'inspect', '--format', '{{.Manifest.Digest}}', $alias)
                    if ($digest -cne $report.Digest) { throw "Registry alias $alias resolved to $digest, expected $($report.Digest)." }
                }
            }
        }
        finally {
            & docker image rm $candidate 2>$null | Out-Null
            & docker buildx rm $builder 2>$null | Out-Null
            Remove-Item -LiteralPath $workspace -Recurse -Force
        }
    }

    if ($PassThru) {
        return $invocation
    }
}

Export-ModuleMember -Function Resolve-DotNetSdkTagSet, Assert-UniqueResolvedTags, BuildAndPublish
