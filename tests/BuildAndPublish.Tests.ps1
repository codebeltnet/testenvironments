$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../BuildAndPublish.psm1" -Force

function Assert-Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected '$Expected', got '$Actual'." }
}

$single = BuildAndPublish 10.0.404 -WhatIf -PassThru
Assert-Equal ($single.Tags -join ',') '10.0.404,10.0,10'
Assert-Equal $single.Dockerfile '.\Dockerfile'
Assert-Equal ($single.Platforms -join ',') 'linux/amd64,linux/arm64'
$combined = BuildAndPublish 10.0.404 11.0.100 -WhatIf -PassThru
Assert-Equal ($combined.Tags -join ',') '10.0.404-11.0.100,10.0-11.0,10-11'
Assert-Equal $combined.BuildArgs 'DOTNET_VERSIONS=10.0.404 11.0.100'
$reverse = BuildAndPublish 11.0.100 10.0.404 -WhatIf -PassThru
Assert-Equal $reverse.MajorTags '11-10'
$preview = BuildAndPublish 11.0.100-rc.3.26522.148 -WhatIf -PassThru
Assert-Equal ($preview.Tags -join ',') '11.0.100-rc.3,11.0-prerelease,11-prerelease'
Assert-Equal $preview.BuildArgs 'DOTNET_VERSIONS=11.0.100-rc.3.26522.148'

try {
    BuildAndPublish 10.0.404 10.0.405 -WhatIf
    throw 'Expected duplicate-tag validation to fail.'
}
catch {
    if ($_ -notlike '*resolve to a unique*') { throw }
}

$custom = BuildAndPublish 11.0.100 -ImageName test -Repository registry.example/namespace -Dockerfile ./Other.Dockerfile -WhatIf -PassThru
Assert-Equal $custom.ImageName 'test'
Assert-Equal $custom.Repository 'registry.example/namespace'
Assert-Equal $custom.Dockerfile './Other.Dockerfile'

try {
    BuildAndPublish 11.0.100 -Repository index.docker.io/codebeltnet/ -Confirm:$false
    throw 'Expected a direct production destination to be rejected.'
}
catch {
    if ($_ -notlike '*approved GitHub Release workflow*') { throw }
}

$previousExitCode = $global:LASTEXITCODE
function global:docker {
    if (($args[0] -eq 'buildx' -and $args[1] -in @('create', 'rm')) -or ($args[0] -eq 'image' -and $args[1] -eq 'rm')) {
        $global:LASTEXITCODE = 0
        return
    }
    if ($args[0] -ne 'buildx' -or $args[1] -ne 'build' -or $args -notcontains 'linux/amd64,linux/arm64') {
        throw "Unexpected Docker command in failed-build test: $($args -join ' ')."
    }
    $global:LASTEXITCODE = 42
}
try {
    BuildAndPublish 11.0.100 -Repository localhost:5000 -Confirm:$false
    throw 'Expected a failed build to prevent publication.'
}
catch {
    if ($_ -notlike '*Buildx failed with exit code 42*') { throw }
}
finally {
    Remove-Item Function:\docker
    $global:LASTEXITCODE = $previousExitCode
}
