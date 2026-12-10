// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper
//
// Run-time glue to Apple's private wallpaper types: the remote CAContext WallpaperAgent hosts, the reply objects
// it expects (WallpaperRemoteContextXPC, WallpaperSnapshotXPC), reading its request structs by reflection, and
// checking that the caller is Apple's WallpaperAgent. Every private class/selector is looked up by name and
// guarded, so a macOS update that changes them makes the extension fail closed (log + empty reply), not crash.
//
// createRemoteContextXPC / createSnapshotXPC, the Mirror-based request parsing and the caller check are adapted
// from Phosphene (PhospheneExtension/RuntimeHelpers.swift, WallpaperIDProbe.swift, WallpaperXPCHandler.swift,
// CallerValidation.swift) — https://github.com/kageroumado/phosphene (commit 9ecb15285555326b25d76d1d54ee166b3d5b153c).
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
import ObjectiveC
import QuartzCore
import IOSurface
import Security

// MARK: - Log (the extension's own file, inside its sandbox container: ~/Library/Containers/<id>/Data/Library/Logs)

private let logQueue = DispatchQueue(label: "lucid.wallpaper.log")
private let logURL: URL = {
    if let p = ProcessInfo.processInfo.environment["LUCID_WALLPAPER_LOG"] { return URL(fileURLWithPath: p) }   // tools/lockscreen-renderer-check.sh
    let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("LucidWallpaper.log")
}()
var extLogPath: String { logURL.path }

/// Appends one line. Capped at 512 KB (rotated once), and a failed write is dropped, never fatal.
func extLog(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) [\(getpid())] \(s)\n"
    logQueue.async {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: logURL.path))?[.size] as? UInt64, size > 512 * 1024 {
            let old = logURL.appendingPathExtension("1")
            try? fm.removeItem(at: old); try? fm.moveItem(at: logURL, to: old)
        }
        if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: logURL) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(line.utf8))
    }
}

// MARK: - Private classes, by name

enum WallpaperKit {
    static let frameworkPath = "/System/Library/PrivateFrameworks/WallpaperExtensionKit.framework/WallpaperExtensionKit"
    static let xpcTypeNames = [
        "WallpaperIDXPC", "WallpaperCreationRequestXPC", "WallpaperUpdateRequestXPC", "WallpaperRemoteContextXPC",
        "WallpaperSnapshotXPC", "WallpaperContentTypeSetXPC", "WallpaperChoiceIDXPC", "WallpaperChoiceIDsXPC",
        "WallpaperExtensionChoiceRequestXPC", "WallpaperChoiceRequestAdditionResultXPC", "WallpaperDebugRequestXPC",
        "WallpaperDebugResponseXPC", "WallpaperMigrationVersionXPC", "WallpaperSettingsViewModelsXPC", "AuditTokenXPC",
    ]
    static let critical = ["WallpaperRemoteContextXPC", "WallpaperSnapshotXPC", "WallpaperCreationRequestXPC",
                           "WallpaperSettingsViewModelsXPC", "WallpaperIDXPC"]
    /// dlopen the private framework (kept loaded for the life of the process). False on a Mac without it.
    static func load() -> Bool {
        guard dlopen(frameworkPath, RTLD_LAZY) != nil else {
            extLog("dlopen failed: \(dlerror().map { String(cString: $0) } ?? "?")")
            return false
        }
        let missing = critical.filter { objc_getClass($0) == nil }
        extLog(missing.isEmpty ? "WallpaperExtensionKit loaded, all \(critical.count) critical classes present"
                               : "UNSUPPORTED RUNTIME, missing: \(missing.joined(separator: ", "))")
        return missing.isEmpty
    }
}

// MARK: - Remote CAContext (QuartzCore's private CAContext, called through the runtime)

/// A CAContext whose layer tree WallpaperAgent hosts in its own process (CALayerHost) by context id.
final class RemoteContext {
    let object: NSObject
    let contextId: UInt32
    private init(_ o: NSObject, _ id: UInt32) { object = o; contextId = id }

    static func make(displayID: UInt32?) -> RemoteContext? {
        guard let cls = NSClassFromString("CAContext") as? NSObject.Type else { return nil }
        let obj: AnyObject?
        if let d = displayID, cls.responds(to: NSSelectorFromString("remoteContextWithOptions:")) {
            obj = cls.perform(NSSelectorFromString("remoteContextWithOptions:"), with: ["displayId": d] as NSDictionary)?.takeUnretainedValue()
        } else if cls.responds(to: NSSelectorFromString("remoteContext")) {
            obj = cls.perform(NSSelectorFromString("remoteContext"))?.takeUnretainedValue()
        } else { obj = nil }
        guard let ctx = obj as? NSObject, let n = ctx.value(forKey: "contextId") as? NSNumber, n.uint32Value != 0 else { return nil }
        return RemoteContext(ctx, n.uint32Value)
    }
    var layer: CALayer? {
        get { object.value(forKey: "layer") as? CALayer }
        set { object.setValue(newValue, forKey: "layer") }
    }
    func invalidate() {
        let sel = NSSelectorFromString("invalidate")
        if object.responds(to: sel) { object.perform(sel) }
    }
}

/// WallpaperRemoteContextXPC carrying our context id (its `box` ivar, or offset 8 on older layouts).
func makeRemoteContextXPC(contextId: UInt32) -> AnyObject? {
    guard let cls = objc_getClass("WallpaperRemoteContextXPC") as? AnyClass, let raw = class_createInstance(cls, 0) else { return nil }
    let obj = raw as AnyObject
    let offset = class_getInstanceVariable(cls, "box").map { ivar_getOffset($0) } ?? 8
    guard offset >= 0, offset + MemoryLayout<UInt32>.size <= class_getInstanceSize(cls) else {
        extLog("WallpaperRemoteContextXPC layout unexpected (offset \(offset)), failing closed"); return nil
    }
    Unmanaged.passUnretained(obj).toOpaque().advanced(by: offset).storeBytes(of: contextId, as: UInt32.self)
    return obj
}

/// WallpaperSnapshotXPC wrapping an IOSurface (its `rawValue` at offset 8). The surface is retained by the object.
func makeSnapshotXPC(surface: IOSurface) -> AnyObject? {
    guard let cls = objc_getClass("WallpaperSnapshotXPC") as? AnyClass, let raw = class_createInstance(cls, 0) else { return nil }
    let offset = 8
    guard offset + MemoryLayout<UnsafeRawPointer>.size <= class_getInstanceSize(cls) else {
        extLog("WallpaperSnapshotXPC layout unexpected, failing closed"); return nil
    }
    let obj = raw as AnyObject
    let ref = Unmanaged.passRetained(surface).toOpaque()
    Unmanaged.passUnretained(obj).toOpaque().advanced(by: offset).storeBytes(of: UnsafeRawPointer(ref), as: UnsafeRawPointer.self)
    return obj
}

/// A BGRA IOSurface holding `image` (used for snapshots, which the Lock Screen shows during transitions).
func makeSurface(from image: CGImage, maxSide: Int = 3840) -> IOSurface? {
    let scale = min(1, Double(maxSide) / Double(max(image.width, image.height)))
    let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
    guard let s = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: 0x42475241 /* 'BGRA' */]) else { return nil }
    s.lock(options: [], seed: nil)
    defer { s.unlock(options: [], seed: nil) }
    guard let ctx = CGContext(data: s.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: s.bytesPerRow,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return s
}

// MARK: - Reading Apple's request structs by reflection

enum Reflect {
    static func find(_ label: String, in value: Any, depth: Int = 0) -> Any? {
        guard depth < 7 else { return nil }
        for c in Mirror(reflecting: value).children {
            if c.label == label { return c.value }
            if let f = find(label, in: c.value, depth: depth + 1) { return f }
        }
        return nil
    }
    static func caseName(_ v: Any) -> String {
        let m = Mirror(reflecting: v)
        if m.displayStyle == .enum, let l = m.children.first?.label { return l }
        return String(describing: v)
    }
    static func uuid(in value: Any?, depth: Int = 0) -> UUID? {
        guard let value, depth < 8 else { return nil }
        if let u = value as? UUID { return u }
        for c in Mirror(reflecting: value).children { if let u = uuid(in: c.value, depth: depth + 1) { return u } }
        return nil
    }
    struct Destination { var size = CGSize(width: 2560, height: 1440); var scale: CGFloat = 2; var displayID: UInt32?; var isPreview = false }
    static func destination(_ request: Any?) -> Destination {
        var d = Destination()
        guard let request else { return d }
        if let dest = find("destination", in: request) {
            for c in Mirror(reflecting: dest).children {
                if c.label == "size", let s = c.value as? CGSize { d.size = s }
                if c.label == "scaleFactor", let s = c.value as? CGFloat { d.scale = s }
                if c.label == "directDisplayID", let i = c.value as? UInt32 { d.displayID = i }
            }
        }
        if let p = find("isPreview", in: request) as? Bool { d.isPreview = p }
        return d
    }
    static func presentation(_ request: Any?) -> LockScreen.Presentation? {
        guard let request, let m = find("presentationMode", in: request) else { return nil }
        return LockScreen.presentation(caseName: caseName(m))
    }
    /// `activityState`: "active", or one of several suspended cases.
    static func suspended(_ request: Any?) -> Bool? {
        guard let request, let a = find("activityState", in: request) else { return nil }
        return caseName(a).contains("suspended")
    }
}

// MARK: - Caller check

enum CallerCheck {
    /// Accept only Apple-signed callers (WallpaperAgent, Settings, the thumbnail service). Fails open only when the
    /// caller's identity can't be read at all (an OS change to the private audit-token property).
    static func isApple(_ c: NSXPCConnection) -> Bool {
        guard c.responds(to: NSSelectorFromString("auditToken")), let v = c.value(forKey: "auditToken") as? NSValue else {
            extLog("caller: audit token unavailable, accepting"); return true
        }
        var token = audit_token_t()
        v.getValue(&token, size: MemoryLayout<audit_token_t>.size)
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &code) == errSecSuccess,
              let code else { extLog("caller: no SecCode, accepting"); return true }
        var req: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple" as CFString, [], &req) == errSecSuccess, let req else { return true }
        let ok = SecCodeCheckValidity(code, [], req) == errSecSuccess
        if !ok { extLog("caller REJECTED: not signed by Apple (pid \(c.processIdentifier))") }
        return ok
    }
}
