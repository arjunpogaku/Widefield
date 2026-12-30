import CoreMedia
import ScreenCaptureKit
import os

/// The live picture of one extra screen.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Frame { var image: CVPixelBuffer?, number = 0, lag = 0.0, taken = 0.0 }
    let display: CGDirectDisplayID
    private let lock = OSAllocatedUnfairLock(uncheckedState: Frame()), queue = DispatchQueue(label: "capture", qos: .userInteractive)
    private var stream: SCStream?, wanted = true
    private let size: CGSize, hz: Int32, config = SCStreamConfiguration()
    init(_ d: CGDirectDisplayID, size: CGSize, hz: Int32 = 60) {
        display = d
        self.size = size
        self.hz = hz
    }
    var frame: Frame { lock.withLockUnchecked { $0 } }

    /// For timing the drawing without any screens.
    func pretend(_ i: CVPixelBuffer) {
        lock.withLockUnchecked {
            $0.image = i
            $0.number += 1
        }
    }
    func start() async throws {
        let all = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let d = all.displays.first(where: { $0.displayID == display }) else {
            throw Problem("One of the extra screens went missing.")
        }
        let c = config
        slow = false
        c.width = Int(size.width)
        c.height = Int(size.height)
        c.minimumFrameInterval = CMTime(value: 1, timescale: hz)
        c.showsCursor = false  // drawn by the workspace instead, so the pointer has no capture delay
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.sRGB
        c.queueDepth = 5
        let s = SCStream(filter: SCContentFilter(display: d, excludingWindows: []), configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }
    /// A screen you can't see needs far fewer pictures.
    private var slow = false
    func slow(_ on: Bool) {
        guard on != slow, let s = stream else { return }
        slow = on
        let c = config
        c.minimumFrameInterval = CMTime(value: 1, timescale: on ? 4 : hz)
        Task {
            do { try await s.updateConfiguration(c) } catch {
                Diary.note("couldn't change a screen's speed: \(error.localizedDescription)")
            }
        }
    }
    func stop() { Task { await end() } }
    /// Returns once macOS has really stopped, or after a second and a half if it doesn't answer.
    /// A screen must not disappear while macOS is still recording it.
    func end() async {
        wanted = false
        guard let s = stream else { return }
        stream = nil
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let told = OSAllocatedUnfairLock(initialState: false)
            let tell: @Sendable () -> Void = {
                if told.withLock({
                    let first = !$0
                    $0 = true
                    return first
                }) {
                    c.resume()
                }
            }
            s.stopCapture { _ in tell() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { tell() }
        }
    }
    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let i = b.imageBuffer else { return }
        let lag = CMClockGetTime(CMClockGetHostTimeClock()).seconds - b.presentationTimeStamp.seconds
        lock.withLockUnchecked {
            $0.image = i
            $0.number += 1
            $0.lag = lag
            $0.taken = b.presentationTimeStamp.seconds
        }
    }
    func stream(_ s: SCStream, didStopWithError e: Error) {
        Diary.note("a screen's picture stopped: \(e.localizedDescription)")
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .seconds(2))
                guard wanted else { return }
                if (try? await start()) != nil {
                    Diary.note("picture back")
                    return
                }
            }
        }
    }
}
