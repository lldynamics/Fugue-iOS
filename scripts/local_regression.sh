#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
simulator_destination() {
    python3 - "$1" <<'PYTHON'
import json
import re
import subprocess
import sys

family = sys.argv[1]
devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"]))
candidates = []
for runtime, items in devices["devices"].items():
    version = re.search(r"\.iOS-([0-9-]+)$", runtime)
    if not version:
        continue
    os_version = tuple(int(part) for part in version.group(1).split("-"))
    if os_version[0] < 18:
        continue
    for item in items:
        model = item["name"]
        if not model.startswith(family) or not item.get("isAvailable"):
            continue
        preferred = ("Pro" in model and "Max" not in model) if family == "iPhone" else "Pro 13" in model
        candidates.append((os_version, preferred, model, item["udid"]))
if not candidates:
    sys.exit(f"No available {family} simulator running iOS 18 or later")
print("platform=iOS Simulator,id=" + max(candidates)[-1])
PYTHON
}

derived_data="${DERIVED_DATA_PATH:-$PWD/build/local-regression}"
phone="${IPHONE_DESTINATION:-$(simulator_destination iPhone)}"
common=(-project iOSBox.xcodeproj -scheme iOSBox -derivedDataPath "$derived_data")

swift test --package-path Packages/FugueKit
python3 -B -m unittest discover -s scripts -p 'test_*.py'
xcodebuild build-for-testing "${common[@]}" -destination "$phone"
python3 -B scripts/generate_string_catalogs.py --extract-from "$derived_data/Build/Intermediates.noindex" --verify-synced
xcodebuild test-without-building "${common[@]}" -destination "$phone" -parallel-testing-enabled NO -only-testing:iOSBoxTests
if [[ "${RUN_UI_TESTS:-0}" == 1 ]]; then
    pad="${IPAD_DESTINATION:-$(simulator_destination iPad)}"
    xcodebuild test-without-building "${common[@]}" -destination "$phone" -parallel-testing-enabled NO -only-testing:iOSBoxUITests
    xcodebuild test-without-building "${common[@]}" -destination "$pad" -parallel-testing-enabled NO -only-testing:iOSBoxUITests
fi
