# 由 build_ios_*.sh 引用：xcodebuild 编译 MacRemote 并组装 .app。
# 需要变量：PROJECT_DIR SCRATCH_DIR DESTINATION CONFIG PRODUCTS_SUBDIR PLATFORM APP_BUNDLE BUNDLE_ID VERSION
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode-beta.app/Contents/Developer}"
cd "$PROJECT_DIR"
if ! xcodebuild -scheme MacRemote -destination "$DESTINATION" -configuration "$CONFIG" \
    -derivedDataPath "$SCRATCH_DIR/derived" build >"$SCRATCH_DIR/build.log" 2>&1; then
    grep -E "error:" "$SCRATCH_DIR/build.log" | sort -u | head -60
    echo "ERROR: 构建失败"
    exit 1
fi
BINARY="$SCRATCH_DIR/derived/Build/Products/$PRODUCTS_SUBDIR/MacRemote"
[[ -f "$BINARY" ]] || { echo "ERROR: 未找到二进制文件 $BINARY"; exit 1; }
mkdir -p "$APP_BUNDLE"
cp "$BINARY" "$APP_BUNDLE/MacRemote"
chmod +x "$APP_BUNDLE/MacRemote"
ICON_DIR="$(readlink -f "$PROJECT_DIR/Resources/icon")"
cp "$ICON_DIR"/AppIcon60x60@*.png "$ICON_DIR"/AppIcon76x76@2x.png "$ICON_DIR"/AppIcon83.5x83.5@2x.png "$APP_BUNDLE/"
sed -e "s/__BUNDLE_ID__/${BUNDLE_ID}/g" -e "s/__VERSION__/${VERSION}/" -e "s/__PLATFORM__/${PLATFORM}/" \
    "$PROJECT_DIR/Resources/iOS-Info.plist.in" > "$APP_BUNDLE/Info.plist"
plutil -lint "$APP_BUNDLE/Info.plist" >/dev/null
echo -n "APPL????" > "$APP_BUNDLE/PkgInfo"
