import Foundation
import simd

/// A small grey picture taken from the middle of a video frame.
struct Patch {
    var width: Int, height: Int
    var pixels: [Float]

    func halved() -> Patch {
        var out = Patch(width: width / 2, height: height / 2, pixels: [])
        out.pixels.reserveCapacity(out.width * out.height)
        for y in 0..<out.height {
            for x in 0..<out.width {
                let i = 2 * y * width + 2 * x
                out.pixels.append((pixels[i] + pixels[i + 1] + pixels[i + width] + pixels[i + width + 1]) / 4)
            }
        }
        return out
    }

    /// How far the middle of the picture moved since `old`, in patch pixels (right and down are positive).
    /// Turning and zooming are measured separately so that tilting the head doesn't look like movement.
    func shift(since old: Patch) -> SIMD2<Double>? {
        var levels = [(old, self)]
        while levels.last!.0.width > 50 { levels.append((levels.last!.0.halved(), levels.last!.1.halved())) }
        var m = Motion()
        for (a, b) in levels.reversed() {
            m.x *= 2
            m.y *= 2
            for _ in 0..<15 {
                guard let step = Self.refine(a, b, m) else { return nil }
                m.x += step.x
                m.y += step.y
                m.turn += step.turn
                m.zoom += step.zoom
                if abs(step.x) + abs(step.y) + (abs(step.turn) + abs(step.zoom)) * Double(a.width) / 2 < 0.01 { break }
            }
        }
        guard abs(m.x) < Double(width) / 3, abs(m.y) < Double(height) / 3, abs(m.turn) < 0.3, abs(m.zoom) < 0.3 else { return nil }
        return [m.x, m.y]
    }

    private struct Motion { var x = 0.0, y = 0.0, turn = 0.0, zoom = 0.0 }

    /// One least-squares step: finds the extra movement that best explains the difference,
    /// while allowing for an overall brightness change.
    private static func refine(_ a: Patch, _ b: Patch, _ d: Motion) -> Motion? {
        let w = a.width, h = a.height, cx = Double(w - 1) / 2, cy = Double(h - 1) / 2
        var m = [Double](repeating: 0, count: 25), v = [Double](repeating: 0, count: 5), n = 0
        a.pixels.withUnsafeBufferPointer { pa in
            b.pixels.withUnsafeBufferPointer { pb in
                m.withUnsafeMutableBufferPointer { m in
                    v.withUnsafeMutableBufferPointer { v in
                        for y in 1..<(h - 1) {
                            for x in 1..<(w - 1) {
                                let px = Double(x) - cx, py = Double(y) - cy
                                let sx = Double(x) + d.x + d.zoom * px - d.turn * py, sy = Double(y) + d.y + d.zoom * py + d.turn * px
                                guard sx >= 0, sy >= 0, sx < Double(w - 1), sy < Double(h - 1) else { continue }
                                let ix = Int(sx), iy = Int(sy), tx = Float(sx - Double(ix)), ty = Float(sy - Double(iy))
                                let i = y * w + x, j = iy * w + ix
                                let moved =
                                    (pb[j] * (1 - tx) + pb[j + 1] * tx) * (1 - ty) + (pb[j + w] * (1 - tx) + pb[j + w + 1] * tx) * ty
                                let gx = Double(pa[i + 1] - pa[i - 1]) / 2, gy = Double(pa[i + w] - pa[i - w]) / 2
                                let g = (gx, gy, gy * px - gx * py, gx * px + gy * py, 1.0), e = Double(pa[i] - moved)
                                withUnsafeBytes(of: g) { raw in
                                    let g = raw.bindMemory(to: Double.self)
                                    for r in 0..<5 {
                                        v[r] += g[r] * e
                                        for c in r..<5 { m[r * 5 + c] += g[r] * g[c] }
                                    }
                                }
                                n += 1
                            }
                        }
                    }
                }
            }
        }
        guard n > w * h / 4 else { return nil }
        for r in 0..<5 { for c in 0..<r { m[r * 5 + c] = m[c * 5 + r] } }
        // Solve the 5 x 5 system by elimination.
        for i in 0..<5 {
            let p = (i..<5).max { abs(m[$0 * 5 + i]) < abs(m[$1 * 5 + i]) }!
            guard abs(m[p * 5 + i]) > 1e-3 else { return nil }
            if p != i {
                for c in 0..<5 { m.swapAt(p * 5 + c, i * 5 + c) }
                v.swapAt(p, i)
            }
            for r in 0..<5 where r != i {
                let k = m[r * 5 + i] / m[i * 5 + i]
                for c in i..<5 { m[r * 5 + c] -= k * m[i * 5 + c] }
                v[r] -= k * v[i]
            }
        }
        let s = (0..<5).map { v[$0] / m[$0 * 5 + $0] }
        return s.allSatisfy(\.isFinite) ? Motion(x: s[0], y: s[1], turn: s[2], zoom: s[3]) : nil
    }
}

/// What the app needs to turn a pixel into a direction and back.
struct CameraFit {
    var focal: Double  // in full-size video pixels
    var stretch = 1.0  // vertical focal length divided by horizontal
    var toSensor: simd_quatd  // camera axes -> sensor axes (x right, y down, z forward)
    var lag: Double  // seconds between the camera seeing something and the frame's timestamp

    func ray(_ p: SIMD2<Double>, size: SIMD2<Double>) -> SIMD3<Double> {
        toSensor.act(simd_normalize([(p.x - size.x / 2) / focal, (p.y - size.y / 2) / (focal * stretch), 1]))
    }
    /// Direction in camera axes for a direction in sensor axes.
    func inCamera(_ d: SIMD3<Double>) -> SIMD3<Double> { toSensor.inverse.act(d) }

    /// Where a direction (in camera axes) appears in the picture, measured from its middle.
    func project(_ d: SIMD3<Double>) -> SIMD2<Double> { SIMD2(d.x, d.y * stretch) * (focal / max(abs(d.z), 0.001)) }

    var array: [Double] { [focal, toSensor.imag.x, toSensor.imag.y, toSensor.imag.z, toSensor.real, lag, stretch] }
    init(focal: Double, stretch: Double = 1, toSensor: simd_quatd, lag: Double) {
        self.focal = focal
        self.stretch = stretch
        self.toSensor = toSensor
        self.lag = lag
    }
    init?(array a: [Double]) {
        guard a.count == 7 else { return nil }
        self.init(focal: a[0], toSensor: simd_quatd(ix: a[1], iy: a[2], iz: a[3], r: a[4]), lag: a[5])
        stretch = a[6]
    }
}

/// Compares how the picture moved with how the head turned. Turning the camera shifts the
/// picture in proportion to its focal length, so one straight-line fit gives the focal length
/// and which way the camera is mounted. Trying different delays gives the video lag.
struct Calibrator {
    struct Move { let from: Double, to: Double, shift: SIMD2<Double> }  // full-size pixels
    struct Result { let fit: CameraFit, match: Double, used: Int, focalX: Double, focalY: Double, skew: Double }
    enum Problem: Error { case tooFewFrames, notEnoughMovement, poorMatch(Double) }

    static func solve(_ moves: [Move], times: [Double], travel: [SIMD3<Double>], patchSize: SIMD2<Double>) -> Swift.Result<Result, Problem>
    {
        guard moves.count >= 150, times.count > 1000 else { return .failure(.tooFewFrames) }

        func at(_ t: Double) -> SIMD3<Double>? {
            guard t > times[0], t < times[times.count - 1] else { return nil }
            var lo = 0, hi = times.count - 1
            while hi - lo > 1 {
                let m = (lo + hi) / 2
                if times[m] <= t { lo = m } else { hi = m }
            }
            return simd_mix(travel[lo], travel[hi], SIMD3(repeating: (t - times[lo]) / max(1e-9, times[hi] - times[lo])))
        }
        struct Line { var x = SIMD3<Double>(repeating: 0), y = SIMD3<Double>(repeating: 0) }
        func turns(_ use: [Move], _ lag: Double) -> [(SIMD3<Double>, SIMD2<Double>)] {
            use.compactMap { m in
                guard let a = at(m.from - lag), let b = at(m.to - lag) else { return nil }
                return (b - a, m.shift)
            }
        }
        func fit(_ data: [(SIMD3<Double>, SIMD2<Double>)]) -> (Line, Double, Double) {
            var m = simd_double3x3(diagonal: SIMD3(repeating: 1e-6)), vx = SIMD3<Double>(repeating: 0), vy = vx
            for (w, s) in data {
                m += simd_double3x3(columns: (w * w.x, w * w.y, w * w.z))
                vx += w * s.x
                vy += w * s.y
            }
            let inv = m.inverse, line = Line(x: inv * vx, y: inv * vy)
            var left = 0.0, all = 0.0
            for (w, s) in data {
                left += simd_length_squared(s - [simd_dot(line.x, w), simd_dot(line.y, w)])
                all += simd_length_squared(s)
            }
            return (line, left / Double(max(1, data.count)), all / Double(max(1, data.count)))
        }
        func bestLag(_ use: [Move]) -> Double {
            stride(from: -0.1, through: 0.3, by: 0.002).min { fit(turns(use, $0)).1 < fit(turns(use, $1)).1 } ?? 0
        }

        // Fit, drop frames that disagree (people walking past, bad matches), fit again.
        var use = moves, lag = bestLag(moves)
        for _ in 0..<3 {
            let (line, _, _) = fit(turns(use, lag))
            let errors = moves.map { m -> Double in
                guard let a = at(m.from - lag), let b = at(m.to - lag) else { return .infinity }
                return simd_length(m.shift - [simd_dot(line.x, b - a), simd_dot(line.y, b - a)])
            }
            let typical = errors.sorted()[errors.count / 2]
            use = zip(moves, errors).filter { $0.1 <= max(1, 3.5 * typical) }.map(\.0)
            lag = bestLag(use)
        }
        guard use.count >= 100 else { return .failure(.poorMatch(0)) }
        let data = turns(use, lag)
        let spreadX = data.map { abs($0.1.x) }.reduce(0, +), spreadY = data.map { abs($0.1.y) }.reduce(0, +)
        guard spreadX > 2 * patchSize.x, spreadY > patchSize.y else { return .failure(.notEnoughMovement) }
        let (line, left, all) = fit(data)
        let match = 1 - left / all

        // Things away from the middle move a little faster than the middle itself. Undo that.
        func corrected(_ f: Double, _ side: Double) -> Double {
            var g = f
            for _ in 0..<20 { g = f / (1 + side * side / (12 * g * g)) }
            return g
        }
        let fx = corrected(simd_length(line.x), patchSize.x), fy = corrected(simd_length(line.y), patchSize.y)
        // Picture moves left when turning right (about y), and down when looking up (about x).
        let y = -simd_normalize(line.x), x = simd_normalize(line.y), skew = simd_dot(x, y)
        let xs = simd_normalize(x - y * skew / 2), z = simd_normalize(simd_cross(xs, y)), ys = simd_cross(z, xs)
        guard match > 0.8, abs(fx / fy - 1) < 0.25, abs(skew) < 0.25, z.z > 0.3 else { return .failure(.poorMatch(match)) }
        let q = simd_quatd(simd_double3x3(columns: (xs, ys, z)))
        return .success(
            Result(
                fit: CameraFit(focal: fx, stretch: fy / fx, toSensor: q, lag: lag),
                match: match, used: use.count, focalX: fx, focalY: fy, skew: skew))
    }
}
