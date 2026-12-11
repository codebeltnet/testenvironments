param(
    [Parameter(Mandatory)][string]$Image,
    [Parameter(Mandatory)][ValidateSet('amd64', 'arm64')][string]$Architecture,
    [Parameter(Mandatory)][string[]]$SdkVersion,
    [switch]$RequireNative
)

$ErrorActionPreference = 'Stop'
$serverArchitecture = & docker version --format '{{.Server.Arch}}'
if ($LASTEXITCODE -ne 0) { throw 'Unable to identify the Docker server architecture.' }
if ($Architecture -ne $serverArchitecture) {
    if ($RequireNative) { throw "Expected a native $Architecture daemon, got $serverArchitecture." }
    Write-Host "Running $Architecture on $serverArchitecture using emulation."
}

$machine = if ($Architecture -eq 'amd64') { '3e00' } else { 'b700' }
& docker run --rm --network none --platform "linux/$Architecture" --user app $Image bash -e -o pipefail -c '
    test -x /vsdbg/vsdbg
    test -s /vsdbg/license.txt
    test "$(od -An -tx1 -j18 -N2 /vsdbg/vsdbg | tr -d "[:space:]")" = "$1"
    /vsdbg/vsdbg --help | grep -- --interpreter=vscode >/dev/null
' bash $machine
if ($LASTEXITCODE -ne 0) { throw "Offline debugger verification failed for $Image ($Architecture)." }

$temp = Get-Item -LiteralPath ([System.IO.Path]::GetTempPath())
$work = New-Item -ItemType Directory -Path (Join-Path $temp.FullName "testenvironments-$([guid]::NewGuid())")
if ($work.Parent.FullName -ne [System.IO.Path]::TrimEndingDirectorySeparator($temp.FullName)) {
    throw 'Unexpected functional test workspace location.'
}
try {
    New-Item -ItemType Directory -Path "$work/work", "$work/cache", "$work/home/.nuget/NuGet" | Out-Null
    $user = if ($IsWindows) { 'app' } else { '{0}:{1}' -f (& id -u), (& id -g) }
    $arguments = @('run', '--rm', '--platform', "linux/$Architecture", '--user', $user,
        '--mount', "type=bind,source=$PSScriptRoot,target=/fixtures,readonly",
        '--mount', "type=bind,source=$work/work,target=/work",
        '--mount', "type=bind,source=$work/home,target=/fixture-home",
        '--mount', "type=bind,source=$PSScriptRoot/Public.NuGet.Config,target=/fixture-home/.nuget/NuGet/NuGet.Config,readonly",
        '--mount', "type=bind,source=$work/cache,target=/packages",
        '--env', 'HOME=/fixture-home', '--env', 'DOTNET_CLI_HOME=/fixture-home',
        '--env', 'DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE=true',
        '--env', 'NUGET_PACKAGES=/packages', '--workdir', '/work')
    & docker @arguments $Image bash /fixtures/verify.sh $Architecture @SdkVersion
    if ($LASTEXITCODE -ne 0) { throw "Functional verification failed for $Image ($Architecture)." }
}
finally {
    Remove-Item -LiteralPath $work.FullName -Recurse -Force
}
