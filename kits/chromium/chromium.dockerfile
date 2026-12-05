# syntax=docker/dockerfile:1
# Debian 13's Chromium, as the sandbox is Debian 13: the program, its resources and every library it links (but
# glibc's own) go to one folder, with NSS's modules it loads itself and a font, so nothing of the sandbox's system
# changes. `chrome` there starts it with that folder's libraries.
FROM debian:trixie-slim AS build
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends chromium fonts-dejavu-core fontconfig \
    && out=/out/usr/local/lib/ai-studio/chromium \
    && mkdir -p "$out/lib" "$out/fonts" /out/usr/share/fonts/truetype \
    && cp -a /usr/lib/chromium "$out/chromium" \
    && nss=$(dirname "$(find /usr/lib -name libsoftokn3.so | head -1)") \
    && cp -aL "$nss"/libsoftokn3.so "$nss"/libfreeblpriv3.so "$nss"/libnssckbi.so "$out/lib/" 2>/dev/null; \
    for f in "$out"/chromium/chromium "$out"/chromium/*.so "$out"/lib/*.so; do ldd "$f" 2>/dev/null; done \
        | awk '/=> \// { print $3 }' | sort -u \
        | grep -vE '/(libc|libm|libdl|libpthread|librt|libresolv|ld-linux[^/]*)\.so' \
        | while read -r lib; do cp -aL "$lib" "$out/lib/"; done \
    && cp -a /etc/fonts "$out/fonts/etc" \
    && cp -a /usr/share/fonts/truetype/dejavu /out/usr/share/fonts/truetype/dejavu \
    && printf '%s\n' '#!/bin/sh' 'here=${AI_STUDIO_CHROMIUM:-/usr/local/lib/ai-studio/chromium}' \
        'export LD_LIBRARY_PATH="$here/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" FONTCONFIG_PATH="$here/fonts/etc"' \
        'exec "$here/chromium/chromium" "$@"' > "$out/chrome" \
    && chmod 755 "$out/chrome" \
    && AI_STUDIO_CHROMIUM="$out" "$out/chrome" --headless=new --no-sandbox --disable-gpu --dump-dom about:blank >/dev/null

FROM scratch
COPY --from=build /out/ /
