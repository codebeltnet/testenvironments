# Codebelt Test Environments

Codebelt publishes Ubuntu 26.04 LTS (Resolute) .NET build and test environments as `codebeltnet/ubuntu-testrunner` on [Docker Hub](https://hub.docker.com/r/codebeltnet/ubuntu-testrunner). Each new release targets Linux AMD64 and ARM64 through one OCI index per tag. Use [Microsoft’s SDK images](https://github.com/dotnet/dotnet-docker/blob/main/README.sdk.md) for standard single-SDK jobs, especially if you need their bundled PowerShell tooling. Use Codebelt when you need the exact SDK inventory, multiple SDKs in the same workspace, or the remote test setup described here.

The release matrix pins the serviced .NET 10 LTS and .NET 11 STS SDKs, their combination, and an explicitly selected .NET 11 RC validation case. The Dockerfile uses Microsoft’s digest-pinned Resolute [runtime-deps image](https://github.com/dotnet/dotnet-docker/tree/main/src/runtime-deps), with full ICU globalization, time zones, TLS and CA trust. It adds Git and SDK tooling, then verifies each exact SDK archive against Microsoft’s SHA-512 sidecar. The Microsoft base provides the native dependencies without installing an SDK of its own. PowerShell inside the image is outside the product scope.

Each SDK’s license and third-party notices are preserved under `/usr/share/dotnet/licenses/<sdk-version>`.

| SDK selection | Docker tags |
|---|---|
| `10.0.404` | `10`, `10.0`, `10.0.404` |
| `11.0.100` | `11`, `11.0`, `11.0.100` |
| `10.0.404 11.0.100` | `10-11`, `10.0-11.0`, `10.0.404-11.0.100` |

Combination tags follow argument order to preserve existing names. Prerelease floating tags end in `-prerelease`. The specific prerelease tag follows the existing shortening convention, for example `11.0.100-rc.3` for `11.0.100-rc.3.26522.148`. Prefer an OCI digest when you need immutable consumption. GitHub product versions such as `v1.0.0` identify the release containing the verified image set.

## Build and test

```powershell
Import-Module .\BuildAndPublish.psm1 -Force
BuildAndPublish 10.0.404 11.0.100 -WhatIf -PassThru

docker build --build-arg 'DOTNET_VERSIONS=10.0.404 11.0.100' -t testrunner:local .
.\tests\Test-Image.ps1 -Image testrunner:local -Architecture amd64 -SdkVersion '10.0.404','11.0.100'
```

`BuildAndPublish 10.0.404`, `BuildAndPublish 11.0.100` and `BuildAndPublish 10.0.404 11.0.100` build and test a local multi-platform image before pushing. Use a Docker daemon with the containerd image store and support for running both platforms, plus credentials for the destination registry. Use `-Repository` and `-ImageName` for a development registry. `-Dockerfile` defaults to `.\Dockerfile`. The project release workflow is the production path with native functional gates and verified artifact promotion. Use `global.json` with `rollForward: disable` to select an exact installed SDK per solution.

## NuGet, certificates and workspace permissions

NuGet uses its normal configuration hierarchy. On Linux, mount centrally managed user settings at `$HOME/.nuget/NuGet/NuGet.Config` or machine-wide settings under `/etc/opt/NuGet/Config`. Some developer tools also use `$HOME/.config/NuGet`. A read-only mount works for restore. A job that supplies an explicit file can use `dotnet restore --configfile /run/config/NuGet.Config`. Configure a private feed with `NuGetPackageSourceCredentials_<source-name>` or a compatible credential provider installed at runtime. Windows-encrypted credentials need to be resolved by the host or supplied through a Linux-compatible credential mechanism. [NuGet configuration](https://learn.microsoft.com/en-us/nuget/consume-packages/configuring-nuget-behavior) · [Authenticated feeds](https://learn.microsoft.com/en-us/nuget/consume-packages/consuming-packages-authenticated-feeds)

Supply private CAs at execution time. For .NET, provision Ubuntu’s system trust with `update-ca-certificates` or add the CA to the running user’s .NET root store. For tools such as cURL, a mounted PEM bundle that includes the public roots and enterprise CA can be selected with `SSL_CERT_FILE`. [Linux .NET trust stores](https://learn.microsoft.com/en-us/dotnet/standard/security/cross-platform-cryptography#trusted-root-certificate-locations-on-linux)

The default user is root, consistent with the legacy and Microsoft SDK images. Use `--user app` (UID 1654) or a host-matched UID/GID with a writable `HOME` and `NUGET_PACKAGES` mount. Grant that identity access to the workspace and cache on the host. SDK files are shared read-only for non-root users.

## Visual Studio remote testing and debugging

Add a `testenvironments.json` next to the solution and select **Codebelt Ubuntu** in Visual Studio Test Explorer. [Visual Studio remote testing](https://learn.microsoft.com/en-us/visualstudio/test/remote-testing)

```json
{
  "version": "1",
  "environments": [
    {
      "name": "Codebelt Ubuntu",
      "type": "docker",
      "dockerImage": "codebeltnet/ubuntu-testrunner:10-11"
    }
  ]
}
```

For a manual run and attach session, start the container with your workspace mounted.

```powershell
docker run -d --name remote-tests --cap-add=SYS_PTRACE -v "${PWD}:/work" codebeltnet/ubuntu-testrunner:10-11 sleep infinity
docker exec remote-tests dotnet test /work/MySolution.sln
docker exec remote-tests install-vsdbg /vsdbg
docker exec -d remote-tests dotnet run --project /work/src/MyApp/MyApp.csproj
```

In Visual Studio, use **Debug → Attach to Process**, select **Docker (Linux Container)** and choose the running container. The checksum-pinned `install-vsdbg` command downloads the matching Microsoft debugger for licensed local use. An IDE-managed installation also works. The Microsoft license in the archive governs use. [Visual Studio Docker attach](https://learn.microsoft.com/en-us/visualstudio/debugger/attach-to-process-running-in-docker-container)

## Contributing and releasing

Use a short-lived `vMAJOR.MINOR.PATCH/context` branch and a pull request into `main`. Require the **Native quality gate** and review on `main`. CI tests the exact SDK selections in [the release matrix](.github/sdk-versions.json) on native AMD64 and ARM64. Set a prerelease entry’s `publish` to `true` explicitly when its aliases should be promoted.

Tag a reviewed commit in `main` history with `vMAJOR.MINOR.PATCH`. The release workflow collects both native-tested exports, assembles their OCI indexes and prepares a draft with the archives, digests and checksums. BuildKit records an SBOM and minimal provenance for each platform. Enable GitHub immutable releases before publishing the draft. The **Production** environment requires an approver and a repository-scoped Docker Hub publishing identity in `DOCKER_HUB_USERNAME` and `DOCKER_HUB_TOKEN`. Deployment validates the current published release, copies the saved indexes by digest and verifies every registry alias.

Refresh the base and tool pins as part of servicing. Exact SDK versions and the base are pinned. The Ubuntu tool packages follow the signed Resolute repositories at build time, so clean rebuilds can include newer packages. The verified release archive preserves the exact content promoted to Docker Hub. Legacy Mono images remain outside this release matrix.
