# Changelog

## [1.0.0] - 2026-12-10

### Added

- Ubuntu 26.04 test runner with exact .NET SDK selection for AMD64 and ARM64.
- Native functional verification and release promotion of verified OCI indexes.
- Microsoft’s Visual Studio debugger preinstalled at `/vsdbg` for AMD64 and ARM64.
- Durable release archives with signed OCI index provenance and deployment recovery.

### Changed

- Consolidated the Ubuntu, ARM64 and preview build recipes into `Dockerfile`.
- Isolated prerelease floating tags from stable tags.

### Fixed

- Restored ICU globalization and provided certificate, OpenSSL and time-zone dependencies through Microsoft’s runtime-deps image.
