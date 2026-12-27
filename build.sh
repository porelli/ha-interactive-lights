#!/bin/bash
# Build "TV Lights.app" into dist/: universal (Intel + Apple silicon) binary for macOS 13+, Sparkle embedded, signed inside-out
# with an Apple Development identity (macOS refuses privacy grants to ad-hoc signed apps, and the
# permissions are tied to this identity, so keep using the same one).
set -euo pipefail
cd "$(dirname "$0")"
[ -f local/local.env ] || { echo "copy local.env.example to local/local.env and fill it in"; exit 1; }
source local/local.env
FEED_URL="$FEED_BASE_URL/appcast.xml"
# Build number = BUILD_BASE + commit count. Sparkle only installs higher numbers, and the history was
# squashed when the project went public (builds up to 18 had shipped), hence the base.
BUILD_BASE=20
SPARKLE_VERSION=2.9.5
SPARKLE_SHA256=015336b601493e05c237964954bff6191370003d94edefe663724c88840d73cc
SPARKLE="vendor/Sparkle-$SPARKLE_VERSION"

if [ ! -d "$SPARKLE/Sparkle.framework" ]; then
  mkdir -p vendor
  curl -sSL -o "vendor/Sparkle-$SPARKLE_VERSION.tar.xz" \
    "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz"
  echo "$SPARKLE_SHA256  vendor/Sparkle-$SPARKLE_VERSION.tar.xz" | shasum -a 256 -c -
  mkdir -p "$SPARKLE" && tar -xf "vendor/Sparkle-$SPARKLE_VERSION.tar.xz" -C "$SPARKLE"
fi

BUILD=$((BUILD_BASE + $(git rev-list --count HEAD)))
VERSION="1.$BUILD"
if [ -n "$(git status --porcelain)" ]; then VERSION="$VERSION-dev"; fi

APP="dist/TV Lights.app"
rm -rf dist && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp helper/Resources/AppIcon.icns "$APP/Contents/Resources/"   # redraw with: swift tools/make-icon.swift helper/Resources/AppIcon.icns
sed -e "s|@BUILD@|$BUILD|" -e "s|@VERSION@|$VERSION|" -e "s|@FEED_URL@|$FEED_URL|" \
    -e "s|@BUNDLE_ID@|$BUNDLE_ID|" -e "s|@SU_PUBLIC_KEY@|$SU_PUBLIC_KEY|" helper/Info.plist > "$APP/Contents/Info.plist"
plutil -lint -s "$APP/Contents/Info.plist"

# Universal binary: one slice per CPU, joined with lipo (Sparkle ships universal already).
for ARCH in x86_64 arm64; do
  swiftc -O -target "$ARCH-apple-macos13.0" -F "$SPARKLE" -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "dist/music-sync-$ARCH" helper/*.swift 2> dist/build.log || { cat dist/build.log; exit 1; }
done
lipo -create -output "$APP/Contents/MacOS/music-sync" dist/music-sync-x86_64 dist/music-sync-arm64
rm dist/music-sync-x86_64 dist/music-sync-arm64
ditto "$SPARKLE/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"

# Sign inside-out, one piece at a time (never --deep): helpers keep the hardened runtime.
sign() { codesign --force --timestamp=none -s "$SIGN_IDENTITY" "$@"; }
F="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
sign -o runtime "$F/XPCServices/Installer.xpc"
sign -o runtime --preserve-metadata=entitlements "$F/XPCServices/Downloader.xpc"
sign -o runtime "$F/Autoupdate"
sign -o runtime "$F/Updater.app"
sign -o runtime "$APP/Contents/Frameworks/Sparkle.framework"
sign --identifier "$BUNDLE_ID" "$APP"
codesign --verify --strict --deep "$APP"
echo "built TV Lights $VERSION (build $BUILD)"
