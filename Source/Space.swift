import CoreGraphics
import Foundation
import QuartzCore
import simd

// Everything about where things are in the room. No drawing here, so it can be tested and reused on iPhone.
// Room axes: x right, y up, z straight ahead. Angles in degrees: yaw + is right, pitch + is up.

enum HeadView {
    static func matrix(q: simd_quatd, rate: SIMD3<Double>, mount: simd_quatd, yawZero h: Double, ahead: Double) -> simd_double3x3 {
        let speed = simd_length(rate)
        let turned = speed * ahead > 1e-9 ? q * simd_quatd(angle: speed * ahead, axis: rate / speed) : q
        let head = turned * mount
        let eye = simd_double3x3(columns: (head.act([1, 0, 0]), head.act([0, -1, 0]), head.act([0, 0, 1])))
        return eye.transpose * room(h)
    }
    /// Room axes in the tracker's own axes, for a room whose front is at heading `h`.
    static func room(_ h: Double) -> simd_double3x3 {
        simd_double3x3(columns: (SIMD3(sin(h), -cos(h), 0), SIMD3(0, 0, 1), SIMD3(cos(h), sin(h), 0)))
    }
    /// For looking around with the mouse when there is no head tracking.
    static func matrix(yaw: Double, pitch: Double) -> simd_double3x3 {
        let a = yaw * .pi / 180, b = pitch * .pi / 180
        let right = SIMD3(cos(a), 0, -sin(a)), ahead = SIMD3(sin(a) * cos(b), sin(b), cos(a) * cos(b))
        let up = SIMD3(-sin(a) * sin(b), cos(b), -cos(a) * sin(b))
        return simd_double3x3(rows: [right, up, ahead])
    }
    static func angles(_ v: simd_double3x3) -> (yaw: Double, pitch: Double) {
        let f = v.transpose * SIMD3(0, 0, 1)
        return (atan2(f.x, f.z) * 180 / .pi, asin(max(-1, min(1, f.y))) * 180 / .pi)
    }
}

/// Which way the head points, and where the eyes are. The eyes sit in front of and above the point the head turns
/// about, so turning also carries them a few centimetres. Without this, nearby windows seem to slide by about 5%.
struct Look {
    var m: simd_double3x3  // room axes -> view axes
    var eye = SIMD3<Double>(repeating: 0)  // metres from where the eyes are when looking straight ahead
    static let neck = SIMD3<Double>(0, 0.075, 0.10)
    static let still = Look(m: matrix_identity_double3x3)
    /// Both eyes get the same picture, so every window looks about this far away whatever its size. Windows must shift by
    /// as much as a real thing at that distance would, or they seem to slide against the room behind them.
    static let pictureDistance = 4.0
    func eye(for distance: Double) -> SIMD3<Double> { eye * (distance / Self.pictureDistance) }
    init(m: simd_double3x3, neck: Bool = false) {
        self.m = m
        if neck { eye = m.transpose * Self.neck - Self.neck }
    }
}

struct Place: Codable, Equatable {
    var yaw = 0.0, pitch = 0.0, distance = 2.0
    static let near = 0.7, far = 6.0

    static func wrap(_ d: Double) -> Double { remainder(d, 360) }

    var center: SIMD3<Double> {
        let a = yaw * .pi / 180, b = pitch * .pi / 180
        return distance * SIMD3(sin(a) * cos(b), sin(b), cos(a) * cos(b))
    }
    /// The window's own right and up directions. It always faces the wearer.
    var axes: (right: SIMD3<Double>, up: SIMD3<Double>) {
        let a = yaw * .pi / 180, b = pitch * .pi / 180
        return (SIMD3(cos(a), 0, -sin(a)), SIMD3(-sin(a) * sin(b), cos(b), -cos(a) * sin(b)))
    }
    init(yaw: Double = 0, pitch: Double = 0, distance: Double = 2) {
        self.yaw = yaw
        self.pitch = pitch
        self.distance = distance
    }
    init(toward d: SIMD3<Double>, distance: Double) {
        let n = simd_normalize(d)
        self.init(yaw: atan2(n.x, n.z) * 180 / .pi, pitch: asin(max(-1, min(1, n.y))) * 180 / .pi, distance: distance)
    }
}

/// The lens the room is drawn through. Matching the glasses' real viewing angle is what makes
/// windows stay still in the room when the head turns.
struct Lens: Equatable {
    var size: CGSize
    var diagonal: Double  // degrees
    /// 1 is life-size. Less shows more of the room, smaller, like a wide camera lens. Only used with the camera view.
    var zoom = 1.0
    var focal: Double { hypot(size.width, size.height) / 2 / tan(diagonal * .pi / 360) * zoom }
    var halfAngles: (x: Double, y: Double) { (atan(size.width / 2 / focal) * 180 / .pi, atan(size.height / 2 / focal) * 180 / .pi) }

    /// The real viewing angle of XREAL One series glasses, corner to corner.
    static let glasses = 57.0
    /// Window points per metre: one window point covers one screen pixel at 2 m.
    static let pointsPerMetre = 1013.0

    /// Maps a point in a window (from its bottom left) to the screen (from its bottom left).
    /// Nil when any of the window is beside or behind the wearer.
    func mapping(_ p: Place, _ window: CGSize, look: Look) -> simd_double3x3? {
        let (r, u) = p.axes, k = 1 / Self.pointsPerMetre, w = window.width, h = window.height, view = look.m
        let corner = p.center - look.eye(for: p.distance) - r * (w * k / 2) - u * (h * k / 2)
        let R = view * r * k, U = view * u * k, O = view * corner
        for (x, y) in [(0.0, 0.0), (w, 0), (0, h), (w, h)] where (O + R * x + U * y).z < 0.1 { return nil }
        let K = simd_double3x3(rows: [[focal, 0, size.width / 2], [0, focal, size.height / 2], [0, 0, 1]])
        return K * simd_double3x3(columns: (R, U, O))
    }
    /// The same mapping as a Core Animation transform for a layer whose anchor is its middle and whose position is (0, 0).
    /// Measured from the middle, it doesn't depend on the window's size, so resizing can never make it jump.
    static func transform(_ m: simd_double3x3, _ window: CGSize, height: Double, flipped: Bool) -> CATransform3D {
        var g = m * simd_double3x3(rows: [[1, 0, window.width / 2], [0, 1, window.height / 2], [0, 0, 1]])
        if flipped { g = simd_double3x3(rows: [[1, 0, 0], [0, -1, height], [0, 0, 1]]) * g * simd_double3x3(diagonal: [1, -1, 1]) }
        g = g * (1 / g[2][2])
        var t = CATransform3DIdentity
        t.m11 = g[0][0]
        t.m12 = g[0][1]
        t.m14 = g[0][2]
        t.m21 = g[1][0]
        t.m22 = g[1][1]
        t.m24 = g[1][2]
        t.m41 = g[2][0]
        t.m42 = g[2][1]
        t.m44 = g[2][2]
        t.m33 = 0.0001
        return t
    }
    static func apply(_ m: simd_double3x3, _ p: CGPoint) -> CGPoint {
        let q = m * SIMD3(p.x, p.y, 1)
        return CGPoint(x: q.x / q.z, y: q.y / q.z)
    }
    /// Direction in the room under a point on the screen.
    func ray(_ p: CGPoint, look: Look) -> SIMD3<Double> {
        look.m.transpose * simd_normalize(SIMD3((p.x - size.width / 2) / focal, (p.y - size.height / 2) / focal, 1))
    }
    /// The place `distance` metres away that is under a point on the screen.
    func place(under p: CGPoint, look: Look, distance d: Double) -> Place {
        let r = ray(p, look: look), e = look.eye(for: d), b = simd_dot(e, r), c = simd_length_squared(e) - d * d
        return Place(toward: e + r * (-b + sqrt(max(0, b * b - c))), distance: d)
    }
    /// Diagonal viewing angle, from how far the head has to turn to carry something between two points `half` either side of the middle.
    static func diagonal(turned degrees: Double, half: Double, size: CGSize) -> Double {
        let f = half / tan(degrees * .pi / 360)
        return 2 * atan(hypot(size.width, size.height) / 2 / f) * 180 / .pi
    }
}

/// Angular size and arrangement of windows.
enum Layout {
    static func span(_ s: CGSize, _ distance: Double) -> (w: Double, h: Double) {
        func a(_ x: Double) -> Double { 2 * atan(x / 2 / Lens.pointsPerMetre / distance) * 180 / .pi }
        return (a(s.width), a(s.height))
    }
    static func overlaps(_ a: Place, _ sa: CGSize, _ b: Place, _ sb: CGSize, gap: Double = 1) -> Bool {
        let x = span(sa, a.distance), y = span(sb, b.distance)
        return abs(Place.wrap(a.yaw - b.yaw)) < (x.w + y.w) / 2 + gap && abs(a.pitch - b.pitch) < (x.h + y.h) / 2 + gap
    }
    /// The free place closest to where the wearer is looking.
    static func freeSpot(_ size: CGSize, distance: Double, near yaw: Double, others: [(Place, CGSize)]) -> Place {
        for step in 0..<90 {
            for side in step == 0 ? [1.0] : [1.0, -1.0] {
                let p = Place(yaw: Place.wrap(yaw + side * Double(step) * 2), pitch: 1.5, distance: distance)
                if !others.contains(where: { overlaps(p, size, $0.0, $0.1) }) { return p }
            }
        }
        return Place(yaw: yaw, pitch: 1.5, distance: distance)
    }
    /// Lines a dropped window up with its neighbours when it is nearly there already.
    static func snap(_ p: Place, _ s: CGSize, others: [(Place, CGSize)], reach: Double = 1.6, gap: Double = 1.2) -> Place {
        var out = p
        let a = span(s, p.distance)
        var bestY = reach, bestX = reach
        for (q, t) in others {
            let b = span(t, q.distance), dx = Place.wrap(p.yaw - q.yaw), side = (a.w + b.w) / 2 + gap
            guard abs(dx) < side + reach + 4, abs(p.pitch - q.pitch) < (a.h + b.h) / 2 + gap + reach else { continue }
            for (mine, theirs) in [(0, 0), (a.h / 2, b.h / 2), (-a.h / 2, -b.h / 2)] {  // middles, tops, bottoms
                let d = q.pitch + theirs - (p.pitch + mine)
                if abs(d) < bestY {
                    bestY = abs(d)
                    out.pitch = p.pitch + d
                }
            }
            for target in [side, -side] {
                let d = target - dx
                if abs(d) < bestX {
                    bestX = abs(d)
                    out.yaw = Place.wrap(p.yaw + d)
                }
            }
        }
        return out
    }
    /// Puts windows side by side in an arc, centred on `yaw`, wrapping to a second row when it gets too wide.
    static func arc(_ sizes: [CGSize], distance: Double, around yaw: Double) -> [Place] {
        guard !sizes.isEmpty else { return [] }
        let spans = sizes.map { span($0, distance) }, gap = 2.0
        var rows: [[Int]] = [[]], width = 0.0
        for i in sizes.indices {
            if width + spans[i].w > 200, !rows[rows.count - 1].isEmpty {
                rows.append([])
                width = 0
            }
            rows[rows.count - 1].append(i)
            width += spans[i].w + gap
        }
        var out = [Place](repeating: Place(), count: sizes.count), pitch = 1.5
        for (n, row) in rows.enumerated() {
            let tall = row.map { spans[$0].h }.max()!
            if n > 0 { pitch += tall / 2 + gap }
            var x = -(row.map { spans[$0].w }.reduce(0, +) + gap * Double(row.count - 1)) / 2
            for i in row {
                out[i] = Place(yaw: Place.wrap(yaw + x + spans[i].w / 2), pitch: pitch, distance: distance)
                x += spans[i].w + gap
            }
            pitch += tall / 2
        }
        return out
    }
}
