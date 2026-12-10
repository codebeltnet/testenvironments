#!/usr/bin/env bash
set -Eeuo pipefail
trap 'echo "Functional verification failed at line $LINENO." >&2' ERR

arch=$1
shift
case "$arch" in
    amd64) [[ $(uname -m) == x86_64 ]]; export FIXTURE_ARCH=x64; machine=3e00 ;;
    arm64) [[ $(uname -m) == aarch64 ]]; export FIXTURE_ARCH=arm64; machine=b700 ;;
    *) exit 1 ;;
esac
[[ $(id -u) != 0 && ! -w $DOTNET_ROOT ]]
[[ -z $(ls -A "$NUGET_PACKAGES") ]]
[[ $(dotnet --list-sdks | cut -d ' ' -f 1 | sort) == "$(printf '%s\n' "$@" | sort)" ]]
dotnet --list-runtimes
test ! -e /vsdbg/vsdbg
install-vsdbg "$HOME/vsdbg"
test -x "$HOME/vsdbg/vsdbg"
[[ $(od -An -tx1 -j18 -N2 "$HOME/vsdbg/vsdbg" | tr -d ' \n') == "$machine" ]]
test ! -w "$HOME/.nuget/NuGet/NuGet.Config"

verify_sdk() (
    sdk=$1
    echo "Verify SDK $sdk on $arch"
    export FixtureTfm="net${sdk%%.*}.0"
    mkdir "$sdk"
    cd "$sdk"
    cp -R /fixtures/{Functional.slnx,Feed,Workloads} .
    git init -q
    git remote add origin https://github.com/codebeltnet/testenvironments.git
    git add .
    git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm fixture
    git tag 1.2.3
    revision=$(git rev-parse HEAD)

    printf '{"sdk":{"version":"%s","rollForward":"disable","allowPrerelease":true},"test":{"runner":"Microsoft.Testing.Platform"}}\n' "$sdk" > global.json
    [[ $(dotnet --version) == "$sdk" ]]
    runtime=$(sed -n 's|.*<BundledNETCoreAppPackageVersion>\([^<]*\)</.*|\1|p' \
        "$DOTNET_ROOT/sdk/$sdk/Microsoft.NETCoreSdk.BundledVersions.props")
    [[ -n "$runtime" ]]
    for framework in Microsoft.NETCore.App Microsoft.AspNetCore.App; do
        test -d "$DOTNET_ROOT/shared/$framework/$runtime"
    done
    dotnet nuget list source | grep -F 'FixturePublic'
    dotnet restore Functional.slnx --no-http-cache
    dotnet build Functional.slnx -c Release --no-restore
    dotnet test --solution Functional.slnx -c Release --no-build --no-restore --minimum-expected-tests 3
    grep -F "$revision" Feed/obj/Release/"$FixtureTfm"/Feed.sourcelink.json
    dotnet pack Feed/Feed.csproj -c Release --no-build --no-restore -o packages
    dotnet publish Feed/Feed.csproj -c Release --no-build --no-restore -o publish

    export FIXTURE_PACKAGE="$PWD/packages/Codebelt.TestEnvironments.Fixture.1.2.3.nupkg"
    export FIXTURE_CA="$PWD/enterprise-ca.pem"
    export FIXTURE_PASSWORD
    read -r FIXTURE_PASSWORD </proc/sys/kernel/random/uuid
    test -f "$FIXTURE_PACKAGE"
    dotnet publish/Feed.dll >feed.log 2>&1 &
    feed_pid=$!
    trap 'kill "$feed_pid" 2>/dev/null || true; wait "$feed_pid" 2>/dev/null || true' EXIT
    for attempt in {1..50}; do
        if [[ -s "$FIXTURE_CA" ]] && curl -fs --cacert "$FIXTURE_CA" https://127.0.0.1:18443/health > /dev/null; then
            break
        fi
        kill -0 "$feed_pid" || { cat feed.log; exit 1; }
        sleep .2
    done
    [[ $(curl -fs --cacert "$FIXTURE_CA" https://127.0.0.1:18443/health) == ready ]]
    [[ $(curl -s -o /dev/null -w '%{http_code}' --cacert "$FIXTURE_CA" https://127.0.0.1:18443/v3/index.json) == 401 ]]
    if curl -fs https://127.0.0.1:18443/health > /dev/null; then
        echo 'The disposable CA was already trusted.' >&2
        exit 1
    fi
    dotnet publish/Feed.dll trust "$FIXTURE_CA"
    mkdir private
    cat > private/Restore.csproj <<EOF
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><TargetFramework>$FixtureTfm</TargetFramework></PropertyGroup>
  <ItemGroup><PackageReference Include="Codebelt.TestEnvironments.Fixture" Version="1.2.3" /></ItemGroup>
</Project>
EOF
    export NuGetPackageSourceCredentials_Fixture="Username=fixture;Password=$FIXTURE_PASSWORD;ValidAuthenticationTypes=Basic"
    dotnet restore private/Restore.csproj --configfile /fixtures/Private.NuGet.Config --packages "$NUGET_PACKAGES/$sdk" --no-http-cache
    test -f "$NUGET_PACKAGES/$sdk/codebelt.testenvironments.fixture/1.2.3/codebelt.testenvironments.fixture.1.2.3.nupkg"
)

# Each SDK must be exercised through its own global.json in a combined image.
for sdk do
    verify_sdk "$sdk"
done
