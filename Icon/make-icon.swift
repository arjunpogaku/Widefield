// Draws the app icon: three glowing panels with the side ones turned towards you.
// Run with: swift Icon/make-icon.swift   It writes Icon/AppIcon.icns and Icon/icon.png.
import AppKit

let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func colour(_ hex: Int, _ alpha: Double = 1) -> CGColor {
    CGColor(
        colorSpace: rgb,
        components: [Double(hex >> 16 & 255) / 255, Double(hex >> 8 & 255) / 255, Double(hex & 255) / 255, alpha].map { CGFloat($0) })!
}
func fade(_ colours: [CGColor]) -> CGGradient { CGGradient(colorsSpace: rgb, colors: colours as CFArray, locations: nil)! }

/// A shape with straight sides and rounded corners.
func panel(_ p: [CGPoint], radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: (p[0].x + p[3].x) / 2, y: (p[0].y + p[3].y) / 2))
    for i in 0..<4 { path.addArc(tangent1End: p[i], tangent2End: p[(i + 1) % 4], radius: radius) }
    path.closeSubpath()
    return path
}

/// Everything is laid out on a 1024 grid, with the margins macOS icons have.
func draw(_ c: CGContext, size: CGFloat) {
    c.scaleBy(x: size / 1024, y: size / 1024)
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824),
        shape = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * size / 1024), blur: 24 * size / 1024, color: colour(0x000000, 0.35))
    c.addPath(shape)
    c.setFillColor(colour(0x101827))
    c.fillPath()
    c.restoreGState()

    c.saveGState()
    c.addPath(shape)
    c.clip()
    c.drawLinearGradient(
        fade([colour(0x26345C), colour(0x0B1020)]), start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // Light from the panels falls into the room behind them.
    c.drawRadialGradient(
        fade([colour(0x5B7CFF, 0.55), colour(0x5B7CFF, 0)]), startCenter: CGPoint(x: 512, y: 520), startRadius: 0,
        endCenter: CGPoint(x: 512, y: 520), endRadius: 430, options: [])

    let left = [CGPoint(x: 172, y: 742), CGPoint(x: 334, y: 690), CGPoint(x: 334, y: 354), CGPoint(x: 172, y: 302)]
    let right = left.map { CGPoint(x: 1024 - $0.x, y: $0.y) }
    let middle = [CGPoint(x: 362, y: 690), CGPoint(x: 662, y: 690), CGPoint(x: 662, y: 354), CGPoint(x: 362, y: 354)]
    let looks: [([CGPoint], [CGColor], CGPoint, CGPoint)] = [
        (left, [colour(0x7C5CFF), colour(0x4B7BFF)], CGPoint(x: 172, y: 742), CGPoint(x: 334, y: 354)),
        (right, [colour(0x18C6D9), colour(0x3C8DFF)], CGPoint(x: 852, y: 742), CGPoint(x: 690, y: 354)),
        (middle, [colour(0xFFFFFF), colour(0xCFE0FF)], CGPoint(x: 512, y: 690), CGPoint(x: 512, y: 354)),
    ]
    for (points, colours, from, to) in looks {
        let path = panel(points, radius: 26)
        c.saveGState()
        c.setShadow(offset: .zero, blur: 36 * size / 1024, color: colour(0x6F94FF, 0.6))
        c.addPath(path)
        c.setFillColor(colours[1])
        c.fillPath()
        c.restoreGState()
        c.saveGState()
        c.addPath(path)
        c.clip()
        c.drawLinearGradient(fade(colours), start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()
    }
    // Lines of text on the page you are reading. Left out where they would only be a smudge.
    if size >= 64 {
        for (i, width) in [212.0, 180, 212, 128].enumerated() {
            c.addPath(
                CGPath(
                    roundedRect: CGRect(x: 406, y: 606 - Double(i) * 58, width: width, height: 24), cornerWidth: 12, cornerHeight: 12,
                    transform: nil))
        }
        c.setFillColor(colour(0x33436F, 0.85))
        c.fillPath()
    }
    c.restoreGState()

    // A thin light edge, as on glass.
    c.addPath(CGPath(roundedRect: tile.insetBy(dx: 2, dy: 2), cornerWidth: 184, cornerHeight: 184, transform: nil))
    c.setStrokeColor(colour(0xFFFFFF, 0.14))
    c.setLineWidth(4)
    c.strokePath()
}
func png(_ size: Int) -> Data {
    let c = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    draw(c, size: CGFloat(size))
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

let set = FileManager.default.temporaryDirectory.appending(path: "AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try png(size).write(to: set.appending(path: "icon_\(size)x\(size).png"))
    try png(size * 2).write(to: set.appending(path: "icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", folder.appending(path: "AppIcon.icns").path]
try tool.run()
tool.waitUntilExit()
try FileManager.default.removeItem(at: set)
try png(512).write(to: folder.appending(path: "icon.png"))
print(tool.terminationStatus == 0 ? "Icon made" : "iconutil failed")
