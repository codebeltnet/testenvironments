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

Export-ModuleMember -Function Get-AssetRecord, Save-ArchiveParts, Assert-AssetRecord, Restore-ArchiveParts
