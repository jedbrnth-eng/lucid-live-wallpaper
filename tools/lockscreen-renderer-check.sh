#!/bin/bash
# Copyright (c) 2026 Jed Brown
# SPDX-License-Identifier: GPL-3.0-only
# Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

# Off-screen check of the Lock Screen renderer in a remote CAContext (no window, nothing on screen).
# Usage: tools/lockscreen-renderer-check.sh <video> [seconds]   (exit 0 = frames flowed and the clip looped)
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -swift-version 5 -target arm64-apple-macosx14.0 -module-name LockRendererCheck \
  -import-objc-header Sources/LucidWallpaperExtension/WallpaperExtensionKit.h \
  Sources/Lucid/Core/LockScreen.swift Sources/LucidWallpaperExtension/LockRenderer.swift \
  Sources/LucidWallpaperExtension/WallpaperRuntime.swift tools/LockRendererCheck/main.swift -o build/LockRendererCheck
LUCID_WALLPAPER_LOG="${LUCID_WALLPAPER_LOG:-$PWD/build/LockRendererCheck.log}" build/LockRendererCheck "$@"
