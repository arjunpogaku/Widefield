import AppKit
import SwiftUI

/// Where one screen floats, measured from the main one, in degrees, and how big it is compared with the others.
struct Spot: Codable, Equatable { var yaw = 0.0, pitch = 0.0, scale = 1.0 }

struct Choices: Codable, Equatable {
    var screens = 3, width = 48.0, diagonal = 57.0, extraDelay = 0.012, brightness = 1.0, auto = true, version: Int? = 3
    var text = 1440.0, spots: [String: [Spot]] = [:], room = Room.Mode.off, roomLight = 0.45, bring = true, pointer = 1.4, dim = false,
        chair = false, sharp = 0.35, zoom = 2.0, dark: [Int] = [], tall: [Int] = [], steady = true
    init() {}
    /// Settings saved by an older version lack the newer ones. Those keep their usual value, and nothing the user chose is lost.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ v: inout T) { if let x = try? c.decodeIfPresent(T.self, forKey: k) { v = x } }
        get(.screens, &screens)
        get(.width, &width)
        get(.diagonal, &diagonal)
        get(.extraDelay, &extraDelay)
        get(.brightness, &brightness)
        get(.auto, &auto)
        version = try? c.decodeIfPresent(Int.self, forKey: .version)
        get(.text, &text)
        get(.spots, &spots)
        get(.room, &room)
        get(.roomLight, &roomLight)
        get(.bring, &bring)
        get(.pointer, &pointer)
        get(.dim, &dim)
        get(.chair, &chair)
        get(.sharp, &sharp)
        get(.zoom, &zoom)
        get(.dark, &dark)
        get(.tall, &tall)
        get(.steady, &steady)
    }

    /// The part that needs the Mac's screens to change.
    struct Arrangement: Equatable { let screens: Int, text: Double, spots: [String: [Spot]], tall: Set<Int> }
    var arrangement: Arrangement { .init(screens: screens, text: text, spots: spots, tall: Set(tall)) }

    /// Brings settings from an older version up to date.
    func updated() -> Choices {
        var c = self
        // The viewing angle was once moved to fight a room that looked bent. That is fixed, so start from the glasses' own number.
        if (version ?? 1) < 2 { c.diagonal = Lens.glasses }
        // Raising it was also a way to fit a whole screen in view. A smaller size looks exactly the same, and keeps screens still in the room.
        if (version ?? 1) < 3 {
            if c.diagonal != Lens.glasses {
                let k = tan(Lens.glasses * .pi / 360) / tan(c.diagonal * .pi / 360)
                let width = min(60, max(28, 2 * atan(tan(c.width * .pi / 360) * k) * 180 / .pi))
                c.scale(to: width)
                c.diagonal = Lens.glasses
            }
            // 2.5 stretches macOS's letters. At 2 they are shown exactly as they were drawn.
            if c.zoom == 2.5 { c.zoom = 2 }
        }
        c.version = 3
        return c
    }
    /// Another size for all screens. Ones that were moved keep their arrangement.
    mutating func scale(to new: Double) {
        let k = (new + Workspace.gap) / (width + Workspace.gap)
        spots = spots.mapValues { $0.map { Spot(yaw: $0.yaw * k, pitch: $0.pitch * k, scale: $0.scale) } }
        width = new
    }
    /// Reading sizes, in glasses dots to a point. Whole and half steps keep the letters even.
    static let zooms = [1.5, 2, 2.5, 3, 3.5, 4, 5]
    func zoom(_ step: Int) -> Double {
        let now = Self.zooms.indices.min { abs(Self.zooms[$0] - zoom) < abs(Self.zooms[$1] - zoom) }!
        return Self.zooms[max(0, min(Self.zooms.count - 1, now + step))]
    }
}

/// The laptop's own backlight. Uses a macOS part that isn't documented; if it's missing, nothing happens.
enum Laptop {
    private static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW),
        key = "laptopLight"
    private static var id: CGDirectDisplayID? { Screens.online().first { CGDisplayIsBuiltin($0) != 0 } }
    static var light: Float? {
        get {
            guard let d = id, let f = dlsym(lib, "DisplayServicesGetBrightness") else { return nil }
            var v: Float = 0
            return unsafeBitCast(f, to: (@convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32).self)(d, &v) == 0 ? v : nil
        }
        set {
            guard let v = newValue, let d = id, let f = dlsym(lib, "DisplayServicesSetBrightness") else { return }
            _ = unsafeBitCast(f, to: (@convention(c) (UInt32, Float) -> Int32).self)(d, v)
        }
    }
    static func dim() {
        guard UserDefaults.standard.object(forKey: key) == nil, let l = light, l > 0.02 else { return }
        UserDefaults.standard.set(l, forKey: key)
        light = 0
    }
    /// Also called when the app starts, in case it crashed while the laptop was dark. If you turned it up yourself, that stays.
    static func restore() {
        guard let l = UserDefaults.standard.object(forKey: key) as? Float else { return }
        if let now = light, now < 0.02 { light = l }
        if light != nil { UserDefaults.standard.removeObject(forKey: key) }
    }
}

/// A picture that shows what the glasses do with single dots. The app sends it untouched, so anything smeared happened after the Mac.
@MainActor enum Card {
    static func make(_ r: Renderer, _ size: CGSize) -> MTLTexture? {
        let w = Int(size.width), h = Int(size.height)
        guard
            let c = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            let d = c.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        func write(_ s: String, _ x: Double, _ y: Double, _ f: Double, _ k: NSColor = .white) {
            (s as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: f), .foregroundColor: k])
        }
        NSColor.black.setFill()
        CGRect(origin: .zero, size: size).fill()
        NSColor.white.setStroke()
        let b = NSBezierPath(rect: CGRect(x: 0.5, y: 0.5, width: size.width - 1, height: size.height - 1))
        b.lineWidth = 1
        b.stroke()
        let mx = size.width / 2, my = size.height / 2
        write(
            "1.  Is the box in the middle as bright as the band around it, or brighter?  Any light and dark waves?", mx - 640, my + 420, 27)
        write("2.  Which box shows separate lines?", mx - 520, my + 160, 27)
        for (i, s) in ["A", "B", "C", "D", "E"].enumerated() { write(s, mx - 455 + Double(i) * 210, my + 110, 27) }
        write("3.  Which is the smallest line you can read easily?", mx - 520, my - 130, 27)
        for (i, n) in [16.0, 20, 24, 28, 34].enumerated() {
            write("\(i + 1)   The quick brown fox jumps over 13 lazy dogs", mx - 420, my - 180 - Double(i) * 52, n)
        }
        NSGraphicsContext.restoreGraphicsState()
        func dots(_ x0: Int, _ x1: Int, _ y0: Int, _ y1: Int, _ on: (Int, Int) -> Bool) {
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let i = (y * w + x) * 4, v: UInt8 = on(x, y) ? 255 : 0
                    d[i] = v
                    d[i + 1] = v
                    d[i + 2] = v
                    d[i + 3] = 255
                }
            }
        }
        // Lines one dot wide, right across, and lines four dots wide in the box. Both are half white, so from afar they are equally bright,
        // even for blurry eyes. If the glasses resize the picture, the thin lines mix to a dark grey and the box stands out, or waves appear.
        dots(0, w, h / 2 - 390, h / 2 - 250) { x, _ in x % 2 == 0 }
        dots(w / 2 - 160, w / 2 + 160, h / 2 - 355, h / 2 - 285) { x, _ in (x - w / 2 + 160) / 4 % 2 == 0 }
        for (k, n) in [1, 2, 3, 4, 6].enumerated() {
            let x0 = w / 2 - 520 + k * 210
            dots(x0, x0 + 144, h / 2 - 100, h / 2 + 60) { x, _ in (x - x0) / n % 2 == 0 }
        }
        let t = r.device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false))
        t?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: d, bytesPerRow: w * 4)
        return t
    }
}

/// A short message for the glasses.
@MainActor enum Sign {
    static func make(_ text: String, _ r: Renderer) -> Renderer.Note? {
        let
            a = NSAttributedString(
                string: text, attributes: [.font: NSFont.systemFont(ofSize: 26, weight: .medium), .foregroundColor: NSColor.white]),
            t = a.size(), w = Int(t.width) + 56, h = Int(t.height) + 28
        guard
            let c = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        NSColor(srgbRed: 0.1, green: 0.12, blue: 0.15, alpha: 0.95).setFill()
        NSBezierPath(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), xRadius: Double(h) / 2, yRadius: Double(h) / 2).fill()
        a.draw(at: CGPoint(x: 28, y: 14))
        NSGraphicsContext.restoreGraphicsState()
        guard let d = c.data,
            let x = r.device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false))
        else { return nil }
        x.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: d, bytesPerRow: w * 4)
        return .init(image: x, size: CGSize(width: w, height: h))
    }
}
