// Draws the three 1024 px layers of Resources/AppIcon.icon. Needed only to change the icon:
// swift scripts/make-icon.swift Resources/AppIcon.icon/Assets
// build.sh compiles the .icon; it can also be opened in Icon Composer.
// The picture: one monitor that shows two sources, blue and orange. The foot is one piece of metal that catches their light.
import AppKit

let out = CommandLine.arguments[1]
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let screen = CGRect(x: 112, y: 336, width: 800, height: 520), middle: CGFloat = 512

struct Source { let ramp: [UInt32]; let light, deep: UInt32 }
let blue = Source(ramp: [0x1DA9F2, 0x1478F5, 0x1C57E2], light: 0x58DCFB, deep: 0x2436CF)
let orange = Source(ramp: [0xFFA029, 0xFF7A1F, 0xF45F17], light: 0xFFD063, deep: 0xE8430F)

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

// The gradient of one glass or metal part: light in the upper left corner, deep colour at the bottom.
func paint(_ c: CGContext, _ part: CGRect, _ source: Source) {
    let size = max(part.width, part.height)
    linear(c, source.ramp, point(part.minX, part.maxY), point(part.midX + part.width * 0.1, part.minY))
    glow(c, source.light, 0.6, point(part.minX + part.width * 0.12, part.maxY - part.height * 0.06), size * 0.55)
    glow(c, source.deep, 0.5, point(part.midX, part.minY), size * 0.45)
}

// A calm slate background, a little lighter at the top.
layer("background") { c in
    linear(c, [0x5F6F94, 0x2F3B5A], point(512, 1024), point(512, 0))
    glow(c, 0x95A3C4, 0.3, point(512, 980), 620)
}

// The left half is blue, the right half is its mirror image in orange.
layer("picture") { c in
    c.addPath(CGPath(roundedRect: screen, cornerWidth: 116, cornerHeight: 116, transform: nil)); c.clip()
    let half = CGRect(x: screen.minX, y: screen.minY, width: screen.width / 2, height: screen.height)
    c.saveGState(); c.clip(to: half); paint(c, half, blue); c.restoreGState()
    c.translateBy(x: 2 * middle, y: 0); c.scaleBy(x: -1, y: 1)
    c.clip(to: half); paint(c, half, orange)
}

// The light falls from the screen and fades towards the base, so the corners stay plain metal.
// The two colours do not overlap much: blue mixed with orange would turn pink.
layer("foot") { c in
    let p = CGMutablePath(), base: CGFloat = 176, corner = base + 26, half: CGFloat = 180, neck = half * 0.57
    p.move(to: point(512 - neck, 400))
    p.addCurve(to: point(520 - half, corner), control1: point(508 - neck, 330), control2: point(552 - half, corner + 26))
    p.addCurve(to: point(532 - half, base), control1: point(506 - half, corner - 12), control2: point(514 - half, base))
    p.addLine(to: point(492 + half, base))
    p.addCurve(to: point(504 + half, corner), control1: point(510 + half, base), control2: point(518 + half, corner - 12))
    p.addCurve(to: point(512 + neck, 400), control1: point(472 + half, corner + 26), control2: point(516 + neck, 330))
    p.closeSubpath()
    c.addPath(p); c.clip()
    paint(c, p.boundingBoxOfPath, Source(ramp: [0xEEF2FA, 0xD3DAE8, 0xB2BCD0], light: 0xFFFFFF, deep: 0x97A3BC))
    glow(c, 0x3E95FF, 0.5, point(418, 326), 110); glow(c, 0xFF9238, 0.45, point(606, 326), 110)
    c.drawLinearGradient(gradient([color(0x0A0B20, 0.45), color(0x0A0B20, 0)]), start: point(0, 340), end: point(0, 235), options: [.drawsBeforeStartLocation])
}
