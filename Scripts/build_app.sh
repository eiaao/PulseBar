#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> Building PulseBar (release)"
swift build -c release --product PulseBar
BIN="$(swift build -c release --show-bin-path)/PulseBar"

APP="dist/PulseBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/logos" "$APP/Contents/Resources/i18n"

cp "$BIN" "$APP/Contents/MacOS/PulseBar"
chmod +x "$APP/Contents/MacOS/PulseBar"

# Bundle official provider logos
cp -a Resources/logos/. "$APP/Contents/Resources/logos/"

# Bundle translations (loaded by Sources/PulseBar/I18n/Catalog.swift)
cp Resources/i18n/*.json "$APP/Contents/Resources/i18n/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>PulseBar</string>
    <key>CFBundleDisplayName</key><string>PulseBar</string>
    <key>CFBundleIdentifier</key><string>com.local.pulsebar</string>
    <key>CFBundleExecutable</key><string>PulseBar</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>zh-Hans</string><string>en</string></array>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# 缺词条的包一启动就会退出，签名前先拦下
for LANG_ID in zh-CN en-US; do
  python3 - "$APP/Contents/Resources/i18n/$LANG_ID.json" <<'PY'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as file:
        table = json.load(file)
except (OSError, ValueError) as error:
    sys.exit(f"error: bad translation table: {error}")
if not isinstance(table, dict) or not table:
    sys.exit(f"error: empty translation table: {sys.argv[1]}")
bad = [key for key, text in table.items() if not key.strip() or not isinstance(text, str) or not text.strip()]
if bad:
    sys.exit(f"error: entries that are not non-empty strings in {sys.argv[1]}: {', '.join(map(repr, bad))}")
PY
done
echo "==> Translations verified"

SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F\" '/Apple Development:/ { print $2; exit }' || true)}"
if [ -n "$SIGN_ID" ]; then
  echo "==> Signing with: $SIGN_ID"
  codesign --force --options runtime --sign "$SIGN_ID" "$APP"
else
  echo "==> Ad-hoc signing"
  codesign --force --sign - "$APP"
fi

codesign --verify --deep --strict --verbose=2 "$APP"
echo "==> Built $APP"
