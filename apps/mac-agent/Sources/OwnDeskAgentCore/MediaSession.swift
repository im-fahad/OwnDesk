import AppKit
import CoreMedia
import Foundation
import OwnDeskProtocol
import WebRTC

public enum MediaConnectionState: Sendable, Equatable {
    case connecting
    case connected(path: String)
    case disconnected
    case failed
    case closed
}

public protocol MediaSessionDelegate: AnyObject, Sendable {
    func media(didGenerateCandidate candidate: IceCandidatePayload)
    func media(didChangeState state: MediaConnectionState)
    func media(didOpenChannel label: ChannelLabel)
    func media(didReceive frame: DataChannelFrame, on label: ChannelLabel)
    func media(didRejectMessage error: DataChannelError)
    /// Capture stopped, or came back. `display` is non-nil only when it came back, and may differ
    /// from the one the session started with if the display was reconfigured meanwhile.
    func media(didChangeCapture state: CaptureState, detail: String?, display: MediaDisplay?)
    /// A display was plugged in, unplugged or rearranged: `displays` is different now.
    func mediaDidChangeDisplays()
}

/// The coordinator's view of screen capture plus WebRTC. Injected so tests can run without either.
public protocol MediaSession: AnyObject, Sendable {
    var delegate: MediaSessionDelegate? { get set }
    /// The path the controller declared in SESSION_REQUEST. Sets bitrate limits (spec section 15).
    func setPath(_ path: ConnectionPath)
    /// A `stream_settings` request from the controller.
    func applyStreamSettings(maxHeight: Int?, maxFps: Int?, preferLatency: Bool)
    /// Starts capture and prepares the peer connection. Returns the display being streamed.
    func start() async throws -> MediaDisplay
    /// Every display this Mac could show.
    var displays: [DisplayChoice] { get }
    /// Shows another of them. False when there is none with that id. Otherwise the delegate hears
    /// `didChangeCapture` with it, once a frame of it has gone out.
    func select(displayId: String) -> Bool
    func answer(offer: String) async throws -> String
    func add(candidate: IceCandidatePayload)
    func send(_ message: DataChannelMessage, ts: Int64)
    func stop() async
}

public typealias MediaSessionFactory = @Sendable () throws -> MediaSession

public enum MediaError: Error, Sendable {
    case screenRecordingDenied
}

/// ScreenCaptureKit into libwebrtc. One instance per session.
public final class LiveMediaSession: MediaSession, WebRTCSessionDelegate, @unchecked Sendable {
    public weak var delegate: MediaSessionDelegate?
    private let webrtc: WebRTCSession
    private var source: (any RestartableSource)?
    private var path: ConnectionPath = .lan
    private let config: AgentConfig
    private var announcedConnected = false
    private var supervisor: CaptureSupervisor?
    private var observers: [any NSObjectProtocol] = []
    private var displaysSettling: DispatchWorkItem?

    public init(config: AgentConfig) throws {
        self.config = config
        webrtc = try WebRTCSession(iceServers: [], maxBitrateBps: config.maxBitrateBps, maxFramerate: config.maxFramerate)
        webrtc.delegate = self
    }

    public func setPath(_ path: ConnectionPath) {
        self.path = path
        webrtc.setPath(path)
    }

    public func applyStreamSettings(maxHeight: Int?, maxFps: Int?, preferLatency: Bool) {
        webrtc.applyStreamSettings(maxHeight: maxHeight, maxFps: maxFps, preferLatency: preferLatency)
    }

    public func start() async throws -> MediaDisplay {
        let webrtc = self.webrtc
        let handler: ScreenCapturer.FrameHandler = { pixelBuffer, time in
            webrtc.deliver(pixelBuffer: pixelBuffer, time: time)
        }
        let source: any RestartableSource
        let supervisor: CaptureSupervisor
        if config.syntheticScreen {
            source = SyntheticFrameSource(frameHandler: handler, width: config.syntheticWidth, height: config.syntheticHeight,
                                          displays: config.syntheticDisplays)
            supervisor = makeSupervisor(for: source)
        } else {
            guard Permissions.screenRecordingGranted else {
                Permissions.requestScreenRecording()
                throw MediaError.screenRecordingDenied
            }
            let capturer = ScreenCapturer(frameHandler: handler)
            supervisor = makeSupervisor(for: capturer)
            // Both paths mean the same thing to us: no more pixels are coming.
            capturer.onStopped = { [weak supervisor] error in supervisor?.captureFailed(error.localizedDescription) }
            capturer.onStalled = { [weak supervisor] in supervisor?.captureFailed("no new frame") }
            source = capturer
            installSystemObservers()
        }
        self.source = source
        self.supervisor = supervisor
        // Capturing at the rate we intend to send saves encode work and keeps pacing honest.
        let started = try await supervisor.start(maxLongEdge: config.maxLongEdge, fps: WebRTCSession.framerate(for: path, cap: config.maxFramerate))
        // With nothing to capture yet, the main display stands in until capture says which it is.
        let display = started ?? .main()
        webrtc.setCaptureHeight(Int(display.captureSize.height))
        return display
    }

    private func makeSupervisor(for source: any RestartableSource) -> CaptureSupervisor {
        CaptureSupervisor(source: source) { [weak self] state, detail, display in
            guard let self else { return }
            if let display { self.webrtc.setCaptureHeight(Int(display.captureSize.height)) }
            self.delegate?.media(didChangeCapture: state, detail: detail, display: display)
        }
    }

    public var displays: [DisplayChoice] { source?.displays ?? [] }

    public func select(displayId: String) -> Bool {
        guard let source, let supervisor, source.displays.contains(where: { $0.id == displayId }) else { return false }
        source.want(displayId: displayId)
        supervisor.recapture(reason: "another display was chosen")
        return true
    }

    public func answer(offer: String) async throws -> String {
        try await webrtc.answer(offerSDP: offer)
    }

    public func add(candidate: IceCandidatePayload) {
        webrtc.add(candidate: candidate)
    }

    public func send(_ message: DataChannelMessage, ts: Int64) {
        webrtc.send(message, ts: ts)
    }

    public func stop() async {
        supervisor?.cancel()
        supervisor = nil
        removeSystemObservers()
        await source?.stop()
        source = nil
        webrtc.close()
    }

    // MARK: Keeping capture alive

    /// Unlock and wake are when a frozen picture is most obviously wrong, so they get an immediate
    /// look rather than waiting for the next backoff tick.
    private func installSystemObservers() {
        let kick: @Sendable (Notification) -> Void = { [weak self] note in
            self?.supervisor?.kick(reason: note.name.rawValue)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil, using: kick))
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil, using: kick))
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.displaysChanged()
        })
        let distributed = DistributedNotificationCenter.default()
        observers.append(distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil, using: kick))
    }

    /// Plugging in one monitor sends several of these while the displays settle, so only the last of
    /// a burst counts.
    private func displaysChanged() {
        displaysSettling?.cancel()
        let settled = DispatchWorkItem { [weak self] in
            guard let self, let source = self.source else { return }
            if source.isOutOfDate { self.supervisor?.recapture(reason: "the displays changed") }
            self.delegate?.mediaDidChangeDisplays()
        }
        displaysSettling = settled
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: settled)
    }

    private func removeSystemObservers() {
        displaysSettling?.cancel()
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        for o in observers { workspace.removeObserver(o); distributed.removeObserver(o); NotificationCenter.default.removeObserver(o) }
        observers = []
    }

    // MARK: WebRTCSessionDelegate

    public func webrtc(_ session: WebRTCSession, didGenerateCandidate candidate: IceCandidatePayload) {
        delegate?.media(didGenerateCandidate: candidate)
    }

    public func webrtc(_ session: WebRTCSession, didChangeConnectionState state: RTCPeerConnectionState) {
        switch state {
        case .connected:
            session.selectedPath { [weak self] path in
                self?.delegate?.media(didChangeState: .connected(path: path ?? "Direct"))
            }
        case .disconnected: delegate?.media(didChangeState: .disconnected)
        case .failed: delegate?.media(didChangeState: .failed)
        case .closed: delegate?.media(didChangeState: .closed)
        default: delegate?.media(didChangeState: .connecting)
        }
    }

    public func webrtc(_ session: WebRTCSession, didOpenChannel label: ChannelLabel) {
        delegate?.media(didOpenChannel: label)
    }

    public func webrtc(_ session: WebRTCSession, didReceive frame: DataChannelFrame, on label: ChannelLabel) {
        delegate?.media(didReceive: frame, on: label)
    }

    public func webrtc(_ session: WebRTCSession, didRejectMessage error: DataChannelError, on label: String) {
        delegate?.media(didRejectMessage: error)
    }
}
