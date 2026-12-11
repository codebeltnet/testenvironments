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
}
finally {
    Remove-Item -LiteralPath $workspace -Recurse -Force
}
