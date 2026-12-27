import AppKit
import AVFoundation
import Accelerate
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

// MARK: - Home Assistant WebSocket client

final class HomeAssistant {
    private let config: Config
    private var task: URLSessionWebSocketTask?
    private var nextId = 1
    private var subscriptionId = 0
    private var authenticated = false
    private var pingSentAt: Date?           // an unanswered ping, if any
    private(set) var everConnected = false
    private var pingTimer: Timer?
    private var generation = 0
    private var pending: [Int: ([String: Any]) -> Void] = [:]
    private(set) var haVersion = ""
    private(set) var lastError = ""          // why the last connection dropped or failed
    static let connectionChanged = Notification.Name("HomeAssistantConnectionChanged")
    var isConnected: Bool { authenticated }
    var onStateChange: ((String, String) -> Void)?   // (entity_id, state)
    var onConnectionChange: ((Bool) -> Void)?
    var modeOptions: [String] = []
    private var watched: [String] { [config.active_entity, config.screen_entity, config.mode_entity] }

    init(config: Config) { self.config = config }

    func connect() {
        generation += 1
        let gen = generation
        authenticated = false
        guard let url = URL(string: config.ha_url) else { log("bad ha_url"); exit(2) }
        let t = URLSession.shared.webSocketTask(with: url)
        t.maximumMessageSize = 16 * 1024 * 1024
        task = t
        t.resume()
        receive(t, gen)
    }

    private func reconnect(after seconds: Double, reason: String) {
        guard task != nil else { return }
        log("disconnected from HA (\(reason)), retrying in \(Int(seconds)) s")
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        pingTimer?.invalidate(); pingTimer = nil
        for e in watched { onStateChange?(e, "unavailable") }
        let failed = pending; pending = [:]
        for (_, done) in failed { done(["success": false, "error": ["message": "connection to Home Assistant lost"]]) }
        authenticated = false
        lastError = reason == "auth_invalid" ? "Home Assistant rejected the access token" : reason
        onConnectionChange?(false)
        NotificationCenter.default.post(name: Self.connectionChanged, object: self)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.connect() }
    }

    private func receive(_ t: URLSessionWebSocketTask, _ gen: Int) {
        t.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                switch result {
                case .failure(let error):
                    self.reconnect(after: 5, reason: error.localizedDescription)
                case .success(let message):
                    if case .string(let text) = message, let data = text.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        self.handle(json)
                    }
                    if self.task === t { self.receive(t, gen) }
                }
            }
        }
    }

    private func send(_ payload: [String: Any]) {
        guard let task, let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { error in
            if let error { log("send failed: \(error.localizedDescription)") }
        }
    }

    private func newId() -> Int { defer { nextId += 1 }; return nextId }

    private func handle(_ msg: [String: Any]) {
        switch msg["type"] as? String {
        case "auth_required":
            send(["type": "auth", "access_token": config.token])
        case "auth_ok":
            authenticated = true
            haVersion = msg["ha_version"] as? String ?? ""
            log("connected to HA")
            lastError = ""
            onConnectionChange?(true)
            NotificationCenter.default.post(name: Self.connectionChanged, object: self)
            subscriptionId = newId()
            send(["id": subscriptionId, "type": "subscribe_entities", "entity_ids": watched])
            everConnected = true
            pingSentAt = nil
            // Keep-alive: the connection is dead only if a ping goes unanswered for 20 s. A timer that
            // fires late (the Mac was busy or asleep) just sends the next ping late.
            pingTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                guard let self else { return }
                if let sent = self.pingSentAt {
                    if Date().timeIntervalSince(sent) > 20 { self.reconnect(after: 5, reason: "no pong"); return }
                } else {
                    self.pingSentAt = Date()
                    self.send(["id": self.newId(), "type": "ping"])
                }
            }
        case "auth_invalid":
            log("HA rejected the token: \(msg["message"] ?? "")")
            reconnect(after: 300, reason: "auth_invalid")
        case "pong":
            pingSentAt = nil
        case "result":
            if let id = msg["id"] as? Int, let done = pending.removeValue(forKey: id) { done(msg); return }
            if (msg["success"] as? Bool) == false { log("HA error: \(msg["error"] ?? "")") }
        case "event":
            guard (msg["id"] as? Int) == subscriptionId, let ev = msg["event"] as? [String: Any] else { return }
            for e in watched {
                if let added = ev["a"] as? [String: Any], let ent = added[e] as? [String: Any], let st = ent["s"] as? String {
                    if let attrs = ent["a"] as? [String: Any], let opts = attrs["options"] as? [String] { modeOptions = opts }
                    onStateChange?(e, st)
                }
                if let changed = ev["c"] as? [String: Any], let ent = changed[e] as? [String: Any],
                   let plus = ent["+"] as? [String: Any] {
                    if let attrs = plus["a"] as? [String: Any], let opts = attrs["options"] as? [String] { modeOptions = opts }
                    if let st = plus["s"] as? String { onStateChange?(e, st) }
                }
                if let removed = ev["r"] as? [String], removed.contains(e) { onStateChange?(e, "unavailable") }
            }
        default:
            break
        }
    }

    /// One WebSocket command with a reply. Called and answered on the main queue.
    func request(_ payload: [String: Any], _ done: @escaping ([String: Any]) -> Void) {
        guard authenticated else { done(["success": false, "error": ["message": "not connected to Home Assistant"]]); return }
        var p = payload
        let id = newId()
        p["id"] = id
        pending[id] = done
        send(p)
    }

    /// Async wrapper: returns `result`, or throws HA's error message.
    func call(_ payload: [String: Any]) async throws -> Any? {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.main.async {
                self.request(payload) { msg in
                    if (msg["success"] as? Bool) == true { cont.resume(returning: msg["result"]) }
                    else {
                        let e = (msg["error"] as? [String: Any])?["message"] as? String ?? "request failed"
                        cont.resume(throwing: NSError(domain: "HA", code: 1, userInfo: [NSLocalizedDescriptionKey: e]))
                    }
                }
            }
        }
    }

    /// Connect once with the given URL and token and report the HA version, without touching the
    /// running connection. Used by the setup window's Test button.
    static func test(url: String, token: String) async -> Result<String, Error> {
        guard let u = URL(string: url) else { return .failure(NSError(domain: "HA", code: 2, userInfo: [NSLocalizedDescriptionKey: "That isn't a valid URL"])) }
        let task = URLSession.shared.webSocketTask(with: u)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        func next() async throws -> [String: Any] {
            let m = try await task.receive()
            guard case .string(let t) = m, let d = t.data(using: .utf8),
                  let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
            return j
        }
        do {
            _ = try await next()   // auth_required
            let auth = try JSONSerialization.data(withJSONObject: ["type": "auth", "access_token": token])
            try await task.send(.string(String(data: auth, encoding: .utf8)!))
            let r = try await next()
            switch r["type"] as? String {
            case "auth_ok": return .success(r["ha_version"] as? String ?? "?")
            case "auth_invalid": return .failure(NSError(domain: "HA", code: 3, userInfo: [NSLocalizedDescriptionKey: "Home Assistant rejected the token"]))
            default: return .failure(NSError(domain: "HA", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unexpected reply from Home Assistant"]))
            }
        } catch {
            return .failure(error)
        }
    }

    func selectMode(_ option: String) {
        guard authenticated else { return }
        send(["id": newId(), "type": "call_service", "domain": "input_select", "service": "select_option",
              "target": ["entity_id": config.mode_entity], "service_data": ["option": option]])
    }

    func fire(_ eventType: String, _ data: [String: Any]) {
        guard authenticated else { return }
        send(["id": newId(), "type": "fire_event", "event_type": eventType, "event_data": data])
    }
}

