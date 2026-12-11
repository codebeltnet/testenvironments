# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
FROM mcr.microsoft.com/dotnet/runtime-deps:10.0-resolute AS tools

RUN apt-get update \
    && apt-get install -y --no-install-recommends curl git libatomic1 procps \
    && rm -rf /var/lib/apt/lists/*

FROM tools AS sdk
ARG TARGETOS
ARG TARGETARCH
ARG DOTNET_VERSIONS

# Use the architecture-specific archive and SHA-512 sidecar used by dotnet/dotnet-docker.
RUN set -efu; \
    case "$TARGETOS/$TARGETARCH" in \
        linux/amd64) rid=linux-x64 ;; \
        linux/arm64) rid=linux-arm64 ;; \
        *) echo "Unsupported platform: $TARGETOS/$TARGETARCH" >&2; exit 1 ;; \
    esac; \
    set -- ${DOTNET_VERSIONS:-}; \
    test "$#" -gt 0 || { echo 'DOTNET_VERSIONS must contain exact SDK versions.' >&2; exit 1; }; \
    for version do \
        printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9]+([.-][A-Za-z0-9]+)*)?$' \
            || { echo "Invalid SDK version: $version" >&2; exit 1; }; \
    done; \
    mkdir -p /usr/share/dotnet /tmp/sdk; \
    cd /tmp/sdk; \
    # Extract the newest SDK last so shared host files come from the newest archive.
    for version in $(printf '%s\n' "$@" | sed 's/-/~/' | sort -Vu | sed 's/~/-/'); do \
        archive="dotnet-sdk-$version-$rid.tar.gz"; \
        url="https://builds.dotnet.microsoft.com/dotnet/Sdk/$version/$archive"; \
        curl -fsSL --retry 3 -O "$url" -O "$url.sha512"; \
        checksum=$(cut -d ' ' -f 1 "$archive.sha512"); \
        test "${#checksum}" -eq 128; \
        printf '%s  %s\n' "$checksum" "$archive" | sha512sum -c -; \
        tar -xzf "$archive" --no-same-owner -C /usr/share/dotnet; \
        install -D -m 0644 /usr/share/dotnet/LICENSE.txt "/usr/share/dotnet/licenses/$version/LICENSE.txt"; \
        install -D -m 0644 /usr/share/dotnet/ThirdPartyNotices.txt "/usr/share/dotnet/licenses/$version/ThirdPartyNotices.txt"; \
        rm "$archive" "$archive.sha512"; \
    done

FROM tools
ENV DOTNET_ROOT=/usr/share/dotnet \
    DOTNET_GENERATE_ASPNET_CERTIFICATE=false \
    DOTNET_NOLOGO=true \
    DOTNET_USE_POLLING_FILE_WATCHER=true \
    VSTEST_ARTIFACTS_BASE_DIRECTORY=/tmp \
    NUGET_XMLDOC_MODE=skip

COPY --from=sdk /usr/share/dotnet /usr/share/dotnet
ARG TARGETARCH
RUN set -eu; \
    case "$TARGETARCH" in \
        amd64) debugger_rid=linux-x64 ;; \
        arm64) debugger_rid=linux-arm64 ;; \
        *) exit 1 ;; \
    esac; \
    curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' https://aka.ms/getvsdbgsh -o /tmp/getvsdbg.sh; \
    sh /tmp/getvsdbg.sh -v latest -r "$debugger_rid" -l /vsdbg; \
    rm /tmp/getvsdbg.sh; \
    test -x /vsdbg/vsdbg; \
    test -s /vsdbg/license.txt; \
    ln -s /usr/share/dotnet/dotnet /usr/bin/dotnet \
    && ln -s /usr/share/dotnet/dnx /usr/bin/dnx \
    && ln -s /usr/share/dotnet /usr/local/.dotnet_install \
    && install -d -o app -g app /work

WORKDIR /work
CMD ["/bin/bash"]
