// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper
//
// Lucid's wallpaper extension (experimental, macOS 26+): shows the wallpaper set in Lucid on the Lock Screen.
// WallpaperAgent launches it only after Lucid's Settings toggle registers it with pluginkit and the user picks
// the "Lucid wallpaper" tile in System Settings > Wallpaper. How it works, and its risks: docs/lockscreen.md.
//
// The entry point and the NSXPCInterface set-up (class allow-list from the run-time-loaded framework) are adapted
// from Phosphene, PhospheneExtension/PhospheneExtension.swift and WallpaperExtensionConfig.swift —
// https://github.com/kageroumado/phosphene (commit 9ecb15285555326b25d76d1d54ee166b3d5b153c).
//
// MIT License
//
// Copyright (c) 2026 kageroumado
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
import Foundation
import ExtensionFoundation
import CoreGraphics

@main
final class LucidWallpaperExtension: NSObject, AppExtension {
    /// False when the private framework or its classes are missing (an older or changed macOS): then every
    /// connection is refused and nothing is drawn.
    static var runtimeOK = false

    override required init() {
        super.init()
        extLog("INIT \(Bundle.main.bundleIdentifier ?? "?") macOS \(ProcessInfo.processInfo.operatingSystemVersionString) log=\(extLogPath)")
        guard LockScreen.isSupportedHere else { extLog("macOS older than \(LockScreen.minimumMajor): staying idle"); return }
        Self.runtimeOK = WallpaperKit.load()
        guard Self.runtimeOK else { return }
        extLog("handoff: \(Handoff.file.path) -> \(Surfaces.handoff.map { "\($0.kind.rawValue) \($0.path)" } ?? "none")")
        observe()
    }

    private func observe() {
        // Lucid posts this after writing a new handoff file.
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            Surfaces.queue.async { Surfaces.reloadHandoff() }
        }, "com.jedbrn.lucid.lockscreen.changed" as CFString, nil, .deliverImmediately)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: nil) { _ in
            Surfaces.queue.async { Surfaces.sessionLocked = true; extLog("screen locked"); Surfaces.applyPolicy() }
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: nil) { _ in
            Surfaces.queue.async { Surfaces.sessionLocked = false; extLog("screen unlocked"); Surfaces.applyPolicy() }
        }
        if let d = CGSessionCopyCurrentDictionary() as? [String: Any] {
            Surfaces.queue.async { Surfaces.sessionLocked = (d["CGSSessionScreenIsLocked"] as? Bool) ?? false }
        }
    }

    var configuration: some AppExtensionConfiguration { WallpaperConfig() }
}

struct WallpaperConfig: AppExtensionConfiguration {
    func accept(connection: NSXPCConnection) -> Bool {
        guard LucidWallpaperExtension.runtimeOK else { extLog("XPC refused: runtime unsupported"); return false }
        guard CallerCheck.isApple(connection) else { return false }
        let exported = NSXPCInterface(with: WallpaperExtensionXPCProtocol.self)
        let classes = NSMutableSet()
        WallpaperKit.xpcTypeNames.compactMap { objc_getClass($0) }.forEach { classes.add($0) }
        [NSString.self, NSNumber.self, NSData.self, NSArray.self, NSDictionary.self, NSURL.self, NSError.self].forEach { classes.add($0) }
        let allowed = classes as! Set<AnyHashable>
        let H = WallpaperHandler.self
        let selectors: [(Selector, Int, Bool)] = [
            (#selector(H.acquire(withId:request:reply:)), 0, false), (#selector(H.acquire(withId:request:reply:)), 1, false),
            (#selector(H.acquire(withId:request:reply:)), 0, true),
            (#selector(H.update(withId:request:reply:)), 0, false), (#selector(H.update(withId:request:reply:)), 1, false),
            (#selector(H.invalidate(withId:reply:)), 0, false),
            (#selector(H.snapshot(withId:reply:)), 0, false), (#selector(H.snapshot(withId:reply:)), 0, true),
            (#selector(H.provideSettingsViewModels(withContentTypes:reply:)), 0, false),
            (#selector(H.provideSettingsViewModels(withContentTypes:reply:)), 0, true),
            (#selector(H.addChoiceRequest(withChoiceRequest:onBehalfOfProcess:reply:)), 0, false),
            (#selector(H.addChoiceRequest(withChoiceRequest:onBehalfOfProcess:reply:)), 1, false),
            (#selector(H.addChoiceRequest(withChoiceRequest:onBehalfOfProcess:reply:)), 0, true),
            (#selector(H.removeChoiceRequest(withChoiceRequest:reply:)), 0, false),
            (#selector(H.selectedChoicesDidChange(for:reply:)), 0, false),
            (#selector(H.invokeContextMenuAction(withMenuItemID:groupItemID:reply:)), 0, false),
            (#selector(H.invokeContextMenuAction(withMenuItemID:groupItemID:reply:)), 1, false),
            (#selector(H.isChoiceDownloaded(with:reply:)), 0, false),
            (#selector(H.download(withChoiceID:reply:)), 0, false),
            (#selector(H.pauseDownload(for:reply:)), 0, false), (#selector(H.cancelDownload(for:reply:)), 0, false),
            (#selector(H.resumeDownload(for:reply:)), 0, false), (#selector(H.removeDownload(for:reply:)), 0, false),
            (#selector(H.migrateSelectedChoice(for:reply:)), 0, false), (#selector(H.migrateSelectedChoice(for:reply:)), 0, true),
            (#selector(H.migrate(from:to:reply:)), 0, false), (#selector(H.migrate(from:to:reply:)), 1, false),
            (#selector(H.skipShuffledContent(withId:reply:)), 0, false), (#selector(H.canSkipShuffledContent(withId:reply:)), 0, false),
            (#selector(H.handleDebugRequest(for:reply:)), 0, false), (#selector(H.handleDebugRequest(for:reply:)), 0, true),
            (#selector(H.handleNotification(withNamed:reply:)), 0, false),
        ]
        for (sel, i, isReply) in selectors { exported.setClasses(allowed, for: sel, argumentIndex: i, ofReply: isReply) }
        connection.exportedInterface = exported
        connection.remoteObjectInterface = NSXPCInterface(with: WallpaperExtensionProxyXPCProtocol.self)
        let handler = WallpaperHandler(pid: connection.processIdentifier)
        connection.exportedObject = handler
        handler.agent = connection.remoteObjectProxy as? WallpaperExtensionProxyXPCProtocol
        // Surfaces outlive the connection: a pick or a lock drops it and acquires again a second later.
        connection.invalidationHandler = { [weak handler] in handler?.agent = nil }
        connection.resume()
        extLog("XPC accepted from pid \(connection.processIdentifier)")
        return true
    }
}
