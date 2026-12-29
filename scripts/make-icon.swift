// Draws the three 1024 px layers of Resources/AppIcon.icon. Needed only to change the icon:
// swift scripts/make-icon.swift Resources/AppIcon.icon/Assets
// build.sh compiles the .icon; it can also be opened in Icon Composer.
// The picture: one monitor that shows two sources, blue and orange. The foot is one piece of metal that catches their light.
import AppKit

let out = CommandLine.arguments[1]
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let screen = CGRect(x: 122, y: 336, width: 780, height: 510), middle: CGFloat = 512

struct Source { let ramp: [UInt32]; let light, deep, room: UInt32 }
let blue = Source(ramp: [0x22C3F0, 0x1478F5, 0x2436CF], light: 0x6FE6FF, deep: 0x2A22B8, room: 0x1F8CFF)
let orange = Source(ramp: [0xFFB52E, 0xFF7A1F, 0xE8430F], light: 0xFFDC7A, deep: 0xC92F0A, room: 0xFF6A1F)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func gradient(_ colors: [CGColor]) -> CGGradient { CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)! }
func linear(_ c: CGContext, _ colors: [UInt32], _ from: CGPoint, _ to: CGPoint) {
    c.drawLinearGradient(gradient(colors.map { color($0) }), start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
func glow(_ c: CGContext, _ hex: UInt32, _ alpha: CGFloat, _ center: CGPoint, _ radius: CGFloat) {
    c.drawRadialGradient(gradient([color(hex, alpha), color(hex, 0)]), startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
}
func layer(_ name: String, _ draw: (CGContext) -> Void) {
    let c = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    draw(c)
    try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
}

// A dark room, lit by the two pictures.
layer("background") { c in
    linear(c, [0x20243A, 0x0A0B14], point(512, 1024), point(512, 0))
    glow(c, blue.room, 0.5, point(250, 390), 470); glow(c, orange.room, 0.42, point(774, 390), 470)
}

layer("picture") { c in
    c.addPath(CGPath(roundedRect: screen, cornerWidth: 112, cornerHeight: 112, transform: nil)); c.clip()
    for (source, edge, x) in [(blue, screen.minX, CGFloat(0)), (orange, screen.maxX, middle)] {
        c.saveGState(); c.clip(to: CGRect(x: x, y: 0, width: 512, height: 1024))
        linear(c, source.ramp, point(edge, screen.maxY), point(middle + (middle - edge) * 0.1, screen.minY))
        glow(c, source.light, 0.6, point(edge + (middle - edge) * 0.15, screen.maxY - 30), 280)
        glow(c, source.deep, 0.55, point((edge + middle) / 2, screen.minY), 260)
        c.restoreGState()
    }
}

// The light falls from the screen and fades towards the base, so the corners stay plain metal.
// The two colours do not overlap much: blue mixed with orange would turn pink.
layer("foot") { c in
    let p = CGMutablePath(), base: CGFloat = 176, corner = base + 26
    p.move(to: point(412, 400)); p.addLine(to: point(412, 336))
    p.addCurve(to: point(340, corner), control1: point(408, 262), control2: point(372, corner + 26))
    p.addCurve(to: point(352, base), control1: point(326, corner - 12), control2: point(334, base))
    p.addLine(to: point(672, base))
    p.addCurve(to: point(684, corner), control1: point(690, base), control2: point(698, corner - 12))
    p.addCurve(to: point(612, 336), control1: point(652, corner + 26), control2: point(616, 262))
    p.addLine(to: point(612, 400)); p.closeSubpath()
    c.addPath(p); c.clip()
    linear(c, [0x9AA2B8, 0xB9C1D2], point(0, 336), point(0, base))
    glow(c, 0x3E95FF, 0.85, point(418, 318), 130); glow(c, 0xFF9238, 0.75, point(606, 318), 130)
    c.drawLinearGradient(gradient([color(0x0A0B20, 0.45), color(0x0A0B20, 0)]), start: point(0, 340), end: point(0, 235), options: [.drawsBeforeStartLocation])
}
