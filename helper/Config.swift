import AppKit
import AVFoundation
import Accelerate
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

func log(_ message: String) {
    let ts = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
    print("\(ts) \(message)")
}

struct Config: Codable {
    var ha_url: String              // ws://<ha>:8123/api/websocket
    var token: String
    var active_entity: String = "binary_sensor.music_sync_active"
    var event_type: String = "music_sync_beat"
    var min_interval: Double = 0.25 // seconds between beats sent to HA
    var sensitivity: Double = 1.5   // standard deviations above the recent mean
    var min_level_db: Double = -55  // ignore audio quieter than this (dBFS)
    var beat_clarity: Double = 0.2  // how periodic the onsets must be before beats are sent (0-1)
    var lone_hit_db: Double = 14    // without a steady beat, a hit must rise this far above the noise floor
    var screen_entity: String = "binary_sensor.screen_sync_active"
    var mode_entity: String = "input_select.tv_lights_mode"
    var screen_event_type: String = "screen_sync_colors"
    var screen_fps: Double = 12     // most colour updates sent to HA per second
    var screen_min_change: Double = 6  // skip updates smaller than this (0-255 per channel)
    var screen_saturation: Double = 1.3 // >1 makes the bulbs' colours punchier than the picture
    var screen_brightness_gain: Double = 1.6
    var screen_smoothing: Double = 1.0  // share of the way to the new colour per update (1 = none: the bulbs glide)
    var app_roles: [String: String]?    // bundle id -> "music" / "screen" for the app in front (nil = the defaults)

    enum CodingKeys: String, CodingKey {
        case ha_url, token, active_entity, event_type, min_interval, sensitivity, min_level_db, beat_clarity, lone_hit_db
        case screen_entity, mode_entity, screen_event_type, screen_fps, screen_min_change, screen_saturation, screen_brightness_gain, screen_smoothing
        case app_roles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ha_url = try c.decode(String.self, forKey: .ha_url)
        token = try c.decode(String.self, forKey: .token)
        active_entity = try c.decodeIfPresent(String.self, forKey: .active_entity) ?? active_entity
        event_type = try c.decodeIfPresent(String.self, forKey: .event_type) ?? event_type
        min_interval = try c.decodeIfPresent(Double.self, forKey: .min_interval) ?? min_interval
        sensitivity = try c.decodeIfPresent(Double.self, forKey: .sensitivity) ?? sensitivity
        min_level_db = try c.decodeIfPresent(Double.self, forKey: .min_level_db) ?? min_level_db
        beat_clarity = try c.decodeIfPresent(Double.self, forKey: .beat_clarity) ?? beat_clarity
        lone_hit_db = try c.decodeIfPresent(Double.self, forKey: .lone_hit_db) ?? lone_hit_db
        screen_entity = try c.decodeIfPresent(String.self, forKey: .screen_entity) ?? screen_entity
        mode_entity = try c.decodeIfPresent(String.self, forKey: .mode_entity) ?? mode_entity
        screen_event_type = try c.decodeIfPresent(String.self, forKey: .screen_event_type) ?? screen_event_type
        screen_fps = try c.decodeIfPresent(Double.self, forKey: .screen_fps) ?? screen_fps
        screen_min_change = try c.decodeIfPresent(Double.self, forKey: .screen_min_change) ?? screen_min_change
        screen_saturation = try c.decodeIfPresent(Double.self, forKey: .screen_saturation) ?? screen_saturation
        screen_brightness_gain = try c.decodeIfPresent(Double.self, forKey: .screen_brightness_gain) ?? screen_brightness_gain
        screen_smoothing = try c.decodeIfPresent(Double.self, forKey: .screen_smoothing) ?? screen_smoothing
        app_roles = try c.decodeIfPresent([String: String].self, forKey: .app_roles)
    }
}

extension Config {
    /// An empty config for first run: the setup window fills it in.
    static var blank: Config {
        try! JSONDecoder().decode(Config.self, from: #"{"ha_url": "", "token": ""}"#.data(using: .utf8)!)
    }

    static func load(_ path: String) -> Config? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(Config.self, from: data)
    }

    /// Written atomically with mode 600, because it holds the HA token.
    func save(_ path: String) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(self)
        let tmp = path + ".tmp"
        FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600])
        _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: tmp))
    }

    var isConfigured: Bool { !ha_url.isEmpty && !token.isEmpty }

    /// ws(s)://host/api/websocket from whatever the user typed (http(s) base URL or a websocket URL).
    static func websocketURL(from base: String) -> String {
        var u = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if u.hasSuffix("/") { u.removeLast() }
        if u.hasPrefix("http://") { u = "ws://" + u.dropFirst(7) }
        else if u.hasPrefix("https://") { u = "wss://" + u.dropFirst(8) }
        else if !u.hasPrefix("ws://") && !u.hasPrefix("wss://") { u = "ws://" + u }
        if !u.hasSuffix("/api/websocket") { u += "/api/websocket" }
        return u
    }

    /// http(s)://host for links (token page) from the websocket URL.
    var httpBase: String {
        var u = ha_url
        if u.hasPrefix("ws://") { u = "http://" + u.dropFirst(5) } else if u.hasPrefix("wss://") { u = "https://" + u.dropFirst(6) }
        if u.hasSuffix("/api/websocket") { u.removeLast("/api/websocket".count) }
        return u
    }
}

