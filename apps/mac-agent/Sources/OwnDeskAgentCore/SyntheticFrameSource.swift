import AppKit
import CoreMedia
import CoreVideo
import Foundation
import OwnDeskProtocol

/// Anything that produces NV12 frames for the media pipeline. ScreenCaptureKit in production,
/// a generated pattern for headless testing.
public protocol FrameSource: AnyObject, Sendable {
    func start(maxLongEdge: Int, fps: Int) async throws -> MediaDisplay
    func stop() async
}

extension ScreenCapturer: FrameSource {}

/// TEST ONLY. A moving pattern, 720p unless asked otherwise, at up to 30 fps, so the encoder and WebRTC path can be
/// exercised end to end without Screen Recording permission. Never enabled by default.
///
/// It can pretend to be several displays, so choosing between them can be tested on a Mac with one.
/// Every second one is 4:3 and has its stripes reversed, so a switch shows in the size and the picture.
public final class SyntheticFrameSource: RestartableSource, @unchecked Sendable {
    public enum SyntheticError: Error { case pool }

    private let frameHandler: ScreenCapturer.FrameHandler
    private let queue = DispatchQueue(label: "owndesk.synthetic", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var tick = 0
    private let baseWidth: Int
    private let baseHeight: Int
    private let displayCount: Int
    private var width = 1280
    private var height = 720
    private var wanted = 0
    private var showing = 0
    private var delivered = false
    private var params = (maxLongEdge: 1920, fps: 30)

    public init(frameHandler: @escaping ScreenCapturer.FrameHandler, width: Int = 1280, height: Int = 720, displays: Int = 1) {
        self.frameHandler = frameHandler
        baseWidth = width
        baseHeight = height
        displayCount = max(1, min(displays, Limits.maxDisplays))
    }

    private func size(of display: Int) -> (width: Int, height: Int) {
        display % 2 == 0 ? (baseWidth, baseHeight) : (baseHeight * 4 / 3, baseHeight)
    }

    public var displays: [DisplayChoice] {
        (0..<displayCount).map {
            DisplayChoice(id: String($0), name: "Test Display \($0 + 1)", widthPx: size(of: $0).width, heightPx: size(of: $0).height, isMain: $0 == 0)
        }
    }

    public func want(displayId: String) {
        guard let id = Int(displayId), (0..<displayCount).contains(id) else { return }
        queue.sync { wanted = id }
    }

    public var isOutOfDate: Bool { queue.sync { wanted != showing } }
    public var hasDeliveredFrame: Bool { queue.sync { delivered } }

    public func restart() async throws -> MediaDisplay {
        await stop()
        let last = queue.sync { params }
        return try await start(maxLongEdge: last.maxLongEdge, fps: last.fps)
    }

    public func start(maxLongEdge: Int, fps: Int) async throws -> MediaDisplay {
        let display = queue.sync { params = (maxLongEdge, fps); return wanted }
        let base = size(of: display)
        let scale = min(1, Double(maxLongEdge) / Double(max(base.width, base.height)))
        let width = Int((Double(base.width) * scale) / 2) * 2
        let height = Int((Double(base.height) * scale) / 2) * 2
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess, let pool else { throw SyntheticError.pool }
        queue.sync {
            self.width = width
            self.height = height
            self.pool = pool
            showing = display
            delivered = false
        }

        let rate = max(1, min(fps, 30))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(1000 / rate))
        timer.setEventHandler { [weak self] in self?.emit() }
        timer.resume()
        self.timer = timer

        let main = MediaDisplay.main()
        Log.media.notice("synthetic frame source started \(width, privacy: .public)x\(height, privacy: .public) @\(rate, privacy: .public)")
        return MediaDisplay(displayID: CGDirectDisplayID(display), pointBounds: main.pointBounds, scale: 1, pixelSize: CGSize(width: width, height: height), captureSize: CGSize(width: width, height: height))
    }

    public func stop() async {
        timer?.cancel()
        timer = nil
        queue.sync { pool = nil }
    }

    private func emit() {
        guard let pool else { return }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        let t = tick
        tick += 1
        let bar = (t * 8) % width
        let lean = showing % 2 == 0 ? 1 : -1
        if let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let base = y.assumingMemoryBound(to: UInt8.self)
            for row in 0..<height {
                let line = base + row * stride
                let rowShade = UInt8(truncatingIfNeeded: 40 + (row * 120) / max(height, 1))
                for col in 0..<width {
                    let inBar = abs(col - bar) < 24
                    let diagonal = ((col + lean * row + height + t * 3) / 32) & 1 == 0
                    line[col] = inBar ? 235 : (diagonal ? rowShade : rowShade &+ 60)
                }
            }
        }
        if let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let base = uv.assumingMemoryBound(to: UInt8.self)
            let cb = UInt8(truncatingIfNeeded: 128 + Int(40 * sin(Double(t) / 20)))
            let cr = UInt8(truncatingIfNeeded: 128 + Int(40 * cos(Double(t) / 20)))
            for row in 0..<(height / 2) {
                let line = base + row * stride
                var col = 0
                while col + 1 < width {
                    line[col] = cb
                    line[col + 1] = cr
                    col += 2
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        delivered = true
        frameHandler(buffer, CMClockGetTime(CMClockGetHostTimeClock()))
    }
}
