# Changelog

## [1.0.0] - 2026-12-11

This is the first versioned release of the Ubuntu 26.04 .NET test runner from a public repository with CI/CD, following earlier images that were maintained locally and published to Docker Hub without a release process. The version transition is `initial` because this repository has no earlier version tag, and the release does not document breaking changes against those earlier images. It adds exact SDK selection for Linux AMD64 and ARM64, native verification, verified OCI index promotion and Docker Hub deployment.

### Added

- Versioned Ubuntu 26.04 (Resolute) .NET test runner recipe in one `Dockerfile` for Linux AMD64 and ARM64, with exact .NET SDK selection through `DOTNET_VERSIONS`,
- Checksum-verified .NET SDK archives using Microsoft's SHA-512 sidecars, with each SDK's license and third-party notices kept under `/usr/share/dotnet/licenses/<sdk-version>`,
- ICU globalization, time zone, TLS and CA trust dependencies provided by Microsoft's `runtime-deps` base image, plus Git and curl,
- Microsoft's Visual Studio debugger installed at `/vsdbg` for AMD64 and ARM64 during the image build,
- Release SDK matrix in `.github/sdk-versions.json` selecting .NET 10.0.405, .NET 11.0.101 and their combination, with image tags derived by `BuildAndPublish.psm1`,
- Floating prerelease tags that end in `-prerelease`, kept separate from stable floating tags,
- `BuildAndPublish` command that builds an OCI archive, tests both platforms from it and checks the digest of every published alias,
- Native verification scripts and .NET workload tests that build and run against a local NuGet feed fixture on each native architecture,
- Verified multi-architecture OCI index assembly and promotion by digest, with GitHub-signed index provenance and durable release archives,
- Deployment recovery for interrupted release preparation and Docker Hub deployment,
- Pull request, container validation, release and Docker Hub deployment GitHub Actions workflows,
- Test tooling packages `xunit.v3.mtp-v2` 3.2.2 for the workload tests and `MinVer` 6.0.0 for the feed fixture,
- README covering the published images, SDK tag matrix, local builds, NuGet configuration, Visual Studio remote testing and the release process,
- MIT license.

[1.0.0]: https://github.com/codebeltnet/testenvironments/releases/tag/v1.0.0
