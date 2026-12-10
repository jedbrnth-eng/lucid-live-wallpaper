// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// Off-screen check of the Lock Screen renderer (Sources/LucidWallpaperExtension/LockRenderer.swift) in the same
// cross-process drawing setup WallpaperAgent uses: a remote CAContext whose layer tree another process could host.
// Nothing is put on screen (no window, no CALayerHost). Plays the clip for N seconds, then holds, and prints JSON.
// Run through tools/lockscreen-renderer-check.sh <video> [seconds].
import AppKit
import AVFoundation

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
guard args.count >= 2 else { print("usage: LockRendererCheck <video> [seconds]"); exit(2) }
let seconds = args.count > 2 ? Double(args[2]) ?? 25 : 25
let app = NSApplication.shared          // a window-server connection, as the extension process has; no window is made
app.setActivationPolicy(.prohibited)
var report: [String: Any] = ["clip": args[1], "seconds": seconds]
guard let ctx = RemoteContext.make(displayID: CGMainDisplayID()) else { print("{\"error\":\"no remote CAContext\"}"); exit(1) }
report["contextId"] = ctx.contextId
let root = CALayer(); root.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080); root.contentsScale = 2
let r = LockRenderer(frame: root.bounds, scale: 2, fill: true)
CATransaction.begin(); root.addSublayer(r.layer); ctx.layer = root; CATransaction.commit(); CATransaction.flush()
let h = LockScreenHandoff(kind: .video, path: args[1], poster: nil, title: "check", fill: true, updated: Date())
r.load(h)
report["afterSeed"] = r.status
func rssMB() -> Double {
    var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
}
r.setPlaying(true)
let t0 = Date()
var samples: [[String: Any]] = []
Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { t in
    samples.append(["t": Int(Date().timeIntervalSince(t0)), "status": r.status, "rssMB": rssMB(), "timebase": r.layer.controlTimebase.map { CMTimebaseGetTime($0).seconds } ?? -1])
    if Date().timeIntervalSince(t0) >= seconds {
        t.invalidate()
        r.setPlaying(false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            report["samples"] = samples
            report["afterHold"] = r.status
            r.stop(); ctx.invalidate()
            report["final"] = r.status
            if let d = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { print(String(data: d, encoding: .utf8)!) }
            exit(r.loops > 0 && r.framesEnqueued > 0 ? 0 : 1)
        }
    }
}
app.run()
