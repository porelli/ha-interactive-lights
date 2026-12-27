import AppKit
import AVFoundation
import Accelerate
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

// MARK: - Screen colours

/// One zone's colour as sent to HA: full-chroma RGB plus a separate brightness, which is how
/// light.turn_on wants it.
struct ZoneColor {
    var r: Double, g: Double, b: Double, brightness: Double
    func distance(_ o: ZoneColor) -> Double {
        max(abs(r - o.r), abs(g - o.g), abs(b - o.b), abs(brightness - o.brightness))
    }
    /// rgb + brightness (0-255) for light.turn_on, and h (0-360) / s / v (0-1000) for the Tuya bulbs'
    /// music channel, which switches colour instantly instead of fading.
    var payload: [String: Any] {
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        var h = 0.0
        if d > 0 {
            if mx == r { h = ((g - b) / d).truncatingRemainder(dividingBy: 6) }
            else if mx == g { h = (b - r) / d + 2 }
            else { h = (r - g) / d + 4 }
            h *= 60; if h < 0 { h += 360 }
        }
        let sat = mx > 0 ? d / mx : 0
        return ["rgb": [Int(r.rounded()), Int(g.rounded()), Int(b.rounded())], "brightness": Int(brightness.rounded()),
                "h": Int(h.rounded()) % 360, "s": Int((sat * 1000).rounded()), "v": max(10, Int((brightness / 255 * 1000).rounded()))]
    }
}

/// Samples the main display at low resolution and averages the colour of each edge zone.
final class ScreenSampler: NSObject, SCStreamOutput, SCStreamDelegate {
    private let config: Config
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "music-sync.screen")
    private var latest: [String: ZoneColor] = [:]   // newest frame, unsmoothed
    private var smoothed: [String: ZoneColor] = [:]
    private var timer: DispatchSourceTimer?
    private var lastSent: [String: ZoneColor] = [:]
    private var lastSendTime = Date.distantPast
    private(set) var running = false
    private var starting = false
    private var askedPermission = false
    private var loggedFailure = false
    var onColors: (([String: ZoneColor]) -> Void)?

    init(config: Config) { self.config = config }

    func start() {
        guard !running, !starting else { return }
        if !CGPreflightScreenCaptureAccess() && !askedPermission {
            askedPermission = true
            log("asking for screen recording permission (approve the prompt on this Mac's screen)")
            CGRequestScreenCaptureAccess()
        }
        starting = true
        Task {
            defer { DispatchQueue.main.async { self.starting = false } }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                    log("no display to sample"); return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.width = 64
                cfg.height = 36
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(30, config.screen_fps * 2))))
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = false
                cfg.queueDepth = 3
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try await s.startCapture()
                DispatchQueue.main.async {
                    self.stream = s
                    self.running = true
                    self.queue.async {
                        self.latest = [:]; self.smoothed = [:]; self.lastSent = [:]; self.lastSendTime = .distantPast
                        let t = DispatchSource.makeTimerSource(queue: self.queue)
                        t.schedule(deadline: .now(), repeating: 1 / max(0.5, min(10, self.config.screen_fps)))
                        t.setEventHandler { [weak self] in self?.tick() }
                        t.resume()
                        self.timer?.cancel()
                        self.timer = t
                    }
                    self.loggedFailure = false
                    log("sampling the screen (\(display.width)x\(display.height))")
                }
            } catch {
                // Usually missing permission: keep retrying quietly while HA wants screen mode, so an
                // approval takes effect without restarting the helper.
                if !self.loggedFailure { log("could not start screen capture (will keep retrying): \(error.localizedDescription)") }
                self.loggedFailure = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if self.wanted && !self.running { self.start() } }
            }
        }
    }

    func stop() {
        guard running, let s = stream else { return }
        running = false
        stream = nil
        queue.async { self.timer?.cancel(); self.timer = nil }
        s.stopCapture { _ in }
        log("stopped sampling the screen")
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("screen capture stopped: \(error.localizedDescription)")
        DispatchQueue.main.async {
            self.running = false
            self.stream = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if self.wanted { self.start() } }
        }
    }

    /// Set by main: whether HA currently wants screen mode (so a crashed stream is restarted).
    var wanted = false

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let pb = sampleBuffer.imageBuffer else { return }
        // Frames with no change come through without an image or with a non-complete status.
        if let att = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = att.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status != .complete {
            return
        }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let px = base.assumingMemoryBound(to: UInt8.self)

        let zones: [(String, (Int, Int) -> Bool)] = [
            ("left", { x, _ in x < w / 4 }),
            ("right", { x, _ in x >= w - w / 4 }),
            ("top", { _, y in y < h / 4 }),
            ("all", { _, _ in true }),
        ]
        var result: [String: ZoneColor] = [:]
        for (name, inside) in zones {
            var sr = 0.0, sg = 0.0, sb = 0.0, colored = 0.0, lum = 0.0, count = 0.0
            for y in 0..<h {
                for x in 0..<w where inside(x, y) {
                    let p = px + y * row + x * 4
                    let b = Double(p[0]), g = Double(p[1]), r = Double(p[2])
                    lum += 0.2126 * r + 0.7152 * g + 0.0722 * b
                    count += 1
                    if max(r, g, b) > 16 { sr += r; sg += g; sb += b; colored += 1 }  // ignore black bars
                }
            }
            guard count > 0 else { continue }
            result[name] = shape(r: colored > 0 ? sr / colored : 255, g: colored > 0 ? sg / colored : 255,
                                 b: colored > 0 ? sb / colored : 255, luminance: lum / count)
        }

        latest = result
    }

    /// Runs screen_fps times a second, independent of frames: macOS only delivers a frame when the
    /// picture changes, so anything done per frame would stall on a static picture.
    private func tick() {
        guard !latest.isEmpty else { return }
        let a = min(1, max(0.05, config.screen_smoothing))
        for (k, v) in latest {
            if let old = smoothed[k] {
                smoothed[k] = ZoneColor(r: old.r + a * (v.r - old.r), g: old.g + a * (v.g - old.g),
                                        b: old.b + a * (v.b - old.b), brightness: old.brightness + a * (v.brightness - old.brightness))
            } else { smoothed[k] = v }
        }
        let now = Date()
        let changed = smoothed.contains { k, v in lastSent[k].map { v.distance($0) >= config.screen_min_change } ?? true }
        guard changed || now.timeIntervalSince(lastSendTime) > 10 else { return }
        lastSendTime = now
        lastSent = smoothed
        let snapshot = smoothed
        DispatchQueue.main.async { self.onColors?(snapshot) }
    }

    /// Average picture colour -> full-chroma bulb colour, with extra saturation, plus a brightness
    /// from the zone's luminance.
    private func shape(r: Double, g: Double, b: Double, luminance: Double) -> ZoneColor {
        let mx = max(r, g, b), mn = min(r, g, b)
        var hue = 0.0
        let delta = mx - mn
        if delta > 0 {
            if mx == r { hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
            else if mx == g { hue = (b - r) / delta + 2 }
            else { hue = (r - g) / delta + 4 }
            hue *= 60; if hue < 0 { hue += 360 }
        }
        let sat = mx > 0 ? min(1, delta / mx * config.screen_saturation) : 0
        // HSV with V = 1 back to RGB.
        let c = sat, xh = c * (1 - abs((hue / 60).truncatingRemainder(dividingBy: 2) - 1)), m = 1 - c
        var (rr, gg, bb): (Double, Double, Double)
        switch hue {
        case ..<60: (rr, gg, bb) = (c, xh, 0)
        case ..<120: (rr, gg, bb) = (xh, c, 0)
        case ..<180: (rr, gg, bb) = (0, c, xh)
        case ..<240: (rr, gg, bb) = (0, xh, c)
        case ..<300: (rr, gg, bb) = (xh, 0, c)
        default: (rr, gg, bb) = (c, 0, xh)
        }
        let brightness = min(255, max(3, luminance * config.screen_brightness_gain))
        return ZoneColor(r: (rr + m) * 255, g: (gg + m) * 255, b: (bb + m) * 255, brightness: brightness)
    }
}

