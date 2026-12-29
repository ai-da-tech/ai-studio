# syntax=docker/dockerfile:1
# JetBrains' Kotlin language server where AI Studio starts it from (KotlinLSP.version), the archive for the sandbox's
# architecture checked against its SHA-256. It carries its own Java runtime.
ARG TARGETARCH

FROM debian:trixie-slim AS server-arm64
ADD --checksum=sha256:275753f169c46c596d09caae44858077b625a57e164ddea5273441b7fd783353 \
    https://download.jetbrains.com/language-server/kotlin-server/271.6135.0/kotlin-server-271.6135.0-aarch64.tar.gz /tmp/server.tar.gz

FROM debian:trixie-slim AS server-amd64
ADD --checksum=sha256:e0407b58bd94622dad6ceb8752cb146b970fdaa12ee6ea8d34d36a1b1f9fd08d \
    https://download.jetbrains.com/language-server/kotlin-server/271.6135.0/kotlin-server-271.6135.0.tar.gz /tmp/server.tar.gz

FROM server-${TARGETARCH} AS build
RUN mkdir -p /out/kotlin-server-271.6135.0 \
    && tar -xzf /tmp/server.tar.gz -C /out/kotlin-server-271.6135.0 --strip-components=1 \
    && chmod -R a+rX /out

FROM scratch
COPY --from=build /out/ /usr/local/lib/ai-studio/
