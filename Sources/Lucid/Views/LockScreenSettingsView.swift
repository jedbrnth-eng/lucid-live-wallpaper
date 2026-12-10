// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// Settings > Lock Screen (experimental, macOS 26+). Hidden on older macOS. See Engine/LockScreenBridge.swift.
import SwiftUI
import AppKit

struct LockScreenSettingsSection: View {
    @ObservedObject private var bridge = LockScreenBridge.shared
    @State private var on = LockScreenBridge.enabled

    var body: some View {
        if LockScreen.isSupportedHere {
            GroupBox("Lock Screen") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Lock Screen (experimental, macOS 26+)", isOn: $on)
                        .onChange(of: on) { _, v in
                            if let e = bridge.setEnabled(v) { NSLog("Lucid Lock Screen: %@", e); if v { on = false } }
                        }
                    Text(on ? "Now open System Settings → Wallpaper and pick \"Lucid wallpaper\" under \"Lucid (experimental)\". Your Lock Screen then plays the wallpaper you set in Lucid; on the desktop Lucid keeps playing it as before. To go back, pick any other wallpaper there or turn this off."
                            : "Shows your Lucid wallpaper moving on the Lock Screen, through a wallpaper extension macOS loads into its own wallpaper process. It uses a part of macOS Apple doesn't document, so a macOS update can break it. Off by default.")
                        .font(.caption).foregroundStyle(.secondary)
                    if on {
                        Button("Open Wallpaper settings") {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") { NSWorkspace.shared.open(u) }
                        }
                    }
                    if let e = bridge.lastError { Text(e).font(.caption).foregroundStyle(.orange) }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
        }
    }
}
