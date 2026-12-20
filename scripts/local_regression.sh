#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
pool="$HOME/.codex/bin/simulator-session.py"
portable_mode=0
if [[ -x "$pool" ]]; then
    if [[ -z "${CODEX_SIM_SESSION_FD:-}" ]]; then
        # Keep one foreground lock through both test destinations, including teardown.
        exec "$pool" -- /bin/bash "$PWD/scripts/local_regression.sh" "$@"
    fi
    "$pool" --check-held primary
else
    portable_mode=1
    echo "Shared simulator session tool not found ($pool); using portable simulator selection." >&2
fi

simulator_destination() {
    if [[ "$portable_mode" == 1 ]]; then
        python3 -B scripts/simulator_destination.py --portable "$1" "$2"
    else
        python3 -B scripts/simulator_destination.py "$1" "$2"
    fi
}

derived_data="${DERIVED_DATA_PATH:-$PWD/build/local-regression}"
phone="$(simulator_destination iPhone "${IPHONE_DESTINATION:-}")"
if [[ "${RUN_UI_TESTS:-0}" == 1 ]]; then
    pad="$(simulator_destination iPad "${IPAD_DESTINATION:-}")"
fi
common=(-project iOSBox.xcodeproj -scheme iOSBox -derivedDataPath "$derived_data")

swift test --package-path Packages/FugueKit
python3 -B -m unittest discover -s scripts -p 'test_*.py'
xcodebuild build-for-testing "${common[@]}" -destination "$phone"
python3 -B scripts/generate_string_catalogs.py --extract-from "$derived_data/Build/Intermediates.noindex" --verify-synced
xcodebuild test-without-building "${common[@]}" -destination "$phone" -parallel-testing-enabled NO -only-testing:iOSBoxTests
if [[ "${RUN_UI_TESTS:-0}" == 1 ]]; then
    xcodebuild test-without-building "${common[@]}" -destination "$phone" -parallel-testing-enabled NO -only-testing:iOSBoxUITests
    xcodebuild test-without-building "${common[@]}" -destination "$pad" -parallel-testing-enabled NO -only-testing:iOSBoxUITests
fi
