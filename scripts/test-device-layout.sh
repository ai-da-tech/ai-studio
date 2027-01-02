#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Compile the actual SwiftUI controls without launching the workspace or connecting devices.
{
    echo 'import SwiftUI'
    sed -n '/^struct DeviceInspectorHeader:/,/^}/p' App/DeviceInspectorView.swift
    sed -n '/^struct DeviceButton:/,/^@MainActor/{ /^@MainActor/d; p; }' App/MobileDevices.swift
    echo 'enum MobileDeviceLabel {'
    sed -n '/public static func unique(/,$p' Packages/StudioKit/Sources/BuiltinTools/MobileDeviceLabel.swift
} > "$tmp/Controls.swift"
xcrun swiftc -module-cache-path "$tmp/modules" -swift-version 6 -warnings-as-errors "$tmp/Controls.swift" App/AdaptiveSegmentedPicker.swift scripts/ui-tests/DeviceLayout.swift -o "$tmp/layout"
"$tmp/layout"
