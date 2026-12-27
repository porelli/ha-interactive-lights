// Draws the app icon: swift tools/make-icon.swift helper/Resources/AppIcon.icns
import AppKit

func draw(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect { NSRect(x: x * s, y: y * s, width: w * s, height: h * s) }

    // Squircle-ish background (macOS icon grid: 824 pt body in a 1024 canvas).
    let body = NSBezierPath(roundedRect: r(100, 100, 824, 824), xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(colors: [NSColor(red: 0.07, green: 0.08, blue: 0.16, alpha: 1), NSColor(red: 0.16, green: 0.12, blue: 0.30, alpha: 1)])!
        .draw(in: body, angle: 90)
    body.addClip()

    // Light from the three bulbs: left, right, top.
    func glow(_ cx: CGFloat, _ cy: CGFloat, _ radius: CGFloat, _ c: NSColor) {
        NSGradient(colors: [c.withAlphaComponent(0.95), c.withAlphaComponent(0.35), c.withAlphaComponent(0)])!
            .draw(fromCenter: NSPoint(x: cx * s, y: cy * s), radius: 0, toCenter: NSPoint(x: cx * s, y: cy * s), radius: radius * s, options: [])
    }
    glow(230, 470, 330, NSColor(red: 1.0, green: 0.18, blue: 0.55, alpha: 1))   // magenta
    glow(794, 470, 330, NSColor(red: 0.10, green: 0.80, blue: 1.0, alpha: 1))   // cyan
    glow(512, 780, 300, NSColor(red: 1.0, green: 0.72, blue: 0.15, alpha: 1))   // amber

    // The TV: dark screen with a light frame, on a small stand.
    let frame = NSBezierPath(roundedRect: r(262, 330, 500, 320), xRadius: 34 * s, yRadius: 34 * s)
    NSColor(white: 0.96, alpha: 1).setFill(); frame.fill()
    let screen = NSBezierPath(roundedRect: r(290, 358, 444, 264), xRadius: 16 * s, yRadius: 16 * s)
    NSGradient(colors: [NSColor(red: 0.10, green: 0.12, blue: 0.22, alpha: 1), NSColor(red: 0.22, green: 0.20, blue: 0.40, alpha: 1)])!
        .draw(in: screen, angle: 90)
    // A music note on the screen.
    NSColor(white: 1, alpha: 0.92).setFill()
    NSBezierPath(ovalIn: r(436, 400, 62, 48)).fill()
    NSBezierPath(rect: r(486, 422, 14, 150)).fill()
    let flag = NSBezierPath()
    flag.move(to: NSPoint(x: 500 * s, y: 572 * s)); flag.line(to: NSPoint(x: 570 * s, y: 540 * s))
    flag.line(to: NSPoint(x: 570 * s, y: 505 * s)); flag.line(to: NSPoint(x: 500 * s, y: 537 * s)); flag.close(); flag.fill()
    NSColor(white: 0.96, alpha: 1).setFill()
    NSBezierPath(rect: r(492, 290, 40, 42)).fill()
    NSBezierPath(roundedRect: r(412, 270, 200, 26), xRadius: 13 * s, yRadius: 13 * s).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"
let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon-\(getpid()).iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
        try! draw(pt * scale).representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
    }
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out]
try! p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(at: set)
print(p.terminationStatus == 0 ? "wrote \(out)" : "iconutil failed")
