# syntax=docker/dockerfile:1
# JetBrains' Kotlin language server where AI Studio starts it from (KotlinLSP.version), the archive for the sandbox's
# architecture checked against its SHA-256. It carries its own Java runtime.
ARG TARGETARCH

FROM debian:trixie-slim AS server-arm64
ADD --checksum=sha256:a31835754904fb6286a974bb415edbde971a19fb81646fd431601f57cf33ff52 \
    https://download.jetbrains.com/language-server/kotlin-server/271.3588.0/kotlin-server-271.3588.0-aarch64.tar.gz /tmp/server.tar.gz

FROM debian:trixie-slim AS server-amd64
ADD --checksum=sha256:0232cf959ff59e138c7ce2e8665018ca4622cad1088d63aa727e5b4f6ce73717 \
    https://download.jetbrains.com/language-server/kotlin-server/271.3588.0/kotlin-server-271.3588.0.tar.gz /tmp/server.tar.gz

FROM server-${TARGETARCH} AS build
RUN mkdir -p /out/kotlin-server-271.3588.0 \
    && tar -xzf /tmp/server.tar.gz -C /out/kotlin-server-271.3588.0 --strip-components=1 \
    && chmod -R a+rX /out

FROM scratch
COPY --from=build /out/ /usr/local/lib/ai-studio/
