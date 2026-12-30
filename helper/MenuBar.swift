import AppKit
import AVFoundation
import Accelerate
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// Menu bar icon: shows the mode and whether it's running, and switches HA's mode selector.
/// HA stays the single source of truth; the menu only reflects and sets input_select.tv_lights_mode.
final class MenuBar: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let ha: HomeAssistant
    var onSettings: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var configured = true { didSet { refresh() } }
    var connected = false { didSet { refresh() } }
    var mode = "unavailable" { didSet { refresh() } }
    var musicActive = false { didSet { refresh() } }
    var screenActive = false { didSet { refresh() } }

    init(ha: HomeAssistant) {
        self.ha = ha
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refresh()
    }

    private var statusText: String {
        guard configured else { return "Not set up yet: open Settings…" }
        guard connected else { return ha.everConnected ? "Reconnecting to Home Assistant…" : "Not connected to Home Assistant" }
        switch mode {
        case "Auto": return screenActive ? "Auto: following the TV picture" : musicActive ? "Auto: following the beat" : "Auto: waiting for a player to start"
        case "Music": return "Music: following the beat"
        case "Screen": return screenActive ? "Screen: following the TV picture" : "Screen: waiting for the TV"
        case "On": return "TV lights are on"
        case "Off": return "TV lights are off"
        default: return "Mode: \(mode)"
        }
    }

    private func refresh() {
        guard let button = item.button else { return }
        let symbol: String
        if !connected { symbol = "exclamationmark.triangle" }
        else {
            switch mode {
            case "Music": symbol = "music.note"
            case "Auto": symbol = screenActive ? "tv.fill" : "music.note.house"
            case "Screen": symbol = screenActive ? "tv.fill" : "tv"
            case "On": symbol = "lightbulb.fill"
            default: symbol = "lightbulb"
            }
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: statusText)
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = !(musicActive || screenActive || mode == "On")
        button.toolTip = "TV lights: " + statusText
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let header = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        let options = ha.modeOptions.isEmpty ? ["Off", "On", "Auto", "Music", "Screen"] : ha.modeOptions
        for option in options {
            let mi = NSMenuItem(title: option, action: #selector(choose(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = option
            mi.state = option == mode ? .on : .off
            mi.isEnabled = connected
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        if onCheckForUpdates != nil {
            let upd = NSMenuItem(title: "Check for Updates…", action: #selector(checkUpdates(_:)), keyEquivalent: "")
            upd.target = self
            menu.addItem(upd)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit TV Lights", action: #selector(quit(_:)), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc private func openSettings(_ sender: NSMenuItem) { onSettings?() }
    @objc private func checkUpdates(_ sender: NSMenuItem) { onCheckForUpdates?() }

    @objc private func quit(_ sender: NSMenuItem) {
        // A clean exit: the LaunchAgent only restarts the app after a crash, so it stays quit until
        // it's opened again (or the next login).
        log("menu: quit")
        exit(0)
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let option = sender.representedObject as? String else { return }
        log("menu: switching TV lights mode to \(option)")
        ha.selectMode(option)
    }
}

