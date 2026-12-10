#!/bin/sh
set -eu

# Microsoft getvsdbgsh 18.10.10709.3 release URLs and measured upstream hashes.
case "$(uname -m)" in
    x86_64) arch=x64; hash=1a337cf2c3d240d4fde58d1a4988c17215dc653c4d63f9e6e9339e67a8a47ed8 ;;
    aarch64) arch=arm64; hash=3012f912c67b1146bb29251825e165158234f341717418edcfd1854984aebb7a ;;
    *) echo 'vsdbg is available for x64 and ARM64.' >&2; exit 1 ;;
esac
destination=${1:-/vsdbg}
archive=$(mktemp)
trap 'rm -f -- "$archive"' EXIT
curl -fsSL --retry 3 "https://download.visualstudio.microsoft.com/download/pr/d93f66b9-311f-4c85-8812-48e1350348ff/vsdbg-linux-$arch.tar.gz" -o "$archive"
printf '%s  %s\n' "$hash" "$archive" | sha256sum -c -
mkdir -p -- "$destination"
tar -xzf "$archive" --no-same-owner --no-same-permissions -C "$destination"
chmod 755 "$destination/vsdbg"
