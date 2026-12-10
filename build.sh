#!/bin/bash
# Copyright (c) 2026 Jed Brown
# SPDX-License-Identifier: GPL-3.0-only
# Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

# Build "Lucid.app" from the Swift sources in Sources/Lucid (no Xcode project needed).
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Lucid.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
SOURCES=()
while IFS= read -r f; do SOURCES+=("$f"); done < <(find Sources/Lucid -name '*.swift' | sort)
swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macosx14.0 \
  -framework SwiftUI -framework AppKit -framework AVKit -framework AVFoundation \
  -framework IOKit -framework ServiceManagement -framework Security \
  -framework CoreAudio -framework AudioToolbox -framework Accelerate -framework CoreLocation -framework Carbon \
  "${SOURCES[@]}" -o "$APP/Contents/MacOS/Lucid"
cp Info.plist "$APP/Contents/Info.plist"
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
[ ! -f catalog.json ] || cp catalog.json "$APP/Contents/Resources/catalog.json"

# Lock Screen (experimental, macOS 26+): Lucid's wallpaper extension, embedded but inert until the Settings toggle
# registers it with pluginkit. It loads Apple's private WallpaperExtensionKit at run time (dlopen), so it builds on
# older SDKs too (CI: macOS 15). docs/lockscreen.md explains the route. LUCID_LOCK_DEV_SUPPORT (a folder relative
# to your home) points a development build at a throwaway Lucid folder instead of ~/Library/Application Support/Lucid.
APPEX="$APP/Contents/Extensions/LucidWallpaper.appex"
mkdir -p "$APPEX/Contents/MacOS"
EXT_SOURCES=(Sources/Lucid/Core/LockScreen.swift)
while IFS= read -r f; do EXT_SOURCES+=("$f"); done < <(find Sources/LucidWallpaperExtension -name '*.swift' | sort)
swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macosx14.0 -module-name LucidWallpaper \
  -application-extension -Xlinker -e -Xlinker _NSExtensionMain \
  -import-objc-header Sources/LucidWallpaperExtension/WallpaperExtensionKit.h \
  -framework Foundation -framework ExtensionFoundation -framework AVFoundation -framework CoreMedia \
  -framework QuartzCore -framework IOSurface -framework Security -framework ImageIO -framework CoreGraphics \
  "${EXT_SOURCES[@]}" -o "$APPEX/Contents/MacOS/LucidWallpaper"
cp Sources/LucidWallpaperExtension/Info.plist "$APPEX/Contents/Info.plist"
for k in CFBundleShortVersionString CFBundleVersion; do
  /usr/libexec/PlistBuddy -c "Set :$k $(/usr/libexec/PlistBuddy -c "Print :$k" Info.plist)" "$APPEX/Contents/Info.plist"
done
ENTITLEMENTS="build/LucidWallpaper.entitlements"
cp Sources/LucidWallpaperExtension/LucidWallpaper.entitlements "$ENTITLEMENTS"
if [ -n "${LUCID_LOCK_DEV_SUPPORT:-}" ]; then
  DEV="${LUCID_LOCK_DEV_SUPPORT#/}"; DEV="${DEV%/}"
  /usr/libexec/PlistBuddy -c "Add :LucidSupportRelative string $DEV" "$APPEX/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.temporary-exception.files.home-relative-path.read-only: string /$DEV/" "$ENTITLEMENTS"
  echo "Dev Lock Screen build: the extension reads ~/$DEV"
fi
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APPEX" >/dev/null
# Not --deep: that would re-sign the extension without its sandbox entitlements.
codesign --force --sign - "$APP" >/dev/null
echo "Built: $APP"
