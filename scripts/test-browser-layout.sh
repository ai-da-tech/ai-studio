#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    echo 'import WebKit'
    sed -n '/^extension WKWebViewConfiguration {/,/^}/p' Packages/StudioKit/Sources/Browsing/PreviewPage.swift
} > "$tmp/Inspector.swift"
xcrun swiftc -module-cache-path "$tmp/modules" -swift-version 6 -warnings-as-errors \
    "$tmp/Inspector.swift" Studio/BrowserSurface.swift scripts/ui-tests/BrowserLayout.swift -o "$tmp/layout"
"$tmp/layout"
