#requires -Version 7.4
using namespace System.IO
using namespace System.Formats.Tar

$ErrorActionPreference = 'Stop'
$indexType = 'application/vnd.oci.image.index.v1+json'
$manifestType = 'application/vnd.oci.image.manifest.v1+json'

function Invoke-Checked {
    param([string]$Command, [string[]]$Arguments)
    $PSNativeCommandUseErrorActionPreference = $false
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command $($Arguments[0]) failed with exit code $LASTEXITCODE." }
}

function Get-Sha256([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function New-RunnerBuilder($Name) {
    Invoke-Checked docker @('buildx', 'create', '--name', $Name, '--driver', 'docker-container', '--driver-opt',
        'image=moby/buildkit:v0.35.1@sha256:baf6138eb8c37644800c7c913fba051e840ebb9ba13eaf92d92ef9a1712d0b4c')
}

function New-RunnerArchive {
    param($Archive, $Builder, $Image, $Platforms, $Dockerfile, $BuildArgs, $Revision, $Source)
    $arguments = @('buildx', 'build', '--builder', $Builder, '--platform', ($Platforms -join ','),
        '--file', $Dockerfile, '--build-arg', $BuildArgs, '--tag', $Image,
        '--label', "org.opencontainers.image.revision=$Revision", '--provenance=mode=min',
        '--sbom=generator=docker/buildkit-syft-scanner@sha256:a190379321cf51fba8c284a1834555b55e7bf58d577d574db23370461defc430',
        '--output', "type=oci,dest=$Archive")
    if ($Source) { $arguments += @('--label', "org.opencontainers.image.source=$Source") }
    try { Invoke-Checked docker ($arguments + '.') | Out-Host }
    catch { throw "Docker Buildx failed with exit code $LASTEXITCODE. $_" }
}

function Get-BlobPath($Layout, $Descriptor) {
    if ($Descriptor.digest -cnotmatch '^sha256:[0-9a-f]{64}$') { throw 'Invalid OCI descriptor digest.' }
    $path = Join-Path $Layout "blobs/sha256/$($Descriptor.digest.Substring(7))"
    if ((Get-Item -LiteralPath $path).Length -ne $Descriptor.size) {
        throw "Wrong OCI blob size for $($Descriptor.digest)."
    }
    $path
}

function Read-OciJson($Path) {
    Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable -Depth 100
}

function Expand-VerifiedOci($Archive, $Layout) {
    $stream = [File]::OpenRead($Archive)
    $reader = [TarReader]::new($stream)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    try {
        while ($null -ne ($entry = $reader.GetNextEntry())) {
            $name = $entry.Name
            if ($entry.EntryType -eq [TarEntryType]::Directory -and $name.TrimEnd('/') -cin @('blobs', 'blobs/sha256')) { continue }
            if ($entry.EntryType -notin @([TarEntryType]::RegularFile, [TarEntryType]::V7RegularFile) -or
                $name -cnotmatch '^(index\.json|oci-layout|blobs/sha256/[0-9a-f]{64})$' -or -not $seen.Add($name)) {
                throw "Unexpected or duplicate OCI archive entry '$name'."
            }
            $path = Join-Path $Layout $name
            if ([File]::Exists($path)) {
                # The earlier platform already supplied this blob. Verify the duplicate bytes too.
                $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($entry.DataStream)).ToLowerInvariant()
            }
            else {
                [Directory]::CreateDirectory([Path]::GetDirectoryName($path)) | Out-Null
                $target = [File]::Open($path, [FileMode]::CreateNew)
                try { $entry.DataStream.CopyTo($target) }
                finally { $target.Dispose() }
                if ($name.StartsWith('blobs/')) { $digest = Get-Sha256 $path }
            }
            if ($name.StartsWith('blobs/') -and $name -cne "blobs/sha256/$digest") {
                throw "Corrupt OCI blob '$name'."
            }
        }
        if (-not ($seen.Contains('index.json') -and $seen.Contains('oci-layout'))) { throw 'Incomplete OCI layout.' }
    }
    finally { $reader.Dispose() }
}

function Get-VerifiedIndex($Layout, [string[]]$Architectures, $Revision) {
    $root = Read-OciJson (Join-Path $Layout 'index.json')
    if ($root.manifests.Count -ne 1 -or $root.manifests[0].mediaType -cne $indexType) { throw 'Expected one OCI index.' }
    $descriptor = $root.manifests[0]
    $path = Get-BlobPath $Layout $descriptor
    $index = Read-OciJson $path
    if ($index.schemaVersion -ne 2 -or $index.mediaType -cne $indexType) { throw 'Invalid OCI index.' }
    $images = @{}
    $attestations = @{}
    foreach ($item in $index.manifests) {
        if ($item.mediaType -cne $manifestType) { throw 'Expected an OCI image manifest.' }
        $manifest = Read-OciJson (Get-BlobPath $Layout $item)
        $config = Read-OciJson (Get-BlobPath $Layout $manifest.config)
        foreach ($layer in $manifest.layers) { $null = Get-BlobPath $Layout $layer }
        if ($item.annotations.'vnd.docker.reference.type' -ceq 'attestation-manifest') {
            $subject = $item.annotations.'vnd.docker.reference.digest'
            $predicates = @($manifest.layers | ForEach-Object { $_.annotations.'in-toto.io/predicate-type' })
            if (-not $subject -or $attestations.ContainsKey($subject) -or 'https://spdx.dev/Document' -cnotin $predicates -or
                -not ($predicates -clike 'https://slsa.dev/provenance/*')) {
                throw 'Expected one BuildKit SBOM and provenance manifest per image.'
            }
            $attestations[$subject] = $true
            continue
        }
        $cpu = $item.platform.architecture
        if ($cpu -cnotin $Architectures -or $images.ContainsKey($cpu) -or $item.platform.os -cne 'linux' -or
            $config.os -cne 'linux' -or $config.architecture -cne $cpu -or
            $config.config.Labels.'org.opencontainers.image.revision' -cne $Revision) {
            throw "Unexpected image platform or source revision for '$cpu'."
        }
        if ($config.config.Env -match '^[^=]*(password|credential|token|secret)[^=]*=') {
            throw 'Credential-like environment name in OCI image.'
        }
        $images[$cpu] = @{ Digest = $item.digest; Config = $manifest.config.digest
            LayerBytes = ($manifest.layers.size | Measure-Object -Sum).Sum }
    }
    if ($images.Count -ne $Architectures.Count -or $attestations.Count -ne $images.Count) { throw 'Missing OCI platforms or attestations.' }
    foreach ($image in $images.Values) {
        if (-not $attestations.ContainsKey($image.Digest)) { throw "Missing embedded attestations for $($image.Digest)." }
    }
    @{ Digest = $descriptor.digest; Index = $index; Path = $path; Images = $images }
}

function Test-RunnerArchive {
    param($Archive, $Image, $Architectures, $SdkVersions, $Revision, [switch]$RequireNative)
    $layout = (New-Item -ItemType Directory -Path "$Archive.layout").FullName
    Expand-VerifiedOci $Archive $layout
    $report = Get-VerifiedIndex $layout $Architectures $Revision
    Invoke-Checked docker @('load', '--input', $Archive) | Out-Host
    foreach ($cpu in $Architectures) {
        $identity = Invoke-Checked docker @('image', 'inspect', '--platform', "linux/$cpu", '--format', '{{.Id}}', $Image)
        if ($identity -cne $report.Images[$cpu].Digest) {
            throw "Loaded linux/$cpu manifest '$identity' differs from the verified OCI manifest."
        }
        & "$PSScriptRoot/../tests/Test-Image.ps1" -Image $Image -Architecture $cpu -SdkVersion $SdkVersions -RequireNative:$RequireNative | Out-Host
        Write-Host "linux/${cpu}: $($report.Images[$cpu].LayerBytes) compressed layer bytes"
    }
    $report
}

function Write-OciJson($Path, $Value) {
    [File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Compress -Depth 100))
}

function Join-RunnerArchives($Amd64, $Arm64, $Archive, $Version, $Revision) {
    $layout = (New-Item -ItemType Directory -Path "$Archive.layout").FullName
    $descriptors = foreach ($cpu in 'amd64', 'arm64') {
        $source = if ($cpu -eq 'amd64') { $Amd64 } else { $Arm64 }
        Expand-VerifiedOci $source $layout
        (Get-VerifiedIndex $layout @($cpu) $Revision).Index.manifests
        Remove-Item -LiteralPath "$layout/index.json", "$layout/oci-layout"
    }
    $index = [ordered]@{
        schemaVersion = 2; mediaType = $indexType; manifests = @($descriptors)
        annotations = [ordered]@{'org.opencontainers.image.version' = $Version; 'org.opencontainers.image.revision' = $Revision}
    }
    Write-OciJson "$layout/oci-layout" @{ imageLayoutVersion = '1.0.0' }
    Write-OciJson "$layout/image-index.json" $index
    $digest = Get-Sha256 "$layout/image-index.json"
    Move-Item -LiteralPath "$layout/image-index.json" -Destination "$layout/blobs/sha256/$digest"
    Write-OciJson "$layout/index.json" ([ordered]@{
        schemaVersion = 2; mediaType = $indexType; manifests = @([ordered]@{
            mediaType = $indexType; digest = "sha256:$digest"; size = (Get-Item "$layout/blobs/sha256/$digest").Length
            annotations = @{ 'org.opencontainers.image.ref.name' = $Version }
        })
    })
    # Normalize tar entry metadata so recovery can reproduce the identical attachments.
    Invoke-Checked tar @('--sort=name', '--mtime=@0', '--owner=0', '--group=0', '--numeric-owner',
        '-cf', $Archive, '-C', $layout, 'oci-layout', 'index.json', 'blobs')
    $report = Get-VerifiedIndex $layout @('amd64', 'arm64') $Revision
    "$(Get-Sha256 $Archive)  $([Path]::GetFileName($Archive))" | Set-Content -LiteralPath "$Archive.sha256"
    $report
}

function Publish-RunnerAliases {
    param($Archive, $Reference, $Repository, [string[]]$Tags, $Digest, [scriptblock]$BeforeWrite, [switch]$Loopback)
    if ($Loopback) {
        $directory = Split-Path -Parent $Archive
        $source = "oci-archive:/artifact/$([Path]::GetFileName($Archive)):${Reference}"
        $network = if ($IsLinux) { @('--network', 'host') } else {
            $Repository = $Repository -replace '^(localhost|127\.0\.0\.1)(?=:)', 'host.docker.internal'
            @()
        }
        $container = @('run', '--rm') + $network + @('--mount', "type=bind,source=$directory,target=/artifact,readonly",
            'quay.io/skopeo/stable:v1.20.0@sha256:47853bb9fb24202af9110531ebd6e43c5f97701254ca290596640290d17942f4')
        $tool = { param($Arguments) & docker @container @Arguments }
    }
    else {
        $source = "oci-archive:${Archive}:${Reference}"
        $tool = { param($Arguments) & skopeo @Arguments }
    }
    $PSNativeCommandUseErrorActionPreference = $false
    foreach ($tag in $Tags) {
        $target = "docker://${Repository}:$tag"
        $raw = & $tool (@('inspect', '--raw') + @(if ($Loopback) { '--tls-verify=false' }) + $target) 2>&1
        $exists = $LASTEXITCODE -eq 0
        if (-not $exists -and ($raw -join ' ') -notmatch '(?i)manifest unknown|name unknown') {
            throw "Could not check registry alias ${Repository}:$tag. $raw"
        }
        if ($exists) {
            $current = Get-RegistryIndexDigest $target $container
            if ($current -ceq $Digest) { Write-Host "${Repository}:$tag already resolves to $Digest"; continue }
            if ($tag -ceq $Tags[0]) { throw "Conflicting immutable tag ${Repository}:$tag ($current)." }
        }
        if ($BeforeWrite) { & $BeforeWrite }
        $copySource = if ($tag -ceq $Tags[0]) { $source } else { "docker://${Repository}@$Digest" }
        $options = if ($Loopback) {
            @('--dest-tls-verify=false') + @(if ($copySource.StartsWith('docker://')) { '--src-tls-verify=false' })
        }
        else { @() }
        & $tool (@('copy', '--all', '--preserve-digests') + $options + @($copySource, $target)) | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "Digest-preserving promotion failed for $target." }
        if ((Get-RegistryIndexDigest $target $container) -cne $Digest) { throw "Wrong registry digest for $target." }
        Write-Host "${Repository}:$tag resolves to $Digest"
    }
}

function Get-RegistryIndexDigest($Target, $Container) {
    # PowerShell 7.4 preserves native stdout bytes when redirecting to a file.
    $rawPath = [Path]::GetTempFileName()
    try {
        if ($Container) { & docker @Container inspect --raw --tls-verify=false $Target > $rawPath }
        else { & skopeo inspect --raw $Target > $rawPath }
        if ($LASTEXITCODE -ne 0) { throw "Could not inspect $Target." }
        "sha256:$(Get-Sha256 $rawPath)"
    }
    finally { Remove-Item -LiteralPath $rawPath }
}

Export-ModuleMember -Function Invoke-Checked, Get-Sha256, New-RunnerBuilder, New-RunnerArchive, Test-RunnerArchive, Join-RunnerArchives, Expand-VerifiedOci, Get-VerifiedIndex, Publish-RunnerAliases
