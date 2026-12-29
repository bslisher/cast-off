// Draws Cast Off's app icon: a crisp white eject emblem rising above a deep-navy & teal sea.
// Matches the nautical palette of docs/index.html (#0e203f sky, #117f94 sea, #eaf7f7 foam, #e5383b bobber).
// Usage: swift Resources/make-icon.swift <output.png>
import AppKit

guard CommandLine.arguments.count > 1 else {
    fputs("Usage: swift Resources/make-icon.swift <output.png>\n", stderr)
    exit(1)
}

let outputPath = CommandLine.arguments[1]
let size: CGFloat = 1024
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
), let graphicsContext = NSGraphicsContext(bitmapImageRep: rep) else {
    fputs("Failed to initialize graphics context\n", stderr)
    exit(1)
}

NSGraphicsContext.current = graphicsContext
let cg = graphicsContext.cgContext

func rgb(_ hex: UInt32, _ a: CGFloat = 1.0) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
        green: CGFloat((hex >> 8) & 0xFF) / 255.0,
        blue: CGFloat(hex & 0xFF) / 255.0,
        alpha: a
    )
}

// Apple macOS icon grid: 824×824 squircle tile inset by 100pt.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)

// Outer soft drop shadow
NSGraphicsContext.saveGraphicsState()
let tileShadow = NSShadow()
tileShadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
tileShadow.shadowBlurRadius = 24
tileShadow.shadowOffset = NSSize(width: 0, height: -10)
tileShadow.set()
rgb(0x0E203F).setFill()
tilePath.fill()
NSGraphicsContext.restoreGraphicsState()

// Clip interior to rounded tile
NSGraphicsContext.saveGraphicsState()
tilePath.addClip()

// Sky gradient (top half)
if let skyGrad = NSGradient(colors: [rgb(0x0A1730), rgb(0x132B52), rgb(0x124D6A)]) {
    skyGrad.draw(in: tile, angle: -90)
}

// Back wave swell
let backWave = NSBezierPath()
backWave.move(to: NSPoint(x: tile.minX - 20, y: tile.minY))
backWave.line(to: NSPoint(x: tile.minX - 20, y: tile.minY + 335))
backWave.curve(
    to: NSPoint(x: tile.midX, y: tile.minY + 330),
    controlPoint1: NSPoint(x: tile.minX + 140, y: tile.minY + 395),
    controlPoint2: NSPoint(x: tile.midX - 120, y: tile.minY + 275)
)
backWave.curve(
    to: NSPoint(x: tile.maxX + 20, y: tile.minY + 345),
    controlPoint1: NSPoint(x: tile.midX + 150, y: tile.minY + 385),
    controlPoint2: NSPoint(x: tile.maxX - 120, y: tile.minY + 315)
)
backWave.line(to: NSPoint(x: tile.maxX + 20, y: tile.minY))
backWave.close()
rgb(0x1C98AB, 0.85).setFill()
backWave.fill()

// Front sea body with wave crest
let frontWave = NSBezierPath()
frontWave.move(to: NSPoint(x: tile.minX - 20, y: tile.minY))
frontWave.line(to: NSPoint(x: tile.minX - 20, y: tile.minY + 290))
frontWave.curve(
    to: NSPoint(x: tile.midX + 20, y: tile.minY + 286),
    controlPoint1: NSPoint(x: tile.minX + 160, y: tile.minY + 225),
    controlPoint2: NSPoint(x: tile.midX - 130, y: tile.minY + 355)
)
frontWave.curve(
    to: NSPoint(x: tile.maxX + 20, y: tile.minY + 280),
    controlPoint1: NSPoint(x: tile.midX + 170, y: tile.minY + 225),
    controlPoint2: NSPoint(x: tile.maxX - 110, y: tile.minY + 335)
)
frontWave.line(to: NSPoint(x: tile.maxX + 20, y: tile.minY))
frontWave.close()
if let seaGrad = NSGradient(colors: [rgb(0x117F94), rgb(0x0B5E73), rgb(0x084355)]) {
    seaGrad.draw(in: frontWave, angle: -90)
}

// Delicate foam highlight along the front wave crest
let crest = NSBezierPath()
crest.move(to: NSPoint(x: tile.minX - 20, y: tile.minY + 290))
crest.curve(
    to: NSPoint(x: tile.midX + 20, y: tile.minY + 286),
    controlPoint1: NSPoint(x: tile.minX + 160, y: tile.minY + 225),
    controlPoint2: NSPoint(x: tile.midX - 130, y: tile.minY + 355)
)
crest.curve(
    to: NSPoint(x: tile.maxX + 20, y: tile.minY + 280),
    controlPoint1: NSPoint(x: tile.midX + 170, y: tile.minY + 225),
    controlPoint2: NSPoint(x: tile.maxX - 110, y: tile.minY + 335)
)
crest.lineWidth = 7
rgb(0xEAF7F7, 0.45).setStroke()
crest.stroke()

// Subtle red/gold fishing bobber accent floating on the upper-right horizon
let bobberCenter = NSPoint(x: tile.maxX - 155, y: tile.minY + 315)
let bobberRadius: CGFloat = 34
let bobberRect = NSRect(
    x: bobberCenter.x - bobberRadius,
    y: bobberCenter.y - bobberRadius,
    width: bobberRadius * 2,
    height: bobberRadius * 2
)
cg.saveGState()
NSBezierPath(ovalIn: bobberRect).addClip()
rgb(0xEAF7F7).setFill()
bobberRect.fill()
rgb(0xE5383B).setFill()
NSRect(x: bobberRect.minX, y: bobberCenter.y, width: bobberRect.width, height: bobberRadius + 2).fill()
rgb(0x0E203F).setFill()
NSRect(x: bobberRect.minX, y: bobberCenter.y - 3, width: bobberRect.width, height: 6).fill()
cg.restoreGState()

// Eject emblem (bold rounded upward triangle + horizontal bar) centered in the tile
let emblemShadow = NSShadow()
emblemShadow.shadowColor = rgb(0x051020, 0.45)
emblemShadow.shadowBlurRadius = 26
emblemShadow.shadowOffset = NSSize(width: 0, height: -12)

// Rounded equilateral-ish eject triangle
func roundedTrianglePath(centerX: CGFloat, baseY: CGFloat, width: CGFloat, height: CGFloat, cornerRadius: CGFloat) -> NSBezierPath {
    let p1 = CGPoint(x: centerX, y: baseY + height)       // top apex
    let p2 = CGPoint(x: centerX + width / 2, y: baseY)    // bottom right
    let p3 = CGPoint(x: centerX - width / 2, y: baseY)    // bottom left

    let path = CGMutablePath()
    let midLeft = CGPoint(x: (p3.x + p1.x) / 2, y: (p3.y + p1.y) / 2)
    path.move(to: midLeft)
    path.addArc(tangent1End: p1, tangent2End: p2, radius: cornerRadius)
    path.addArc(tangent1End: p2, tangent2End: p3, radius: cornerRadius)
    path.addArc(tangent1End: p3, tangent2End: p1, radius: cornerRadius)
    path.closeSubpath()

    let bezier = NSBezierPath()
    path.applyWithBlock { elemPtr in
        let elem = elemPtr.pointee
        switch elem.type {
        case .moveToPoint:
            bezier.move(to: elem.points[0])
        case .addLineToPoint:
            bezier.line(to: elem.points[0])
        case .addQuadCurveToPoint:
            bezier.curve(to: elem.points[1], controlPoint1: elem.points[0], controlPoint2: elem.points[0])
        case .addCurveToPoint:
            bezier.curve(to: elem.points[2], controlPoint1: elem.points[0], controlPoint2: elem.points[1])
        case .closeSubpath:
            bezier.close()
        @unknown default:
            break
        }
    }
    return bezier
}

let triangle = roundedTrianglePath(centerX: tile.midX, baseY: 452, width: 416, height: 266, cornerRadius: 34)
let barRect = NSRect(x: tile.midX - 208, y: 318, width: 416, height: 80)
let barPath = NSBezierPath(roundedRect: barRect, xRadius: 30, yRadius: 30)

NSGraphicsContext.saveGraphicsState()
emblemShadow.set()
rgb(0xEAF7F7).setFill()
triangle.fill()
barPath.fill()
NSGraphicsContext.restoreGraphicsState()

// Subtle top-edge inner sheen on the tile
tilePath.lineWidth = 5
rgb(0xEAF7F7, 0.16).setStroke()
tilePath.stroke()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
try png.write(to: URL(fileURLWithPath: outputPath))
