// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// User preferences and Keychain storage for optional API keys.
import SwiftUI
import AppKit
import AVKit
import AVFoundation
import IOKit.ps
import ServiceManagement
import Security
import UniformTypeIdentifiers
import ImageIO

// MARK: - Settings

/// Development-only switches, read from this launch's command line only (never from saved preferences, so a stray
/// `defaults write` can't make every launch run a test or start a download).
enum DevMode {
    static let launchArgs = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    static func arg(_ k: String) -> String? { launchArgs[k].map { "\($0)" } }
    static func flag(_ k: String) -> Bool { arg(k).map { ["YES", "TRUE", "1"].contains($0.uppercased()) } ?? false }
    /// `-lucidCheck YES` was passed.
    static let checkRequested = flag("lucidCheck")
    /// The headless check runs only against a throwaway folder (LUCID_SUPPORT_DIR), never your real library.
    static let check = checkRequested && ProcessInfo.processInfo.environment["LUCID_SUPPORT_DIR"] != nil
    /// `-lucidBench <video>` was passed: the headless playback benchmark (App/Headless.swift), which never draws.
    static let benchRequested = arg("lucidBench") != nil
    /// `-lucidShots <folder>` was passed: headless PNGs of app screens with a generated demo library (App/DevShots.swift).
    static let shotsRequested = arg("lucidShots") != nil
    /// Like the check, these headless runs need LUCID_SUPPORT_DIR (a throwaway folder).
    static let bench = benchRequested && ProcessInfo.processInfo.environment["LUCID_SUPPORT_DIR"] != nil
    static let shots = shotsRequested && ProcessInfo.processInfo.environment["LUCID_SUPPORT_DIR"] != nil
    /// This launch is a headless development run (the check, the benchmark or the screenshots; App/Headless.swift):
    /// the SwiftUI app never starts, nothing is put on screen and the Keychain is never read.
    /// `-lucidLockScreen on|off|status [-lockClip <video>]` (with LUCID_SUPPORT_DIR): the Lock Screen toggle's work
    /// (pluginkit, handoff file) without the app, printing JSON. Never sets a wallpaper (App/Headless.swift).
    static let lockRequested = arg("lucidLockScreen") != nil
    static let lock = lockRequested && ProcessInfo.processInfo.environment["LUCID_SUPPORT_DIR"] != nil
    static let headless = checkRequested || benchRequested || shotsRequested || lockRequested
    static let checkSuite = "com.jedbrn.lucid.devcheck"
    /// Settings storage: during the check or the benchmark, a separate suite that starts empty every run, so they
    /// never read or change your real preferences (shortcuts, update check, location, speed).
    static let defaults: UserDefaults = {
        guard check || bench || shots || lock, let s = UserDefaults(suiteName: checkSuite) else { return .standard }
        s.removePersistentDomain(forName: checkSuite)
        return s
    }()
}

enum Pref {
    static let d = DevMode.defaults
    /// Missing key -> default. `bool(forKey:)`/`integer(forKey:)` also accept "YES"/"5" given as launch arguments.
    private static func bool(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) == nil ? def : d.bool(forKey: k) }
    private static func int(_ k: String, _ def: Int) -> Int { d.object(forKey: k) == nil ? def : d.integer(forKey: k) }
    static var pauseOnBattery: Bool { get { bool("pauseOnBattery", false) } set { d.set(newValue, forKey: "pauseOnBattery") } }
    static var pauseLowPower: Bool { get { bool("pauseLowPower", true) } set { d.set(newValue, forKey: "pauseLowPower") } }
    static var pauseWhenCovered: Bool { get { bool("pauseWhenCovered", true) } set { d.set(newValue, forKey: "pauseWhenCovered") } }
    /// Pause on battery below this charge (0 = off).
    static var batteryBelowPercent: Int { get { int("batteryBelowPercent", 20) } set { d.set(newValue, forKey: "batteryBelowPercent") } }
    /// Pause at this thermal pressure or above (-1 = off). Default: serious.
    static var thermalLimitRaw: Int { get { int("thermalLimit", ThermalLevel.serious.rawValue) } set { d.set(newValue, forKey: "thermalLimit") } }
    static var thermalLimit: ThermalLevel? { ThermalLevel(rawValue: thermalLimitRaw) }
    /// Pause while the whole Mac's CPU use averages above this over 30 s (0 = off).
    static var cpuAbovePercent: Int { get { d.integer(forKey: "cpuAbovePercent") } set { d.set(newValue, forKey: "cpuAbovePercent") } }
    /// Release players after this many minutes of pause (0 = never).
    static var releaseAfterMinutes: Int { get { int("releaseAfterMinutes", 5) } set { d.set(newValue, forKey: "releaseAfterMinutes") } }
    static var rotateMinutes: Int { get { d.integer(forKey: "rotateMinutes") } set { d.set(newValue, forKey: "rotateMinutes") } }
    static var writeStatus: Bool { d.bool(forKey: "writeStatus") }   // observed by the engine (UserDefaults.writeStatus)
    static var speed: Double { get { d.object(forKey: "speed") as? Double ?? 1.0 } set { d.set(newValue, forKey: "speed") } }
    /// Play 240 fps videos (Apple's Aerials) at half speed: half the frames to decode (HighFrameRate). Off by default.
    static var halfSpeedHighFrameRate: Bool { get { d.bool(forKey: "halfSpeedHighFrameRate") } set { d.set(newValue, forKey: "halfSpeedHighFrameRate") } }
    static var fillScreen: Bool { get { bool("fillScreen", true) } set { d.set(newValue, forKey: "fillScreen") } }
    static var dim: Double { get { d.double(forKey: "dim") } set { d.set(newValue, forKey: "dim") } }
    /// Import "in place": point at your file instead of copying it into Lucid's Media folder (off = copy, the default).
    static var importInPlace: Bool { get { d.bool(forKey: "importInPlace") } set { d.set(newValue, forKey: "importInPlace") } }
    static var watchDownloads: Bool { get { d.bool(forKey: "watchDownloads") } set { d.set(newValue, forKey: "watchDownloads") } }
    static var activePlaylist: String? { get { d.string(forKey: "activePlaylist") } set { d.set(newValue, forKey: "activePlaylist") } }

    // Audio reactive (off by default)
    static var audioReactive: Bool { get { d.bool(forKey: "audioReactive") } set { d.set(newValue, forKey: "audioReactive") } }
    static var audioSensitivity: Double { get { d.object(forKey: "audioSensitivity") as? Double ?? 1.0 } set { d.set(newValue, forKey: "audioSensitivity") } }

    /// Opt-in daily check of GitHub's latest release (no telemetry, nothing installed automatically).
    static var updateCheck: Bool { get { d.bool(forKey: "updateCheck") } set { d.set(newValue, forKey: "updateCheck") } }
    static var lastUpdateCheck: Date? { get { d.object(forKey: "lastUpdateCheck") as? Date } set { d.set(newValue, forKey: "lastUpdateCheck") } }

    // Weather wallpapers (off by default; see WeatherService)
    static var weatherEnabled: Bool { get { d.bool(forKey: "weatherEnabled") } set { d.set(newValue, forKey: "weatherEnabled") } }

    // Day/Night
    static var dayNightManual: Bool { get { d.bool(forKey: "dayNightManual") } set { d.set(newValue, forKey: "dayNightManual") } }
    /// Turning location off also forgets the saved fix.
    static var dayNightUseLocation: Bool {
        get { d.bool(forKey: "dayNightUseLocation") }
        set { d.set(newValue, forKey: "dayNightUseLocation"); if !newValue { d.removeObject(forKey: "lastLocation") } }
    }
    static var dayStartMinute: Int { get { int("dayStartMinute", 7 * 60) } set { d.set(newValue, forKey: "dayStartMinute") } }
    static var nightStartMinute: Int { get { int("nightStartMinute", 19 * 60) } set { d.set(newValue, forKey: "nightStartMinute") } }
    /// Last location fix, rounded to ~1 km, so Auto keeps working offline and after relaunch.
    static var lastLocation: (Double, Double)? {
        get { guard let a = d.array(forKey: "lastLocation") as? [Double], a.count == 2 else { return nil }; return (a[0], a[1]) }
        set { d.set(newValue.map { [($0.0 * 100).rounded() / 100, ($0.1 * 100).rounded() / 100] }, forKey: "lastLocation") }
    }
}

// MARK: - Keychain (API keys typed by the user into Settings)

/// Never used in a headless development run: a different build of Lucid reading the login Keychain can make macOS
/// ask for access, and nobody may be there to answer.
enum Keychain {
    static let service = "com.jedbrn.lucid"
    static func get(_ k: KeyName) -> String? {
        guard !DevMode.headless else { return nil }
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                  kSecAttrAccount: k.rawValue, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        let s = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (s?.isEmpty ?? true) ? nil : s
    }
    static func set(_ k: KeyName, _ v: String) {
        guard !DevMode.headless else { return }
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: k.rawValue]
        SecItemDelete(base as CFDictionary)
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var add = base; add[kSecValueData] = Data(t.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

extension UserDefaults {
    /// Key-value observable, so the status file starts and stops with `defaults write com.jedbrn.lucid writeStatus`.
    @objc dynamic var writeStatus: Bool { bool(forKey: "writeStatus") }
}
