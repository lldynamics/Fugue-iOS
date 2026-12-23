#!/usr/bin/env bash
# A foreground invocation for a single registered device, including targeted retests.
set -euo pipefail
cd "$(dirname "$0")/.."
pool="$HOME/.codex/bin/simulator-session.py"
[[ -x "$pool" ]] || { echo "Shared simulator session tool required: $pool" >&2; exit 1; }
case "${1:-}" in
    iPhone) alias_name=iphone; requested="${IPHONE_DESTINATION:-}" ;;
    iPad) alias_name=ipad; requested="${IPAD_DESTINATION:-}" ;;
    *) echo 'Usage: managed_test.sh iPhone|iPad test-target[/suite[/method]] ...' >&2; exit 2 ;;
esac
[[ $# -ge 2 ]] || { echo 'At least one test target required.' >&2; exit 2; }
if [[ "${FUGUE_SIMULATOR_PINYIN:-}" == 1 && -z "${FUGUE_SIMULATOR_AXE:-}" ]]; then
    echo 'Managed Pinyin input requires FUGUE_SIMULATOR_AXE.' >&2
    exit 2
fi
if [[ -z "${CODEX_SIM_SESSION_FD:-}" ]]; then
    exec "$pool" --managed "$alias_name" -- /bin/bash "$PWD/scripts/managed_test.sh" "$@"
fi
destination="$(python3 -B scripts/simulator_destination.py "$1" "$requested")"
shift
tests=()
for test in "$@"; do
    tests+=("-only-testing:$test")
done
runner=(xcodebuild)
if [[ -n "${FUGUE_SIMULATOR_AXE:-}" ]]; then
    runner=(python3 -B scripts/simulator_touch.py)
fi
exec "${runner[@]}" test-without-building -project iOSBox.xcodeproj -scheme iOSBox \
    -derivedDataPath "${DERIVED_DATA_PATH:-$PWD/build/local-regression}" \
    -destination "$destination" -parallel-testing-enabled NO "${tests[@]}" \
    IOSBOX_BUNDLE_ID="${REGRESSION_BUNDLE_ID:-com.iosbox.app.regression}"
