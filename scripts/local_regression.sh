#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ -n "${CODEX_SIM_SESSION_FD:-}" ]]; then
    echo "Run local_regression.sh outside a simulator session. For a held device use managed_test.sh." >&2
    exit 1
fi
case "${1:-}" in
    ""|--build-only) ;;
    *) echo "Usage: $0 [--build-only]" >&2; exit 2 ;;
esac
export DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$PWD/build/local-regression}"
export REGRESSION_BUNDLE_ID="${REGRESSION_BUNDLE_ID:-com.iosbox.app.regression}"
swift test --package-path Packages/FugueKit
python3 -B -m unittest discover -s scripts -p 'test_*.py'
xcodebuild build-for-testing -project iOSBox.xcodeproj -scheme iOSBox -derivedDataPath "$DERIVED_DATA_PATH" \
    -destination 'generic/platform=iOS Simulator' ARCHS="$(uname -m)" IOSBOX_BUNDLE_ID="$REGRESSION_BUNDLE_ID"
python3 -B scripts/generate_string_catalogs.py --extract-from "$DERIVED_DATA_PATH/Build/Intermediates.noindex" --verify-synced
if [[ "${1:-}" == --build-only ]]; then
    echo "Package tests, script checks, simulator build and catalog verification passed. Device tests not requested."
    exit 0
fi
if [[ "${RUN_UI_TESTS:-0}" == 1 ]]; then
    result=0
    /bin/bash scripts/managed_test.sh iPhone iOSBoxTests iOSBoxUITests || result=$?
    /bin/bash scripts/managed_test.sh iPad iOSBoxUITests || result=$?
    exit "$result"
else
    /bin/bash scripts/managed_test.sh iPhone iOSBoxTests
fi
