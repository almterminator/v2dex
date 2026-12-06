#!/bin/zsh
# Native macOS target used by the installed com.alireza.v2dex app.
set -euo pipefail
cd "${0:A:h:h}"
ROOT_DIR="$PWD"
BUILD_DIR="$ROOT_DIR/.build-artifacts/fox-macos"
APP_DIR="$BUILD_DIR/V2Dex.app"
mkdir -p "$BUILD_DIR/module" "$BUILD_DIR/cache" "$APP_DIR/Contents/"{MacOS,Resources,Frameworks}
for name in xray sing-box firefox-vpn-core; do
  if [[ ! -x "$ROOT_DIR/.local/bin/$name" ]]; then
    print -u2 "Missing .local/bin/$name; see docs/fox-macos.md"
    exit 1
  fi
done
swiftc -parse-as-library -emit-library -emit-module -enable-testing \
  -module-name V2DexCore -module-cache-path "$BUILD_DIR/cache" \
  -target arm64-apple-macosx14.0 \
  native/V2DexCore/Sources/*.swift \
  -o "$APP_DIR/Contents/Frameworks/libV2DexCore.dylib" \
  -emit-module-path "$BUILD_DIR/module/V2DexCore.swiftmodule"
install_name_tool -id @rpath/libV2DexCore.dylib "$APP_DIR/Contents/Frameworks/libV2DexCore.dylib"
swiftc -parse-as-library -I "$BUILD_DIR/module" -L "$APP_DIR/Contents/Frameworks" -lV2DexCore \
  -module-cache-path "$BUILD_DIR/cache" -target arm64-apple-macosx14.0 \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  Sources/V2DexApp/*.swift -o "$APP_DIR/Contents/MacOS/V2Dex"
for name in xray sing-box firefox-vpn-core; do
  cp -p "$ROOT_DIR/.local/bin/$name" "$APP_DIR/Contents/Resources/$name"
done
python3 - "$APP_DIR" <<'PY'
import plistlib,pathlib,sys
p=pathlib.Path(sys.argv[1])
info={'CFBundleIdentifier':'com.alireza.v2dex','CFBundleExecutable':'V2Dex','CFBundleName':'V2Dex',
      'CFBundleDisplayName':'V2Dex','CFBundlePackageType':'APPL','CFBundleShortVersionString':'0.3.3',
      'CFBundleVersion':'33','LSMinimumSystemVersion':'14.0','NSHighResolutionCapable':True,
      'CFBundleIconFile':'AppIcon'}
(p/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
PY
if [[ -f /Applications/V2Dex.app/Contents/Resources/AppIcon.icns ]]; then
  cp -p /Applications/V2Dex.app/Contents/Resources/AppIcon.icns "$APP_DIR/Contents/Resources/"
fi
cp vendor/firefox-vpn-client/LICENSE "$APP_DIR/Contents/Resources/Fox-GPL-3.0.txt"
cp docs/fox-macos.md "$APP_DIR/Contents/Resources/Fox-Source-and-Notes.txt"
cp scripts/install_macos_tunnel_helper.py "$APP_DIR/Contents/Resources/"
cp native/privileged-helper/tunnel_daemon.py "$APP_DIR/Contents/Resources/"
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
print "Built: $APP_DIR"
