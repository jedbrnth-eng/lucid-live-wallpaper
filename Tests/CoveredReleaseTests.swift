// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// A display covered for a long time (a full-screen app or game on it) lets its paused video player go, so the
// decoded frames it held (176 MB for a 4K 30 fps clip, 483 MB for a 4K 240 fps Aerial, measured) are freed. Its
// window stays, showing the exact frame it stopped on, and the video carries on from there when uncovered.
import Foundation

func registerCoveredReleaseTests() {
    let t0 = Date(timeIntervalSince1970: 2_000_000)
    test("Covered release: due the release delay after the display was covered") {
        let covered = ["left": t0, "right": t0.addingTimeInterval(120)]
        expectEqual(IdleRelease.coveredDue(coveredSince: covered, now: t0.addingTimeInterval(299), afterMinutes: 5), [])
        expectEqual(IdleRelease.coveredDue(coveredSince: covered, now: t0.addingTimeInterval(300), afterMinutes: 5), ["left"])
        expectEqual(IdleRelease.coveredDue(coveredSince: covered, now: t0.addingTimeInterval(420), afterMinutes: 5), ["left", "right"])
    }
    test("Covered release: 'never' (0 minutes) keeps every player, and a clock moved back releases nothing") {
        expectEqual(IdleRelease.coveredDue(coveredSince: ["a": t0], now: t0.addingTimeInterval(99_999), afterMinutes: 0), [])
        expectEqual(IdleRelease.coveredDue(coveredSince: ["a": t0], now: t0.addingTimeInterval(-600), afterMinutes: 5), [])
    }
    test("Covered release: one wake-up at the earliest deadline, global pause or covered display") {
        let p = t0.addingTimeInterval(200)
        expectEqual(IdleRelease.nextDeadline(pausedSince: nil, coveredSince: [], afterMinutes: 5), nil, "nothing paused: no timer")
        expectEqual(IdleRelease.nextDeadline(pausedSince: p, coveredSince: [], afterMinutes: 5), p.addingTimeInterval(300))
        expectEqual(IdleRelease.nextDeadline(pausedSince: p, coveredSince: [t0], afterMinutes: 5), t0.addingTimeInterval(300), "the covered display is due first")
        expectEqual(IdleRelease.nextDeadline(pausedSince: nil, coveredSince: [p, t0], afterMinutes: 5), t0.addingTimeInterval(300))
        expectEqual(IdleRelease.nextDeadline(pausedSince: p, coveredSince: [t0], afterMinutes: 0), nil, "0 = never: no timer")
    }
}
