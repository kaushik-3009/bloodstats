import AppKit
import CoreGraphics
import Foundation

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "build/AppIcon.iconset"
let fm = FileManager.default
try? fm.removeItem(atPath: outDir)
try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func drawIcon(size: Int, path: String) throws {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // Scale the drop (and its details) around the icon center so it sits in
    // the squircle with clear padding on every side.
    let iconScale: CGFloat = 0.78
    func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        // Top-down normalized coordinates to AppKit's bottom-up space.
        let sx = 0.5 + (x - 0.5) * iconScale
        let sy = 0.49 + (y - 0.49) * iconScale
        return CGPoint(x: s * sx, y: s * (1.0 - sy))
    }

    // macOS icon inset & continuous rounded square.
    let pad = s * 0.08
    let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let corner = s * 0.215
    let squircle = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)

    // Deep oxblood backdrop.
    squircle.addClip()
    let bgGrad = NSGradient(colors: [
        NSColor(srgbRed: 0.27, green: 0.055, blue: 0.095, alpha: 1.0),
        NSColor(srgbRed: 0.055, green: 0.012, blue: 0.028, alpha: 1.0),
    ])!
    bgGrad.draw(in: rect, angle: -90)

    // Soft crimson glow behind the drop.
    ctx.saveGState()
    let glowColors = [
        NSColor(srgbRed: 1.0, green: 0.22, blue: 0.30, alpha: 0.36).cgColor,
        NSColor(srgbRed: 1.0, green: 0.22, blue: 0.30, alpha: 0.0).cgColor,
    ] as CFArray
    if let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glowColors, locations: [0.0, 1.0]) {
        let gc = P(0.50, 0.49)
        ctx.drawRadialGradient(glow, startCenter: gc, startRadius: 0, endCenter: gc, endRadius: s * 0.46 * iconScale, options: [])
    }
    ctx.restoreGState()

    // Blood drop silhouette.
    let drop = NSBezierPath()
    drop.move(to: P(0.50, 0.07))
    drop.curve(to: P(0.80, 0.60), controlPoint1: P(0.57, 0.20), controlPoint2: P(0.80, 0.40))
    drop.curve(to: P(0.50, 0.90), controlPoint1: P(0.80, 0.766), controlPoint2: P(0.666, 0.90))
    drop.curve(to: P(0.20, 0.60), controlPoint1: P(0.334, 0.90), controlPoint2: P(0.20, 0.766))
    drop.curve(to: P(0.50, 0.07), controlPoint1: P(0.20, 0.40), controlPoint2: P(0.43, 0.20))
    drop.close()

    // Gradient fill plus a soft upper-left sheen.
    ctx.saveGState()
    drop.addClip()
    let dropGrad = NSGradient(colors: [
        NSColor(srgbRed: 1.0, green: 0.40, blue: 0.47, alpha: 1.0),
        NSColor(srgbRed: 0.72, green: 0.055, blue: 0.16, alpha: 1.0),
    ])!
    dropGrad.draw(in: drop, angle: -90)
    let hlColors = [
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.34).cgColor,
        NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.0).cgColor,
    ] as CFArray
    if let hl = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: hlColors, locations: [0.0, 1.0]) {
        let hc = P(0.42, 0.46)
        ctx.drawRadialGradient(hl, startCenter: hc, startRadius: 0, endCenter: hc, endRadius: s * 0.25 * iconScale, options: [])
    }
    ctx.restoreGState()

    // Glossy highlight arc.
    let gloss = NSBezierPath()
    gloss.appendArc(withCenter: P(0.50, 0.60), radius: s * 0.205 * iconScale, startAngle: 112, endAngle: 158, clockwise: false)
    gloss.lineWidth = max(1.0, s * 0.055 * iconScale)
    gloss.lineCapStyle = .round
    NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.55).setStroke()
    gloss.stroke()

    // Heartbeat pulse line with a soft glow.
    let pulsePts: [(CGFloat, CGFloat)] = [
        (0.26, 0.66), (0.36, 0.66), (0.41, 0.73), (0.47, 0.48),
        (0.53, 0.80), (0.59, 0.66), (0.65, 0.66), (0.75, 0.66),
    ]
    let pulse = NSBezierPath()
    for (i, pt) in pulsePts.enumerated() {
        let p = P(pt.0, pt.1)
        if i == 0 { pulse.move(to: p) } else { pulse.line(to: p) }
    }
    pulse.lineCapStyle = .round
    pulse.lineJoinStyle = .round
    NSColor(srgbRed: 1.0, green: 0.56, blue: 0.63, alpha: 0.30).setStroke()
    pulse.lineWidth = max(2.0, s * 0.14 * iconScale)
    pulse.stroke()
    NSColor(srgbRed: 1.0, green: 0.96, blue: 0.965, alpha: 0.98).setStroke()
    pulse.lineWidth = max(1.2, s * 0.072 * iconScale)
    pulse.stroke()

    // Subtle rim light on the squircle.
    let rim = NSBezierPath(
        roundedRect: rect.insetBy(dx: s * 0.01, dy: s * 0.01),
        xRadius: corner * 0.94,
        yRadius: corner * 0.94
    )
    NSColor(white: 1.0, alpha: 0.14).setStroke()
    rim.lineWidth = max(1.0, s * 0.012)
    rim.stroke()

    NSGraphicsContext.restoreGraphicsState()
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: URL(fileURLWithPath: path))
}

let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]
for (name, px) in sizes {
    try drawIcon(size: px, path: "\(outDir)/\(name)")
}
print("Generated iconset at \(outDir)")
