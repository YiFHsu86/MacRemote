#!/usr/bin/env bash
# MacRemote iOS 真机构建：只产出未签名 .ipa，由使用者自行签名（全能签等）。
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(grep -oE '// version: [0-9]+\.[0-9]+\.[0-9]+' "$PROJECT_DIR/Package.swift" | awk '{print $3}')"
BUNDLE_ID="${BUNDLE_ID:-com.ifanhsu.macremote}"
OUTPUT_DIR="$(cd "$PROJECT_DIR/../.." && pwd)/Publish"
IPA_NAME="MacRemote_iOS_v${VERSION}_unsigned.ipa"
IPA_PATH="$OUTPUT_DIR/$IPA_NAME"
echo "=== MacRemote iOS Device Build v${VERSION} (bundle id: ${BUNDLE_ID}) ==="
if [[ -e "$IPA_PATH" && "${OVERWRITE:-0}" != "1" ]]; then
    echo "ERROR: $IPA_PATH 已存在。确认覆盖请加 OVERWRITE=1，或先升版本号。"
    exit 1
fi
SCRATCH_DIR="$(mktemp -d /tmp/macremote-device-build-XXXXXX)"
trap 'rm -rf "$SCRATCH_DIR" "$PROJECT_DIR/.swiftpm"' EXIT
APP_BUNDLE="$SCRATCH_DIR/Payload/MacRemote.app"
DESTINATION="generic/platform=iOS" CONFIG=Release PRODUCTS_SUBDIR=Release-iphoneos PLATFORM=iPhoneOS
source "$PROJECT_DIR/build_ios_common.sh"
codesign --remove-signature "$APP_BUNDLE/MacRemote" 2>/dev/null || true
rm -f "$IPA_PATH"
(cd "$SCRATCH_DIR" && zip -qr "$IPA_PATH" Payload)
(cd "$OUTPUT_DIR" && shasum -a 256 "$IPA_NAME" > "$IPA_NAME.sha256")
echo "=== 完成: $IPA_PATH ==="
ls -lh "$IPA_PATH"
