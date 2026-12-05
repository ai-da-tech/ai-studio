# syntax=docker/dockerfile:1
# Swift.org's toolchain for Debian 13, the sandbox's own release, on plain Debian 13 with the dependencies swift.org
# lists for it: the mixin keeps only what the install adds. The tarball is checked against its signature with
# swift.org's keys. It brings swift (build, run, test), SourceKit-LSP and LLDB with lldb-dap.
FROM debian:trixie-slim
ARG TARGETARCH
ARG SWIFT_VERSION=6.4.3
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl gnupg \
      binutils binutils-gold gcc git libcurl4-openssl-dev libedit-dev libicu-dev libncurses-dev libpython3-dev \
      libsqlite3-dev libstdc++-14-dev libxml2-dev pkg-config tzdata unzip uuid-dev zip \
    && platform="debian13$([ "$TARGETARCH" != arm64 ] || echo -aarch64)" \
    && url="https://download.swift.org/swift-${SWIFT_VERSION}-release/${platform}/swift-${SWIFT_VERSION}-RELEASE/swift-${SWIFT_VERSION}-RELEASE-${platform}.tar.gz" \
    && curl -fsSL -o /tmp/swift.tar.gz "$url" \
    && curl -fsSL -o /tmp/swift.tar.gz.sig "$url.sig" \
    && export GNUPGHOME="$(mktemp -d)" \
    && curl -fsSL https://swift.org/keys/all-keys.asc | gpg --batch --quiet --import \
    && gpg --batch --verify /tmp/swift.tar.gz.sig /tmp/swift.tar.gz \
    && tar -xzf /tmp/swift.tar.gz -C / --strip-components=1 \
    && rm -rf /tmp/swift.tar.gz /tmp/swift.tar.gz.sig "$GNUPGHOME" /var/lib/apt/lists/* /var/cache/apt/*
# The runtime's crash handler can't protect its memory in the sandbox's VM and says so on every run; it is off.
ENV SWIFT_BACKTRACE=enable=no
