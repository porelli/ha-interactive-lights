// music-sync: two modes, each switched on and off by a Home Assistant binary sensor.
// - Music: listens to the Mac's microphone, detects beats, and fires an HA event for each one.
// - Screen: samples the Mac's display (the TV) and fires an HA event with the colour of each edge.
// HA decides what to do with the events.
//
// Usage: music-sync <config.json>              (menu bar app; the normal LaunchAgent mode)
//        music-sync <config.json> --listen   (no HA: print beats for tuning, runs until Ctrl-C)
//        music-sync <config.json> --watch    (no HA: print screen colours, runs until Ctrl-C)

import AppKit
import AVFoundation
import Accelerate
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: - Main

let args = CommandLine.arguments
var noAppNap: NSObjectProtocol?   // held for the life of the app
let agentLabel = Bundle.main.bundleIdentifier ?? "ha-interactive-lights"

/// Opened by hand (Finder, `open`, or Sparkle's relaunch) rather than by launchd: start the
/// LaunchAgent instead and exit, so there's only ever one copy and launchd keeps supervising it.
func handOffToLaunchAgentIfNeeded() {
    guard !args.contains("--listen"), !args.contains("--watch"),
          ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != agentLabel else { return }
    let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist").path
    if !FileManager.default.fileExists(atPath: plist) {
        // First run of an installed copy: set up the LaunchAgent (start at login, restart after a
        // crash). Not from a translocated or disk-image copy, whose path won't last.
        guard let exe = Bundle.main.executablePath, Bundle.main.bundlePath.hasSuffix(".app"),
              !exe.contains("/AppTranslocation/"), !exe.hasPrefix("/Volumes/") else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let agent: [String: Any] = [
            "Label": agentLabel,
            "ProgramArguments": [exe, home + "/Library/Application Support/music-sync/config.json"],
            "AssociatedBundleIdentifiers": agentLabel,
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 30,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "StandardOutPath": home + "/Library/Logs/music-sync.log",
            "StandardErrorPath": home + "/Library/Logs/music-sync.log",
        ]
        try? FileManager.default.createDirectory(atPath: (plist as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard (agent as NSDictionary).write(toFile: plist, atomically: true) else { return }
    }
    let domain = "gui/\(getuid())"
    func launchctl(_ a: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = a
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }
    if launchctl(["kickstart", "\(domain)/\(agentLabel)"]) != 0 {
        _ = launchctl(["bootstrap", domain, plist])
    }
    exit(0)
}
handOffToLaunchAgentIfNeeded()

// Config path: the first argument, or the standard location when opened without one.
let defaultConfigPath = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/music-sync/config.json").path
let configPath = args.dropFirst().first { !$0.hasPrefix("-") } ?? defaultConfigPath
try? FileManager.default.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent,
                                         withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
let config = Config.load(configPath) ?? Config.blank

let mic = Microphone(config: config)
let screen = ScreenSampler(config: config)

func describe(_ zones: [String: ZoneColor]) -> String {
    zones.keys.sorted().map { k in
        let z = zones[k]!
        return String(format: "%@ rgb(%.0f,%.0f,%.0f) bri %.0f", k, z.r, z.g, z.b, z.brightness)
    }.joined(separator: " | ")
}

if args.contains("--listen") {
    mic.onBeat = { b in log(String(format: "beat strength %.2f level %.0f dBFS hue %.0f bpm %.0f%@", b.strength, b.level, b.hue, b.bpm, b.accent ? " accent" : "")) }
    mic.start()
} else if args.contains("--watch") {
    screen.onColors = { log(describe($0)) }
    screen.wanted = true
    screen.start()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    // No App Nap: an idle menu-bar app gets its timers deferred, which delayed the HA keep-alive (and
    // looked like a dead connection) and would slow the reaction when music starts. The Mac can still sleep.
    noAppNap = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                     reason: "Follows Home Assistant and drives lights in real time")
    let ha = HomeAssistant(config: config)
    let menuBar = MenuBar(ha: ha)
    let updates = UpdatesModel()
    let settings = SettingsWindowController(model: SettingsModel(configPath: configPath, config: config, ha: ha, mic: mic), updates: updates)
    menuBar.configured = config.isConfigured
    menuBar.onSettings = { settings.show() }
    if updates.available { menuBar.onCheckForUpdates = { updates.check() } }
    updates.start()
    mic.onBeat = { beat in ha.fire(config.event_type, beat.payload) }   // already on the main queue
    screen.onColors = { zones in ha.fire(config.screen_event_type, ["zones": zones.mapValues { $0.payload }]) }
    ha.onConnectionChange = { up in
        menuBar.connected = up
        if up { FrontApp.shared.connected() }
    }
    FrontApp.shared.start(ha: ha, roles: config.app_roles)
    ha.onStateChange = { entity, state in
        let on = state == "on"
        if entity == config.active_entity {
            menuBar.musicActive = on
            if on { mic.start() } else { mic.stop() }
        } else if entity == config.screen_entity {
            menuBar.screenActive = on
            screen.wanted = on
            if on { screen.start() } else { screen.stop() }
        } else if entity == config.mode_entity {
            menuBar.mode = state
        }
    }
    if config.isConfigured { ha.connect() } else { DispatchQueue.main.async { settings.show() } }
    app.run()
}
RunLoop.main.run()
