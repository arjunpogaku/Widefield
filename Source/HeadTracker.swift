import Foundation
import simd

/// One reading from the glasses' motion sensor.
struct MotionSample {
    let time: Double  // seconds, glasses' own clock
    let gyro: SIMD3<Double>  // rotation speed, rad/s
    let accel: SIMD3<Double>  // m/s², includes gravity
}

/// Splits the glasses' motion stream into samples.
/// Records are 134 bytes: header 28 36 00 00 00 80, time in ns at byte 14,
/// record type at 30 (11 = gyro + accelerometer, 4 = compass), then floats from 34.
struct MotionParser {
    static let recordSize = 134
    private static let header: [UInt8] = [0x28, 0x36, 0, 0, 0, 0x80]
    private var buffer: [UInt8] = []

    mutating func add(_ data: Data) -> [MotionSample] {
        buffer.append(contentsOf: data)
        var out: [MotionSample] = [], i = 0
        while buffer.count - i >= Self.recordSize {
            guard buffer[i..<i + 6].elementsEqual(Self.header) else {
                i += 1
                continue
            }
            buffer.withUnsafeBytes { b in
                guard b.loadUnaligned(fromByteOffset: i + 30, as: UInt32.self) == 11 else { return }
                func f(_ n: Int) -> Double { Double(b.loadUnaligned(fromByteOffset: i + 34 + 4 * n, as: Float.self)) }
                let s = MotionSample(
                    time: Double(b.loadUnaligned(fromByteOffset: i + 14, as: UInt64.self)) / 1e9,
                    gyro: [f(0), f(1), f(2)], accel: [f(3), f(4), f(5)])
                if s.gyro.x.isFinite, s.gyro.y.isFinite, s.gyro.z.isFinite,
                    s.accel.x.isFinite, s.accel.y.isFinite, s.accel.z.isFinite
                {
                    out.append(s)
                }
            }
            i += Self.recordSize
        }
        buffer.removeFirst(i)
        return out
    }
}

/// Turns motion samples into head direction. The gyro gives fast movement; gravity keeps up/down and tilt right.
/// A Kalman filter works out the gyro's own small resting error while the glasses are worn, so the room doesn't
/// creep. Nothing here can see left/right creep, except when the glasses lie still, so that error is also remembered.
struct HeadTracker {
    // Sensor axes: x = right, y = down, z = forward.
    static let forward = SIMD3<Double>(0, 0, 1), right = SIMD3<Double>(1, 0, 0)
    private static let worldUp = SIMD3<Double>(0, 0, 1)

    private(set) var q = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)  // sensor -> world
    private(set) var bias = SIMD3<Double>(repeating: 0)  // what the gyro reads when nothing moves, rad/s
    private(set) var rate = SIMD3<Double>(repeating: 0)  // turning speed used to look ahead, rad/s
    private(set) var pull = SIMD3<Double>(repeating: 0)  // how quickly that is changing, rad/s²
    /// Which way to say the wearer is facing after a break in the stream, so the room doesn't jump round to the front.
    var resumeYaw = 0.0
    private var last: Double?
    private(set) var yawZero = 0.0
    private(set) var travel = SIMD3<Double>(repeating: 0)  // gyro added up over time, for calibration
    private(set) var restarts = 0  // directions from before a restart are no longer valid

    // The filter: how unsure it is of the direction (a), of the gyro error (b), and how the two are linked (c).
    private var a = simd_double3x3(diagonal: SIMD3(repeating: 1e-3)), b = simd_double3x3(diagonal: SIMD3(repeating: 3.6e-5)),
        c = simd_double3x3(0)
    private var owed = SIMD3<Double>.zero  // correction worked out but not shown yet
    private var accelSum = SIMD3<Double>.zero, gyroSum = SIMD3<Double>.zero, held = 0, heldTime = 0.0
    private var quiet = Quiet(), posture = SIMD3<Double>.zero  // posture: which way gravity usually pulls while worn
    var settled = 0  // times the error was measured with the glasses lying still
    private var rests: [SIMD3<Double>] = []
    private var recent = [SIMD3<Double>](repeating: .zero, count: 32), at = 0  // the last 32 ms, for looking ahead
    private var calm = SIMD3<Double>.zero, mid = SIMD3<Double>.zero

    /// Mean and spread over half a second, to notice glasses that are lying on a table.
    private struct Quiet {
        var n = 0.0, g = SIMD3<Double>.zero, gg = SIMD3<Double>.zero, a = SIMD3<Double>.zero, aa = SIMD3<Double>.zero
        mutating func add(_ s: MotionSample) {
            n += 1
            g += s.gyro
            gg += s.gyro * s.gyro
            a += s.accel
            aa += s.accel * s.accel
        }
        /// The gyro's mean reading, if nothing but sensor noise was moving.
        var resting: SIMD3<Double>? {
            let m = g / n, spread = gg / n - m * m, am = a / n, shake = aa / n - am * am
            return spread.max() < 5.3e-6 && shake.max() < 1.2e-3 && simd_length(m) < 0.03 ? m : nil
        }
    }

    /// How the sensor sits in the frame (head -> sensor). It points well above straight ahead;
    /// about 38 degrees until Recenter measures it.
    var mount = simd_quatd(angle: -38 * .pi / 180, axis: [1, 0, 0])

    /// How far off the gyro error may still be in the direction it knows least, rad/s.
    var doubt: Double { sqrt(max(b[0][0], b[1][1], b[2][2])) }
    /// Starts from an error measured earlier.
    mutating func trust(_ known: SIMD3<Double>, doubt: Double) {
        bias = known
        b = simd_double3x3(diagonal: SIMD3(repeating: doubt * doubt))
        c = simd_double3x3(0)
    }

    mutating func add(_ s: MotionSample) {
        let size = simd_length(s.accel)
        guard size > 1 else { return }
        guard let previous = last, s.time > previous, s.time - previous < 0.1 else {
            // First sample, or a gap: level from gravity and start again. The gyro error is still the same.
            q = simd_quatd(from: s.accel / size, to: Self.worldUp)
            last = s.time
            restarts += 1
            yawZero = heading + resumeYaw
            a = simd_double3x3(diagonal: SIMD3(repeating: 4e-3))
            c = simd_double3x3(0)
            accelSum = .zero
            gyroSum = .zero
            held = 0
            heldTime = 0
            quiet = Quiet()
            rests = []
            recent = [SIMD3<Double>](repeating: .zero, count: 32)
            owed = .zero
            calm = .zero
            mid = .zero
            rate = .zero
            pull = .zero
            return
        }
        let dt = s.time - previous, turn = s.gyro - bias
        last = s.time
        travel += turn * dt
        let angle = simd_length(turn) * dt
        if angle > 1e-12 { q = (q * simd_quatd(angle: angle, axis: simd_normalize(turn))).normalized }
        // Corrections are eased in over about half a second, so the room never jumps.
        owed -= simd_cross(turn, owed) * dt
        let pay = owed * min(1, dt / 0.2), much = simd_length(pay)
        if much > 1e-12 {
            q = (q * simd_quatd(angle: much, axis: pay / much)).normalized
            owed -= pay
        }

        accelSum += s.accel
        gyroSum += turn
        held += 1
        heldTime += dt
        if held == 20 {
            correct()
            accelSum = .zero
            gyroSum = .zero
            held = 0
            heldTime = 0
        }
        quiet.add(s)
        if quiet.n == 500 {
            settle(quiet.resting)
            quiet = Quiet()
        }
        lookAhead(turn, dt)
    }

    private var believed: simd_quatd {
        let n = simd_length(owed)
        return n > 1e-12 ? q * simd_quatd(angle: n, axis: owed / n) : q
    }
    /// Every 20 ms: grow the doubt, then compare with gravity. The more the head is moving, the less the
    /// accelerometer shows gravity alone, so the less it counts.
    private mutating func correct() {
        let dt = heldTime, w = gyroSum / 20, acc = accelSum / 20, size = simd_length(acc)
        let I = matrix_identity_double3x3, F = I - Self.cross(w * dt)
        let fc = F * c - b * dt
        a = F * a * F.transpose - dt * (F * c + (F * c).transpose) + b * (dt * dt) + I * (2.5e-7 * dt)
        c = fc
        b = b + I * (4e-10 * dt)
        guard size > 5 else { return }
        let g = believed.inverse.act(Self.worldUp), noise = 0.12 + 6 * abs(size / 9.8 - 1) + 0.8 * simd_length(w)
        let H = Self.cross(g), Ht = H.transpose, inside = (H * a * Ht + I * (noise * noise)).inverse, off = acc / size - g
        // Gravity says nothing about turning left or right. Without `across`, small mistakes add up until the filter is sure of a wrong answer.
        posture = simd_normalize(posture == .zero ? g : posture + (g - posture) * min(1, dt / 60))
        func across(_ v: SIMD3<Double>) -> simd_double3x3 { I - simd_double3x3(columns: (v * v.x, v * v.y, v * v.z)) }
        let ka = across(g) * a * Ht * inside, kb = across(posture) * across(g) * c.transpose * Ht * inside
        let r = noise * noise
        owed += ka * off
        bias += kb * off
        let M = I - ka * H, N = kb * H, nc = N * c
        b = b + N * a * N.transpose - nc - nc.transpose + r * (kb * kb.transpose)
        c = M * (c - a * N.transpose) + r * (ka * kb.transpose)
        a = M * a * M.transpose + r * (ka * ka.transpose)
        a = (a + a.transpose) * 0.5
        b = (b + b.transpose) * 0.5
    }
    /// A slow, smooth turn can look like lying still for half a second. Rest means the same reading for two whole seconds,
    /// and nothing far from what is already known.
    private mutating func settle(_ m: SIMD3<Double>?) {
        guard let m, simd_length(m - bias) < 0.0006 + 4 * doubt else {
            rests = []
            return
        }
        rests.append(m)
        if rests.count > 4 { rests.removeFirst() }
        let mean = rests.reduce(.zero, +) / Double(rests.count)
        if rests.count == 4, rests.allSatisfy({ simd_length($0 - mean) < 0.0003 }) {
            learn(mean)
            settled += 1
        }
    }
    /// The glasses are lying still, so what the gyro reads is its error.
    private mutating func learn(_ m: SIMD3<Double>) {
        let inside = (b + simd_double3x3(diagonal: SIMD3(repeating: 2.5e-7))).inverse, kb = b * inside, ka = c * inside, off = m - bias
        owed += ka * off
        bias += kb * off
        a = a - ka * c.transpose
        c = c - ka * b
        b = b - kb * b
        a = (a + a.transpose) * 0.5
        b = (b + b.transpose) * 0.5
    }
    private static func cross(_ v: SIMD3<Double>) -> simd_double3x3 {
        simd_double3x3(rows: [[0, -v.z, v.y], [v.z, 0, -v.x], [-v.y, v.x, 0]])
    }

    /// Weights for the average speed over the last 0-3, 3-8, 8-16 and 16-32 ms, fitted to real head movement.
    static let now = SIMD4<Double>(1.495, -0.350, -0.134, -0.011), change = SIMD4<Double>(62.5, -38.1, -31.6, 7.2)
    private mutating func lookAhead(_ turn: SIMD3<Double>, _ dt: Double) {
        at = (at + 1) % 32
        recent[at] = turn
        var f = [SIMD3<Double>](repeating: .zero, count: 4)
        for i in 0..<32 { f[i < 3 ? 0 : i < 8 ? 1 : i < 16 ? 2 : 3] += recent[(at - i + 32) % 32] }
        f[0] /= 3
        f[1] /= 5
        f[2] /= 8
        f[3] /= 16
        calm += (turn - calm) * min(1, dt / 0.04)
        mid += (turn - mid) * min(1, dt / 0.02)
        // Looking ahead magnifies sensor noise. Nearly still, use a calm reading, so windows don't shimmer.
        let w = max(0, min(1, (simd_length(mid) - 0.02) / 0.10)), blend = w * w * (3 - 2 * w)
        var quick = SIMD3<Double>.zero, more = quick
        for i in 0..<4 {
            quick += f[i] * Self.now[i]
            more += f[i] * Self.change[i]
        }
        rate = simd_mix(calm, quick, SIMD3(repeating: blend))
        pull = more * 2 * blend
    }

    private var head: simd_quatd { q * mount }
    private var heading: Double {
        let f = head.act(Self.forward)
        return atan2(f.y, f.x)
    }

    /// Treats wherever the wearer is looking now as straight ahead and level.
    mutating func recenter() {
        let h = heading
        let f = SIMD3<Double>(cos(h), sin(h), 0), down = SIMD3<Double>(0, 0, -1)
        let level = simd_quatd(simd_double3x3(columns: (simd_cross(down, f), down, f)))
        mount = (q.inverse * level).normalized
        yawZero = h
    }

    /// Degrees. Positive = looking right, looking up, tilting to the right.
    var angles: (yaw: Double, pitch: Double, roll: Double) {
        let f = head.act(Self.forward), r = head.act(Self.right), up = head.act([0, -1, 0])
        let yaw = remainder(yawZero - heading, 2 * .pi)
        return (yaw * 180 / .pi, asin(max(-1, min(1, f.z))) * 180 / .pi, atan2(-r.z, up.z) * 180 / .pi)
    }
}
