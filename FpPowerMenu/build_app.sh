#!/bin/zsh
set -euo pipefail
ROOT="${0:A:h}"
BIN="$ROOT/.build/debug/FpPowerMenu"
APP="$ROOT/dist/指纹电源助手.app"
ICON_ICNS="$ROOT/dist/AppIcon.icns"
MENU_ICON="$ROOT/icon/out/menu_44.png"

[[ -x "$BIN" ]] || { echo "binary not found: $BIN (run 'swift build' first)" >&2; exit 1; }

# 图标缺失时从源码生成（make_icon.m → 各尺寸 PNG → icns）
if [[ ! -f "$MENU_ICON" || ! -f "$ICON_ICNS" ]]; then
  echo "generating icons from source..."
  clang -fobjc-arc -O2 -framework Cocoa -framework CoreGraphics \
    -o "$ROOT/icon/make_icon" "$ROOT/icon/make_icon.m"
  "$ROOT/icon/make_icon" "$ROOT/icon/out" >/dev/null
  rm -rf "$ROOT/icon/out/AppIcon.iconset"
  mkdir -p "$ROOT/icon/out/AppIcon.iconset"
  for s in 16 32 64 128 256 512; do
    cp "$ROOT/icon/out/app_$s.png" "$ROOT/icon/out/AppIcon.iconset/icon_${s}x${s}.png"
    if [[ "$s" -lt 512 ]]; then
      dbl=$((s*2))
      cp "$ROOT/icon/out/app_$dbl.png" "$ROOT/icon/out/AppIcon.iconset/icon_${s}x${s}@2x.png"
    fi
  done
  cp "$ROOT/icon/out/app_1024.png" "$ROOT/icon/out/AppIcon.iconset/icon_512x512@2x.png"
  iconutil -c icns -o "$ICON_ICNS" "$ROOT/icon/out/AppIcon.iconset"
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/FpPowerMenu"
cp "$ICON_ICNS" "$APP/Contents/Resources/AppIcon.icns"
cp "$MENU_ICON" "$APP/Contents/Resources/MenuIcon.png"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>指纹电源助手</string>
  <key>CFBundleDisplayName</key><string>指纹电源助手</string>
  <key>CFBundleIdentifier</key><string>local.fppower.menu</string>
  <key>CFBundleExecutable</key><string>FpPowerMenu</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>FPC1022 指纹 + RyzenAdj 电源</string>
</dict>
</plist>
PLIST

codesign --force --deep -s - "$APP" 2>/dev/null || true
echo "built: $APP"
