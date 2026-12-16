#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$PROJECT_DIR/.build/touchbar-tests"
TEST_APP="$TEST_DIR/TouchBarTests.app"
SDK_PATH="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
mkdir -p "$TEST_APP/Contents/MacOS" "$TEST_DIR"
cd "$PROJECT_DIR"

source scripts/hook-core-build.sh
source scripts/swift-module-cache.sh
SWIFT_MODULE_CACHE="$(swift_module_cache_path "$(uname -m)-apple-macosx11.0" "$SDK_PATH")"
swiftc "${HOOK_CORE_SWIFT_FLAGS[@]}" -swift-version 5 -sdk "$SDK_PATH" -target "$(uname -m)-apple-macosx11.0" \
    -module-cache-path "$SWIFT_MODULE_CACHE" \
    Sources/DiagnosticEvent.swift Sources/DiagnosticTaskTrace.swift Sources/TouchBarHardware.swift Sources/SystemTouchBarPresenter.swift Sources/PersistentTouchBarController.swift \
    Sources/DesignTokens.swift Sources/ResetForecastIndicator.swift Sources/TouchBarRateLimitsView.swift Sources/AppIdentity.swift Sources/TaskStatusAppearance.swift Sources/SegmentedBatteryBar.swift \
    Sources/DiagnosticTaskPresentation.swift Sources/LimitModels.swift Sources/LocalTokenUsageReader.swift Sources/TokenUsageScanner.swift \
    Sources/CompactHUDPanel.swift Sources/CompactHUDViewController.swift Sources/HUDAppearance.swift \
    Tests/PersistentTouchBarTests.swift \
    -o "$TEST_APP/Contents/MacOS/TouchBarTests"
cp Tests/TouchBarTests-Info.plist "$TEST_APP/Contents/Info.plist"
"$TEST_APP/Contents/MacOS/TouchBarTests" "$@"
