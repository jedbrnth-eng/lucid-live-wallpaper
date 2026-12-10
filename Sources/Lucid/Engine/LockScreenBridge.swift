// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// Lock Screen (experimental, macOS 26+), Lucid's side. When the Settings toggle is on, Lucid registers its embedded
// wallpaper extension (Contents/Extensions/LucidWallpaper.appex) with pluginkit and keeps a small handoff file
// (<support>/LockScreen/lockscreen.json) naming the wallpaper to show; the user then picks the "Lucid wallpaper"
// tile in System Settings > Wallpaper. Off (the default) = nothing registered, nothing written, nothing observed.
// Pure rules live in Core/LockScreen.swift; how the route works and its risks: docs/lockscreen.md.
import AppKit
import Combine

@MainActor final class LockScreenBridge: ObservableObject {
    static let shared = LockScreenBridge()
    nonisolated static let changedNotification = "com.jedbrn.lucid.lockscreen.changed"
    nonisolated static let prefKey = "lockScreenExperimental"

    @Published private(set) var lastError: String?
    @Published private(set) var registeredPaths: [String] = []
    private var sub: AnyCancellable?
    private weak var engine: LucidEngine?

    /// Off by default; only offered on macOS 26 and newer.
    nonisolated static var enabled: Bool {
        get { LockScreen.isSupportedHere && DevMode.defaults.bool(forKey: prefKey) }
        set { DevMode.defaults.set(newValue, forKey: prefKey) }
    }
    var appexURL: URL { Bundle.main.bundleURL.appendingPathComponent(LockScreen.appexRelativePath, isDirectory: true) }
    var hasAppex: Bool { FileManager.default.fileExists(atPath: appexURL.appendingPathComponent("Contents/Info.plist").path) }

    /// Called once at launch. Does nothing unless the toggle is on.
    func start(_ engine: LucidEngine) {
        self.engine = engine
        guard Self.enabled else { return }
        // The app may have moved or been updated since: make sure pluginkit points at this copy.
        if !refreshStatus().contains(appexURL.path) { _ = register(true) }
        follow(engine)
    }

    /// The Settings toggle. Returns an error message for the UI, or nil.
    @discardableResult func setEnabled(_ on: Bool) -> String? {
        guard LockScreen.isSupportedHere else { return "Needs macOS \(LockScreen.minimumMajor) or newer." }
        Self.enabled = on
        let err = register(on)
        if on, err == nil, let e = engine { follow(e) }
        if !on {
            sub = nil
            try? FileManager.default.removeItem(at: LockScreen.handoffFolder(support: Paths.support))
            engine?.reapplyDesktopPictures()
        }
        lastError = err
        return err
    }

    /// Runs pluginkit (user level, no admin) to add or remove this copy's extension. Removing also drops stale
    /// registrations of the same id whose files are gone.
    private func register(_ on: Bool) -> String? {
        guard hasAppex else { return "This copy of Lucid has no Lock Screen extension (build it with build.sh)." }
        var paths = [appexURL.path]
        if !on { paths += refreshStatus().filter { $0 != appexURL.path && !FileManager.default.fileExists(atPath: $0) } }
        for p in paths {
            let r = Self.pluginkit(LockScreen.pluginkitArguments(register: on, appex: p))
            if r.status != 0 { return "pluginkit \(on ? "-a" : "-r") failed: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))" }
        }
        if on { _ = Self.pluginkit(["-e", "use", "-i", LockScreen.extensionID]) }
        refreshStatus()
        return nil
    }

    /// pluginkit is quick (well under a second); output and errors together.
    static func pluginkit(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        p.arguments = args
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: out, encoding: .utf8) ?? "")
    }

    @discardableResult func refreshStatus() -> [String] {
        let r = Self.pluginkit(["-m", "-v", "-i", LockScreen.extensionID])
        registeredPaths = LockScreen.registeredPaths(pluginkitOutput: r.output, id: LockScreen.extensionID)
        return registeredPaths
    }

    /// True when the toggle is on and Lucid's tile is the system wallpaper. Lucid then leaves the macOS desktop
    /// picture alone: setting it would replace the tile (and the moving Lock Screen) with a still.
    nonisolated static var ownsSystemWallpaper: Bool {
        guard enabled else { return false }
        let index = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
        guard let d = try? Data(contentsOf: index) else { return false }
        return LockScreen.isSelected(indexPlist: d, provider: LockScreen.extensionID)
    }

    // MARK: Handoff

    private func follow(_ engine: LucidEngine) {
        sub = engine.$state.debounce(for: .seconds(1), scheduler: RunLoop.main).sink { [weak self] _ in
            Task { @MainActor in await self?.writeHandoff() }
        }
    }

    /// The wallpaper on the main display (the Lock Screen shows one wallpaper per display; Lucid hands over one).
    func currentAssignment() -> Assignment? {
        guard let e = engine else { return nil }
        if let s = NSScreen.main ?? NSScreen.screens.first, let a = e.assignment(for: s) { return a }
        return e.currentAssignments.first
    }

    /// Writes the handoff file when what it names has changed, then tells the extension.
    @discardableResult func writeHandoff(_ a: Assignment? = nil) async -> LockScreenHandoff? {
        guard let a = a ?? currentAssignment(), FileManager.default.fileExists(atPath: a.path) else { return nil }
        let folder = LockScreen.handoffFolder(support: Paths.support)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let roots = [Paths.support.path, Paths.aerialsRoot.path]
        var path = a.path
        if LockScreen.route(path: a.path, roots: roots) == .link {
            // Imported "in place" (outside Lucid's folder, where the sandboxed extension can't read): a hard link.
            let link = folder.appendingPathComponent(LockScreen.linkName(for: a.path))
            try? FileManager.default.removeItem(at: link)
            if (try? FileManager.default.linkItem(atPath: a.path, toPath: link.path)) != nil { path = link.path }
        }
        let poster = a.kind == .video ? await Media.poster(a)?.path : nil
        let fill = (a.options?.fit ?? (Pref.fillScreen ? .fill : .fit)) == .fill
        var h = LockScreenHandoff(kind: a.kind == .video ? .video : .image, path: path, poster: poster, title: a.title, fill: fill, updated: Date())
        let file = LockScreen.handoffFile(support: Paths.support)
        if let old = (try? Data(contentsOf: file)).flatMap(LockScreenHandoff.decode) {
            var same = old; same.updated = h.updated
            if same == h { return old }
        }
        h.updated = Date()
        do { try h.encoded().write(to: file, options: .atomic) } catch { lastError = "Couldn't write \(file.path): \(error.localizedDescription)"; return nil }
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(Self.changedNotification as CFString), nil, nil, true)
        return h
    }
}
