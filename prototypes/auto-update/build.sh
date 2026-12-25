#!/usr/bin/env bash
# build.sh <版本> <输出目录> <公钥> [签名身份]：打一个测试应用。不给身份就是 ad-hoc。
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
version=$1 out=$2 key=$3 sign=${4:--}
bin="$(swift build --package-path "$here" -c release --show-bin-path)"
app="$out/UpdateLab.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks"
cp "$bin/UpdateLab" "$app/Contents/MacOS/"
ditto "$here/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
# 没开沙盒的应用用不到这两个 XPC 服务（官方文档允许删）。
rm -rf "$app/Contents/Frameworks/Sparkle.framework/XPCServices" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>UpdateLab</string>
<key>CFBundleIdentifier</key><string>${LAB_ID:-top.pulsebar.updatelab}</string>
<key>CFBundleExecutable</key><string>UpdateLab</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
<key>SUFeedURL</key><string>${FEED_URL:-http://localhost:8123/appcast.xml}</string>
<key>SUPublicEDKey</key><string>$key</string>
<key>SUEnableAutomaticChecks</key><false/>
<key>SUAutomaticallyUpdate</key><true/>
<key>SUAllowsAutomaticUpdates</key><true/>
<key>SUVerifyUpdateBeforeExtraction</key><true/>
<key>SURequireSignedFeed</key><true/>
</dict></plist>
PLIST
# 从里到外签，不用 --deep。
options=(--force --sign "$sign" --timestamp=none)
if [ "$sign" != - ]; then options+=(--options runtime); fi
fw="$app/Contents/Frameworks/Sparkle.framework"
codesign "${options[@]}" "$fw/Versions/B/Autoupdate" "$fw/Versions/B/Updater.app" "$fw" "$app" 2>&1 | grep -v 'replacing existing signature' || true
codesign --verify --deep --strict "$app"
