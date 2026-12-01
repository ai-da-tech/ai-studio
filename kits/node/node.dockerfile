# syntax=docker/dockerfile:1
FROM node:24 AS build
# The js-debug release AI Studio pins (Packages/StudioKit/Sources/Debugging/DebugAdapters.swift, JSDebug.version).
ARG JS_DEBUG=1.140.1
RUN mkdir -p /out/cache/js-debug-$JS_DEBUG /out/bin \
    && curl -fsSL https://github.com/microsoft/vscode-js-debug/releases/download/v$JS_DEBUG/js-debug-dap-v$JS_DEBUG.tar.gz | tar -xz -C /out/cache/js-debug-$JS_DEBUG \
    && ln -s ../lib/node_modules/npm/bin/npm-cli.js /out/bin/npm \
    && ln -s ../lib/node_modules/npm/bin/npx-cli.js /out/bin/npx \
    && cp /usr/local/bin/node /out/bin/node

FROM scratch
COPY --from=build /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=build /out/bin/ /usr/local/bin/
# Outside the agent's home, whose .cache other tools must still be able to create.
COPY --from=build /out/cache/ /usr/local/lib/ai-studio/
