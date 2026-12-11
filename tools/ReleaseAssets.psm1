#requires -Version 7.4
using namespace System.IO

Import-Module "$PSScriptRoot/Oci.psm1"
$ErrorActionPreference = 'Stop'

function Get-AssetRecord($Path) {
    $file = Get-Item -LiteralPath $Path
    [ordered]@{ name = $file.Name; size = $file.Length; digest = "sha256:$(Get-Sha256 $file.FullName)" }
}

# Bound each attachment below GitHub's 2 GiB limit, as Soveraign does.
function Save-ArchiveParts($Archive, $Destination, [long]$PartSize = 1900MB) {
    if ($PartSize -le 0 -or $PartSize -ge 2GB) { throw 'Invalid release attachment part size.' }
    $source = [File]::OpenRead($Archive)
    $name = [Path]::GetFileName($Archive)
    $buffer = [byte[]]::new(1MB)
    $part = 0
    try {
        while ($source.Position -lt $source.Length) {
            $partName = if ($source.Length -le $PartSize) { $name } else { '{0}.part{1:D3}' -f $name, $part++ }
            $path = Join-Path $Destination $partName
            $target = [File]::Create($path)
            try {
                $remaining = [Math]::Min($PartSize, $source.Length - $source.Position)
                while ($remaining -gt 0) {
                    $count = [int][Math]::Min($buffer.Length, $remaining)
                    $source.ReadExactly($buffer, 0, $count)
                    $target.Write($buffer, 0, $count)
                    $remaining -= $count
                }
            }
            finally { $target.Dispose() }
            Get-AssetRecord $path
        }
    }
    finally { $source.Dispose() }
}

function Assert-AssetRecord($Actual, $Expected) {
    if (-not $Expected -or -not $Actual -or $Actual.name -cne $Expected.name -or
        $Actual.size -ne $Expected.size -or $Actual.digest -cne $Expected.digest) {
        throw "Conflicting or incomplete release attachment '$($Expected.name ?? $Actual.name)'."
    }
}

function Restore-ArchiveParts($Record, $Source, $Archive) {
    $target = [File]::Create($Archive)
    try {
        foreach ($asset in $Record.parts) {
            $path = Join-Path $Source $asset.name
            Assert-AssetRecord (Get-AssetRecord $path) $asset
            $part = [File]::OpenRead($path)
            try { $part.CopyTo($target) }
            finally { $part.Dispose() }
        }
    }
    finally { $target.Dispose() }
    Assert-AssetRecord (Get-AssetRecord $Archive) $Record.archive
}

function Assert-VerifierDigest([string]$Expected, [string]$Verified) {
    if ($Verified -cnotmatch '^sha256:[0-9a-f]{64}$' -or $Verified -cne $Expected) {
        throw "OCI verifier digest '$Verified' does not match the expected digest '$Expected'."
    }
}

function Get-NativePlatforms($Report, [string]$Inputs, [string]$Variant, [string]$Revision, [string]$RunId) {
    # Each native export travels with the record its verification job wrote. Bind both to the assembled index.
    foreach ($cpu in 'amd64', 'arm64') {
        $path = Join-Path $Inputs "native-$Variant-$cpu/records/$Variant-$cpu.native.json"
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "linux/$cpu of $Variant has no native verification record." }
        $native = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        $image = $Report.Images[$cpu]
        if ($native.nativeVerified -ne $true -or $native.variant -cne $Variant -or $native.platform -cne "linux/$cpu" -or
            $native.revision -cne $Revision -or "$($native.runId)" -cne $RunId -or -not $image -or $native.manifestDigest -cne $image.Digest) {
            throw "linux/$cpu of $Variant does not match its native verification record."
        }
        [ordered]@{ platform = "linux/$cpu"; manifestDigest = $image.Digest; layerBytes = [long]$image.LayerBytes; nativeVerified = $true }
    }
}

function Test-JobName([string]$Name, [string]$Job) {
    $Name -ceq $Job -or $Name.EndsWith(" / $Job", [StringComparison]::Ordinal)
}

function Get-RetainedAction($Artifacts, $Jobs, [string]$Artifact, [string]$Job, [string]$Step) {
    # Decide how a rerun treats a verified output: reuse it, build it for the first time, or refuse to rebuild it.
    # Artifacts and Jobs are the pages returned by 'gh api --paginate --slurp'.
    $retained = @($Artifacts | ForEach-Object { $_.artifacts } | Where-Object { $_.name -ceq $Artifact -and -not $_.expired })
    if ($retained) { return 'reuse' }
    $verified = @($Jobs | ForEach-Object { $_.jobs } | Where-Object {
            (Test-JobName $_.name $Job) -and @($_.steps | Where-Object { $_.name -ceq $Step -and $_.conclusion -eq 'success' })
        })
    if ($verified) { 'refuse' } else { 'build' }
}

Export-ModuleMember -Function Get-AssetRecord, Save-ArchiveParts, Assert-AssetRecord, Restore-ArchiveParts, Assert-VerifierDigest, Get-NativePlatforms, Test-JobName, Get-RetainedAction
