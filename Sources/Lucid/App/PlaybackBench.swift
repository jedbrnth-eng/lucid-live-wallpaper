// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// The headless playback benchmark (started by Headless.swift, never draws). For each video and each display
// count N it builds N wallpaper surfaces exactly as the desktop does (ScreenSurface: looping player and
// AVPlayerLayer per display) in windows that are never shown, lets them play, and measures this process with
// ProcessMeter: CPU %, the kernel's CPU energy estimate, memory footprint and wakeups, and the decoded frames
// (IOSurfaces: real memory that Activity Monitor's footprint leaves out) while playing, paused and after closing. Rounds are interleaved
// and each figure is the median of the rounds.
// Not included: the window server compositing each frame, the display itself and the media engine's own power,
// so a wallpaper on screen costs more in total. Other work on the Mac skews the figures, so every run records the
// 1-minute load average; compare builds at similar load, or by ratios within one run (for example 2 displays vs 1).
import AppKit
import AVFoundation

@MainActor enum PlaybackBench {
    static let warmUp = 4.0

    /// A single video, or every video directly inside a folder (sorted by name).
    static func videos(at path: String) -> [String] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return [] }
        guard isDir.boolValue else { return [path] }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
            .filter { !$0.hasPrefix(".") && ImportPolicy.kind(forExtension: URL(fileURLWithPath: $0).pathExtension) == .video }
            .map { dir.appendingPathComponent($0).path }
    }

    /// `halfSpeed`: the "Half speed for 240 fps videos" setting for each run, interleaved within every round
    /// (`-benchHalfSpeed off,on` compares the two in one process, at the same load).
    static func run(files: [String], displays: [Int], seconds: Double, rounds: Int, halfSpeed: [Bool] = [false]) async -> [String: Any] {
        guard let screen = NSScreen.screens.first else { return ["error": "no screen"] }
        guard !files.isEmpty else { return ["error": "no video found"] }
        var measured: [String: [ProcessRates]] = [:]
        var loads: [String: [Double]] = [:]
        var shape: [String: [String: Any]] = [:]
        var frames: [String: [String: [Double]]] = [:]   // IOSurface MB playing / paused / closed
        for _ in 0..<rounds {
            for f in files {
                for n in displays {
                    for h in halfSpeed {
                        let key = "\(f)|\(n)|\(h)"
                        Pref.halfSpeedHighFrameRate = h
                        _ = await FrameRates.rate(f)   // the engine reads it before making a window, too
                        let a = Assignment(itemID: "bench", title: "Bench", path: f, kind: .video)
                        let surfaces = (0..<n).map { ScreenSurface(screen: screen, key: "bench-\($0)", assignment: a) }
                        surfaces.forEach { $0.setRunning(true) }
                        await wait(warmUp)
                        let s0 = ProcessMeter.sample(), l0 = ProcessMeter.load1()
                        await wait(seconds)
                        let s1 = ProcessMeter.sample(), l1 = ProcessMeter.load1()
                        measured[key, default: []].append(ProcessMeter.rates(from: s0, to: s1))
                        loads[key, default: []].append(((l0 + l1) / 2 * 10).rounded() / 10)
                        let times = surfaces.compactMap { $0.player?.currentTime().seconds }
                        shape[key] = [
                            "players": Set(surfaces.compactMap { $0.player.map(ObjectIdentifier.init) }).count,
                            "layers_ready": surfaces.filter { ($0.host?.contentLayer as? AVPlayerLayer)?.isReadyForDisplay == true }.count,
                            "surfaces_running": surfaces.filter(\.isRunning).count,
                            "playhead_spread_ms": ProcessMeter.spreadMilliseconds(times),
                            "speed": surfaces.first?.playSpeed ?? 0,
                        ]
                        frames[key, default: [:]]["playing", default: []].append(ProcessMeter.mappedMB(tag: ProcessMeter.iosurfaceTag))
                        surfaces.forEach { $0.setRunning(false) }
                        await wait(2)
                        frames[key, default: [:]]["paused", default: []].append(ProcessMeter.mappedMB(tag: ProcessMeter.iosurfaceTag))
                        surfaces.forEach { $0.close() }
                        await wait(1.5)
                        frames[key, default: [:]]["closed", default: []].append(ProcessMeter.mappedMB(tag: ProcessMeter.iosurfaceTag))
                    }
                }
            }
        }
        var results: [[String: Any]] = []
        for f in files {
            let info = await describe(f)
            for n in displays {
                for h in halfSpeed {
                    let key = "\(f)|\(n)|\(h)"
                    let rs = measured[key] ?? []
                    var row = info
                    row["displays"] = n
                    row["half_speed_240"] = h
                    for (state, mbs) in frames[key] ?? [:] { row["frames_mb_\(state)"] = ProcessMeter.median(mbs) }
                    row["cpu_pct"] = ProcessMeter.median(rs.map(\.cpuPercent))
                    row["cpu_energy_mw"] = ProcessMeter.median(rs.map(\.energyMilliwatts))
                    row["footprint_mb"] = ProcessMeter.median(rs.map(\.footprintMB))
                    row["wakeups_per_s"] = ProcessMeter.median(rs.map(\.wakeupsPerSecond))
                    row["cpu_pct_rounds"] = rs.map(\.cpuPercent)
                    row["cpu_energy_mw_rounds"] = rs.map(\.energyMilliwatts)
                    row["load1_rounds"] = loads[key] ?? []
                    row["load1"] = ProcessMeter.median(loads[key] ?? [])
                    for (k, v) in shape[key] ?? [:] { row[k] = v }
                    results.append(row)
                }
            }
        }
        return ["seconds_per_run": seconds, "warm_up_seconds": warmUp, "rounds": rounds, "cpu": ProcessMeter.cpuBrand,
                "cores": ProcessInfo.processInfo.activeProcessorCount,
                "os": ProcessInfo.processInfo.operatingSystemVersionString, "results": results,
                "scope": "this process only: decode and playback; not the window server, the display or media-engine power",
                "frames_note": "frames_mb_*: decoded video frames (IOSurface regions mapped into Lucid) while playing, 2 s after pausing, and after the windows closed. Real memory, but not part of footprint_mb"]
    }

    /// `-lucidBench idle`: the real app state (the Store with its engine, Day/Night, weather and folder watching) with
    /// nothing playing and no window, measured like a playback run. What Lucid costs while it only waits; most of
    /// it is timer wakeups.
    static func idle(seconds: Double, rounds: Int) async -> [String: Any] {
        let store = Store.shared
        store.engine.refresh()
        await wait(warmUp)
        var rs: [ProcessRates] = [], loads: [Double] = []
        for _ in 0..<rounds {
            let s0 = ProcessMeter.sample(), l0 = ProcessMeter.load1()
            await wait(seconds)
            let s1 = ProcessMeter.sample(), l1 = ProcessMeter.load1()
            rs.append(ProcessMeter.rates(from: s0, to: s1))
            loads.append(((l0 + l1) / 2 * 10).rounded() / 10)
        }
        let row: [String: Any] = [
            "scenario": "idle", "wallpaper_windows": store.engine.surfaces.count, "video_players": SharedPlayers.shared.count,
            "wakeups_per_s": ProcessMeter.median(rs.map(\.wakeupsPerSecond)), "wakeups_per_s_rounds": rs.map(\.wakeupsPerSecond),
            "cpu_pct": ProcessMeter.median(rs.map(\.cpuPercent)), "cpu_pct_rounds": rs.map(\.cpuPercent),
            "cpu_energy_mw": ProcessMeter.median(rs.map(\.energyMilliwatts)), "footprint_mb": ProcessMeter.median(rs.map(\.footprintMB)),
            "frames_mb": ProcessMeter.mappedMB(tag: ProcessMeter.iosurfaceTag),
            "load1": ProcessMeter.median(loads), "load1_rounds": loads,
        ]
        return ["seconds_per_run": seconds, "warm_up_seconds": warmUp, "rounds": rounds, "cpu": ProcessMeter.cpuBrand,
                "cores": ProcessInfo.processInfo.activeProcessorCount,
                "os": ProcessInfo.processInfo.operatingSystemVersionString, "results": [row],
                "scope": "this process only, nothing playing: the app's own timers and housekeeping"]
    }

    /// `-lucidBench <video> -benchCovered YES`: the real engine plays the video on every display (windows never shown),
    /// then every display is marked covered as a full-screen app would, the release delay is skipped by moving the
    /// engine's clock, and the displays are uncovered again. Reports decoded-frame memory (IOSurfaces), footprint and
    /// players at each step, the still shown meanwhile and where the video resumed.
    static func covered(file: String, seconds: Double) async -> [String: Any] {
        let engine = Store.shared.engine
        engine.apply(Assignment(itemID: "bench", title: "Bench", path: file, kind: .video), screenKey: nil)
        let ss = Array(engine.surfaces.values)
        ss.forEach { $0.visible = true }; engine.updatePlayback()   // never on screen: count them as visible to start
        var out: [String: Any] = await describe(file)
        out["scenario"] = "covered"; out["displays"] = ss.count; out["release_after_minutes"] = Pref.releaseAfterMinutes
        func snap(_ step: String) {
            let s = ProcessMeter.sample()
            out["\(step)_frames_mb"] = ProcessMeter.mappedMB(tag: ProcessMeter.iosurfaceTag)
            out["\(step)_footprint_mb"] = (Double(s.footprintBytes) / 1_048_576 * 100).rounded() / 100
            out["\(step)_players"] = SharedPlayers.shared.count
            out["\(step)_running"] = ss.filter(\.isRunning).count
            out["\(step)_load1"] = ProcessMeter.load1()
        }
        await wait(warmUp + seconds)
        snap("playing")
        ss.forEach { $0.visible = false }; engine.updatePlayback()   // what each window's occlusion change does
        await wait(2)
        snap("covered")
        let stopped = ss.compactMap { $0.player?.currentTime().seconds }.first
        engine.now = { Date().addingTimeInterval(Double(max(1, Pref.releaseAfterMinutes)) * 60 + 1) }
        engine.checkIdleRelease()
        await wait(3)
        snap("released")
        out["released_stills"] = ss.filter { $0.host?.stillShown == true }.count
        out["released_still_px"] = ss.compactMap { s -> String? in
            guard let c = s.host?.stillLayer.contents else { return nil }
            let img = c as! CGImage
            return "\(img.width)x\(img.height)"
        }
        out["released_windows_open"] = WallpaperWindow.open
        engine.now = Date.init
        ss.forEach { $0.visible = true }; engine.updatePlayback()
        await wait(0.5)
        out["resumed_at_s"] = ss.compactMap { $0.player?.currentTime().seconds }.first.flatMap(ProcessMeter.seconds)
        out["stopped_at_s"] = stopped.flatMap(ProcessMeter.seconds)
        await wait(3)
        snap("uncovered")
        out["uncovered_layers_ready"] = ss.filter { ($0.host?.contentLayer as? AVPlayerLayer)?.isReadyForDisplay == true }.count
        out["uncovered_stills_left"] = ss.filter { $0.host?.stillShown == true }.count
        out["uncovered_presentation_size"] = ss.compactMap { s -> String? in
            guard let sz = s.player?.currentItem?.presentationSize else { return nil }
            return "\(Int(sz.width))x\(Int(sz.height))"
        }
        out["pause_reason"] = engine.pauseReason ?? "none"
        engine.clear(screenKey: nil)
        return out
    }

    /// Codec, size, frame rate and length, for the report.
    private static func describe(_ path: String) async -> [String: Any] {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        var d: [String: Any] = ["file": URL(fileURLWithPath: path).lastPathComponent]
        if let t = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, fps, formats) = try? await t.load(.naturalSize, .nominalFrameRate, .formatDescriptions) {
            d["size"] = "\(Int(size.width))x\(Int(size.height))"
            d["fps"] = Int(fps.rounded())
            if let f = formats.first {
                let c = CMFormatDescriptionGetMediaSubType(f)
                d["codec"] = String(bytes: [24, 16, 8, 0].map { UInt8((c >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
            }
        }
        if let dur = try? await asset.load(.duration), let s = ProcessMeter.seconds(dur.seconds) { d["length_s"] = s }
        return d
    }

    private static func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
}
