#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
    echo 'import SwiftUI'
    sed -n '/^struct FlowLayout:/,/^}/p' App/ProjectEnvironmentViews.swift
} > "$tmp/Flow.swift"
xcrun swiftc -module-cache-path "$tmp/modules" -swift-version 6 -warnings-as-errors "$tmp/Flow.swift" Studio/UsageMetric.swift scripts/ui-tests/UsageLayout.swift -o "$tmp/layout"
"$tmp/layout"
