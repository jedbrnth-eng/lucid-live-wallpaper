// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// Lock Screen (experimental, macOS 26+): version gating, the file Lucid hands the wallpaper extension,
// which clips the sandboxed extension can read, pluginkit parsing, and when the extension plays.
import Foundation

func registerLockScreenTests() {
    test("Lock Screen: offered on macOS 26 and newer only") {
        expect(!LockScreen.isSupported(osMajor: 14))
        expect(!LockScreen.isSupported(osMajor: 15))
        expect(LockScreen.isSupported(osMajor: 26))
        expect(LockScreen.isSupported(osMajor: 27))
    }
    test("Lock Screen: extension id is prefixed by Lucid's app id (ExtensionKit rule)") {
        expect(LockScreen.extensionID.hasPrefix("com.jedbrn.lucid."))
        expectEqual(LockScreen.extensionID, "com.jedbrn.lucid.wallpaper")
    }
    test("Lock Screen: handoff paths live in <support>/LockScreen") {
        let support = URL(fileURLWithPath: "/Users/x/Library/Application Support/Lucid", isDirectory: true)
        expectEqual(LockScreen.handoffFolder(support: support).path, "/Users/x/Library/Application Support/Lucid/LockScreen")
        expectEqual(LockScreen.handoffFile(support: support).path, "/Users/x/Library/Application Support/Lucid/LockScreen/lockscreen.json")
    }
    test("Lock Screen: the extension finds the support folder from the real home, default or overridden") {
        let home = URL(fileURLWithPath: "/Users/x", isDirectory: true)
        expectEqual(LockScreen.supportFolder(home: home, relative: nil).path, "/Users/x/Library/Application Support/Lucid")
        expectEqual(LockScreen.supportFolder(home: home, relative: "").path, "/Users/x/Library/Application Support/Lucid")
        expectEqual(LockScreen.supportFolder(home: home, relative: "/.hermes/dev/").path, "/Users/x/.hermes/dev")
        expectEqual(LockScreen.supportFolder(home: home, relative: "../etc").path, "/Users/x/Library/Application Support/Lucid", "no escaping home")
    }
    test("Lock Screen: real home from the sandbox container path") {
        expectEqual(LockScreen.realHome(fromContainerHome: "/Users/x/Library/Containers/com.jedbrn.lucid.wallpaper/Data"), "/Users/x")
        expectEqual(LockScreen.realHome(fromContainerHome: "/Users/x"), "/Users/x", "not sandboxed: unchanged")
    }
    test("Lock Screen: only files inside the allowed folders count as readable (no .. tricks, no prefix lookalikes)") {
        let roots = ["/Users/x/Library/Application Support/Lucid", "/Library/Application Support/com.apple.idleassetsd/Customer/"]
        expect(LockScreen.isInside("/Users/x/Library/Application Support/Lucid/Media/a.mp4", roots: roots))
        expect(LockScreen.isInside("/Library/Application Support/com.apple.idleassetsd/Customer/4KSDR240FPS/b.mov", roots: roots))
        expect(!LockScreen.isInside("/Users/x/Library/Application Support/LucidOther/a.mp4", roots: roots), "lookalike prefix")
        expect(!LockScreen.isInside("/Users/x/Library/Application Support/Lucid/../Secrets/a.mp4", roots: roots), "dot-dot")
        expect(!LockScreen.isInside("/Users/x/Movies/a.mp4", roots: roots))
        expect(!LockScreen.isInside("relative/a.mp4", roots: roots))
        expect(!LockScreen.isInside("/Users/x/Library/Application Support/Lucid", roots: roots), "the root itself is not a file")
    }
    test("Lock Screen: handoff route — direct when readable, a hard link when not, the poster as last resort") {
        let roots = ["/S/Lucid"]
        expectEqual(LockScreen.route(path: "/S/Lucid/Media/a.mp4", roots: roots), .direct)
        expectEqual(LockScreen.route(path: "/Users/x/Movies/a.mp4", roots: roots), .link)
        expectEqual(LockScreen.linkName(for: "/Users/x/Movies/My Clip.MOV"), "clip.mov")
        expectEqual(LockScreen.linkName(for: "/Users/x/Movies/noext"), "clip.mp4")
        expectEqual(LockScreen.linkName(for: "/Users/x/a.weird$ext"), "clip.mp4", "odd extensions are not copied into a file name")
    }
    test("Lock Screen: handoff JSON round-trips and rejects bad input") {
        let h = LockScreenHandoff(kind: .video, path: "/S/Lucid/Media/a.mp4", poster: "/S/Lucid/Thumbs/p.jpg", title: "Aurora", fill: true,
                                  updated: Date(timeIntervalSince1970: 1_800_000_000))
        let d = h.encoded()
        expectEqual(LockScreenHandoff.decode(d), h)
        expect(LockScreenHandoff.decode(Data("{}".utf8)) == nil)
        expect(LockScreenHandoff.decode(Data("not json".utf8)) == nil)
        let rel = #"{"version":1,"kind":"video","path":"a.mp4","title":"t","fill":true,"updated":0}"#
        expect(LockScreenHandoff.decode(Data(rel.utf8)) == nil, "relative path")
        let future = #"{"version":99,"kind":"video","path":"/a.mp4","title":"t","fill":true,"updated":0}"#
        expect(LockScreenHandoff.decode(Data(future.utf8)) == nil, "newer format the extension doesn't know")
        let image = #"{"version":1,"kind":"image","path":"/a.jpg","title":"t","fill":false,"updated":0}"#
        expectEqual(LockScreenHandoff.decode(Data(image.utf8))?.kind, .image)
    }
    test("Lock Screen: pluginkit register/unregister arguments") {
        expectEqual(LockScreen.pluginkitArguments(register: true, appex: "/A/Lucid.app/Contents/Extensions/LucidWallpaper.appex"),
                    ["-a", "/A/Lucid.app/Contents/Extensions/LucidWallpaper.appex"])
        expectEqual(LockScreen.pluginkitArguments(register: false, appex: "/x.appex"), ["-r", "/x.appex"])
    }
    test("Lock Screen: pluginkit -m -v output parsed into registered paths") {
        let out = """
             com.jedbrn.lucid.wallpaper(1.3.0)\tE0DA97E3-5965-5D39-B077-57C64B675AE0\t2026-12-10 12:00:00 +0000\t/Users/x/dev/Lucid.app/Contents/Extensions/LucidWallpaper.appex
        +    com.jedbrn.lucid.wallpaper(1.3.0)\tAAAA\t2026-12-10 12:00:00 +0000\t/Applications/Lucid.app/Contents/Extensions/LucidWallpaper.appex
             com.other.thing(1)\tBBBB\t2026\t/Other.appex
         (2 plug-ins)
        """
        expectEqual(LockScreen.registeredPaths(pluginkitOutput: out, id: LockScreen.extensionID),
                    ["/Users/x/dev/Lucid.app/Contents/Extensions/LucidWallpaper.appex", "/Applications/Lucid.app/Contents/Extensions/LucidWallpaper.appex"])
        expectEqual(LockScreen.registeredPaths(pluginkitOutput: "  (no matches)\n", id: LockScreen.extensionID), [])
    }
    test("Lock Screen: is Lucid's tile the system wallpaper? (WallpaperAgent's Index.plist)") {
        func plist(_ providers: [String]) -> Data {
            let choices = providers.map { ["Provider": $0, "Files": [String](), "Configuration": Data()] as [String: Any] }
            let root: [String: Any] = ["Displays": ["D1": ["Desktop": ["Content": ["Choices": choices]], "Type": "individual"]]]
            return try! PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
        }
        expect(!LockScreen.isSelected(indexPlist: plist(["com.apple.wallpaper.choice.aerials"]), provider: LockScreen.extensionID))
        expect(LockScreen.isSelected(indexPlist: plist([LockScreen.extensionID]), provider: LockScreen.extensionID))
        expect(!LockScreen.isSelected(indexPlist: Data("garbage".utf8), provider: LockScreen.extensionID))
        expect(!LockScreen.isSelected(indexPlist: plist(["com.jedbrn.lucid.wallpaperX"]), provider: LockScreen.extensionID), "exact match")
    }
    test("Lock Screen: the extension plays only while locked or as the screen saver; on the desktop Lucid plays") {
        expectEqual(LockScreen.presentation(caseName: "locked"), .locked)
        expectEqual(LockScreen.presentation(caseName: "default"), .desktop)
        expectEqual(LockScreen.presentation(caseName: "idle"), .idle)
        expectEqual(LockScreen.presentation(caseName: "somethingNew"), .other)
        expect(LockScreen.shouldPlay(.locked, sessionLocked: nil))
        expect(LockScreen.shouldPlay(.idle, sessionLocked: false))
        expect(!LockScreen.shouldPlay(.desktop, sessionLocked: false), "Lucid's own window covers the desktop")
        expect(LockScreen.shouldPlay(.desktop, sessionLocked: true), "the session says locked even if the agent hasn't told us yet")
        expect(!LockScreen.shouldPlay(.other, sessionLocked: nil))
    }
}
