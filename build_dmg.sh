#!/usr/bin/env bash
# MacRemoteHost（Mac 伴侣程序）打包：测试门禁 → release arm64 → 组包签名 → 自检 → DMG
# 签名身份默认“MacRemote Local Signing”（scripts/create_signing_identity.sh 创建）；
# 首次使用时钥匙串会弹窗询问 codesign 能否使用该密钥，请点“始终允许”。
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode-beta.app/Contents/Developer}"
VERSION="$(grep -oE '// version: [0-9]+\.[0-9]+\.[0-9]+' Package.swift | awk '{print $3}')"
SIGN_ID="${SIGN_ID:-MacRemote Local Signing}"
echo "=== MacRemoteHost Build v${VERSION} ==="

PUBLISH_DIR="$(cd "$PROJECT_DIR/../.." && pwd)/Publish"
BUILD_CACHE="$PUBLISH_DIR/.macremote-build"   # SwiftPM 构建缓存，复用
DMG_NAME="MacRemoteHost_${VERSION}_arm64.dmg"
FINAL_DMG="$PUBLISH_DIR/$DMG_NAME"
if [[ -f "$FINAL_DMG" && "${OVERWRITE:-0}" != "1" ]]; then
    echo "ERROR: $FINAL_DMG 已存在，拒绝覆盖。请先提升 Package.swift 的版本号。" >&2
    exit 1
fi
SCRATCH_DIR="$(mktemp -d "$PUBLISH_DIR/.macremote-work-XXXXXX")"
OK=0
cleanup() {
    rm -rf "$PROJECT_DIR/.swiftpm"
    if [[ $OK -eq 1 ]]; then rm -rf "$SCRATCH_DIR"; else echo "构建失败，临时目录保留在 $SCRATCH_DIR" >&2; fi
}
trap cleanup EXIT

if [[ "${SKIP_TESTS:-0}" != "1" ]]; then
    echo "=== 测试门禁：swift test ==="
    swift test --scratch-path "$BUILD_CACHE" >"$SCRATCH_DIR/test.log" 2>&1 || { echo "ERROR: swift test 失败，见 $SCRATCH_DIR/test.log" >&2; exit 1; }
    PASSED="$(grep -oE 'Executed [0-9]+ tests, with 0 failures' "$SCRATCH_DIR/test.log" | grep -oE '[0-9]+' | sort -n | tail -1)"
    [[ "${PASSED:-0}" -ge 15 ]] || { echo "ERROR: 只执行了 ${PASSED:-0} 项测试，疑似截断" >&2; exit 1; }
    echo "=== 测试通过（${PASSED} 项）==="
fi

swift build -c release --arch arm64 --product MacRemoteHost --scratch-path "$BUILD_CACHE" >"$SCRATCH_DIR/build.log" 2>&1 \
    || { echo "ERROR: 构建失败，见 $SCRATCH_DIR/build.log" >&2; exit 1; }
BINARY="$(swift build -c release --arch arm64 --scratch-path "$BUILD_CACHE" --show-bin-path)/MacRemoteHost"

APP="$SCRATCH_DIR/stage/MacRemoteHost.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
sed "s/__VERSION__/${VERSION}/g" Resources/Host-Info.plist.in > "$APP/Contents/Info.plist"
cp "$BINARY" "$APP/Contents/MacOS/MacRemoteHost"
cp "$(readlink -f Resources/icon)/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
echo -n "APPL????" > "$APP/Contents/PkgInfo"

echo "=== 构建虚拟麦克风驱动（含自测）==="
scripts/build_audio_driver.sh "$APP/Contents/Resources" "$VERSION" >"$SCRATCH_DIR/driver.log" 2>&1 \
    || { cat "$SCRATCH_DIR/driver.log" >&2; echo "ERROR: 驱动构建或自测失败" >&2; exit 1; }
grep -q "driver-test ok" "$SCRATCH_DIR/driver.log" || { echo "ERROR: 驱动自测未通过" >&2; exit 1; }
codesign --force --sign - "$APP/Contents/Resources/MacRemoteAudio.driver"

if security find-certificate -c "$SIGN_ID" >/dev/null 2>&1; then
    echo "=== 签名：${SIGN_ID}（如弹出钥匙串授权窗口，请点“始终允许”）==="
    codesign --force --timestamp=none --sign "$SIGN_ID" -r="designated => identifier \"com.ifanhsu.macremote.host\" and certificate leaf = H\"$(security find-certificate -c "$SIGN_ID" -Z | awk '/SHA-1/{print $3}')\"" "$APP"
else
    echo "WARNING: 未找到签名身份 ${SIGN_ID}，使用临时签名（每次重新构建后需重新授权）" >&2
    codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
codesign -d -r- "$APP" 2>&1 | tail -1

"$APP/Contents/MacOS/MacRemoteHost" --selftest | grep -q "selftest ok" || { echo "ERROR: 自检失败" >&2; exit 1; }
echo "=== 自检通过 ==="

cp "docs/使用说明.txt" "$SCRATCH_DIR/stage/"
ln -s /Applications "$SCRATCH_DIR/stage/Applications"
hdiutil create -quiet -srcfolder "$SCRATCH_DIR/stage" -fs APFS -format UDZO -volname "MacRemote" "$SCRATCH_DIR/$DMG_NAME"
hdiutil verify -quiet "$SCRATCH_DIR/$DMG_NAME"
rm -f "$FINAL_DMG"
cp "$SCRATCH_DIR/$DMG_NAME" "$FINAL_DMG"
(cd "$PUBLISH_DIR" && shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256")
OK=1
echo "=== 完成: $FINAL_DMG ==="
cat "$FINAL_DMG.sha256"
