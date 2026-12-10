// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper

// The looping video players behind the wallpaper windows. A video shown on several displays at the same speed is
// decoded once: every display's AVPlayerLayer shows the same player (bookkeeping in PlayerShare.swift).
// Same idea as the Aerial screen saver's mirrored mode (one player, a layer per screen).
import AVFoundation

@MainActor final class SharedPlayers {
    static let shared = SharedPlayers()
    private var share = PlayerShare()
    private var loops: [PlayerShareKey: (player: AVQueuePlayer, looper: AVPlayerLooper)] = [:]
    /// Seeks waiting for a new player's first item, by player.
    private var pendingSeeks: [PlayerShareKey: (id: Int, observation: NSKeyValueObservation)] = [:]
    private var seekCount = 0

    /// Players alive right now (status file and benchmark).
    var count: Int { loops.count }

    /// The looping, muted player for this file at this speed; made on first use. `holder` is one wallpaper window.
    func acquire(path: String, speed: Double, holder: String) -> AVQueuePlayer {
        let k = PlayerShareKey(path: path, speed: speed)
        share.acquire(k, holder: holder)
        if let l = loops[k] { return l.player }
        let p = AVQueuePlayer()
        p.isMuted = true
        p.preventsDisplaySleepDuringVideoPlayback = false
        p.automaticallyWaitsToMinimizeStalling = false
        let item = AVPlayerItem(url: URL(fileURLWithPath: path))
        item.preferredForwardBufferDuration = 2
        let looper = AVPlayerLooper(player: p, templateItem: item)
        p.defaultRate = Float(speed)
        loops[k] = (p, looper)
        return p
    }

    /// Whether this file's player at this speed is running for some display.
    func isRunning(path: String, speed: Double) -> Bool { share.shouldRun(PlayerShareKey(path: path, speed: speed)) }

    /// Moves this file's player at this speed to `time()` (a speed change cross-fades into the new player there).
    /// AVPlayerLooper fills a new player's queue a moment after it is made, and a seek before that is dropped
    /// (the video would start from 0), so this waits for the first item and reads `time()` only then.
    /// `done` runs once the player is there (not at all if the player goes first).
    func seek(path: String, speed: Double, to time: @escaping @MainActor () -> CMTime, done: (@MainActor () -> Void)? = nil) {
        let k = PlayerShareKey(path: path, speed: speed)
        guard let p = loops[k]?.player else { return }
        seekCount += 1
        let id = seekCount
        let observation = p.observe(\.currentItem, options: [.initial, .new]) { [weak self] p, _ in
            guard p.currentItem != nil else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.pendingSeeks[k]?.id == id else { return }
                    self.pendingSeeks[k] = nil
                    p.seek(to: time(), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                        if let done { DispatchQueue.main.async { MainActor.assumeIsolated { done() } } }
                    }
                }
            }
        }
        pendingSeeks[k] = (id, observation)
    }

    /// One window wants the video running or paused; the player runs while any of its windows wants it.
    func setRunning(_ run: Bool, path: String, speed: Double, holder: String) {
        let k = PlayerShareKey(path: path, speed: speed)
        guard let p = loops[k]?.player else { return }
        apply(share.setWantsRun(run, key: k, holder: holder), p, speed)
    }

    /// A window closed. The player stops with its last window; until then it keeps running for the others.
    func release(path: String, speed: Double, holder: String) {
        let k = PlayerShareKey(path: path, speed: speed)
        if share.release(k, holder: holder), let l = loops.removeValue(forKey: k) {
            pendingSeeks[k] = nil
            l.player.pause()
            l.looper.disableLooping()
            l.player.removeAllItems()
        } else if let p = loops[k]?.player {
            apply(share.shouldRun(k), p, speed)
        }
    }

    private func apply(_ run: Bool, _ p: AVQueuePlayer, _ speed: Double) {
        let r = Float(speed)
        if run { if p.rate != r { p.defaultRate = r; p.rate = r } } else if p.rate != 0 { p.pause() }
    }
}
