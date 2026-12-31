#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# UNIVERSAL=1：同时支持 Apple 芯片和 Intel，发布用。
# RELEASE=1：正式发布，缺更新公钥或 Developer ID 签名就停下；不设时照样能打出本机测试用的包。
# 下面三个只给发布演练用。换了名字，标识、数据目录、钥匙串条目都跟着换，和正式版互不相干。
APP_VERSION=${APP_VERSION:-$(cat VERSION)}
APP_NAME=${APP_NAME:-PulseBar}
FEED_URL=${FEED_URL:-https://pulsebar.top/updates/mac/appcast.xml}
PUBLIC_KEY=$(cat Resources/update-public-key.txt 2>/dev/null || true)
if [ -n "${RELEASE:-}" ]; then
  [ -n "$PUBLIC_KEY" ] || { echo "error: Resources/update-public-key.txt is missing; without it the app cannot update itself" >&2; exit 1; }
  [[ "${SIGN_ID:-}" == "Developer ID Application:"* ]] || { echo "error: SIGN_ID is not a Developer ID Application identity" >&2; exit 1; }
fi

ARCHS=()
if [ -n "${UNIVERSAL:-}" ]; then ARCHS=(--arch arm64 --arch x86_64); fi

echo "==> Building PulseBar (release)"
swift build -c release --product PulseBar ${ARCHS[@]+"${ARCHS[@]}"}
swift build -c release --product PulseBarCLI ${ARCHS[@]+"${ARCHS[@]}"}
BIN="$(swift build -c release --show-bin-path ${ARCHS[@]+"${ARCHS[@]}"})"

APP="dist/PulseBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/logos" "$APP/Contents/Resources/i18n" "$APP/Contents/Frameworks"

cp "$BIN/PulseBar" "$APP/Contents/MacOS/PulseBar"
# 默认卷不区分大小写，不能把 pulsebar 和 GUI 的 PulseBar 放在同一目录。
mkdir -p "$APP/Contents/Helpers"
install -m 755 "$BIN/PulseBarCLI" "$APP/Contents/Helpers/pulsebar"
chmod +x "$APP/Contents/MacOS/PulseBar"

# Bundle official provider logos
cp -a Resources/logos/. "$APP/Contents/Resources/logos/"

# Bundle translations (loaded by Sources/PulseBar/I18n/Catalog.swift)
cp Resources/i18n/*.json "$APP/Contents/Resources/i18n/"

SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
ditto .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework "$SPARKLE"
# 这两个 XPC 服务只有开了沙盒的应用才用。
rm -r "$SPARKLE/XPCServices" "$SPARKLE/Versions/B/XPCServices"

cp LICENSE THIRD-PARTY-NOTICES.txt "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>top.pulsebar.app</string>
    <key>CFBundleExecutable</key><string>PulseBar</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array>
        <string>zh-Hans</string><string>zh-Hant</string><string>en</string><string>ja</string><string>ko</string><string>es</string>
        <string>fr</string><string>de</string><string>pt-BR</string><string>ru</string><string>it</string>
    </array>
    <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSLocalNetworkUsageDescription</key><string>PulseBar syncs quotas and usage directly with your other computers on the local network.</string>
    <key>NSBonjourServices</key><array><string>_pulsebar._tcp</string></array>
    <key>SUFeedURL</key><string>$FEED_URL</string>
    <key>SUVerifyUpdateBeforeExtraction</key><true/>
    <key>SURequireSignedFeed</key><true/>
    <key>SUEnableAutomaticChecks</key><false/>
    <key>SUAllowsAutomaticUpdates</key><false/>
</dict>
</plist>
PLIST
[ -z "$PUBLIC_KEY" ] || plutil -insert SUPublicEDKey -string "$PUBLIC_KEY" "$APP/Contents/Info.plist"
if [ "$APP_NAME" != PulseBar ]; then
  plutil -replace CFBundleIdentifier -string "top.pulsebar.$APP_NAME" "$APP/Contents/Info.plist"
  plutil -insert PulseBarDataName -string "$APP_NAME" "$APP/Contents/Info.plist"
fi
# 构建号就用版本号：每次发布都会变大，不用另外记一个数。
plutil -insert CFBundleVersion -string "$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")" "$APP/Contents/Info.plist"

# 缺词条的包一启动就会退出，签名前先拦下。语种以 Catalog.languages 为准。
python3 - Sources/PulseBar/I18n/Catalog.swift "$APP/Contents/Resources/i18n" <<'PY'
import json, re, sys
from pathlib import Path

declared = re.search(r"static let languages = \[(.*?)\]", Path(sys.argv[1]).read_text(encoding="utf-8"), re.S)
languages = re.findall(r'"([^"]+)"', declared.group(1))
keys = None
for language in languages:
    path = Path(sys.argv[2]) / f"{language}.json"
    try:
        table = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        sys.exit(f"error: bad translation table {path}: {error}")
    if not isinstance(table, dict) or not table:
        sys.exit(f"error: empty translation table: {path}")
    bad = [key for key, text in table.items() if not key.strip() or not isinstance(text, str) or not text.strip()]
    if bad:
        sys.exit(f"error: entries that are not non-empty strings in {path}: {', '.join(map(repr, bad))}")
    keys = keys or table.keys()
    if table.keys() != keys:
        sys.exit(f"error: keys in {path} differ from {languages[0]}: {', '.join(sorted(table.keys() ^ keys))}")
print(f"{len(languages)} languages, {len(keys)} entries each")
PY
echo "==> Translations verified"

SIGN_ID="${SIGN_ID-$(security find-identity -v -p codesigning 2>/dev/null | awk -F\" '/Apple Development:/ { print $2; exit }' || true)}"
if [ -n "$SIGN_ID" ]; then
  echo "==> Signing with: $SIGN_ID"
  # 公证要求带时间戳。
  case "$SIGN_ID" in "Developer ID"*) TIMESTAMP=--timestamp ;; *) TIMESTAMP=--timestamp=none ;; esac
  SIGN=(--options runtime "$TIMESTAMP" --sign "$SIGN_ID")
else
  echo "==> Ad-hoc signing"
  SIGN=(--sign -)
fi
# 从里到外逐个签。
for part in "$APP/Contents/Helpers/pulsebar" "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app" "$SPARKLE" "$APP"; do
  codesign --force "${SIGN[@]}" "$part"
done

codesign --verify --deep --strict --verbose=2 "$APP"
echo "==> Built $APP"
