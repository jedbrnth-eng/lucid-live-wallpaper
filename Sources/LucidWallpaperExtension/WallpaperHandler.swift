// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper
//
// What WallpaperAgent calls on Lucid's wallpaper extension. Each surface (a display's desktop, its Lock Screen,
// a Settings preview) gets its own remote CAContext and renderer; surfaces are kept across connection drops and
// re-acquires (a pick or a lock drops the connection and acquires again about a second later), and torn down
// 15 s after an invalidate that isn't followed by a re-acquire.
//
// The surface-reuse model, the reply-after-first-frame ordering and the list of methods the host expects are
// adapted from Phosphene's WallpaperXPCHandler.swift — https://github.com/kageroumado/phosphene
// (commit 9ecb15285555326b25d76d1d54ee166b3d5b153c).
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
import QuartzCore
import AVFoundation
import CoreGraphics
import ImageIO

// MARK: - What Lucid handed over

enum Handoff {
    /// Lucid's support folder under the real home (Info.plist `LucidSupportRelative` overrides it for dev builds).
    static var support: URL {
        let home = URL(fileURLWithPath: LockScreen.realHome(fromContainerHome: NSHomeDirectory()), isDirectory: true)
        return LockScreen.supportFolder(home: home, relative: Bundle.main.object(forInfoDictionaryKey: "LucidSupportRelative") as? String)
    }
    static var file: URL { LockScreen.handoffFile(support: support) }
    static func read() -> LockScreenHandoff? {
        guard let d = try? Data(contentsOf: file) else { extLog("handoff: can't read \(file.path)"); return nil }
        guard let h = LockScreenHandoff.decode(d) else { extLog("handoff: invalid \(file.path)"); return nil }
        return h
    }

    /// The tile picture, written in the extension's own container (WallpaperAgent reads it from there).
    static func thumbnail(for h: LockScreenHandoff?) -> URL {
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("lucid-tile-\(Int(h?.updated.timeIntervalSince1970 ?? 0)).jpg")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        // Only the newest tile picture is kept.
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("lucid-tile-") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
        let img = still(for: h, maxSide: 640) ?? placeholder()
        if let img, let dest = CGImageDestinationCreateWithURL(out as CFURL, "public.jpeg" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        return out
    }

    /// A still of the wallpaper: Lucid's poster, the image itself, or the video's first frame.
    static func still(for h: LockScreenHandoff?, maxSide: Int) -> CGImage? {
        guard let h else { return nil }
        if h.kind == .image { return LockRenderer.image(at: h.path, maxSide: maxSide) }
        if let p = h.poster, let img = LockRenderer.image(at: p, maxSide: maxSide) { return img }
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: h.path)))
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: maxSide, height: maxSide)
        return try? g.copyCGImage(at: .zero, actualTime: nil)
    }

    private static func placeholder() -> CGImage? {
        let w = 640, h = 360
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let colors = [CGColor(red: 0.05, green: 0.06, blue: 0.16, alpha: 1), CGColor(red: 0.27, green: 0.20, blue: 0.52, alpha: 1)] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: w, y: h), options: [])
        }
        return ctx.makeImage()
    }
}

// MARK: - Surfaces

final class Surface {
    let context: RemoteContext
    let root: CALayer
    let renderer: LockRenderer
    var isPreview: Bool
    var presentation: LockScreen.Presentation = .desktop
    var suspended = false
    var teardown: DispatchWorkItem?
    init(context: RemoteContext, root: CALayer, renderer: LockRenderer, isPreview: Bool) {
        self.context = context; self.root = root; self.renderer = renderer; self.isPreview = isPreview
    }
}

enum Surfaces {
    /// Every lifecycle call runs here, one at a time (an invalidate can't slip into the middle of an acquire).
    static let queue = DispatchQueue(label: "lucid.wallpaper.lifecycle")
    static var all: [UUID: Surface] = [:]
    static var handoff: LockScreenHandoff? = Handoff.read()
    static var sessionLocked: Bool? = nil

    static func fallbackKey(display: UInt32?) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012x", display ?? 0)) ?? UUID()
    }

    /// Play only where the Lock Screen (or the screen saver) shows us; elsewhere hold a still.
    static func applyPolicy() {
        for (_, s) in all {
            s.renderer.setPlaying(!s.isPreview && !s.suspended && LockScreen.shouldPlay(s.presentation, sessionLocked: sessionLocked))
        }
    }

    static func reloadHandoff() {
        handoff = Handoff.read()
        extLog("handoff changed: \(handoff.map { "\($0.kind.rawValue) \(URL(fileURLWithPath: $0.path).lastPathComponent)" } ?? "none")")
        for (_, s) in all { s.renderer.load(handoff) }
        applyPolicy()
    }
}

// MARK: - XPC handler

final class WallpaperHandler: NSObject, WallpaperExtensionXPCProtocol {
    var agent: WallpaperExtensionProxyXPCProtocol?
    private var pid: Int32 = 0
    init(pid: Int32) { self.pid = pid }

    func acquire(withId id: Any?, request: Any?, reply: @escaping (Any?, Error?) -> Void) {
        let box = Unsafe((id, request, reply))
        Surfaces.queue.async { let (id, request, reply) = box.value; self.acquireBody(id: id, request: request, reply: reply) }
    }

    private func acquireBody(id: Any?, request: Any?, reply: @escaping (Any?, Error?) -> Void) {
        let dest = Reflect.destination(request)
        let key = Reflect.uuid(in: id) ?? Surfaces.fallbackKey(display: dest.displayID)
        let mode = Reflect.presentation(request)
        extLog("ACQUIRE pid=\(pid) \(key.uuidString.prefix(8)) \(Int(dest.size.width))x\(Int(dest.size.height))@\(dest.scale)x display=\(dest.displayID.map(String.init) ?? "?") preview=\(dest.isPreview) mode=\(mode.map { "\($0)" } ?? "?")")
        if let s = Surfaces.all[key] {
            s.teardown?.cancel(); s.teardown = nil
            s.isPreview = dest.isPreview
            if let mode { s.presentation = mode }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            s.root.frame = CGRect(origin: .zero, size: dest.size); s.renderer.layer.frame = s.root.bounds
            CATransaction.commit(); CATransaction.flush()
            reply(makeRemoteContextXPC(contextId: s.context.contextId), nil)
            Surfaces.applyPolicy()
            return
        }
        guard let ctx = RemoteContext.make(displayID: dest.displayID) else {
            extLog("  remote CAContext creation failed")
            reply(nil, NSError(domain: "LucidWallpaper", code: 4, userInfo: [NSLocalizedDescriptionKey: "No remote CAContext"])); return
        }
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: dest.size)
        root.contentsScale = dest.scale
        root.backgroundColor = CGColor(gray: 0, alpha: 1)
        let r = LockRenderer(frame: root.bounds, scale: dest.scale, fill: Surfaces.handoff?.fill ?? true)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.addSublayer(r.layer)
        ctx.layer = root
        CATransaction.commit(); CATransaction.flush()
        r.load(Surfaces.handoff)   // seeds the first frame before we reply, so the host never hosts an empty context
        let s = Surface(context: ctx, root: root, renderer: r, isPreview: dest.isPreview)
        if let mode { s.presentation = mode }
        Surfaces.all[key] = s
        guard let obj = makeRemoteContextXPC(contextId: ctx.contextId) else {
            reply(nil, NSError(domain: "LucidWallpaper", code: 3, userInfo: nil)); return
        }
        reply(obj, nil)
        extLog("  context \(ctx.contextId) created; surfaces=\(Surfaces.all.count)")
        Surfaces.applyPolicy()
    }

    func update(withId id: Any?, request: Any?, reply: @escaping (Error?) -> Void) {
        let box = Unsafe((id, request))
        Surfaces.queue.async {
            let (id, request) = box.value
            let mode = Reflect.presentation(request), suspended = Reflect.suspended(request)
            let key = Reflect.uuid(in: id)
            let targets = key.flatMap { Surfaces.all[$0] }.map { [$0] } ?? Array(Surfaces.all.values)
            for s in targets {
                if let mode { s.presentation = mode }
                if let suspended { s.suspended = suspended }
            }
            extLog("UPDATE \(key.map { String($0.uuidString.prefix(8)) } ?? "all") mode=\(mode.map { "\($0)" } ?? "?") suspended=\(suspended.map { "\($0)" } ?? "?")")
            Surfaces.applyPolicy()
            reply(nil)
        }
    }

    func invalidate(withId id: Any?, reply: @escaping (Error?) -> Void) {
        let box = Unsafe(id)
        Surfaces.queue.async {
            guard let key = Reflect.uuid(in: box.value), let s = Surfaces.all[key] else { reply(nil); return }
            s.teardown?.cancel()
            let w = DispatchWorkItem {
                guard let cur = Surfaces.all[key], cur === s else { return }
                s.renderer.stop(); s.context.invalidate()
                Surfaces.all[key] = nil
                extLog("teardown \(key.uuidString.prefix(8)); surfaces=\(Surfaces.all.count)")
            }
            s.teardown = w
            Surfaces.queue.asyncAfter(deadline: .now() + 15, execute: w)
            extLog("INVALIDATE \(key.uuidString.prefix(8)) -> teardown in 15 s unless re-acquired")
            reply(nil)
        }
    }

    func snapshot(withId id: Any?, reply: @escaping (Any?, Error?) -> Void) {
        let h = Surfaces.handoff
        DispatchQueue.global(qos: .userInitiated).async {
            let surface = Handoff.still(for: h, maxSide: 3840).flatMap { makeSurface(from: $0) }
            reply(surface.flatMap { makeSnapshotXPC(surface: $0) }, nil)
        }
    }

    func provideSettingsViewModels(withContentTypes _: Any?, reply: @escaping (Any?, Error?) -> Void) {
        let thumb = Handoff.thumbnail(for: Surfaces.handoff)
        let vm = Tiles.viewModels(bundleID: Bundle.main.bundleIdentifier ?? LockScreen.extensionID, thumbnail: thumb) ?? Tiles.empty()
        extLog("SETTINGS: \(vm == nil ? "no view models" : "1 tile") thumb=\(thumb.lastPathComponent)")
        reply(vm, nil)
    }

    func addChoiceRequest(withChoiceRequest _: Any?, onBehalfOfProcess _: Any?, reply: @escaping (Any?, Error?) -> Void) { reply(nil, nil) }
    func removeChoiceRequest(withChoiceRequest _: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func selectedChoicesDidChange(for _: Any?, reply: @escaping (Error?) -> Void) {
        extLog("SELECTED CHOICES DID CHANGE")
        agent?.invalidateSnapshots { _ in }
        reply(nil)
    }
    func invokeContextMenuAction(withMenuItemID _: Any?, groupItemID _: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func isChoiceDownloaded(with _: Any?, reply: @escaping (NSNumber?, Error?) -> Void) { reply(NSNumber(value: true), nil) }
    func download(withChoiceID _: Any?, reply: @escaping (Error?) -> Void) -> Any? { reply(nil); return nil }
    func pauseDownload(for _: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func cancelDownload(for _: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func resumeDownload(for _: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func removeDownload(for _: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func migrateSelectedChoice(for _: Any?, reply: @escaping (Any?, Error?) -> Void) { reply(nil, nil) }
    func migrate(from _: Any?, to _: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func skipShuffledContent(withId _: Any?, reply: @escaping (Error?) -> Void) { reply(nil) }
    func canSkipShuffledContent(withId _: Any?, reply: @escaping (Bool, Error?) -> Void) { reply(false, nil) }
    func handleDebugRequest(for _: Any?, reply: @escaping (Any?, Error?) -> Void) { reply(nil, nil) }
    func handleNotification(withNamed name: Any?, reply: @escaping (Error?) -> Void) {
        extLog("NOTIFICATION \(name.map { "\($0)" } ?? "nil")")
        reply(nil)
    }
}

/// Moves a non-Sendable value onto the lifecycle queue (it is only touched there).
struct Unsafe<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }
