# syntax=docker/dockerfile:1
# Flutter's Linux SDK downloads are x86-64 only; a clone of its stable branch fetches Dart for the sandbox's own
# architecture. The SDK belongs to the agent, as Flutter writes its caches inside it.
FROM debian:trixie-slim AS build
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl git unzip xz-utils \
    && git clone --depth 1 --branch stable https://github.com/flutter/flutter.git /flutter \
    && git config --global --add safe.directory /flutter \
    && /flutter/bin/flutter config --no-analytics --no-cli-animations \
    && /flutter/bin/flutter --version \
    && /flutter/bin/flutter precache --universal \
    && rm -rf /flutter/dev /flutter/examples /flutter/bin/cache/downloads \
    && mkdir -p /out \
    && ln -s /usr/local/flutter/bin/flutter /out/flutter \
    && ln -s /usr/local/flutter/bin/dart /out/dart

FROM scratch
COPY --from=build --chown=1000:1000 /flutter /usr/local/flutter
COPY --from=build /out/ /usr/local/bin/
