// Copyright (c) 2026 Jed Brown
// SPDX-License-Identifier: GPL-3.0-only
// Part of Lucid: https://github.com/jedbrnth-eng/lucid-live-wallpaper
//
// Plays one clip into a layer that WallpaperAgent hosts from another process. AVPlayerLayer draws nothing inside
// a remote CAContext and plain CALayer.contents shows black there, so this feeds an AVSampleBufferDisplayLayer by
// hand: one AVAssetReader passing the compressed samples straight through (the layer decodes in hardware), with the
// timestamps shifted by one loop length each time the file ends, so the loop never needs a flush.
// Memory: one reader, no frame cache. On the desktop it holds one still frame and decodes nothing (Lucid's own
// window is on top there); it plays while the Mac is locked.
//
// The approach (sample-buffer layer in a remote context, PTS-offset looping, the DisplayImmediately still and
// _setDisallowsVideoLayerDisplayCompositing:) follows Phosphene's VideoRenderer — https://github.com/kageroumado/phosphene
// (commit 9ecb15285555326b25d76d1d54ee166b3d5b153c), MIT License, Copyright (c) 2026 kageroumado. Permission is
// hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
// (the "Software"), to deal in the Software without restriction, including without limitation the rights to use,
// copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to
// whom the Software is furnished to do so, subject to the following conditions: The above copyright notice and this
// permission notice shall be included in all copies or substantial portions of the Software. THE SOFTWARE IS PROVIDED
// "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
// MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
// HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE,
// ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
import AVFoundation
import CoreMedia
import QuartzCore
import ImageIO

final class LockRenderer {
    let layer = AVSampleBufferDisplayLayer()
    private let queue = DispatchQueue(label: "lucid.wallpaper.renderer", qos: .userInitiated)
    private var timebase: CMTimebase!
    private var asset: AVURLAsset?
    private var track: AVAssetTrack?
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var offset = CMTime.zero
    private var lastEnd = CMTime.zero
    private var loopStartEnd = CMTime.zero
    private var playing = false
    private var stopped = false
    private var releaseWork: DispatchWorkItem?
    // Counters for the log and the off-screen renderer test.
    private(set) var framesEnqueued = 0
    private(set) var loops = 0
    var status: String { "frames=\(framesEnqueued) loops=\(loops) playing=\(playing) layerStatus=\(layer.status.rawValue) error=\(layer.error?.localizedDescription ?? "none")" }

    init(frame: CGRect, scale: CGFloat, fill: Bool) {
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        timebase = tb
        CMTimebaseSetTime(timebase, time: .zero)
        CMTimebaseSetRate(timebase, rate: 0)
        layer.controlTimebase = timebase
        layer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        layer.frame = frame
        layer.contentsScale = scale
        layer.isOpaque = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        // Private BOOL setter Apple's own wallpaper extensions use; avoids an opaque black layer before the first frame.
        let sel = NSSelectorFromString("_setDisallowsVideoLayerDisplayCompositing:")
        if layer.responds(to: sel), let imp = class_getMethodImplementation(type(of: layer), sel) {
            typealias Fn = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
            unsafeBitCast(imp, to: Fn.self)(layer, sel, ObjCBool(true))
        }
    }

    // MARK: Source

    /// Show `h` (synchronously seeds its first frame, so the reply to WallpaperAgent can follow at once).
    func load(_ h: LockScreenHandoff?) {
        queue.sync {
            self.closeReader()
            self.asset = nil; self.track = nil
            self.layer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
            self.offset = .zero; self.lastEnd = .zero
            CMTimebaseSetTime(self.timebase, time: .zero)
            guard let h else { extLog("renderer: nothing set in Lucid yet"); return }
            switch h.kind {
            case .image:
                self.showImage(at: h.path)
            case .video:
                let a = AVURLAsset(url: URL(fileURLWithPath: h.path))
                guard let t = Self.firstVideoTrack(a) else {
                    extLog("renderer: no readable video track in \(h.path) (sandbox or format); showing poster")
                    if let p = h.poster { self.showImage(at: p) }
                    return
                }
                self.asset = a; self.track = t
                self.seedFirstFrame()
                extLog("renderer: loaded \(URL(fileURLWithPath: h.path).lastPathComponent)")
                if self.playing { self.startFeeding() } else { self.scheduleRelease() }
            }
        }
    }

    /// Play (locked) or hold the current frame (desktop). Holding releases the reader after 20 s.
    func setPlaying(_ on: Bool) {
        queue.async {
            guard !self.stopped, on != self.playing else { return }
            self.playing = on
            if on {
                self.releaseWork?.cancel(); self.releaseWork = nil
                guard self.asset != nil else { return }
                if self.reader == nil {
                    // Continue the timeline where the last frame ended: no flush, no black frame.
                    CMTimebaseSetTime(self.timebase, time: self.lastEnd)
                    self.offset = self.lastEnd
                }
                CMTimebaseSetRate(self.timebase, rate: 1)
                self.startFeeding()
                extLog("renderer: play")
            } else {
                CMTimebaseSetRate(self.timebase, rate: 0)
                self.layer.sampleBufferRenderer.stopRequestingMediaData()
                self.scheduleRelease()
                extLog("renderer: hold")
            }
        }
    }

    /// While holding, the open reader is closed after 20 s (a quick unlock-lock keeps it, a long desktop session frees it).
    private func scheduleRelease() {
        releaseWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.playing, self.reader != nil else { return }
            self.closeReader(); extLog("renderer: held 20 s, reader released")
        }
        releaseWork = w
        queue.asyncAfter(deadline: .now() + 20, execute: w)
    }

    func stop() {
        queue.sync {
            stopped = true; playing = false
            releaseWork?.cancel()
            layer.sampleBufferRenderer.stopRequestingMediaData()
            closeReader()
            CMTimebaseSetRate(timebase, rate: 0)
        }
    }

    // MARK: Feeding

    private func openReader() -> Bool {
        guard let asset, let track, let r = try? AVAssetReader(asset: asset) else { return false }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: nil)   // compressed passthrough: the layer decodes
        o.alwaysCopiesSampleData = false
        guard r.canAdd(o) else { return false }
        r.add(o)
        guard r.startReading() else { extLog("renderer: reader failed: \(r.error?.localizedDescription ?? "?")"); return false }
        reader = r; output = o
        return true
    }
    private func closeReader() { reader?.cancelReading(); reader = nil; output = nil }

    private func seedFirstFrame() {
        guard openReader(), let s = output?.copyNextSampleBuffer() else { return }
        Self.markDisplayImmediately(s)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.sampleBufferRenderer.enqueue(s)
        CATransaction.commit(); CATransaction.flush()
        framesEnqueued += 1
        note(end: s)
        loopStartEnd = .zero
    }

    private func startFeeding() {
        if reader == nil, !openReader() { return }
        let r = layer.sampleBufferRenderer
        r.requestMediaDataWhenReady(on: queue) { [weak self] in self?.feed() }
    }

    private func feed() {
        guard playing, !stopped else { layer.sampleBufferRenderer.stopRequestingMediaData(); return }
        let r = layer.sampleBufferRenderer
        if r.status == .failed {
            extLog("renderer: decoder failed (\(r.error?.localizedDescription ?? "?")), restarting")
            r.stopRequestingMediaData(); r.flush()
            closeReader(); offset = .zero; lastEnd = .zero; CMTimebaseSetTime(timebase, time: .zero)
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.startFeeding() }
            return
        }
        if r.requiresFlushToResumeDecoding { r.flush() }
        while r.isReadyForMoreMediaData {
            guard let o = output else { return }
            guard let s = o.copyNextSampleBuffer() else {
                // End of file: next loop starts where this one ended.
                closeReader()
                offset = lastEnd
                loops += 1
                guard openReader() else { r.stopRequestingMediaData(); return }
                continue
            }
            guard let shifted = Self.shift(s, by: offset) else { continue }
            r.enqueue(shifted)
            framesEnqueued += 1
            note(end: shifted)
        }
    }

    private func note(end s: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(s)
        guard pts.isValid else { return }
        let d = CMSampleBufferGetDuration(s)
        let e = pts + (d.isValid && d > .zero ? d : CMTime(value: 1, timescale: 60))
        if e > lastEnd { lastEnd = e }
    }

    // MARK: Stills (images, posters)

    private func showImage(at path: String) {
        guard let img = Self.image(at: path), let s = Self.sampleBuffer(from: img) else { extLog("renderer: can't read image \(path)"); return }
        Self.markDisplayImmediately(s)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.sampleBufferRenderer.enqueue(s)
        CATransaction.commit(); CATransaction.flush()
        framesEnqueued += 1
    }

    static func image(at path: String, maxSide: Int = 3840) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: maxSide,
                                                            kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
    }

    /// An IOSurface-backed BGRA sample buffer (the only kind of still that composites in a remote context).
    static func sampleBuffer(from img: CGImage) -> CMSampleBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, img.width, img.height, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess, let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: img.width, height: img.height, bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        ctx?.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        CVPixelBufferUnlockBaseAddress(pb, [])
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fmt) == noErr, let fmt else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb)
        return sb
    }

    // MARK: Helpers

    static func firstVideoTrack(_ a: AVURLAsset) -> AVAssetTrack? {
        let sem = DispatchSemaphore(value: 0)
        var t: AVAssetTrack?
        a.loadTracks(withMediaType: .video) { tracks, _ in t = tracks?.first; sem.signal() }
        _ = sem.wait(timeout: .now() + 5)
        return t
    }

    static func markDisplayImmediately(_ s: CMSampleBuffer) {
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true) else { return }
        for i in 0..<CFArrayGetCount(arr) {
            let d = unsafeBitCast(CFArrayGetValueAtIndex(arr, i), to: CFMutableDictionary.self)
            CFDictionarySetValue(d, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
    }

    /// Same sample data, timestamps shifted by `by` (a cheap copy: only the timing differs).
    static func shift(_ s: CMSampleBuffer, by: CMTime) -> CMSampleBuffer? {
        if by == .zero { return s }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(s, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return s }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(s, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in 0..<timing.count {
            if timing[i].presentationTimeStamp.isValid { timing[i].presentationTimeStamp = timing[i].presentationTimeStamp + by }
            if timing[i].decodeTimeStamp.isValid { timing[i].decodeTimeStamp = timing[i].decodeTimeStamp + by }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: s, sampleTimingEntryCount: count, sampleTimingArray: &timing, sampleBufferOut: &out)
        return out
    }
}
