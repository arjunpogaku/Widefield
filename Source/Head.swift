import Foundation
import os
import simd

/// Turns the glasses' motion into a view of the room.
///
/// The sensor sits in the glasses at an angle that never changes. Recentring used to re-measure that angle by assuming you were looking
/// exactly level, so doing it while looking down at a desk bent the whole room: turning also lifted and twisted the screens.
/// Now the angle is fixed, and recentring only moves the screens to where you are looking.
final class Head: @unchecked Sendable {
    private struct S { var tilt: Double }
    private let state: OSAllocatedUnfairLock<S>
    let motion: MotionLink
    static let usual = -37.5, key = "sensorTilt"  // degrees, from two separate measurements on these glasses (38 and 36.9)

    init() {
        let d = UserDefaults.standard, t = d.object(forKey: Self.key) as? Double ?? Self.usual
        state = .init(initialState: S(tilt: t))
        let m = Self.mount(t)
        d.set([m.imag.x, m.imag.y, m.imag.z, m.real], forKey: "sensorMount")  // where the shared tracker looks for it
        motion = MotionLink()
    }
    static func mount(_ degrees: Double) -> simd_quatd { simd_quatd(angle: degrees * .pi / 180, axis: [1, 0, 0]) }

    static func view(q: simd_quatd, rate: SIMD3<Double> = .zero, tilt: Double, zero: Double, ahead: Double = 0) -> simd_double3x3 {
        HeadView.matrix(q: q, rate: rate, mount: mount(tilt), yawZero: zero, ahead: ahead)
    }
    func view(at time: Double) -> simd_double3x3? {
        guard let p = motion.latest else { return nil }
        let s = state.withLock { $0 }, ahead = max(0, min(0.09, time - p.time))
        return Self.view(q: p.q, rate: p.rate + p.pull * ahead * 0.5, tilt: s.tilt, zero: p.yawZero, ahead: ahead)
    }
    var tilt: Double { state.withLock { $0.tilt } }
    /// Where you are looking in the room. The room itself never turns: recentring moves the screens there instead, so a painted room stays true.
    func gaze() -> (yaw: Double, pitch: Double)? { motion.latest.map { HeadView.angles(Self.view(q: $0.q, tilt: tilt, zero: $0.yawZero)) } }
    /// Which way the head pointed at a moment in the last half minute, for camera pictures, which arrive late.
    func past(_ time: Double) -> (view: simd_double3x3, rate: Double, restarts: Int)? {
        motion.pose(at: time).map { (Self.view(q: $0.q, tilt: tilt, zero: $0.yawZero), simd_length($0.rate), $0.restarts) }
    }
    func travel() -> (times: [Double], travel: [SIMD3<Double>]) {
        let all = motion.recentPoses(), same = all.filter { $0.restarts == all.last?.restarts }
        return (same.map(\.time), same.map(\.travel))
    }
    /// Head still, upright and looking roughly ahead: the glasses are being worn, not carried.
    var settled: Bool {
        guard let p = motion.latest, simd_length(p.rate) < 0.2 else { return false }
        let v = Self.view(q: p.q, tilt: state.withLock { $0.tilt }, zero: 0), roll = atan2(v[1].x, v[1].y) * 180 / .pi
        return abs(HeadView.angles(v).pitch) < 40 && abs(roll) < 20
    }
    /// Looking into your own eyes in a mirror is exactly level, whatever your height. That gives the sensor's true angle.
    static func tilt(level q: simd_quatd) -> Double? {
        let best = stride(from: -65.0, through: -10, by: 0.05).min {
            abs(q.act(mount($0).act([0, 0, 1])).z) < abs(q.act(mount($1).act([0, 0, 1])).z)
        }!
        return best > -60 && best < -15 ? best : nil
    }
    func setLevel() -> Double? {
        guard let p = motion.latest, simd_length(p.rate) < 0.15, let t = Self.tilt(level: p.q) else { return nil }
        state.withLock { $0.tilt = t }
        UserDefaults.standard.set(t, forKey: Self.key)
        return t
    }
}

/// Notices when the app itself gets stuck, and writes it down.
final class Watch {
    init() {
        let t = Thread {
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                let asked = CFAbsoluteTimeGetCurrent(), done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                if done.wait(timeout: .now() + 0.4) == .timedOut {
                    done.wait()
                    Diary.note(
                        String(
                            format: "the app's own window was stuck for %.1f s (the glasses keep drawing)",
                            CFAbsoluteTimeGetCurrent() - asked))
                }
            }
        }
        t.name = "watch"
        t.start()
    }
}
