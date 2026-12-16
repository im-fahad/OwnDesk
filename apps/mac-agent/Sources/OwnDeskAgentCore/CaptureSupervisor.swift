import Foundation
import OwnDeskProtocol

/// A frame source that can be brought back after it stops.
public protocol RestartableSource: FrameSource {
    /// Stop and start again with the parameters of the last successful start.
    func restart() async throws -> MediaDisplay
    /// Whether a usable frame has arrived since that start.
    var hasDeliveredFrame: Bool { get }
    /// Every display this source can show, as a controller is told of them.
    var displays: [DisplayChoice] { get }
    /// The display to show from the next start or restart on.
    func want(displayId: String)
    /// Whether a restart would show something other than what is being captured: a different
    /// display, or the same one somewhere else or at another size.
    var isOutOfDate: Bool { get }
}

extension ScreenCapturer: RestartableSource {}

/// Brings screen capture back after it stops, and says what the controller should be told while it
/// is gone.
///
/// ScreenCaptureKit stops on display sleep, screen lock and display reconfiguration, and does not
/// restart itself. Nothing downstream notices: the encoder simply stops being fed, so the
/// controller keeps a healthy connection showing a frozen desktop, with input still working. That
/// combination — live session, dead picture — is the bug this exists to end.
///
/// Split out of `LiveMediaSession` so the retry rules can be tested without ScreenCaptureKit.
public final class CaptureSupervisor: @unchecked Sendable {
    /// How hard to try, and for how long. Eager at first because most interruptions are brief;
    /// patient after that because a locked Mac can sit there all night and asking the window
    /// server twice a second for hours would be its own bug.
    public struct Timing: Sendable {
        public var eagerAttempts: Int
        public var eagerDelayMs: Int
        public var patientAttempts: Int
        public var patientDelayMs: Int
        public var longDelayMs: Int
        /// How long to wait for a frame after a restart reports success.
        public var frameWaitMs: Int
        public var pollMs: Int
        /// How long an outage must last before the controller hears about it. Measured on a real
        /// display wake: ScreenCaptureKit resumes, then stops again within a second with "Failed to
        /// find any displays or windows to capture" while the display list settles. Restarting
        /// through that is right; announcing each blip flickered the controller's banner between
        /// paused and active three times in four seconds.
        public var reportAfterMs: Int

        public init(eagerAttempts: Int = 10, eagerDelayMs: Int = 500, patientAttempts: Int = 30,
                    patientDelayMs: Int = 2000, longDelayMs: Int = 5000, frameWaitMs: Int = 2000,
                    pollMs: Int = 100, reportAfterMs: Int = 1500) {
            self.eagerAttempts = eagerAttempts; self.eagerDelayMs = eagerDelayMs
            self.patientAttempts = patientAttempts; self.patientDelayMs = patientDelayMs
            self.longDelayMs = longDelayMs; self.frameWaitMs = frameWaitMs; self.pollMs = pollMs
            self.reportAfterMs = reportAfterMs
        }
    }

    public typealias Change = @Sendable (CaptureState, String?, MediaDisplay?) -> Void

    private let source: any RestartableSource
    private let timing: Timing
    private let pausedReason: @Sendable () -> CaptureState
    private let onChange: Change
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    /// The first start is under way. Nothing else may start the capturer meanwhile: waking the
    /// display for a new session is itself announced, and would otherwise restart it underneath itself.
    private var starting = false
    private var askedWhileStarting = false
    private var kickRequested = false
    /// Counts the requests to capture something else, so one made while a restart is under way is
    /// seen to when that restart finishes instead of being lost.
    private var request = 0
    private var pendingDetail: String?
    /// Attempts made since the current interruption began. Read by tests.
    public private(set) var attempts = 0

    public init(source: any RestartableSource,
                timing: Timing = Timing(),
                pausedReason: @escaping @Sendable () -> CaptureState = { ScreenState.pausedReason },
                onChange: @escaping Change) {
        self.source = source
        self.timing = timing
        self.pausedReason = pausedReason
        self.onChange = onChange
    }

    public var isRecovering: Bool { lock.lock(); defer { lock.unlock() }; return task != nil }

    /// The first start of a session. A locked Mac often has its display off, and then there is nothing
    /// to capture. That is a reason to wait and say so, exactly as when it happens in the middle of a
    /// session, and not to turn someone away from a Mac that is otherwise ready for them.
    ///
    /// Nil when it has to be waited for. Throws only when macOS refuses, which waiting does not cure.
    public func start(maxLongEdge: Int, fps: Int) async throws -> MediaDisplay? {
        beginStarting()
        do {
            let display = try await source.start(maxLongEdge: maxLongEdge, fps: fps)
            if endStarting() { _ = beginIfIdle() }
            return display
        } catch {
            _ = endStarting()
            if CaptureError.isRefusal(error) { throw error }
            captureFailed(error.localizedDescription)
            return nil
        }
    }

    private func beginStarting() { lock.lock(); starting = true; lock.unlock() }

    /// Whether capture failed, or something else was asked for, before the start was over.
    private func endStarting() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { starting = false; askedWhileStarting = false }
        return askedWhileStarting
    }

    /// Capture stopped. Starts recovery unless it is already under way. The controller is told
    /// only if the outage outlasts `reportAfterMs`, so a blip nobody could see stays invisible.
    public func captureFailed(_ detail: String) {
        lock.lock(); pendingDetail = detail; lock.unlock()
        guard beginIfIdle() else { return }
        Log.media.notice("capture stopped, recovering: \(detail, privacy: .public)")
    }

    /// Unlock and wake are the moments recovery matters most, so they cut the backoff short
    /// instead of leaving the owner watching a stale desktop for another few seconds. If nothing
    /// is recovering, this decides whether anything needs to.
    public func kick(reason: String) {
        lock.lock()
        let busy = task != nil || starting
        kickRequested = true
        lock.unlock()
        guard !busy else { return }
        // Capture can die without ScreenCaptureKit saying so. Only act if it really is silent.
        if !source.hasDeliveredFrame { captureFailed(reason) }
    }

    /// Nothing failed, but what is captured should be something else: another display was chosen,
    /// or the displays were rearranged. Goes through the same loop as recovery, because two
    /// restarts of one capturer at a time would leave it in neither state.
    public func recapture(reason: String) {
        lock.lock()
        request += 1
        kickRequested = true
        pendingDetail = reason
        lock.unlock()
        guard beginIfIdle() else { return }
        Log.media.info("capturing again: \(reason, privacy: .public)")
    }

    public func cancel() {
        lock.lock()
        let running = task
        task = nil
        lock.unlock()
        running?.cancel()
    }

    private func beginIfIdle() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return false }
        guard !starting else { askedWhileStarting = true; return false }
        attempts = 0
        task = Task { [weak self] in await self?.loop() }
        return true
    }

    private func finish() { lock.lock(); task = nil; lock.unlock() }

    /// Ends the loop unless something else was asked for since `seen`, as one step so a request
    /// cannot fall between the question and the answer.
    private func finish(unlessNewerThan seen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard request == seen else { return false }
        task = nil
        return true
    }

    private func currentRequest() -> Int { lock.lock(); defer { lock.unlock() }; return request }

    private func takeKick() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { kickRequested = false }
        return kickRequested
    }

    private func takeDetail() -> String? {
        lock.lock(); defer { lock.unlock() }
        return pendingDetail
    }

    private func bump() -> Int { lock.lock(); defer { lock.unlock() }; attempts += 1; return attempts }

    private func loop() async {
        let began = Date().timeIntervalSince1970
        var reported = false
        func elapsedMs() -> Int { Int((Date().timeIntervalSince1970 - began) * 1000) }

        while !Task.isCancelled {
            let attempt = bump()
            await waitBeforeRetry(attempt: attempt)
            guard !Task.isCancelled else { break }
            if !reported, elapsedMs() >= timing.reportAfterMs {
                reported = true
                let state = pausedReason()
                let detail = takeDetail()
                Log.media.notice("capture paused (\(state.rawValue, privacy: .public)): \(detail ?? "", privacy: .public)")
                onChange(state, detail, nil)
            }
            let seen = currentRequest()
            do {
                let display = try await source.restart()
                // The session can end while ScreenCaptureKit is starting. It has been stopped by
                // then, so this start is nobody's, and would go on capturing.
                guard !Task.isCancelled else { await source.stop(); break }
                // Starting is not enough. At the lock screen ScreenCaptureKit will happily open a
                // stream that never produces anything, and reporting that as recovered would put
                // the frozen picture back with no explanation.
                guard await frameArrives(unlessNewerThan: seen) else {
                    if attempt % 20 == 0 { Log.media.notice("capture restarted but produces no frames (attempt \(attempt, privacy: .public))") }
                    continue
                }
                guard finish(unlessNewerThan: seen) else { continue }
                Log.media.info("capture resumed after \(attempt, privacy: .public) attempt(s), \(elapsedMs(), privacy: .public) ms")
                // Always handed up, reported or not: a restarted capture can be a different size,
                // and the encoder needs to know even when the outage was too short to announce.
                onChange(.active, nil, display)
                return
            } catch {
                if attempt % 20 == 0 {
                    Log.media.notice("capture restart failing (attempt \(attempt, privacy: .public)): \(String(describing: error), privacy: .public)")
                }
            }
        }
        finish()
    }

    private func waitBeforeRetry(attempt: Int) async {
        let delayMs = attempt <= timing.eagerAttempts ? timing.eagerDelayMs
            : (attempt <= timing.patientAttempts ? timing.patientDelayMs : timing.longDelayMs)
        var waited = 0
        while waited < delayMs, !Task.isCancelled {
            await sleepPoll()
            waited += timing.pollMs
            if takeKick() { return }
        }
    }

    private func frameArrives(unlessNewerThan seen: Int) async -> Bool {
        var waited = 0
        while waited < timing.frameWaitMs, !Task.isCancelled, currentRequest() == seen {
            if source.hasDeliveredFrame { return true }
            await sleepPoll()
            waited += timing.pollMs
        }
        return source.hasDeliveredFrame
    }

    private func sleepPoll() async {
        try? await Task.sleep(nanoseconds: UInt64(timing.pollMs) * 1_000_000)
    }
}
