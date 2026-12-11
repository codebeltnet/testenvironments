# Codebelt Test Environments

Codebelt publishes Ubuntu 26.04 LTS (Resolute) .NET build and test environments as `codebeltnet/ubuntu-testrunner` on [Docker Hub](https://hub.docker.com/r/codebeltnet/ubuntu-testrunner). Each new release targets Linux AMD64 and ARM64 through one OCI index per tag. Use [Microsoft’s SDK images](https://github.com/dotnet/dotnet-docker/blob/main/README.sdk.md) for standard single-SDK jobs, especially if you need their bundled PowerShell tooling. Use Codebelt when you need the exact SDK inventory, multiple SDKs in the same workspace, or the remote test setup described here.

The [release matrix](.github/sdk-versions.json) selects exact .NET 10 LTS and .NET 11 STS SDKs and their combination. Each entry is built, verified and published. The Dockerfile uses Microsoft’s floating Resolute [runtime-deps image](https://github.com/dotnet/dotnet-docker/tree/main/src/runtime-deps), with ICU globalization, time zones, TLS and CA trust. It adds Git and SDK tooling and verifies every SDK archive against Microsoft’s SHA-512 sidecar.

Each SDK’s license and third-party notices are preserved under `/usr/share/dotnet/licenses/<sdk-version>`.

| SDK selection | Docker tags |
|---|---|
| `10.0.405` | `10`, `10.0`, `10.0.405` |
| `11.0.101` | `11`, `11.0`, `11.0.101` |
| `10.0.405 11.0.101` | `10-11`, `10.0-11.0`, `10.0.405-11.0.101` |

Combination tags follow argument order to preserve existing names. Prerelease floating tags end in `-prerelease`. The specific prerelease tag follows the existing shortening convention, for example `11.0.100-rc.3` for `11.0.100-rc.3.26522.148`. Prefer an OCI digest when you need immutable consumption. GitHub product versions such as `v1.0.0` identify the release containing the verified image set.

## Build and test

```powershell
Import-Module .\BuildAndPublish.psm1 -Force
BuildAndPublish 10.0.404 11.0.100 -WhatIf -PassThru

docker build --build-arg 'DOTNET_VERSIONS=10.0.404 11.0.100' -t testrunner:local .
.\tests\Test-Image.ps1 -Image testrunner:local -Architecture amd64 -SdkVersion '10.0.404','11.0.100'
```

`BuildAndPublish 10.0.404`, `BuildAndPublish 11.0.100` and `BuildAndPublish 10.0.404 11.0.100` accept the original positional arguments. To publish, supply a development registry via `-Repository` and optionally an alternate `-ImageName`. The command exports one OCI archive, tests both platforms from it and checks the published digest of every alias. Use PowerShell 7.4+, a Docker daemon with the containerd image store, and native or emulated execution for both platforms. Docker Hub production publishing uses the GitHub Release workflow. Use `global.json` with `rollForward: disable` to select an exact installed SDK per solution.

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
docker exec -d remote-tests dotnet run --project /work/src/MyApp/MyApp.csproj
```

In Visual Studio, use **Debug → Attach to Process**, select **Docker (Linux Container)** and choose the running container. The image installs Microsoft’s architecture-specific debugger at `/vsdbg` during the build. Its license is available at `/vsdbg/license.txt` and governs use and distribution. [Visual Studio Docker attach](https://learn.microsoft.com/en-us/visualstudio/debugger/attach-to-process-running-in-docker-container)

## Contributing and releasing

Use a short-lived `vMAJOR.MINOR.PATCH/context` branch and a pull request into `main`. Require review and **containers / Native quality gate** on `main`. CI runs the release SDK selections on native AMD64 and ARM64. The PowerShell command also accepts explicit prerelease SDKs for development images.

Tag a reviewed commit in `main` history with `vMAJOR.MINOR.PATCH`. The release workflow assembles and independently verifies each pair of native exports, preserving their embedded BuildKit SBOMs and provenance. GitHub signs each resulting index. The draft carries the archive or ordered pieces, their sizes and checksums, and the signature bundle. After verifying the attachments, the workflow deletes transient Actions artifacts. To recover interrupted draft preparation, rerun failed jobs while their verified outputs are retained. The draft reuses matching attachments and rejects conflicts.

Enable GitHub immutable releases before publishing the draft and configure required reviewers on **Production**. Docker Hub deployment requires the `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` secrets. Deployment reconstructs the saved archives and checks integrity and provenance before Production approval. It checks them again before promotion, then verifies all aliases and both platform pulls anonymously. Each workflow run ends with a GitHub Actions Job Summary built from its verification records, including recovery guidance when a stage fails. For interrupted deployment, run **Deploy Docker Hub images** from `main` with the published tag. Recovery requires the highest published stable product version and uses its durable assets without rebuilding.

The trusted Microsoft base and Ubuntu tool packages can refresh on a clean build. Release promotion always uses the exact verified OCI digest. Legacy Mono images remain outside the release matrix.
