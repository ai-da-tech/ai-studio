#!/bin/bash
# Puts swagger-ui-dist into App/SwaggerUI, the copy AI Studio shows OpenAPI files with:
#   bash scripts/update-swagger-ui.sh 5.36.0 sha512-…
# The version and the integrity are npm's (npm view swagger-ui-dist@<version> dist.integrity). Decided 2026-12-02.
set -euo pipefail
version="$1"; integrity="$2"
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
curl -fsSL "https://registry.npmjs.org/swagger-ui-dist/-/swagger-ui-dist-$version.tgz" -o "$work/package.tgz"
got="sha512-$(openssl dgst -sha512 -binary "$work/package.tgz" | base64)"
[ "$got" = "$integrity" ] || { echo "swagger-ui-dist $version doesn't match its integrity: $got" >&2; exit 1; }
tar -xzf "$work/package.tgz" -C "$work"
out="$project_dir/App/SwaggerUI"
mkdir -p "$out"
cp "$work/package/swagger-ui-bundle.js" "$out/swagger-ui-bundle.js"
cp "$work/package/swagger-ui.css" "$out/swagger-ui.css"
cp "$work/package/LICENSE" "$out/SwaggerUI-LICENSE.txt"
cp "$work/package/NOTICE" "$out/SwaggerUI-NOTICE.txt"
cp "$work/package/swagger-ui-bundle.js.LICENSE.txt" "$out/SwaggerUI-bundle-LICENSES.txt"
echo "$version" > "$out/SwaggerUI-VERSION.txt"
echo "swagger-ui-dist $version → $out"
