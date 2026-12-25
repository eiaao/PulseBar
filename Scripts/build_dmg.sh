#!/usr/bin/env bash
# 把 dist/PulseBar.app 装进 dist/PulseBar-<版本>-macos-<架构>.dmg。
# 应用不是 Developer ID 签名的，文件名和磁盘名都写明未签名。
# 设了 NOTARY_KEY（.p8 文件）、NOTARY_KEY_ID、NOTARY_ISSUER 就顺便公证。
set -euo pipefail
cd "$(dirname "$0")/.."

APP=dist/PulseBar.app
VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
case "$(lipo -archs "$APP/Contents/MacOS/PulseBar")" in *" "*) ARCH=universal ;; arm64) ARCH=arm64 ;; *) ARCH=x86_64 ;; esac
SIGN_ID=$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p')

NAME="PulseBar-$VERSION-macos-$ARCH"
VOLUME="PulseBar $VERSION"
if [ -z "$SIGN_ID" ]; then
  NAME="$NAME-unsigned"
  VOLUME="$VOLUME (unsigned)"
elif [ -z "${NOTARY_KEY:-}" ]; then
  NAME="$NAME-not-notarized"
fi
DMG="dist/$NAME.dmg"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

notarize() { xcrun notarytool submit "$1" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait; }

# 应用自己也要带上公证结果，拷出来以后离线也能打开。
if [ -n "$SIGN_ID" ] && [ -n "${NOTARY_KEY:-}" ]; then
  ditto -c -k --keepParent "$APP" "$STAGE/PulseBar.zip"
  notarize "$STAGE/PulseBar.zip"
  xcrun stapler staple "$APP"
  rm "$STAGE/PulseBar.zip"
fi

# 演练版在磁盘映像里就叫演练版的名字，拖进“应用程序”时不会盖掉正式版。
ditto "$APP" "$STAGE/$(plutil -extract CFBundleName raw "$APP/Contents/Info.plist").app"
ln -s /Applications "$STAGE/Applications"
cp LICENSE THIRD-PARTY-NOTICES.txt "$STAGE/"
hdiutil create -quiet -ov -fs HFS+ -format UDZO -volname "$VOLUME" -srcfolder "$STAGE" "$DMG"

if [ -n "$SIGN_ID" ]; then
  codesign --timestamp --sign "$SIGN_ID" "$DMG"
  if [ -n "${NOTARY_KEY:-}" ]; then
    notarize "$DMG"
    xcrun stapler staple "$DMG"
  fi
fi
hdiutil verify -quiet "$DMG"
echo "==> Built $DMG"
