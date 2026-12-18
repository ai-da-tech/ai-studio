#!/bin/bash
# SwiftLint writes its cache before Xcode creates the build tool plugin's Output directory.
set -euo pipefail
plugins="$1/Build/Intermediates.noindex/BuildToolPluginIntermediates"
for target in CodeEditTextView CodeEditSourceEditor; do
    package=$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')
    mkdir -p "$plugins/$package.output/$target/SwiftLint/Output"
done
