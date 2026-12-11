# Codebelt Test Environments

- Keep `main` PR-only. Work from a short-lived versioned feature branch and require the native quality gate before merge.
- Keep SDK release versions in `.github/sdk-versions.json` and derive image tags from `BuildAndPublish.psm1`.
- Use one `Dockerfile` for Linux AMD64 and ARM64. Call any additional recipe `<purpose>.Dockerfile`.
- Verify real workloads on both native architectures. Describe emulation separately.
- Build once for release and promote the verified OCI indexes by digest after approval.
- Keep customer package feeds, credentials and trust material external to the build.
- CI/CD implementations must follow established Codebelt workflow naming, job naming, operational reporting and GitHub Actions Job Summary conventions. Inspect existing Codebelt implementations before introducing new patterns. Prefer reuse and consistency over repository-specific alternatives.
