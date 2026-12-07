# syntax=docker/dockerfile:1
FROM node:24 AS build
# The js-debug release AI Studio pins (Packages/StudioKit/Sources/Debugging/DebugAdapters.swift, JSDebug.version).
ARG JS_DEBUG=1.140.1
RUN mkdir -p /out/cache/js-debug-$JS_DEBUG /out/bin \
    && curl -fsSL https://github.com/microsoft/vscode-js-debug/releases/download/v$JS_DEBUG/js-debug-dap-v$JS_DEBUG.tar.gz | tar -xz -C /out/cache/js-debug-$JS_DEBUG \
    && ln -s ../lib/node_modules/npm/bin/npm-cli.js /out/bin/npm \
    && ln -s ../lib/node_modules/npm/bin/npx-cli.js /out/bin/npx \
    && cp /usr/local/bin/node /out/bin/node \
    && npm install -g typescript@6 typescript-language-server vscode-langservers-extracted \
       @vue/language-server @vue/typescript-plugin @angular/language-server \
    && ln -s ../lib/node_modules/vscode-langservers-extracted/bin/vscode-eslint-language-server /out/bin/vscode-eslint-language-server \
    && ln -s ../lib/node_modules/@vue/language-server/bin/vue-language-server.js /out/bin/vue-language-server \
    && ln -s ../lib/node_modules/@angular/language-server/bin/ngserver /out/bin/ngserver \
    && ln -s ../lib/node_modules/typescript/bin/tsc /out/bin/tsc

FROM scratch
COPY --from=build /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=build /out/bin/ /usr/local/bin/
# Outside the agent's home, whose .cache other tools must still be able to create.
COPY --from=build /out/cache/ /usr/local/lib/ai-studio/
# TypeScript 6, the last with the tsserver the language server drives (7 is the native compiler without it).
COPY --chmod=755 <<'SCRIPT' /usr/local/bin/typescript-language-server
#!/bin/sh
exec node /usr/local/lib/node_modules/typescript-language-server/lib/cli.mjs "$@"
SCRIPT
