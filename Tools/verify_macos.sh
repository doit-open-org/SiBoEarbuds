#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodebuild >/dev/null || { echo "Requires macOS with Xcode and iOS SDK."; exit 1; }
mkdir -p BuildEvidence
SIBO_DERIVED_DATA="${SIBO_DERIVED_DATA:-${TMPDIR:-/tmp}/SiBoEarbuds-DerivedData}"
xcodebuild -workspace SiBoEarbuds.xcworkspace -scheme SiBoEarbuds -destination 'generic/platform=iOS Simulator' -derivedDataPath "$SIBO_DERIVED_DATA" CODE_SIGNING_ALLOWED=NO build 2>&1 | tee BuildEvidence/build.log
if [[ -n "${IOS_TEST_DESTINATION:-}" ]]; then
 xcodebuild -workspace SiBoEarbuds.xcworkspace -scheme SiBoEarbuds -destination "$IOS_TEST_DESTINATION" -derivedDataPath "$SIBO_DERIVED_DATA" -resultBundlePath "BuildEvidence/Tests-$(date +%Y%m%d-%H%M%S).xcresult" CODE_SIGNING_ALLOWED=NO test 2>&1 | tee BuildEvidence/test.log
fi
