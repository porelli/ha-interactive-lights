import AppKit

/// Tells Home Assistant which app is in front on this Mac and its role, as "<Role>: <app name>" in
/// `input_text.tv_lights_front_app` (for example "Screen: Kodi"). Auto mode treats a Screen app in
/// front like a playing screen player, and a Music app like a playing music player, so Kodi or Plex
/// work without an HA media player of their own. Needs no permission.
final class FrontApp {
    static let shared = FrontApp()
    static let entity = "input_text.tv_lights_front_app"
    /// Used until the roles are saved in Settings.
    static let defaultRoles: [String: PlayerRole] = [
        "org.xbmc.kodi": .screen, "tv.plex.htpc": .screen, "tv.plex.desktop": .screen,
        "org.videolan.vlc": .screen, "com.colliderli.iina": .screen, "com.firecore.infuse": .screen,
    ]

    struct App: Hashable { let bundleId: String; let name: String }
    private(set) var front: App?
    private var displayAsleep = false
    var roles: [String: PlayerRole] = defaultRoles { didSet { publish() } }
    private weak var ha: HomeAssistant?
    private var ready = false          // the helper exists (checked after each connect)
    private var sent: String?
    private var observers: [NSObjectProtocol] = []

    func start(ha: HomeAssistant, roles saved: [String: String]?) {
        self.ha = ha
        if let saved { roles = saved.compactMapValues { PlayerRole(rawValue: $0) } }
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.activated(app) }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displayAsleep = true; self?.publish()
        })
        observers.append(nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displayAsleep = false; self?.publish()
        })
        if let app = NSWorkspace.shared.frontmostApplication { activated(app) }
    }

    private func activated(_ app: NSRunningApplication) {
        // Opening Settings brings this app to the front: keep reporting the app that was there.
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier, app.activationPolicy == .regular else { return }
        let id = app.bundleIdentifier ?? app.localizedName ?? "unknown"
        front = App(bundleId: id, name: app.localizedName ?? id)
        publish()
    }

    func role(of bundleId: String) -> PlayerRole { roles[bundleId] ?? .none }

    var value: String {
        if displayAsleep { return "None: display asleep" }
        guard let front else { return "None" }
        let r = role(of: front.bundleId)
        return String("\(r == .none ? "None" : r.title): \(front.name)".prefix(100))
    }

    /// After each (re)connect: make sure the helper exists, then send the current value.
    func connected() {
        guard let ha else { return }
        ready = false
        sent = nil
        Task { @MainActor in
            if (try? await ha.call(["type": "config/entity_registry/get", "entity_id": Self.entity])) == nil {
                do {
                    _ = try await ha.call(["type": "input_text/create", "name": "TV lights front app", "max": 255,
                                           "icon": "mdi:application-outline"])
                    log("created \(Self.entity)")
                } catch { log("couldn't create \(Self.entity): \(error.localizedDescription)") }
            }
            self.ready = true
            self.publish()
        }
    }

    func publish() {
        guard let ha, ha.isConnected, ready else { return }
        let v = value
        guard v != sent else { return }
        sent = v
        ha.request(["type": "call_service", "domain": "input_text", "service": "set_value",
                    "target": ["entity_id": Self.entity], "service_data": ["value": v]]) { [weak self] msg in
            if (msg["success"] as? Bool) != true {
                log("couldn't set \(Self.entity): \((msg["error"] as? [String: Any])?["message"] ?? "")")
                if self?.sent == v { self?.sent = nil }
            }
        }
    }
}
