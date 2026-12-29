#!/bin/bash
# Xcode compiles CodeEditSymbols' asset catalog and generates Bundle.module.
set -euo pipefail
cd "$(dirname "$0")/.."
derived="${STUDIO_TEST_BUILD_DIR:-$PWD/build/StudioKitTests}"
bash scripts/prepare-lint.sh "$derived"
cd Packages/StudioKit
xcodebuild test -scheme StudioKit-Package -destination 'platform=macOS' \
    -derivedDataPath "$derived" -skipPackagePluginValidation -skipMacroValidation "$@"
