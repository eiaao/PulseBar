#!/usr/bin/env bash
# build_appcast.sh <应用> <更新包> <更新包的下载地址>：签更新包，在它旁边生成签过名的 appcast.xml。
# 私钥从环境变量 SPARKLE_PRIVATE_KEY 读（generate_keys -x 导出的内容）。
set -euo pipefail
app=$1 archive=$2 url=$3
root="$(cd "$(dirname "$0")/.." && pwd)"
sign="$root/.build/artifacts/sparkle/Sparkle/bin/sign_update"
: "${SPARKLE_PRIVATE_KEY:?is not set}"

plist() { plutil -extract "$1" raw "$app/Contents/Info.plist"; }
version=$(plist CFBundleShortVersionString)
signature=$("$sign" -p --ed-key-file - "$archive" <<< "$SPARKLE_PRIVATE_KEY")
# 私钥和应用里的公钥不是一对的话，发出去以后所有人都更新不了。
swift "$root/Scripts/verify_signature.swift" "$(plist SUPublicEDKey)" "$signature" "$archive"

feed="$(dirname "$archive")/appcast.xml"
cat > "$feed" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>PulseBar</title>
    <item>
      <title>$version</title>
      <sparkle:version>$(plist CFBundleVersion)</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(plist LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
      <enclosure url="$url" length="$(stat -f %z "$archive")" type="application/octet-stream" sparkle:edSignature="$signature"/>
    </item>
  </channel>
</rss>
XML
"$sign" --ed-key-file - "$feed" <<< "$SPARKLE_PRIVATE_KEY"
echo "==> Built $feed"
