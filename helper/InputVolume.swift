import CoreAudio
import Foundation

/// The default input device's volume (the "Input volume" slider in System Settings > Sound), in dB.
enum InputVolume {
    private static func defaultInput() -> AudioDeviceID? {
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ element: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeInput, mElement: element)
    }

    /// Volume is on the main element on most devices, per channel on some (built-in mics included).
    private static func elements(_ dev: AudioDeviceID) -> [UInt32] {
        [kAudioObjectPropertyElementMain, 1, 2].filter { el in
            var a = address(kAudioDevicePropertyVolumeDecibels, el)
            var settable: DarwinBoolean = false
            return AudioObjectHasProperty(dev, &a) && AudioObjectIsPropertySettable(dev, &a, &settable) == noErr && settable.boolValue
        }
    }

    static var isAdjustable: Bool { defaultInput().map { !elements($0).isEmpty } ?? false }

    static var decibels: Double? {
        guard let dev = defaultInput(), let el = elements(dev).first else { return nil }
        var a = address(kAudioDevicePropertyVolumeDecibels, el)
        var v = Float32(0), size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr ? Double(v) : nil
    }

    static var range: ClosedRange<Double>? {
        guard let dev = defaultInput(), let el = elements(dev).first else { return nil }
        var a = address(kAudioDevicePropertyVolumeRangeDecibels, el)
        var r = AudioValueRange(), size = UInt32(MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &r) == noErr, r.mMaximum > r.mMinimum else { return nil }
        return r.mMinimum...r.mMaximum
    }

    /// Sets every adjustable channel; returns the volume actually applied.
    @discardableResult
    static func set(decibels target: Double) -> Double? {
        guard let dev = defaultInput(), let range else { return nil }
        var v = Float32(min(range.upperBound, max(range.lowerBound, target)))
        for el in elements(dev) {
            var a = address(kAudioDevicePropertyVolumeDecibels, el)
            AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
        }
        return decibels
    }
}
