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
        # The shared helper builds a single platform and pushes before functional tests.
        $candidate = "testenvironments-candidate:$([guid]::NewGuid().ToString('N'))"
        $recipe = if ($Dockerfile -eq '.\Dockerfile') { 'Dockerfile' } else { $Dockerfile }
        $arguments = @('buildx', 'build', '--platform', ($platforms -join ','),
            '--file', $recipe, '--build-arg', $buildArgs,
            '--tag', $candidate, '--output', 'type=docker,oci-mediatypes=true')
        & docker @arguments .
        if ($LASTEXITCODE -ne 0) { throw "Docker Buildx failed with exit code $LASTEXITCODE." }

        try {
            foreach ($platform in $platforms) {
                & "$PSScriptRoot/tests/Test-Image.ps1" -Image $candidate -Architecture ($platform.Split('/')[1]) -SdkVersion $resolvedVersions.FullVersion
            }
            foreach ($tag in $tags) {
                $destination = "${registryPrefix}${ImageName}:$tag"
                & docker tag $candidate $destination
                if ($LASTEXITCODE -ne 0) { throw "Could not tag $destination." }
                & docker push $destination
                if ($LASTEXITCODE -ne 0) { throw "Could not push $destination." }
            }
        }
        finally {
            & docker image rm $candidate | Out-Null
        }
    }

    if ($PassThru) {
        return $invocation
    }
}

Export-ModuleMember -Function Resolve-DotNetSdkTagSet, Assert-UniqueResolvedTags, BuildAndPublish
