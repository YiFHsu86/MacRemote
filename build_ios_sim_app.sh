#!/usr/bin/env bash
# MacRemote iOS 模拟器构建：./build_ios_sim_app.sh [--run]
# .app 只在临时目录组装，装完即删，不往 Publish/ 放东西。
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(grep -oE '// version: [0-9]+\.[0-9]+\.[0-9]+' "$PROJECT_DIR/Package.swift" | awk '{print $3}')"
SIM_NAME="${SIM_NAME:-iPhone 18 Pro}"
BUNDLE_ID="com.ifanhsu.macremote"
SCRATCH_DIR="$(mktemp -d /tmp/macremote-sim-build-XXXXXX)"
APP_BUNDLE="$SCRATCH_DIR/MacRemote.app"
trap 'rm -rf "$SCRATCH_DIR" "$PROJECT_DIR/.swiftpm"' EXIT
DESTINATION="platform=iOS Simulator,name=${SIM_NAME}" CONFIG=Debug PRODUCTS_SUBDIR=Debug-iphonesimulator PLATFORM=iPhoneSimulator
echo "=== MacRemote iOS Simulator Build v${VERSION} (${SIM_NAME}) ==="
source "$PROJECT_DIR/build_ios_common.sh"
codesign --force --sign - "$APP_BUNDLE" >/dev/null 2>&1
xcrun simctl boot "$SIM_NAME" 2>/dev/null || true
xcrun simctl bootstatus "$SIM_NAME" >/dev/null 2>&1 || true
xcrun simctl install "$SIM_NAME" "$APP_BUNDLE"
echo "=== 完成: 已安装到模拟器 ${SIM_NAME} ==="
if [[ "${1:-}" == "--run" ]]; then
    open -a Simulator 2>/dev/null || true
    xcrun simctl launch "$SIM_NAME" "$BUNDLE_ID"
fi
