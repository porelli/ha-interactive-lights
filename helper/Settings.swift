import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import Network
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Discovery

/// Home Assistant instances on the local network, from their Bonjour adverts (_home-assistant._tcp).
final class HADiscovery: ObservableObject {
    struct Server: Identifiable, Hashable { let id: String; let name: String; let url: String }
    @Published var servers: [Server] = []
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_home-assistant._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var found: [Server] = []
            for r in results {
                guard case .service(let name, _, _, _) = r.endpoint else { continue }
                var txt: [String: String] = [:]
                if case .bonjour(let record) = r.metadata { txt = record.dictionary }
                let url = [txt["internal_url"], txt["base_url"]].compactMap { $0 }.first { !$0.isEmpty } ?? ""
                guard !url.isEmpty else { continue }
                found.append(Server(id: name + url, name: txt["location_name"] ?? name, url: url))
            }
            DispatchQueue.main.async { self?.servers = found.sorted { $0.name < $1.name } }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() { browser?.cancel(); browser = nil }
}

// MARK: - Model

enum ScreenPosition: String, CaseIterable, Identifiable {
    case none, left, right, top, all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "—"
        case .left: return "Left"
        case .right: return "Right"
        case .top: return "Top"
        case .all: return "Whole screen"
        }
    }
    var label: String? { self == .none ? nil : "screen_sync_\(rawValue)" }
}

/// What a media player starts in Auto mode: music sync (label `music_sync_source`) or screen sync
/// (label `screen_sync_source`).
enum PlayerRole: String, CaseIterable, Identifiable {
    case none, music, screen
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "—"
        case .music: return "Music"
        case .screen: return "Screen"
        }
    }
    var label: String? {
        switch self {
        case .none: return nil
        case .music: return SettingsModel.sourceLabel
        case .screen: return SettingsModel.screenSourceLabel
        }
    }
}

struct PlayerRow: Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String
    var role: PlayerRole
    let otherLabels: [String]
    let original: Set<String>
}

/// An app on this Mac and what it starts in Auto mode while it's in front.
struct AppRow: Identifiable, Hashable {
    let id: String          // bundle id
    let name: String
    var role: PlayerRole
}

/// An entity that can tell whether the TV is on (label `screen_sync_tv`).
struct TVChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let labels: [String]
}

/// Settings kept in Home Assistant helpers, so the automations can read them. The app creates
/// any that are missing when it saves.
enum HelperSetting {
    static let screenOffDelay = "input_number.tv_lights_screen_off_delay"
    static let musicOffDelay = "input_number.tv_lights_music_off_delay"
    static let autoPriority = "input_select.tv_lights_auto_priority"
    static let priorities = ["Screen first", "Music first"]
}

struct LightRow: Identifiable, Hashable {
    let id: String          // entity_id
    let name: String
    let area: String
    var music: Bool
    var position: ScreenPosition
    let otherLabels: [String]
    let original: Set<String>
}

final class SettingsModel: ObservableObject {
    static let musicLabel = "music_sync"
    static let sourceLabel = "music_sync_source"
    static let screenSourceLabel = "screen_sync_source"
    static let tvLabel = "screen_sync_tv"
    static let labelNames: [String: String] = [
        "music_sync": "Music sync", "music_sync_source": "Music sync source",
        "screen_sync_source": "Screen sync source", "screen_sync_tv": "Screen sync TV",
        "screen_sync_left": "Screen sync left", "screen_sync_right": "Screen sync right",
        "screen_sync_top": "Screen sync top", "screen_sync_all": "Screen sync all",
    ]

    let configPath: String
    let ha: HomeAssistant?
    let mic: Microphone?
    let discovery = HADiscovery()
    @Published var config: Config

    // Connection
    @Published var url: String
    @Published var token: String
    @Published var testStatus = ""
    // Live state of the app's own connection (not the Test button's).
    @Published var connected = false
    @Published var connectedVersion = ""
    @Published var connectionError = ""
    @Published var everConnected = false
    private var connectionObserver: NSObjectProtocol?
    @Published var testing = false

    // Lights
    @Published var lights: [LightRow] = []
    @Published var players: [PlayerRow] = []
    // Players tab: the TV and the settings kept in HA helpers
    @Published var tvChoices: [TVChoice] = []
    @Published var tvEntity = ""                    // "" = none: Screen mode always runs
    private var tvOriginal: [String] = []           // entities that had the TV label when loaded
    @Published var screenOffDelay = 60.0
    @Published var musicOffDelay = 3.0
    @Published var autoPriority = "Screen first"
    private var helpersLoaded: [String: String] = [:]   // entity_id -> state when loaded
    @Published var apps: [AppRow] = []              // apps on this Mac with a role, or running
    private var appsOriginal: [String: PlayerRole] = [:]
    @Published var lightsStatus = ""
    @Published var busy = false

    // Permissions
    @Published var micStatus = PermissionState.notAsked
    @Published var screenStatus = PermissionState.notAsked

    // Microphone meter and calibration (Tuning tab)
    enum CalibrationStep: Equatable { case idle, quiet, readyForMusic, music, done }
    @Published var meter = BeatDetector.Reading()
    @Published var beatFlash = false
    @Published var inputVolume: Double?
    @Published var calibration = CalibrationStep.idle
    @Published var calibrationProgress = 0.0
    @Published var calibrationResult = ""
    private var meterTimer: Timer?
    private var lastBeats = 0
    private var samples: [BeatDetector.Reading] = []
    private var quiet: (level: Double, clarity: Double, beats: Int, peak: Double)?
    static let quietSamples = 50, musicSamples = 120, musicSettle = 40   // at 10 a second

    init(configPath: String, config: Config, ha: HomeAssistant?, mic: Microphone? = nil) {
        self.configPath = configPath
        self.config = config
        self.ha = ha
        self.mic = mic
        url = config.ha_url.isEmpty ? "" : config.httpBase
        token = config.token
        refreshPermissions()
        refreshConnection()
        connectionObserver = NotificationCenter.default.addObserver(forName: HomeAssistant.connectionChanged, object: ha, queue: .main) { [weak self] _ in
            self?.refreshConnection()
            self?.testStatus = ""          // the live state is newer than any Test result
        }
    }

    // MARK: Connection

    /// A discovered server is only an advert on the network: never hand it the saved token. Picking a
    /// different server clears the token, so it's only sent where the user typed it in themselves.
    func use(_ server: HADiscovery.Server) {
        let current = config.ha_url.isEmpty ? "" : config.httpBase
        if normalized(server.url) != normalized(current) {
            token = ""
            testStatus = "Paste a token from \(server.url) to connect to it. Only use a server you recognise: the token is sent to it."
        }
        url = server.url
    }

    private func normalized(_ u: String) -> String {
        var s = u.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    func test() {
        testing = true
        testStatus = "Connecting…"
        let ws = Config.websocketURL(from: url), tok = token.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let r = await HomeAssistant.test(url: ws, token: tok)
            await MainActor.run {
                self.testing = false
                switch r {
                case .success(let v): self.testStatus = "Connected to Home Assistant \(v)"
                case .failure(let e): self.testStatus = "Failed: \(e.localizedDescription)"
                }
            }
        }
    }

    func refreshConnection() {
        connected = ha?.isConnected ?? false
        connectedVersion = ha?.haVersion ?? ""
        connectionError = ha?.lastError ?? ""
        everConnected = ha?.everConnected ?? false
    }

    func openTokenPage() {
        var base = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.hasSuffix("/") { base.removeLast() }
        if !base.hasPrefix("http") { base = "http://" + base }
        if let u = URL(string: base + "/profile/security") { NSWorkspace.shared.open(u) }
    }

    /// Save and restart the helper so every part picks up the new settings.
    func saveAndRestart() {
        config.ha_url = Config.websocketURL(from: url)
        config.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try config.save(configPath)
            log("settings saved; restarting")
            restartViaLaunchd()
        } catch {
            testStatus = "Couldn't save: \(error.localizedDescription)"
        }
    }

    // MARK: Lights

    func loadLights() {
        guard let ha, ha.isConnected else { lightsStatus = "Connect to Home Assistant first (Connection tab)."; return }
        busy = true
        lightsStatus = "Loading lights…"
        loadApps()
        Task { @MainActor in
            do {
                let states = (try await ha.call(["type": "get_states"]) as? [[String: Any]]) ?? []
                let lightStates = states.filter { ($0["entity_id"] as? String)?.hasPrefix("light.") == true }
                let playerStates = states.filter { ($0["entity_id"] as? String)?.hasPrefix("media_player.") == true }
                // What can say the TV is on: its media player or remote, a smart plug or a power sensor, or
                // a switch/binary sensor named after the TV (not the TV lights' own bulbs).
                let candidates = states.filter { st in
                    guard let id = st["entity_id"] as? String else { return false }
                    return ["media_player.", "remote.", "switch.", "binary_sensor."].contains { id.hasPrefix($0) }
                        && id != "binary_sensor.music_sync_active" && id != "binary_sensor.screen_sync_active"
                }
                func looksLikeTV(_ st: [String: Any]) -> Bool {
                    let id = st["entity_id"] as? String ?? ""
                    if id.hasPrefix("media_player.") || id.hasPrefix("remote.") { return true }
                    let attrs = st["attributes"] as? [String: Any] ?? [:]
                    let name = ((attrs["friendly_name"] as? String ?? "") + " " + id).lowercased()
                    let cls = attrs["device_class"] as? String ?? ""
                    let lights = lightStates.compactMap { $0["entity_id"] as? String }.map { String($0.dropFirst(6)) }
                    let ownBulb = lights.contains { name.contains($0) }
                    return ["outlet", "power"].contains(cls)
                        || (!ownBulb && (name.range(of: #"(^|[^a-z])tv([^a-z]|$)"#, options: .regularExpression) != nil || name.contains("television")))
                }
                let ids = Array(Set((lightStates + candidates).compactMap { $0["entity_id"] as? String }))
                let entries = (try await ha.call(["type": "config/entity_registry/get_entries", "entity_ids": ids]) as? [String: Any]) ?? [:]
                let areas = (try await ha.call(["type": "config/area_registry/list"]) as? [[String: Any]]) ?? []
                let areaName = Dictionary(uniqueKeysWithValues: areas.compactMap { a -> (String, String)? in
                    guard let id = a["area_id"] as? String, let n = a["name"] as? String else { return nil }; return (id, n) })
                let devices = (try await ha.call(["type": "config/device_registry/list"]) as? [[String: Any]]) ?? []
                let deviceArea = Dictionary(uniqueKeysWithValues: devices.compactMap { d -> (String, String)? in
                    guard let id = d["id"] as? String, let a = d["area_id"] as? String else { return nil }; return (id, a) })
                var rows: [LightRow] = []
                for st in lightStates {
                    guard let id = st["entity_id"] as? String else { continue }
                    let attrs = st["attributes"] as? [String: Any] ?? [:]
                    let entry = entries[id] as? [String: Any] ?? [:]
                    let labels = entry["labels"] as? [String] ?? []
                    let areaId = (entry["area_id"] as? String) ?? (entry["device_id"] as? String).flatMap { deviceArea[$0] }
                    let pos = ScreenPosition.allCases.first { $0.label.map(labels.contains) ?? false } ?? .none
                    rows.append(LightRow(id: id, name: attrs["friendly_name"] as? String ?? id,
                                         area: areaId.flatMap { areaName[$0] } ?? "",
                                         music: labels.contains(Self.musicLabel), position: pos,
                                         otherLabels: labels.filter { Self.labelNames[$0] == nil },
                                         original: Set(labels)))
                }
                self.lights = rows.sorted { ($0.area, $0.name) < ($1.area, $1.name) }
                // Players: skip the long tail of unavailable ones (old Plex clients and so on) unless
                // they're already chosen.
                var prows: [PlayerRow] = []
                for st in playerStates {
                    guard let id = st["entity_id"] as? String else { continue }
                    let entry = entries[id] as? [String: Any] ?? [:]
                    let labels = entry["labels"] as? [String] ?? []
                    let role: PlayerRole = labels.contains(Self.screenSourceLabel) ? .screen
                        : labels.contains(Self.sourceLabel) ? .music : .none
                    guard role != .none || (st["state"] as? String) != "unavailable" else { continue }
                    let attrs = st["attributes"] as? [String: Any] ?? [:]
                    let platform = entry["platform"] as? String ?? ""
                    prows.append(PlayerRow(id: id, name: attrs["friendly_name"] as? String ?? id,
                                           detail: [platform, id].filter { !$0.isEmpty }.joined(separator: " · "),
                                           role: role,
                                           otherLabels: labels.filter { $0 != Self.sourceLabel && $0 != Self.screenSourceLabel },
                                           original: Set(labels)))
                }
                self.players = prows.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
                // The TV: the entity with the TV label (the first, if several have it).
                var tvs: [TVChoice] = []
                for st in candidates {
                    guard let id = st["entity_id"] as? String else { continue }
                    let labels = (entries[id] as? [String: Any])?["labels"] as? [String] ?? []
                    guard labels.contains(Self.tvLabel)
                          || (looksLikeTV(st) && (st["state"] as? String) != "unavailable") else { continue }
                    let attrs = st["attributes"] as? [String: Any] ?? [:]
                    tvs.append(TVChoice(id: id, name: attrs["friendly_name"] as? String ?? id, labels: labels))
                }
                self.tvChoices = tvs.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
                self.tvOriginal = tvs.filter { $0.labels.contains(Self.tvLabel) }.map(\.id).sorted()
                self.tvEntity = self.tvOriginal.first ?? ""
                // Settings kept in HA helpers (defaults if they don't exist yet).
                let stateOf = Dictionary(states.compactMap { st -> (String, String)? in
                    guard let id = st["entity_id"] as? String, let v = st["state"] as? String else { return nil }; return (id, v) },
                    uniquingKeysWith: { a, _ in a })
                self.helpersLoaded = [HelperSetting.screenOffDelay, HelperSetting.musicOffDelay, HelperSetting.autoPriority]
                    .reduce(into: [:]) { d, id in if let v = stateOf[id] { d[id] = v } }
                self.screenOffDelay = Double(stateOf[HelperSetting.screenOffDelay] ?? "") ?? 60
                self.musicOffDelay = Double(stateOf[HelperSetting.musicOffDelay] ?? "") ?? 3
                self.autoPriority = HelperSetting.priorities.contains(stateOf[HelperSetting.autoPriority] ?? "")
                    ? stateOf[HelperSetting.autoPriority]! : HelperSetting.priorities[0]
                let n = rows.filter { $0.music || $0.position != .none }.count
                self.lightsStatus = "\(rows.count) lights, \(n) taking part."
            } catch {
                self.lightsStatus = "Couldn't load lights: \(error.localizedDescription)"
            }
            self.busy = false
        }
    }

    /// Writes the labels in HA: the automations select lights by label, so this takes effect at once.
    /// Apps with a role, plus the apps running now, so one can be picked while it's open.
    func loadApps() {
        let roles = FrontApp.shared.roles
        var rows: [String: AppRow] = [:]
        for (id, role) in roles {
            rows[id] = AppRow(id: id, name: Self.appName(id) ?? id, role: role)
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier, rows[id] == nil else { continue }
            rows[id] = AppRow(id: id, name: app.localizedName ?? id, role: .none)
        }
        apps = rows.values.sorted { ($0.role == .none ? 1 : 0, $0.name.lowercased()) < ($1.role == .none ? 1 : 0, $1.name.lowercased()) }
        appsOriginal = roles
    }

    static func appName(_ bundleId: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// Pick an app that isn't running (a Plex web app, say) to give it a role.
    func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let id = Bundle(url: url)?.bundleIdentifier, !apps.contains(where: { $0.id == id }) else { continue }
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            apps.insert(AppRow(id: id, name: name, role: .screen), at: 0)
        }
    }

    /// Saved in config.json (the roles are this Mac's business) and applied at once.
    private func saveApps() throws -> Int {
        let roles = Dictionary(uniqueKeysWithValues: apps.filter { $0.role != .none }.map { ($0.id, $0.role) })
        guard roles != appsOriginal else { return 0 }
        var onDisk = Config.load(configPath) ?? config      // not the Tuning tab's unsaved edits
        onDisk.app_roles = roles.mapValues { $0.rawValue }
        try onDisk.save(configPath)
        config.app_roles = onDisk.app_roles
        FrontApp.shared.roles = roles
        appsOriginal = roles
        return 1
    }

    func applyLights() {
        guard let ha, ha.isConnected else { lightsStatus = "Not connected to Home Assistant."; return }
        busy = true
        lightsStatus = "Saving…"
        let rows = lights
        let prows = players
        Task { @MainActor in
            do {
                let existing = (try await ha.call(["type": "config/label_registry/list"]) as? [[String: Any]]) ?? []
                let have = Set(existing.compactMap { $0["label_id"] as? String })
                for (id, name) in Self.labelNames.sorted(by: { $0.key < $1.key }) where !have.contains(id) {
                    _ = try await ha.call(["type": "config/label_registry/create", "name": name, "icon": "mdi:television-ambient-light"])
                }
                var changed = 0
                for r in rows {
                    var labels = Set(r.otherLabels)
                    if r.music { labels.insert(Self.musicLabel) }
                    if let l = r.position.label { labels.insert(l) }
                    guard labels != r.original else { continue }
                    _ = try await ha.call(["type": "config/entity_registry/update", "entity_id": r.id, "labels": Array(labels).sorted()])
                    changed += 1
                }
                for p in prows {
                    var labels = Set(p.otherLabels)
                    if let l = p.role.label { labels.insert(l) }
                    guard labels != p.original else { continue }
                    _ = try await ha.call(["type": "config/entity_registry/update", "entity_id": p.id, "labels": Array(labels).sorted()])
                    changed += 1
                }
                // The TV label goes on exactly the chosen entity.
                let wantTV = tvEntity.isEmpty ? [] : [tvEntity]
                if wantTV != tvOriginal {
                    for c in tvChoices where wantTV.contains(c.id) != c.labels.contains(Self.tvLabel) {
                        var labels = Set(c.labels)
                        if wantTV.contains(c.id) { labels.insert(Self.tvLabel) } else { labels.remove(Self.tvLabel) }
                        _ = try await ha.call(["type": "config/entity_registry/update", "entity_id": c.id, "labels": Array(labels).sorted()])
                        changed += 1
                    }
                }
                changed += try await saveHelpers(ha)
                changed += try self.saveApps()
                self.lightsStatus = changed == 0 ? "No changes." : "Saved \(changed) change\(changed == 1 ? "" : "s")."
                self.busy = false
                self.loadLights()
            } catch {
                self.lightsStatus = "Couldn't save: \(error.localizedDescription)"
                self.busy = false
            }
        }
    }

    /// Create any missing helper, then set the ones whose value changed. Returns the number changed.
    private func saveHelpers(_ ha: HomeAssistant) async throws -> Int {
        var changed = 0
        func number(_ id: String, _ name: String, _ value: Double, max: Double, step: Double, icon: String) async throws {
            if helpersLoaded[id] == nil {
                _ = try await ha.call(["type": "input_number/create", "name": name, "min": 0, "max": max, "step": step,
                                       "initial": value, "unit_of_measurement": "s", "mode": "box", "icon": icon])
                changed += 1
            } else if Double(helpersLoaded[id] ?? "") != value {
                _ = try await ha.call(["type": "call_service", "domain": "input_number", "service": "set_value",
                                       "target": ["entity_id": id], "service_data": ["value": value]])
                changed += 1
            }
        }
        try await number(HelperSetting.screenOffDelay, "TV lights screen off delay", screenOffDelay, max: 600, step: 5, icon: "mdi:television-off")
        try await number(HelperSetting.musicOffDelay, "TV lights music off delay", musicOffDelay, max: 120, step: 1, icon: "mdi:music-off")
        if helpersLoaded[HelperSetting.autoPriority] == nil {
            _ = try await ha.call(["type": "input_select/create", "name": "TV lights Auto priority",
                                   "options": HelperSetting.priorities, "initial": autoPriority, "icon": "mdi:swap-vertical"])
            changed += 1
        } else if helpersLoaded[HelperSetting.autoPriority] != autoPriority {
            _ = try await ha.call(["type": "call_service", "domain": "input_select", "service": "select_option",
                                   "target": ["entity_id": HelperSetting.autoPriority], "service_data": ["option": autoPriority]])
            changed += 1
        }
        return changed
    }

    // MARK: Permissions

    func refreshPermissions() {
        let mic: PermissionState
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = .granted
        case .denied: mic = .denied
        case .restricted: mic = .restricted
        default: mic = .notAsked
        }
        let screen: PermissionState = CGPreflightScreenCaptureAccess() ? .granted : .denied
        if mic != micStatus { micStatus = mic }          // only publish changes: the tab polls this
        if screen != screenStatus { screenStatus = screen }
    }

    func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async { self.refreshPermissions() } }
    }

    func requestScreen() {
        CGRequestScreenCaptureAccess()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.refreshPermissions() }
    }

    func openPrivacy(_ pane: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }

    // MARK: Microphone meter and calibration

    func startMeter() {
        guard meterTimer == nil, let mic else { return }
        mic.startMonitoring()
        inputVolume = InputVolume.decibels
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
    }

    func stopMeter() {
        guard let t = meterTimer else { return }
        t.invalidate(); meterTimer = nil
        mic?.stopMonitoring()
        if calibration == .quiet || calibration == .music { calibration = .idle; calibrationResult = "Calibration stopped." }
    }

    private func tick() {
        // Stop listening once the Settings window is closed.
        guard NSApp.windows.contains(where: { $0.title == "TV Lights" && $0.isVisible }) else { stopMeter(); return }
        let r = mic?.reading ?? BeatDetector.Reading()
        meter = r
        if r.beats != lastBeats { lastBeats = r.beats; beatFlash = true }
        else if beatFlash { beatFlash = false }
        switch calibration {
        case .quiet:
            samples.append(r)
            calibrationProgress = Double(samples.count) / Double(Self.quietSamples)
            if samples.count >= Self.quietSamples { finishQuiet() }
        case .music:
            samples.append(r)
            calibrationProgress = Double(samples.count) / Double(Self.musicSamples)
            if samples.count >= Self.musicSamples { finishMusic() }
        default: break
        }
    }

    /// Step 1: the room as it usually is, with nothing playing.
    func calibrateQuiet() {
        startMeter()
        mic?.resetPeak()
        samples = []; calibrationProgress = 0; calibrationResult = ""
        calibration = .quiet
    }

    private func finishQuiet() {
        let levels = samples.map(\.level).sorted()
        quiet = (level: levels[levels.count * 9 / 10],
                 clarity: samples.map(\.clarity).reduce(0, +) / Double(samples.count),
                 beats: (samples.last?.beats ?? 0) - (samples.first?.beats ?? 0),
                 peak: samples.last?.peakContrast ?? 0)
        calibration = .readyForMusic
    }

    /// Step 2: music with a beat, at the usual volume.
    func calibrateMusic() {
        samples = []; calibrationProgress = 0
        calibration = .music
    }

    private func finishMusic() {
        guard let quiet else { calibration = .idle; return }
        let settled = Array(samples.dropFirst(Self.musicSettle))
        let levels = settled.map(\.level).sorted()
        let musicLevel = levels[levels.count / 2]
        let musicClarity = settled.map(\.clarity).reduce(0, +) / Double(settled.count)
        let musicBeats = (settled.last?.beats ?? 0) - (settled.first?.beats ?? 0)
        var notes: [String] = []

        // 1. Input volume: bring the music to about -24 dBFS, loud enough to read but well clear of
        //    clipping. It scales the noise just as much, so it doesn't remove noise by itself.
        var shift = 0.0
        if let current = InputVolume.decibels, InputVolume.isAdjustable,
           let applied = InputVolume.set(decibels: current + (-24 - musicLevel)) {
            shift = applied - current
            inputVolume = applied
            notes.append(abs(shift) < 0.5 ? String(format: "Input volume is already right (%.0f dB).", applied)
                         : String(format: "Input volume %.0f → %.0f dB (applied now).", current, applied))
        } else {
            notes.append("This microphone's volume can't be set from software; levels left as they are.")
        }

        // 2. Silence gate: between the room noise and the music, if they're far enough apart.
        let noise = quiet.level + shift, music = musicLevel + shift, gap = music - noise
        if gap >= 6 {
            config.min_level_db = (noise + min(gap / 2, 6)).rounded()
            notes.append(String(format: "Silence gate %.0f dBFS (room noise %.0f, music %.0f).", config.min_level_db, noise, music))
        } else {
            config.min_level_db = -70
            notes.append(String(format: "The music is only %.0f dB louder than the room noise at the mic, so level can't tell them apart: the silence gate is off and the beat detection does the filtering.", max(0, gap)))
        }

        // 3. Beat clarity: noise is irregular, music has a beat. Set the bar between the two.
        if musicClarity > quiet.clarity + 0.05 {
            config.beat_clarity = (min(0.45, max(0.12, quiet.clarity + 0.4 * (musicClarity - quiet.clarity))) * 100).rounded() / 100
            notes.append(String(format: "Beat clarity %.2f (room %.2f, music %.2f).", config.beat_clarity, quiet.clarity, musicClarity))
        } else {
            notes.append(String(format: "The music didn't show a clearer beat than the room (%.2f vs %.2f): beat clarity left at %.2f. Try again with a track that has drums.", musicClarity, quiet.clarity, config.beat_clarity))
        }

        // 4. Lone hits: above the biggest bump the room made on its own.
        config.lone_hit_db = min(30, max(14, (quiet.peak + 2).rounded()))
        notes.append(String(format: "Lone-hit threshold %.0f dB (the room's biggest bump was %.0f dB).", config.lone_hit_db, quiet.peak))
        notes.append(String(format: "Beats heard with the old settings: %d in 5 s of quiet room, %d in %d s of music.", quiet.beats, musicBeats, settled.count / 10))
        notes.append("Press Save and restart to apply.")
        calibrationResult = notes.joined(separator: "\n")
        calibration = .done
    }

    func saveTuning() {
        do { try config.save(configPath); log("tuning saved; restarting"); restartViaLaunchd() }
        catch { lightsStatus = "Couldn't save: \(error.localizedDescription)" }
    }
}

/// Restart under launchd (kickstart -k kills this process and starts a fresh one immediately).
func restartViaLaunchd() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["kickstart", "-k", "gui/\(getuid())/\(agentLabel)"]
    try? p.run()
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }   // not under launchd: just quit
}

// MARK: - Views

enum SettingsPane: String, CaseIterable, Identifiable {
    case connection = "Connection", lights = "Lights", players = "Players & TV"
    case permissions = "Permissions", tuning = "Tuning", updates = "Updates"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .connection: return "network"
        case .lights: return "lightbulb.2"
        case .players: return "tv"
        case .permissions: return "lock.shield"
        case .tuning: return "slider.horizontal.3"
        case .updates: return "arrow.down.circle"
        }
    }
}

/// Our own tab strip: a SwiftUI TabView puts its tabs in the window toolbar on recent macOS, where
/// six of them don't fit and all end up behind the toolbar's overflow (>>) button.
struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var updates: UpdatesModel
    @State private var pane = SettingsPane.connection

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(SettingsPane.allCases) { p in
                    Button { pane = p } label: {
                        VStack(spacing: 3) {
                            Image(systemName: p.icon).font(.system(size: 18)).frame(height: 22)
                            Text(p.rawValue).font(.caption)
                        }
                        .frame(minWidth: 76)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 4)
                        .background(RoundedRectangle(cornerRadius: 7).fill(pane == p ? Color.accentColor.opacity(0.18) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(pane == p ? .accentColor : .primary)
                    .help(p.rawValue)
                }
            }
            .padding(.vertical, 8)
            Divider()
            Group {
                switch pane {
                case .connection: ConnectionTab(model: model)
                case .lights: LightsTab(model: model)
                case .players: PlayersTab(model: model)
                case .permissions: PermissionsTab(model: model)
                case .tuning: TuningTab(model: model)
                case .updates: UpdatesTab(updates: updates)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 620, minHeight: 480)
    }
}

struct ConnectionTab: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var discovery: HADiscovery
    init(model: SettingsModel) { self.model = model; self.discovery = model.discovery }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section { liveStatus }
                Section {
                    if discovery.servers.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Looking for Home Assistant on this network… or type its address below.").foregroundColor(.secondary)
                        }
                    } else {
                        ForEach(discovery.servers) { s in
                            HStack {
                                Image(systemName: "house.fill").foregroundColor(.accentColor)
                                VStack(alignment: .leading) { Text(s.name); Text(s.url).font(.caption).foregroundColor(.secondary) }
                                Spacer()
                                Button("Use") { model.use(s) }
                            }
                        }
                    }
                } header: { Text("1. Find Home Assistant") }

                Section {
                    TextField("Address", text: $model.url, prompt: Text("http://homeassistant.local:8123"))
                    SecureField("Access token", text: $model.token, prompt: Text("paste a long-lived access token"))
                    HStack {
                        Text("The token needs an admin user: TV Lights fires events and edits labels.")
                            .font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("Create a token…") { model.openTokenPage() }.disabled(model.url.isEmpty)
                    }
                } header: { Text("2. Connect") } footer: {
                    Text("Create token opens your Home Assistant profile → Security. Under Long-lived access tokens, choose Create token, name it TV Lights, and paste it above.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollIndicators(.visible)

            Divider()
            HStack {
                status
                Spacer()
                Button("Test") { model.test() }.disabled(model.url.isEmpty || model.token.isEmpty || model.testing)
                Button("Save and restart") { model.saveAndRestart() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.url.isEmpty || model.token.isEmpty)
            }
            .padding(12)
        }
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
    }

    @ViewBuilder private var status: some View {
        if model.testing {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Connecting…") }
        } else if model.testStatus.hasPrefix("Connected") {
            Label(model.testStatus, systemImage: "checkmark.circle.fill").foregroundColor(.green)
        } else if model.testStatus.hasPrefix("Failed") || model.testStatus.hasPrefix("Couldn") {
            Label(model.testStatus, systemImage: "xmark.octagon.fill").foregroundColor(.red).lineLimit(2)
        } else if !model.testStatus.isEmpty {
            Label(model.testStatus, systemImage: "info.circle").foregroundColor(.secondary).lineLimit(2)
        } else if model.connected {
            Label("Connected", systemImage: "checkmark.circle.fill").foregroundColor(.green)
        } else if model.config.isConfigured {
            Label(model.everConnected ? "Reconnecting…" : "Not connected", systemImage: "xmark.octagon.fill").foregroundColor(.red)
        } else {
            Text("Not set up yet.").foregroundColor(.secondary)
        }
    }

    /// The app's own connection, live: what the lights depend on.
    @ViewBuilder private var liveStatus: some View {
        HStack(spacing: 12) {
            if model.connected {
                Image(systemName: "checkmark.circle.fill").font(.title).foregroundColor(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.connectedVersion.isEmpty ? "Connected to Home Assistant" : "Connected to Home Assistant \(model.connectedVersion)").bold()
                    Text(model.config.httpBase).font(.caption).foregroundColor(.secondary)
                }
            } else if model.config.isConfigured {
                Image(systemName: "xmark.octagon.fill").font(.title).foregroundColor(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.everConnected ? "Reconnecting to Home Assistant…" : "Not connected to Home Assistant").bold()
                    Text(model.connectionError.isEmpty ? "Connecting to \(model.config.httpBase)…"
                         : "\(model.connectionError). Retrying automatically; check the address and token below.")
                        .font(.caption).foregroundColor(.secondary)
                }
            } else {
                Image(systemName: "circle.dashed").font(.title).foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not set up yet").bold()
                    Text("Pick your Home Assistant below, add an access token, then Save and restart.").font(.caption).foregroundColor(.secondary)
                }
            }
            Spacer()
        }
    }
}

struct LightsTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose which lights follow the music, and where each one sits around the TV for screen mode.")
                .font(.callout)
            HStack {
                Text("Light").bold().frame(maxWidth: .infinity, alignment: .leading)
                Text("Music").bold().frame(width: 60)
                Text("Screen position").bold().frame(width: 150, alignment: .leading)
            }
            List {
                ForEach($model.lights) { $row in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(row.name)
                            Text(row.area.isEmpty ? row.id : "\(row.area) · \(row.id)").font(.caption).foregroundColor(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Toggle("", isOn: $row.music).labelsHidden().frame(width: 60)
                        Picker("", selection: $row.position) {
                            ForEach(ScreenPosition.allCases) { Text($0.title).tag($0) }
                        }.labelsHidden().frame(width: 150)
                    }
                }
            }
            HStack {
                Text(model.lightsStatus).font(.callout).foregroundColor(.secondary)
                Spacer()
                Button("Reload") { model.loadLights() }.disabled(model.busy)
                Button("Save") { model.applyLights() }.keyboardShortcut(.defaultAction).disabled(model.busy || model.lights.isEmpty)
            }
        }
        .onAppear { if model.lights.isEmpty { model.loadLights() } }
    }
}

struct PlayersTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("TV", selection: $model.tvEntity) {
                        Text("None: Screen mode always runs").tag("")
                        ForEach(model.tvChoices) { Text("\($0.name) (\($0.id))").tag($0.id) }
                    }
                    delay("Count the TV or a screen player as off after", $model.screenOffDelay, 0...600, step: 5)
                } header: { Text("Screen") } footer: {
                    Text("Screen mode follows the TV picture while this TV is on. Some TVs report off for a few seconds while they're on: the lights only stop once it has been off this long, in Screen mode and for screen players in Auto.")
                }
                Section {
                    Picker("When a music and a screen player both play", selection: $model.autoPriority) {
                        ForEach(HelperSetting.priorities, id: \.self) { Text($0).tag($0) }
                    }
                    delay("Restore the lights after the music stops for", $model.musicOffDelay, 0...120, step: 1)
                } header: { Text("Auto mode") } footer: {
                    Text("In Auto mode, a playing Music player makes the lights follow the beat and a playing Screen player makes them follow the TV picture. Music mode always follows the beat, whatever plays.")
                }
                Section {
                    ForEach($model.apps) { $row in
                        Picker(selection: $row.role) {
                            ForEach(PlayerRole.allCases) { Text($0.title).tag($0) }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(row.name + (FrontApp.shared.front?.bundleId == row.id ? "  (in front)" : ""))
                                Text(row.id).font(.caption).foregroundColor(.secondary)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    Button("Add an app…") { model.addApp() }
                } header: { Text("Apps on this Mac") } footer: {
                    Text("In Auto mode, a Screen app in front counts like a playing screen player while the TV is on, and a Music app like a playing music player. The list shows the apps with a role and the ones running now.")
                }
                Section(header: Text("Players")) {
                    if model.players.isEmpty {
                        Text(model.busy ? "Loading…" : "No media players found.").foregroundColor(.secondary)
                    }
                    ForEach($model.players) { $row in
                        Picker(selection: $row.role) {
                            ForEach(PlayerRole.allCases) { Text($0.title).tag($0) }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(row.name)
                                Text(row.detail).font(.caption).foregroundColor(.secondary)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollIndicators(.visible)
            Divider()
            HStack {
                Text(model.lightsStatus).font(.callout).foregroundColor(.secondary)
                Spacer()
                Button("Reload") { model.loadLights() }.disabled(model.busy)
                Button("Save") { model.applyLights() }.keyboardShortcut(.defaultAction).disabled(model.busy || model.players.isEmpty)
            }
            .padding(12)
        }
        .onAppear { if model.players.isEmpty { model.loadLights() } }
    }

    private func delay(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double) -> some View {
        Stepper(value: value, in: range, step: step) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue)) s").monospacedDigit().foregroundColor(.secondary)
            }
        }
    }
}

enum PermissionState: Equatable {
    case granted, denied, notAsked, restricted

    var title: String {
        switch self {
        case .granted: return "Granted"
        case .denied: return "Not granted"
        case .notAsked: return "Not asked yet"
        case .restricted: return "Blocked by a device policy"
        }
    }
    var symbol: String {
        switch self {
        case .granted: return "checkmark.circle.fill"
        case .denied, .restricted: return "xmark.octagon.fill"
        case .notAsked: return "questionmark.circle.fill"
        }
    }
    var color: Color {
        switch self {
        case .granted: return .green
        case .denied, .restricted: return .red
        case .notAsked: return .orange
        }
    }
}

struct PermissionsTab: View {
    @ObservedObject var model: SettingsModel
    // Grants made in System Settings show up without pressing anything.
    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            summary
            permission("Microphone", state: model.micStatus,
                       need: "Music and Auto modes listen to the room through it.",
                       request: model.requestMicrophone, pane: "Privacy_Microphone")
            permission("Screen Recording", state: model.screenStatus,
                       need: "Screen mode samples the picture's colours.",
                       request: model.requestScreen, pane: "Privacy_ScreenCapture")
            Text("If Request shows no dialog, macOS isn't allowed to ask on this Mac: turn TV Lights on in System Settings instead (use + and pick TV Lights.app if it isn't listed). macOS can keep reporting Screen Recording as not granted until TV Lights restarts.")
                .font(.caption).foregroundColor(.secondary)
            HStack {
                Button("Refresh") { model.refreshPermissions() }
                Button("Restart TV Lights") { restartViaLaunchd() }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshPermissions() }
        .onReceive(poll) { _ in model.refreshPermissions() }
    }

    private var summary: some View {
        let missing = [model.micStatus, model.screenStatus].filter { $0 != .granted }.count
        return Label(missing == 0 ? "All permissions granted" : "\(missing) of 2 permissions not granted",
                     systemImage: missing == 0 ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
            .font(.headline)
            .foregroundColor(missing == 0 ? .green : .orange)
    }

    private func permission(_ name: String, state: PermissionState, need: String,
                            request: @escaping () -> Void, pane: String) -> some View {
        Section(header: Text(name)) {
            HStack(alignment: .top) {
                Image(systemName: state.symbol).foregroundColor(state.color).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title).bold().foregroundColor(state.color)
                    Text(state == .granted ? need : need + " Without it, that mode does nothing.")
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                if state != .granted {
                    Button("Request", action: request)
                }
                Button("Open System Settings") { model.openPrivacy(pane) }
            }
        }
    }
}

struct TuningTab: View {
    @ObservedObject var model: SettingsModel
    enum Page: String, CaseIterable, Identifiable { case music = "Microphone & music", screen = "Screen"; var id: String { rawValue } }
    @State private var page = Page.music

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $page) { ForEach(Page.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360).padding(.top, 4)
            Form {
                if page == .music {
                    Section(header: Text("Microphone")) {
                        meter
                        calibrationView
                    }
                    Section(header: Text("Music")) {
                        slider("Silence gate", $model.config.min_level_db, -80 ... -20, "%.0f dBFS", hint: "Sound quieter than this is ignored (the orange line on the meter).")
                        slider("Beat clarity", $model.config.beat_clarity, 0.05...0.6, "%.2f", hint: "How steady the rhythm must be before the lights follow. Raise it if noise makes them flash.")
                        slider("Lone-hit threshold", $model.config.lone_hit_db, 6...30, "%.0f dB", hint: "Without a steady beat, only hits this far above the room noise count.")
                        slider("Beat sensitivity", $model.config.sensitivity, 0.5...4, "%.1f", hint: "Higher = fewer beats.")
                        slider("Minimum gap between beats", $model.config.min_interval, 0.1...1, "%.2f s")
                    }
                } else {
                    Section(header: Text("Screen")) {
                        slider("Updates per second", $model.config.screen_fps, 1...12, "%.0f")
                        slider("Smoothing", $model.config.screen_smoothing, 0.1...1, "%.2f", hint: "1 = none: the bulbs glide between colours by themselves.")
                        slider("Saturation boost", $model.config.screen_saturation, 0.5...2, "%.2f")
                        slider("Brightness gain", $model.config.screen_brightness_gain, 0.5...3, "%.2f")
                    }
                }
            }
        .formStyle(.grouped)
        .scrollIndicators(.visible)
            Divider()
            HStack {
                Text("Changes apply after Save and restart.").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Save and restart") { model.saveTuning() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .onAppear { model.startMeter() }
        .onDisappear { model.stopMeter() }
    }

    /// Live input level (-80...0 dBFS) with the silence gate marked, and a dot that lights on each beat.
    private var meter: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                GeometryReader { g in
                    let x = { (db: Double) in g.size.width * CGFloat(min(1, max(0, (db + 80) / 80))) }
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.2))
                        RoundedRectangle(cornerRadius: 3)
                            .fill(model.meter.level < model.config.min_level_db ? Color.secondary : (model.meter.level > -6 ? Color.red : Color.green))
                            .frame(width: x(model.meter.level))
                        Rectangle().fill(Color.orange).frame(width: 2).offset(x: x(model.config.min_level_db) - 1)
                    }
                }.frame(height: 12)
                Circle().fill(model.beatFlash ? Color.accentColor : Color.secondary.opacity(0.25)).frame(width: 14, height: 14)
            }
            Text(String(format: "Level %.0f dBFS · tempo %@ · beat clarity %.2f · input volume %@",
                        model.meter.level, model.meter.bpm > 0 ? String(format: "%.0f BPM", model.meter.bpm) : "none",
                        model.meter.clarity, model.inputVolume.map { String(format: "%.0f dB", $0) } ?? "fixed"))
                .font(.caption).monospacedDigit().foregroundColor(.secondary)
        }
    }

    @ViewBuilder private var calibrationView: some View {
        switch model.calibration {
        case .idle, .done:
            HStack(alignment: .top) {
                Text(model.calibrationResult.isEmpty
                     ? "Calibrate sets the input volume and the noise filters for this room: 5 s of the room as it usually is, then 12 s of music."
                     : model.calibrationResult)
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(model.calibration == .done ? "Calibrate again" : "Calibrate") { model.calibrateQuiet() }
            }
        case .quiet:
            VStack(alignment: .leading) {
                Text("Listening to the room… keep it as it usually is, with nothing playing.").font(.caption)
                ProgressView(value: model.calibrationProgress)
            }
        case .readyForMusic:
            HStack {
                Text("Now play music with a beat at your usual volume.").font(.caption)
                Spacer()
                Button("Music is playing") { model.calibrateMusic() }
                Button("Cancel") { model.calibration = .idle }
            }
        case .music:
            VStack(alignment: .leading) {
                Text("Listening to the music…").font(.caption)
                ProgressView(value: model.calibrationProgress)
            }
        }
    }

    /// One compact row: name, slider, value; the hint underneath.
    func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ fmt: String, hint: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).frame(width: 190, alignment: .leading)
                Slider(value: value, in: range).labelsHidden()
                Text(String(format: fmt, value.wrappedValue)).monospacedDigit().frame(width: 76, alignment: .trailing)
            }
            if let hint { Text(hint).font(.caption).foregroundColor(.secondary) }
        }
    }
}

// MARK: - Window

final class SettingsWindowController {
    private var window: NSWindow?
    let model: SettingsModel
    let updates: UpdatesModel

    init(model: SettingsModel, updates: UpdatesModel) { self.model = model; self.updates = updates }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "TV Lights"
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: SettingsView(model: model, updates: updates))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
