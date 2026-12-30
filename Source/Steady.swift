import Foundation
import os
import simd

/// Holds the picture still while you hold still.
///
/// A head is never quite at rest, and every tiny movement redraws each letter a fraction of a dot further on, which makes text shimmer
/// and look soft. So the picture trails the head on a very short leash: it stays put until the head has moved further than the leash,
/// then follows without a jump. In a real turn the leash shrinks to nothing, so screens stay fixed in the room.
final class Steady: @unchecked Sendable {
    /// Degrees. About four glasses dots, too little to see the screens leave their place.
    static let slack = 0.12
    /// Full leash below the first speed, none above the second, in degrees a second.
    static let slow = 2.0, fast = 10.0

    private struct State {
        var shown: simd_double3x3?, last: simd_double3x3?, time = 0.0, speed = 0.0
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// The view to draw for a head that will look along `target` at `time`.
    func hold(_ target: simd_double3x3, at time: Double, slack: Double) -> simd_double3x3 {
        state.withLockUnchecked { s in
            let step = time - s.time
            guard slack > 0, let last = s.last, let shown = s.shown, step >= 0, step < 0.25 else {
                s = State(shown: target, last: target, time: time, speed: Self.fast)
                return target
            }
            if step > 0.001 {
                let speed = Self.angle(target * last.transpose) / step
                s.speed += (speed - s.speed) * (1 - exp(-step / 0.04))
                s.last = target
                s.time = time
            }
            let leash = slack * max(0, min(1, (Self.fast - s.speed) / (Self.fast - Self.slow)))
            let away = target * shown.transpose, far = Self.angle(away)
            guard far > leash else { return shown }
            let q = simd_quatd(away), part = simd_slerp(simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), q, (far - leash) / far)
            let next = simd_double3x3(part) * shown
            s.shown = next
            return next
        }
    }
    /// How far a rotation turns, in degrees. Stays exact for tiny ones.
    static func angle(_ m: simd_double3x3) -> Double {
        let v = SIMD3(m[1].z - m[2].y, m[2].x - m[0].z, m[0].y - m[1].x)
        return atan2(simd_length(v), m[0].x + m[1].y + m[2].z - 1) * 180 / .pi
    }
}
