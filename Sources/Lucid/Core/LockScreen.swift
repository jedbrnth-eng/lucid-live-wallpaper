// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// Lock Screen (experimental, macOS 26+): the pure rules shared by Lucid and its wallpaper extension
// (Sources/LucidWallpaperExtension). Foundation only, so ./test.sh covers it and the extension compiles it too.
// How the route works and what it risks: docs/lockscreen.md.
import Foundation

enum LockScreen {
    /// The extension's bundle id. ExtensionKit wants an embedded extension's id to start with its app's id.
    static let extensionID = "com.jedbrn.lucid.wallpaper"
    /// Where build.sh puts the extension inside Lucid.app.
    static let appexRelativePath = "Contents/Extensions/LucidWallpaper.appex"
    /// The wallpaper extension point (WallpaperAgent's private WallpaperExtensionKit) exists from macOS 26 on
    /// for third-party extensions in practice; every reference project needs 26+.
    static let minimumMajor = 26
    static func isSupported(osMajor: Int) -> Bool { osMajor >= minimumMajor }
    static var isSupportedHere: Bool { isSupported(osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) }

    // MARK: Handoff files

    static let defaultSupportRelative = "Library/Application Support/Lucid"
    static func handoffFolder(support: URL) -> URL { support.appendingPathComponent("LockScreen", isDirectory: true) }
    static func handoffFile(support: URL) -> URL { handoffFolder(support: support).appendingPathComponent("lockscreen.json") }

    /// The support folder as the sandboxed extension sees it: `relative` (from its Info.plist, set by a dev build)
    /// or Lucid's default, under the real home. Never outside the home folder.
    static func supportFolder(home: URL, relative: String?) -> URL {
        let trimmed = (relative ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let rel = trimmed.isEmpty || trimmed.split(separator: "/").contains("..") ? defaultSupportRelative : trimmed
        return home.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
    }

    /// Inside the sandbox NSHomeDirectory() is the container (~/Library/Containers/<id>/Data); this gives the real home.
    static func realHome(fromContainerHome h: String) -> String {
        guard let r = h.range(of: "/Library/Containers/") else { return h }
        return String(h[..<r.lowerBound])
    }

    /// True when `path` is a file strictly inside one of `roots` (absolute, no `..`, no lookalike prefixes).
    static func isInside(_ path: String, roots: [String]) -> Bool {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
        return roots.contains { root in
            let r = root.hasSuffix("/") ? root : root + "/"
            return path.hasPrefix(r) && path.count > r.count
        }
    }

    enum Route: Equatable { case direct, link }
    /// The extension can read Lucid's support folder and Apple's Aerials only. Anything else (a clip imported "in place")
    /// gets a hard link inside the handoff folder: no extra disk space, no copy.
    static func route(path: String, roots: [String]) -> Route { isInside(path, roots: roots) ? .direct : .link }
    static func linkName(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        let ok = !ext.isEmpty && ext.count <= 5 && ext.allSatisfy { $0.isLetter || $0.isNumber }
        return "clip." + (ok ? ext : "mp4")
    }

    // MARK: pluginkit

    static func pluginkitArguments(register: Bool, appex: String) -> [String] { [register ? "-a" : "-r", appex] }
    /// Paths from `pluginkit -m -v -i <id>` lines: `[+-!=]  <id>(<version>)\t<uuid>\t<date>\t<path>`.
    static func registeredPaths(pluginkitOutput: String, id: String) -> [String] {
        pluginkitOutput.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = fields.first else { return nil }
            let name = first.trimmingCharacters(in: CharacterSet(charactersIn: "+-!=? "))
            guard name == id || name.hasPrefix(id + "(") else { return nil }
            return fields.last { $0.hasPrefix("/") }
        }
    }

    /// Whether WallpaperAgent's store (~/Library/Application Support/com.apple.wallpaper/Store/Index.plist) has a choice
    /// from `provider`, i.e. the user picked Lucid's tile in System Settings. Read-only.
    static func isSelected(indexPlist: Data, provider: String) -> Bool {
        guard let root = try? PropertyListSerialization.propertyList(from: indexPlist, options: [], format: nil) else { return false }
        func walk(_ v: Any, depth: Int) -> Bool {
            guard depth < 12 else { return false }
            if let d = v as? [String: Any] {
                if d["Provider"] as? String == provider { return true }
                return d.values.contains { walk($0, depth: depth + 1) }
            }
            if let a = v as? [Any] { return a.contains { walk($0, depth: depth + 1) } }
            return false
        }
        return walk(root, depth: 0)
    }

    // MARK: When the extension plays

    enum Presentation: Equatable { case desktop, locked, idle, other }
    /// WallpaperAgent's `presentationMode` case name (read by reflection in the extension).
    static func presentation(caseName: String) -> Presentation {
        switch caseName {
        case "default": return .desktop
        case "locked": return .locked
        case "idle": return .idle
        default: return .other
        }
    }
    /// The extension decodes only while the Lock Screen (or the screen saver) shows it. On the desktop Lucid's own
    /// window covers it, so it holds a still frame and decodes nothing: one decoder at a time.
    static func shouldPlay(_ p: Presentation, sessionLocked: Bool?) -> Bool {
        if sessionLocked == true { return true }
        return p == .locked || p == .idle
    }
}

/// The small file Lucid writes for the extension: what to show. The extension never writes it.
struct LockScreenHandoff: Codable, Equatable {
    enum Kind: String, Codable { case video, image }
    static let currentVersion = 1
    var version = LockScreenHandoff.currentVersion
    var kind: Kind
    var path: String
    var poster: String?
    var title: String
    var fill: Bool
    var updated: Date

    init(kind: Kind, path: String, poster: String?, title: String, fill: Bool, updated: Date) {
        self.kind = kind; self.path = path; self.poster = poster; self.title = title; self.fill = fill; self.updated = updated
    }

    func encoded() -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .secondsSince1970
        return (try? e.encode(self)) ?? Data()
    }
    static func decode(_ data: Data) -> LockScreenHandoff? {
        let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970
        guard let h = try? d.decode(LockScreenHandoff.self, from: data), h.version <= currentVersion, h.path.hasPrefix("/") else { return nil }
        if let p = h.poster, !p.hasPrefix("/") { return nil }
        return h
    }
}
