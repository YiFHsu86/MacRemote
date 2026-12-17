#!/usr/bin/env bash
# 构建 MacRemoteAudio.driver（arm64 + x86_64）并用驱动自测程序验证。
# 用法：scripts/build_audio_driver.sh <输出目录> [版本]
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:?输出目录}"
VERSION="${2:-$(grep -oE '// version: [0-9]+\.[0-9]+\.[0-9]+' "$PROJECT_DIR/Package.swift" | awk '{print $3}')}"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode-beta.app/Contents/Developer}"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
DRIVER="$OUT/MacRemoteAudio.driver"
rm -rf "$DRIVER"
mkdir -p "$DRIVER/Contents/MacOS"
sed "s/__VERSION__/${VERSION}/g" "$PROJECT_DIR/Driver/Info.plist" > "$DRIVER/Contents/Info.plist"
xcrun clang -bundle -O2 -Wall -Wextra -Werror -mmacosx-version-min=14.0 -isysroot "$SDK" -arch arm64 -arch x86_64 \
    -framework CoreAudio -framework CoreFoundation -o "$DRIVER/Contents/MacOS/MacRemoteAudio" "$PROJECT_DIR/Driver/MacRemoteAudio.c"
TEST_BIN="$OUT/.driver-test"
xcrun clang -O0 -Wall -isysroot "$SDK" -framework CoreAudio -framework CoreFoundation -o "$TEST_BIN" "$PROJECT_DIR/Driver/test_driver.c"
"$TEST_BIN" "$DRIVER/Contents/MacOS/MacRemoteAudio"
rm -f "$TEST_BIN"
echo "$DRIVER"
