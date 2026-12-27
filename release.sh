#!/bin/bash
# Publish a TV Lights update through Sparkle. The installed app checks the feed hourly, installs the
# update by itself and keeps its permissions (same bundle id and signing identity).
# Needs: a clean, committed tree (the build number is the commit count, and Sparkle only offers
# higher numbers), and the EdDSA key $SPARKLE_KEY_ACCOUNT in this Mac's login Keychain.
set -euo pipefail
cd "$(dirname "$0")"
[ -f local/local.env ] || { echo "copy local.env.example to local/local.env and fill it in"; exit 1; }
source local/local.env
WWW=$HA_WWW
BASE_URL=$FEED_BASE_URL
SPARKLE=vendor/Sparkle-2.9.5

[ -z "$(git status --porcelain)" ] || { echo "commit your changes first"; git status --short; exit 1; }
BUILD=$(( $(sed -n 's/^BUILD_BASE=//p' build.sh) + $(git rev-list --count HEAD) ))
PUBLISHED=$(curl -s -m 10 "$BASE_URL/appcast.xml" | sed -n 's|.*<sparkle:version>\([0-9]*\)</sparkle:version>.*|\1|p' | head -1)
if [ -n "$PUBLISHED" ] && [ "$BUILD" -le "$PUBLISHED" ]; then
  echo "build $BUILD is not newer than the published build $PUBLISHED"; exit 1
fi

./build.sh
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "dist/TV Lights.app/Contents/Info.plist")
ZIP="TV-Lights-$BUILD.zip"
ditto -c -k --sequesterRsrc --keepParent "dist/TV Lights.app" "dist/$ZIP"
SIG=$("$SPARKLE/bin/sign_update" --account "$SPARKLE_KEY_ACCOUNT" "dist/$ZIP")   # sparkle:edSignature="…" length="…"
NOTES=$(git log -1 --pretty=%s | sed 's/&/\&amp;/g; s/</\&lt;/g')
cat > dist/appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>TV Lights</title>
    <item>
      <title>TV Lights $VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <description>$NOTES</description>
      <enclosure url="$BASE_URL/$ZIP" type="application/octet-stream" $SIG />
    </item>
  </channel>
</rss>
XML

# The feed travels over plain HTTP on the LAN, so sign it too: the app (SURequireSignedFeed) ignores
# feeds without a valid signature, and archives are verified before extraction.
"$SPARKLE/bin/sign_update" --account "$SPARKLE_KEY_ACCOUNT" dist/appcast.xml >/dev/null
grep -q "sparkle-signatures" dist/appcast.xml || { echo "feed signing failed"; exit 1; }

ssh -n "$HA_SSH" "sudo mkdir -p $WWW"
ssh "$HA_SSH" "sudo tee $WWW/$ZIP >/dev/null" < "dist/$ZIP"
ssh "$HA_SSH" "sudo tee $WWW/appcast.xml.new >/dev/null && sudo mv $WWW/appcast.xml.new $WWW/appcast.xml" < dist/appcast.xml
# keep the two newest archives
ssh -n "$HA_SSH" "cd $WWW && ls -1t TV-Lights-*.zip | tail -n +3 | xargs -r sudo rm -f"

curl -s -m 10 "$BASE_URL/appcast.xml" | grep -q "<sparkle:version>$BUILD</sparkle:version>" && echo "published TV Lights $VERSION (build $BUILD)"
curl -s -m 30 -o /dev/null -w "archive: HTTP %{http_code}, %{size_download} bytes\n" "$BASE_URL/$ZIP"
