// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// Smart pausing, as pure logic: why playback should pause, the status line shown in Settings and the menu bar,
// a CPU gate with hysteresis, and when to release players after a long pause. The engine feeds in what it
// observes (power, lock, thermal, CPU ticks); nothing here reads the system, so it is fully unit-tested.
import Foundation

enum ThermalLevel: Int, Comparable, CaseIterable {
    case nominal, fair, serious, critical
    static func < (a: ThermalLevel, b: ThermalLevel) -> Bool { a.rawValue < b.rawValue }
}

/// Why every display is paused. Order = priority (first match wins). `covered` is per display.
enum PauseReason: String, CaseIterable, Equatable {
    case user, locked, asleep, batteryLow, onBattery, lowPower, thermal, cpuBusy, covered
    var label: String {
        switch self {
        case .user: return "by you"
        case .locked: return "screen locked"
        case .asleep: return "display asleep"
        case .batteryLow: return "battery low"
        case .onBattery: return "on battery"
        case .lowPower: return "Low Power Mode"
        case .thermal: return "Mac is hot"
        case .cpuBusy: return "CPU busy"
        case .covered: return "full-screen app"
        }
    }
}

/// What the engine observed.
struct PowerSnapshot: Equatable {
    var userPaused = false
    var locked = false
    var asleep = false
    var onBattery = false
    var batteryPercent: Int?
    var lowPower = false
    var thermal: ThermalLevel = .nominal
    var cpuBusy = false     // output of CPUGate
}

/// The user's power-saving choices.
struct PausePrefs: Equatable {
    var pauseOnBattery: Bool
    var batteryBelowPercent: Int      // 0 = off
    var pauseLowPower: Bool
    var thermalLimit: ThermalLevel?   // nil = never pause for heat
    var cpuAbovePercent: Int          // 0 = off
    var pauseWhenCovered: Bool
}

enum PausePolicy {
    /// The reason every display is paused, or nil to play (subject to per-display covering).
    static func reason(_ s: PowerSnapshot, _ p: PausePrefs) -> PauseReason? {
        if s.userPaused { return .user }
        if s.locked { return .locked }
        if s.asleep { return .asleep }
        if s.onBattery, p.batteryBelowPercent > 0, let b = s.batteryPercent, b < p.batteryBelowPercent { return .batteryLow }
        if s.onBattery && p.pauseOnBattery { return .onBattery }
        if s.lowPower && p.pauseLowPower { return .lowPower }
        if let lim = p.thermalLimit, s.thermal >= lim { return .thermal }
        if s.cpuBusy && p.cpuAbovePercent > 0 { return .cpuBusy }
        return nil
    }
}

enum DisplayPlayback: Equatable { case playing, covered }

/// Whether one wallpaper window's video should run. A window on screen runs unless a global pause or its cover
/// stops it. A window cross-fading out (1.2 s) is still on screen, so it keeps what it had, but it never starts
/// again and it stops with a global pause: it may share its player with a display that has just paused.
enum RunDecision {
    static func shouldRun(global: PauseReason?, covered: Bool, fadingOut: Bool, wasRunning: Bool) -> Bool {
        if fadingOut { return wasRunning && global == nil }
        return global == nil && !covered
    }
}

enum PlaybackStatus {
    /// "Playing", "Paused: Low Power Mode", "Playing (1 of 2 displays paused: full-screen app)".
    static func text(global: PauseReason?, displays: [DisplayPlayback]) -> String {
        if let g = global { return "Paused: \(g.label)" }
        if displays.isEmpty { return "No wallpaper playing" }
        let covered = displays.filter { $0 == .covered }.count
        if covered == 0 { return "Playing" }
        if covered == displays.count { return "Paused: \(PauseReason.covered.label)" }
        return "Playing (\(covered) of \(displays.count) displays paused: \(PauseReason.covered.label))"
    }
}

/// Cumulative CPU ticks for the whole Mac (host_statistics HOST_CPU_LOAD_INFO).
struct CPUTicks: Equatable {
    var user: UInt64, system: UInt64, idle: UInt64, nice: UInt64
    /// Busy share of the time between two samples, or nil when it can't be told (no time passed, counters reset).
    static func busyFraction(from a: CPUTicks, to b: CPUTicks) -> Double? {
        guard b.user >= a.user, b.system >= a.system, b.idle >= a.idle, b.nice >= a.nice else { return nil }
        let busy = Double((b.user - a.user) + (b.system - a.system) + (b.nice - a.nice))
        let total = busy + Double(b.idle - a.idle)
        return total > 0 ? busy / total : nil
    }
}

/// Trips when the average of the last `window` samples reaches the threshold; releases 10 points below it,
/// so a wallpaper that pauses (and lowers the load itself) doesn't flap on and off.
struct CPUGate {
    var thresholdPercent: Int
    var window: Int
    private(set) var samples: [Double] = []
    private(set) var tripped = false

    init(thresholdPercent: Int, window: Int) { self.thresholdPercent = thresholdPercent; self.window = max(1, window) }

    mutating func feed(_ busy: Double) -> Bool {
        samples.append(min(1, max(0, busy)))
        if samples.count > window { samples.removeFirst(samples.count - window) }
        guard thresholdPercent > 0, samples.count == window else { tripped = false; return false }
        let avg = samples.reduce(0, +) / Double(samples.count)
        let on = Double(thresholdPercent) / 100, off = on - 0.1
        tripped = tripped ? avg >= off : avg >= on
        return tripped
    }
}

/// On battery or not, and the battery charge (nil = unknown).
struct PowerReading: Equatable {
    var onBattery: Bool
    var percent: Int?
}

/// What macOS's power-source list says (IOPSCopyPowerSourcesInfo): on battery or not, and the battery charge.
/// Running from the Mac's battery or from a UPS ("UPS Power", a desktop Mac in a power cut) is on battery.
/// The Mac's own battery counts, wherever it is listed; another source (a UPS) only when there is no internal battery.
/// Descriptions come in as plain dictionaries with IOKit's keys, so this stays testable.
enum PowerSources {
    static func reading(providing: String?, sources: [[String: Any]]) -> PowerReading {
        func percent(_ d: [String: Any]) -> Int? {
            guard let cur = d["Current Capacity"] as? Int, let mx = d["Max Capacity"] as? Int, mx > 0 else { return nil }
            return Int((Double(cur) / Double(mx) * 100).rounded())
        }
        let own = sources.first { ($0["Type"] as? String) == "InternalBattery" && percent($0) != nil }
        return PowerReading(onBattery: providing == "Battery Power" || providing == "UPS Power",
                            percent: (own ?? sources.first { percent($0) != nil }).flatMap(percent))
    }
}

/// After a long pause, players and their decoded frames are released (the still desktop picture shows meanwhile)
/// and rebuilt on resume.
enum IdleRelease {
    /// When the release is due: `afterMinutes` after a global pause began; nil when not paused or set to never.
    static func deadline(pausedSince: Date?, afterMinutes: Int) -> Date? {
        guard let t = pausedSince, afterMinutes > 0 else { return nil }
        return t.addingTimeInterval(Double(afterMinutes) * 60)
    }
    static func shouldRelease(pausedSince: Date?, now: Date, afterMinutes: Int) -> Bool {
        guard let t = pausedSince, afterMinutes > 0 else { return false }
        let e = now.timeIntervalSince(t)
        return e >= 0 && e >= Double(afterMinutes) * 60
    }
    /// Displays (keys) covered for the release delay: their paused players can go. The window stays (it is what
    /// notices the display being uncovered) and shows the frame it stopped on.
    static func coveredDue(coveredSince: [String: Date], now: Date, afterMinutes: Int) -> [String] {
        coveredSince.filter { shouldRelease(pausedSince: $0.value, now: now, afterMinutes: afterMinutes) }.keys.sorted()
    }
    /// The one wake-up needed next: the earliest of the global pause's and each covered display's deadline.
    static func nextDeadline(pausedSince: Date?, coveredSince: [Date], afterMinutes: Int) -> Date? {
        ([pausedSince] + coveredSince.map(Optional.some)).compactMap { deadline(pausedSince: $0, afterMinutes: afterMinutes) }.min()
    }
}
