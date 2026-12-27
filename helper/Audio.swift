import AppKit
import AVFoundation
import Accelerate
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

// MARK: - Beat detection

/// One detected beat, as sent to HA.
struct Beat {
    var strength: Double   // 0-1, relative to the song's recent strongest hits
    var level: Double      // dBFS
    var hue: Double        // 0-360: the colour for this beat (follows the sound, steps on each beat)
    var bpm: Double        // estimated tempo, 0 while unknown
    var accent: Bool       // a markedly strong beat
    var payload: [String: Any] {
        ["strength": (strength * 100).rounded() / 100, "level": level.rounded(), "hue": Int(hue.rounded()) % 360,
         "bpm": bpm.rounded(), "accent": accent]
    }
}

/// Bass-band spectral flux with an adaptive threshold, gated by an estimated tempo so flashes land
/// on the beat grid. Works on log energy, so it doesn't depend on the playback volume.
final class BeatDetector {
    private let fftSize = 2048
    private let hop = 512
    private let sampleRate: Double
    private let frameRate: Double
    private let config: Config
    private let dft: vDSP_DFT_Setup
    private var zeros: [Float]
    private var outRe: [Float]
    private var outIm: [Float]
    private let window: [Float]
    private let bassBins: ClosedRange<Int>
    private let toneBins: ClosedRange<Int>
    private let binHz: Double
    private var samples: [Float] = []
    private var prevBass: Float = -120
    private var fluxHistory: [Float] = []          // ~1.5 s, for the threshold
    private let historyLength: Int
    private var envelope: [Float] = []             // ~6 s of onset strength, for the tempo
    private let envelopeLength: Int
    private var framesSinceTempo = 0
    private var period: Double = 0                 // seconds per beat, 0 = unknown (no steady beat)
    private var weakEstimates = 0                  // tempo estimates in a row without a clear beat
    private var bassHistory: [Float] = []          // ~3 s of bass level, for the noise floor
    private let bassHistoryLength: Int
    private(set) var confidence: Float = 0         // how periodic the last few seconds were (0-1)
    private(set) var confidenceSum: Float = 0
    private(set) var confidenceCount = 0
    private(set) var rejectedNoise = 0             // onsets dropped as noise since the last report
    private var pendingPeriod: Double = 0
    private var fluxPeak: Float = 1
    private var beatFlux: Float = 0                // typical flux of recent beats, for accents
    private var tone: Double = 0.4                 // 0 = bass-heavy, 1 = bright
    private var hueOffset: Double = 0
    private var clock: Double = 0                  // audio time in seconds, from the sample count
    private var lastBeat: Double = -10
    private(set) var beatsSinceReport = 0
    private(set) var levelSum: Double = 0
    private(set) var frames = 0
    var bpm: Double { period > 0 ? 60 / period : 0 }
    var onBeat: ((Beat) -> Void)?

    init(sampleRate: Double, config: Config) throws {
        self.sampleRate = sampleRate
        self.config = config
        frameRate = sampleRate / Double(hop)
        guard let setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD) else {
            throw NSError(domain: "music-sync", code: 1, userInfo: [NSLocalizedDescriptionKey: "DFT setup failed"])
        }
        dft = setup
        zeros = [Float](repeating: 0, count: fftSize)
        outRe = zeros
        outIm = zeros
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: fftSize, isHalfWindow: false)
        binHz = sampleRate / Double(fftSize)
        bassBins = max(1, Int(40 / binHz))...max(2, Int(160 / binHz))
        toneBins = max(1, Int(100 / binHz))...min(fftSize / 2 - 1, Int(6000 / binHz))
        historyLength = Int(1.5 * frameRate)
        envelopeLength = Int(6 * frameRate)
        bassHistoryLength = Int(3 * frameRate)
    }

    deinit { vDSP_DFT_DestroySetup(dft) }

    func resetReport() { beatsSinceReport = 0; levelSum = 0; frames = 0; confidenceSum = 0; confidenceCount = 0; rejectedNoise = 0 }
    var averageConfidence: Float { confidenceCount > 0 ? confidenceSum / Float(confidenceCount) : 0 }

    /// How far (dB) a hit must rise above the bass noise floor with a steady beat (a bass line fills
    /// the gaps between kicks). Without one it's `lone_hit_db`; the tempo locks only when the onsets
    /// are at least `beat_clarity` periodic, which noise, speech and a fan don't reach.
    static let minContrast: Float = 2

    /// Live readings for the Settings meter, read from the main thread.
    struct Reading { var level: Double = -120; var clarity: Double = 0; var bpm: Double = 0; var beats = 0; var noise = 0
                     var peakContrast: Double = 0 }   // biggest onset above the noise floor since resetPeak()
    private let readingLock = NSLock()
    private var _reading = Reading()
    var reading: Reading { readingLock.lock(); defer { readingLock.unlock() }; return _reading }
    private var totalBeats = 0, totalNoise = 0
    private var meterLevel: Double = -120
    private var peakContrast: Float = 0
    private var peakResetRequested = false
    func resetPeak() { readingLock.lock(); peakResetRequested = true; readingLock.unlock() }

    func process(_ input: UnsafePointer<Float>, count: Int) {
        samples.append(contentsOf: UnsafeBufferPointer(start: input, count: count))
        while samples.count >= fftSize {
            analyse(Array(samples[0..<fftSize]))
            samples.removeFirst(hop)
        }
    }

    private func analyse(_ frame: [Float]) {
        let rms = vDSP.rootMeanSquare(frame)
        let levelDb = Double(20 * log10(max(rms, 1e-9)))
        clock += 1 / frameRate
        meterLevel = levelDb > meterLevel ? levelDb : meterLevel + 0.15 * (levelDb - meterLevel)   // fast up, slow down
        defer {
            readingLock.lock()
            if peakResetRequested { peakContrast = 0; peakResetRequested = false }
            _reading = Reading(level: meterLevel, clarity: Double(confidence), bpm: bpm, beats: totalBeats, noise: totalNoise,
                               peakContrast: Double(peakContrast))
            readingLock.unlock()
        }
        levelSum += levelDb; frames += 1

        let windowed = vDSP.multiply(frame, window)
        vDSP_DFT_Execute(dft, windowed, zeros, &outRe, &outIm)
        var energy: Float = 0
        for k in bassBins { energy += outRe[k] * outRe[k] + outIm[k] * outIm[k] }
        let bass = 10 * log10(max(energy, 1e-12))

        // Spectral centroid (100 Hz - 6 kHz) on a log scale -> tone 0...1, smoothed over ~1 s.
        var wsum = 0.0, msum = 0.0
        for k in toneBins {
            let m = Double((outRe[k] * outRe[k] + outIm[k] * outIm[k]).squareRoot())
            wsum += m * Double(k) * binHz; msum += m
        }
        if msum > 0, levelDb > config.min_level_db {
            let centroid = wsum / msum
            let t = min(1, max(0, log2(max(centroid, 100) / 150) / log2(6000 / 150)))
            tone += 0.01 * (t - tone)
        }

        let flux = max(0, bass - prevBass)
        prevBass = bass
        bassHistory.append(bass)
        if bassHistory.count > bassHistoryLength { bassHistory.removeFirst() }
        fluxPeak = max(flux, fluxPeak * 0.997, 1)   // decays over ~5 s

        fluxHistory.append(flux)
        if fluxHistory.count > historyLength { fluxHistory.removeFirst() }
        envelope.append(flux)
        if envelope.count > envelopeLength { envelope.removeFirst() }
        framesSinceTempo += 1
        if framesSinceTempo >= Int(frameRate), envelope.count >= envelopeLength / 2 {
            framesSinceTempo = 0
            estimateTempo()
        }
        guard fluxHistory.count >= historyLength / 2 else { return }

        let mean = vDSP.mean(fluxHistory)
        let variance = vDSP.mean(vDSP.multiply(vDSP.add(-mean, fluxHistory), vDSP.add(-mean, fluxHistory)))
        let threshold = mean + Float(config.sensitivity) * variance.squareRoot()

        let since = clock - lastBeat
        guard flux > threshold, flux > 1.0, levelDb > config.min_level_db, since >= config.min_interval else { return }
        // Noise gate: compare with the quiet moments of the last 3 s (the 20th percentile of the bass
        // level). Steady noise (a fan, traffic, a TV in standby) flickers but never rises far above
        // it; a kick drum does. Without a steady beat, only a really big hit counts.
        let floor = bassHistory.sorted()[bassHistory.count / 5]
        let contrast = bass - floor
        peakContrast = max(peakContrast, contrast)
        guard contrast >= (period > 0 ? Self.minContrast : Float(config.lone_hit_db)) else {
            rejectedNoise += 1; totalNoise += 1
            return
        }
        let strength = Double(min(1, flux / fluxPeak))
        // An accent stands out from the song's typical beat (equal kicks are never accents).
        let accent = beatFlux > 0 && flux > 1.4 * beatFlux
        // On the grid: once a tempo is known, only take onsets about a whole number of beats after
        // the last one (skips off-beats, syncopation, hi-hats leaking into the bass band) unless
        // they're accents.
        // After a gap of more than 4 beats there's no grid to stay on: the next good hit starts one.
        if period > 0, !accent, since < 4 * period {
            let beats = since / period
            if beats < 0.8 || abs(beats - beats.rounded()) > 0.2 { return }
        }

        lastBeat = clock
        beatsSinceReport += 1; totalBeats += 1
        beatFlux = beatFlux == 0 ? flux : beatFlux + 0.15 * (flux - beatFlux)
        // Colour: a family set by the sound (warm for bass-heavy, cool for bright) that drifts a few
        // degrees on every beat and jumps on accents, kept within ±50° of the family. Brightness
        // carries the beat; colour changes are slower so they don't look random.
        hueOffset += 5 + 8 * strength + (accent ? 35 : 0)
        hueOffset = hueOffset.truncatingRemainder(dividingBy: 200)
        let swing = hueOffset < 100 ? hueOffset : 200 - hueOffset   // 0...100, back and forth
        let family = tone * 260                                       // red -> violet-blue
        var hue = (family + swing - 50).truncatingRemainder(dividingBy: 360)
        if hue < 0 { hue += 360 }
        onBeat?(Beat(strength: strength, level: levelDb, hue: hue, bpm: bpm, accent: accent))
    }

    /// Autocorrelation of the onset envelope over 70-180 BPM, weighted towards ~120 BPM. A new
    /// tempo is only adopted when two estimates in a row agree, so it doesn't jump around.
    private func estimateTempo() {
        let n = envelope.count
        let m = vDSP.mean(envelope)
        let x = vDSP.add(-m, envelope)
        let e0 = vDSP.dot(x, x)
        guard e0 > 0 else { return }
        let minLag = Int(frameRate * 60 / 180), maxLag = min(n / 2, Int(frameRate * 60 / 70))
        guard maxLag > minLag + 2 else { return }
        var best = 0, bestScore: Float = 0
        var ac = [Float](repeating: 0, count: maxLag + 2)
        for lag in minLag...(maxLag + 1) {
            var sum: Float = 0
            x.withUnsafeBufferPointer { p in vDSP_dotpr(p.baseAddress!, 1, p.baseAddress! + lag, 1, &sum, vDSP_Length(n - lag)) }
            ac[lag] = sum
            guard lag <= maxLag else { continue }
            let bpmHere = 60 * frameRate / Double(lag)
            let w = Float(exp(-pow(log2(bpmHere / 120), 2) / (2 * 0.6 * 0.6)))
            if sum * w > bestScore { bestScore = sum * w; best = lag }
        }
        confidence = best > minLag ? max(0, ac[best] / e0) : 0
        confidenceSum += confidence; confidenceCount += 1
        // Lose the tempo after ~3 s without a clear beat, so the lights stop when the music does.
        guard best > minLag, confidence >= Float(config.beat_clarity) else {
            weakEstimates += 1
            if weakEstimates >= 3 { period = 0; pendingPeriod = 0 }
            return
        }
        weakEstimates = 0
        // Parabolic refinement of the peak.
        let a = ac[best - 1], b = ac[best], c = ac[best + 1]
        let shift = (a - 2 * b + c) != 0 ? Double(0.5 * (a - c) / (a - 2 * b + c)) : 0
        let candidate = (Double(best) + max(-0.5, min(0.5, shift))) / frameRate
        if period > 0, abs(candidate - period) / period < 0.08 {
            period += 0.3 * (candidate - period)
        } else if pendingPeriod > 0, abs(candidate - pendingPeriod) / pendingPeriod < 0.08 {
            period = candidate; pendingPeriod = 0
        } else {
            pendingPeriod = candidate
        }
    }
}

// MARK: - Microphone

final class Microphone {
    private let engine = AVAudioEngine()
    private let config: Config
    private var detector: BeatDetector?
    private(set) var running = false
    private var wanted = false        // sync wants beats
    private var monitors = 0          // the Settings meter / calibration only want readings
    var onBeat: ((Beat) -> Void)?
    var reading: BeatDetector.Reading? { detector?.reading }
    func resetPeak() { detector?.resetPeak() }
    private var reportTimer: Timer?

    init(config: Config) {
        self.config = config
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            log("audio configuration changed, restarting input")
            self.stopEngine(); self.startEngine()
        }
    }

    /// Sync on: listen and send beats.
    func start() { wanted = true; startEngine() }
    /// Sync off: stop sending beats; keep listening while the Settings meter is open.
    func stop() { wanted = false; if monitors == 0 { stopEngine() } }
    func startMonitoring() { monitors += 1; startEngine() }
    func stopMonitoring() { monitors = max(0, monitors - 1); if monitors == 0 && !wanted { stopEngine() } }

    private func startEngine() {
        guard !running else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            log("asking for microphone permission (approve the prompt on this Mac's screen)")
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                log(granted ? "microphone permission granted" : "microphone permission denied")
                if granted { DispatchQueue.main.async { self.startEngine() } }
            }
            return
        default:
            log("microphone permission denied: allow music-sync in System Settings > Privacy & Security > Microphone")
            return
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { log("no audio input available"); return }
        do {
            let d = try BeatDetector(sampleRate: format.sampleRate, config: config)
            d.onBeat = { [weak self] beat in
                guard let self else { return }
                DispatchQueue.main.async { if self.wanted { self.onBeat?(beat) } }
            }
            detector = d
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                guard let ch = buffer.floatChannelData?[0] else { return }
                d.process(ch, count: Int(buffer.frameLength))
            }
            engine.prepare()
            try engine.start()
            running = true
            log("listening (\(Int(format.sampleRate)) Hz)")
            reportTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                guard d.frames > 0 else { return }
                log(String(format: "last minute: %d beats, average level %.0f dBFS, tempo %.0f BPM, beat clarity %.2f, %d noise onsets ignored", d.beatsSinceReport, d.levelSum / Double(d.frames), d.bpm, d.averageConfidence, d.rejectedNoise))
                d.resetReport()
            }
        } catch {
            log("could not start audio: \(error)")
            engine.inputNode.removeTap(onBus: 0)
        }
    }

    private func stopEngine() {
        guard running else { return }
        reportTimer?.invalidate(); reportTimer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        detector = nil
        log("stopped listening")
    }
}

