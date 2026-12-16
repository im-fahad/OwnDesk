import Foundation
import OwnDeskIdentity
import OwnDeskPeers
import OwnDeskProtocol

/// The host's brain: verifies every envelope, runs pairing and session authentication, and drives media.
/// One active controller at a time (spec sections 7, 8, 20, 21).
public actor SessionCoordinator {
    public struct Dependencies: Sendable {
        public var identity: any SigningIdentity
        public var peers: PeerStore
        public var config: AgentConfig
        public var transport: any SignalingTransport
        public var mediaFactory: MediaSessionFactory?
        public var input: (any InputSink)?
        public var clipboard: (any ClipboardBridge)?
        public var power: (any PowerControl)?
        public var now: @Sendable () -> Int64

        public init(identity: any SigningIdentity, peers: PeerStore, config: AgentConfig, transport: any SignalingTransport,
                    mediaFactory: MediaSessionFactory? = nil, input: (any InputSink)? = nil,
                    clipboard: (any ClipboardBridge)? = nil, power: (any PowerControl)? = nil,
                    now: @escaping @Sendable () -> Int64 = { nowMs() }) {
            self.identity = identity; self.peers = peers; self.config = config; self.transport = transport
            self.mediaFactory = mediaFactory; self.input = input; self.clipboard = clipboard; self.power = power; self.now = now
        }
    }

    enum SessionState { case challenged, authenticated, connected }

    struct HostSession {
        let id: String
        let deviceId: String
        let deviceName: String
        let clientNonce: String
        let hostNonce: String
        let expiresAt: Int64
        let path: ConnectionPath
        var state: SessionState
        var connection: ConnectionID?
        var signalingUp = true
        var mediaUp = false
        var lastActivity: Int64
        var lastInput: Int64
        var media: MediaSession?
        var display: MediaDisplay
        var malformedCount = 0
        var malformedWindowStart: Int64
        var captureState: CaptureState = .active
        /// The controller has clipboard sync switched on.
        var clipboardWanted = false
        /// The clipboard counter last sent or written by this session, so neither side echoes the other.
        var clipboardSeen = -1
        /// The display the controller asked for and has not been shown yet.
        var displayAsked: String?
    }

    struct PendingPairing {
        let deviceId: String
        let publicKey: String
        let name: String
        let type: DeviceType
        let connection: ConnectionID
    }

    struct PendingTerminalKey {
        let deviceId: String
        let deviceName: String
        let key: String
        let connection: ConnectionID
    }

    struct PairingState {
        let sessionId: String
        let code: Data
        let qr: QRPayload
        var failures = 0
        var pending: PendingPairing?
    }

    private nonisolated let deps: Dependencies
    private var sender: EnvelopeSender
    private var receiver: EnvelopeReceiver
    /// UNPAIR alone may come from a device that is not allowed to control us, such as a Mac we
    /// control, so it is checked against any paired key, by a receiver that handles nothing else.
    private var unpairReceiver: EnvelopeReceiver
    /// The newest UNPAIR accepted from each device. A copy replayed after the two pair again, still
    /// inside the clock window, is older than this and is refused.
    private var lastUnpairTs: [String: Int64] = [:]
    /// TERMINAL_KEY_REQUEST, like UNPAIR, may come from any paired device, so it has a receiver of
    /// its own that handles nothing else; its replay guard is the timestamp, as UNPAIR's is.
    private var terminalKeyReceiver: EnvelopeReceiver
    private var lastTerminalKeyTs: [String: Int64] = [:]
    private var pendingTerminalKey: PendingTerminalKey?
    private var connections: [ConnectionID: String] = [:]
    private var deviceConnections: [String: ConnectionID] = [:]
    private var pairing: PairingState?
    private var session: HostSession?
    private var lastRejectAt: [String: Int64] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private var port: UInt16
    private let mediaBridge = MediaBridge()
    public private(set) var remoteAccessEnabled = true

    private let eventContinuation: AsyncStream<AgentEvent>.Continuation
    public nonisolated let events: AsyncStream<AgentEvent>

    public init(_ deps: Dependencies) {
        self.deps = deps
        port = deps.config.port
        sender = EnvelopeSender(identity: deps.identity, now: deps.now)
        let peers = deps.peers
        // Any paired device's envelopes verify, so one whose control is switched off can be told so
        // instead of being treated as a stranger. Nothing starts without SESSION_REQUEST, which
        // checks the switch, and every later message is bound to the session that request opened.
        receiver = EnvelopeReceiver(selfDeviceId: deps.identity.deviceId, resolveKey: { peers.pairedKey($0) }, now: deps.now)
        unpairReceiver = EnvelopeReceiver(selfDeviceId: deps.identity.deviceId, resolveKey: { peers.pairedKey($0) }, now: deps.now)
        terminalKeyReceiver = EnvelopeReceiver(selfDeviceId: deps.identity.deviceId, resolveKey: { peers.pairedKey($0) }, now: deps.now)
        var continuation: AsyncStream<AgentEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation = $0 }
        eventContinuation = continuation
        mediaBridge.coordinator = self
    }

    public nonisolated var deviceId: String { deps.identity.deviceId }
    public var trustedDevices: [Peer] { deps.peers.controllers }
    public var hasActiveSession: Bool { session != nil }

    public func setPort(_ port: UInt16) {
        self.port = port
        emit(.listening(port: port, addresses: NetworkInterfaces.lanAddresses(port: port)))
    }

    private func emit(_ event: AgentEvent) { eventContinuation.yield(event) }
    private func now() -> Int64 { deps.now() }

    // MARK: Inbound signaling

    public func handleText(_ text: String, from connection: ConnectionID) async {
        let data = Data(text.utf8)
        if (try? JSONDecoder().decode(Envelope.self, from: data))?.type == SignalingType.unpair.rawValue {
            if case .accepted(let env, .unpair, _) = unpairReceiver.receive(data) {
                await handleUnpair(env, connection: connection)
            } else {
                deps.transport.close(connection)
            }
            return
        }
        if (try? JSONDecoder().decode(Envelope.self, from: data))?.type == SignalingType.terminalKeyRequest.rawValue {
            if case .accepted(let env, .terminalKeyRequest(let p), _) = terminalKeyReceiver.receive(data) {
                handleTerminalKeyRequest(env, p, connection: connection)
            } else {
                deps.transport.close(connection)
            }
            return
        }
        let result = receiver.receive(data)
        switch result {
        case .rejected(let reason, let detail):
            let peek = try? JSONDecoder().decode(Envelope.self, from: data)
            Log.session.notice("rejected \(peek?.type ?? "?", privacy: .public) from \(peek?.from.prefix(12) ?? "?", privacy: .public): \(reason.rawValue, privacy: .public) \(detail ?? "", privacy: .public)")
            if reason == .unknownSender, let peek, peek.type == SignalingType.sessionRequest.rawValue, DeviceID.isValid(peek.from) {
                rateLimitedReject(deviceId: peek.from, connection: connection)
            }
            if reason == .badSignature || reason == .tooLarge {
                deps.transport.close(connection)
            }
        case .accepted(let env, let payload, let senderKey):
            connections[connection] = env.from
            deviceConnections[env.from] = connection
            switch payload {
            case .pairRequest(let p): await handlePairRequest(env, p, senderKey: senderKey, connection: connection)
            case .sessionRequest(let p): await handleSessionRequest(env, p, connection: connection)
            case .sessionAuth(let p): await handleSessionAuth(env, p, connection: connection)
            case .sdpOffer(let p): await handleSdpOffer(env, p)
            case .iceCandidate(let p): handleIceCandidate(env, p)
            case .sessionResume: await handleSessionResume(env, connection: connection)
            case .sessionEnd(let p): await handleSessionEnd(env, p)
            case .pairResult, .sessionChallenge, .sessionAccept, .sessionReject, .sdpAnswer, .unpair,
                 .terminalKeyRequest, .terminalKeyResult:
                Log.session.notice("ignoring controller-bound type \(env.type, privacy: .public)")
            }
        }
    }

    public func connectionOpened(_ connection: ConnectionID) {}

    public func connectionClosed(_ connection: ConnectionID) async {
        if let deviceId = connections.removeValue(forKey: connection), deviceConnections[deviceId] == connection {
            deviceConnections.removeValue(forKey: deviceId)
        }
        if let pending = pairing?.pending, pending.connection == connection {
            pairing?.pending = nil
            emit(.pairingFailed("controller disconnected before approval"))
        }
        if let pending = pendingTerminalKey, pending.connection == connection {
            // The device gave up waiting; the question it asked no longer has anyone to answer.
            pendingTerminalKey = nil
            cancelTimer("terminal-key")
            emit(.terminalKeyResolved(deviceName: pending.deviceName, status: .expired))
        }
        if var s = session, s.connection == connection {
            s.signalingUp = false
            s.connection = nil
            session = s
            if s.state == .challenged {
                await tearDown(reason: .error, notify: false)
            } else {
                startResumeWindowIfNeeded()
            }
        }
    }

    // MARK: Pairing

    public func openPairing() -> QRPayload {
        let sessionId = Base64URL.encode(Pairing.randomSecret())
        let code = Pairing.randomSecret()
        let qr = QRPayload(
            hostDeviceId: deps.identity.deviceId,
            hostName: deps.config.hostName,
            addresses: NetworkInterfaces.lanAddresses(port: port),
            rendezvousUrl: deps.config.rendezvousURL,
            pairingSessionId: sessionId,
            pairingCode: code,
            now: now()
        )
        pairing = PairingState(sessionId: sessionId, code: code, qr: qr)
        receiver.acceptPairRequests = true
        schedule("pairing", afterMs: Pairing.ttlMs) { [weak self] in await self?.closePairing(reason: "expired") }
        emit(.pairingOpened(qr))
        return qr
    }

    public func cancelPairing() {
        closePairing(reason: "cancelled")
    }

    private func closePairing(reason: String?) {
        guard pairing != nil else { return }
        pairing = nil
        receiver.acceptPairRequests = false
        cancelTimer("pairing")
        if let reason { emit(.pairingFailed(reason)) }
        emit(.pairingClosed)
    }

    private func handlePairRequest(_ env: Envelope, _ p: PairRequestPayload, senderKey: Data, connection: ConnectionID) async {
        guard var state = pairing else {
            sendPairResult(to: env.from, connection: connection, approved: false, reason: .expired)
            return
        }
        guard now() < state.qr.expires_at else {
            sendPairResult(to: env.from, connection: connection, approved: false, reason: .expired)
            closePairing(reason: "expired")
            return
        }
        guard state.pending == nil else {
            sendPairResult(to: env.from, connection: connection, approved: false, reason: .busy)
            return
        }
        let proofOk = p.pairing_session_id == state.sessionId
            && Pairing.verifyProof(pairingCode: state.code, pairingSessionId: state.sessionId, controllerDeviceId: env.from, proof: p.proof)
        guard proofOk else {
            state.failures += 1
            pairing = state
            sendPairResult(to: env.from, connection: connection, approved: false, reason: .badProof)
            Log.session.notice("pairing proof failed (\(state.failures, privacy: .public))")
            if state.failures >= Pairing.maxFailedProofs { closePairing(reason: "too many failed proofs") }
            return
        }
        state.pending = PendingPairing(deviceId: env.from, publicKey: p.public_key, name: p.device_name, type: p.device_type, connection: connection)
        pairing = state
        let fingerprint = (try? DeviceID.fingerprint(deviceId: env.from)) ?? env.from
        emit(.pairingRequest(deviceId: env.from, deviceName: p.device_name, deviceType: p.device_type, fingerprint: fingerprint))
    }

    /// The user's decision from the host UI or CLI, after comparing fingerprints.
    public func resolvePairing(approved: Bool) async {
        guard let state = pairing, let pending = state.pending else { return }
        if approved {
            do {
                // One pairing records both directions: both sides have each other's key by now, and
                // both users compared fingerprints. Whether the other Mac will actually host for us
                // is still gated by its own Remote Access switch. A phone is the exception: it runs
                // no hosting half, so recording that we may control it only produces a row that can
                // never come alive.
                try deps.peers.pair(deviceId: pending.deviceId, publicKey: pending.publicKey, name: pending.name,
                                    type: pending.type, mayControlUs: true, weMayControl: pending.type == .mac,
                                    now: now())
            } catch {
                emit(.pairingFailed("could not save trusted device: \(error.localizedDescription)"))
                sendPairResult(to: pending.deviceId, connection: pending.connection, approved: false, reason: .denied)
                closePairing(reason: nil)
                return
            }
            sendPairResult(to: pending.deviceId, connection: pending.connection, approved: true, reason: nil)
            emit(.pairingCompleted(deviceId: pending.deviceId, deviceName: pending.name))
            closePairing(reason: nil)
        } else {
            sendPairResult(to: pending.deviceId, connection: pending.connection, approved: false, reason: .denied)
            closePairing(reason: "denied by user")
        }
    }

    private func sendPairResult(to deviceId: String, connection: ConnectionID, approved: Bool, reason: PairRejectReason?) {
        let payload = PairResultPayload(approved: approved, reason: reason, host_public_key: deps.identity.publicKeyB64, host_name: deps.config.hostName, rendezvous_url: deps.config.rendezvousURL)
        send(.pairResult(payload), to: deviceId, session: "", via: connection)
        forgetAttempt(deviceId)
    }

    // MARK: Session establishment

    private func handleSessionRequest(_ env: Envelope, _ p: SessionRequestPayload, connection: ConnectionID) async {
        guard remoteAccessEnabled else { reject(env.from, .remoteAccessDisabled, connection: connection); return }
        guard let device = deps.peers.peer(env.from) else { reject(env.from, .untrusted, connection: connection); return }
        // Paired, but this Mac has switched off that device's control: say so, so it can tell the
        // person why, rather than answer as if it were a stranger and have it drop the pairing.
        guard device.mayControlUs else { reject(env.from, .revoked, connection: connection); return }
        guard p.versions.contains(where: { Envelope.supportedVersions.contains($0) }) else {
            reject(env.from, .versionUnsupported, connection: connection); return
        }
        if let existing = session {
            if existing.deviceId == env.from {
                await tearDown(reason: .replaced, notify: false)
            } else if existing.mediaUp || existing.signalingUp {
                reject(env.from, .busy, connection: connection); return
            } else {
                await tearDown(reason: .error, notify: false)
            }
        }

        let sessionId = Base64URL.encode(Pairing.randomSecret())
        let hostNonce = Base64URL.encode(Pairing.randomSecret())
        let t = now()
        session = HostSession(
            id: sessionId, deviceId: env.from, deviceName: device.name, clientNonce: p.client_nonce, hostNonce: hostNonce,
            expiresAt: t + Int64(Limits.sessionLifetimeHours) * 3_600_000, path: p.path, state: .challenged, connection: connection,
            lastActivity: t, lastInput: t, media: nil, display: MediaDisplay.main(), malformedWindowStart: t
        )
        let challenge = SessionChallengePayload(host_nonce: hostNonce, client_nonce: p.client_nonce, session_id: sessionId, version: Envelope.protocolVersion, expires_at: session!.expiresAt)
        send(.sessionChallenge(challenge), to: env.from, session: sessionId, via: connection)
        forgetAttempt(env.from)
        emit(.sessionRequested(deviceId: env.from, deviceName: device.name))
        schedule("challenge", afterMs: Int64(Limits.challengeTimeoutSeconds) * 1000) { [weak self] in
            await self?.challengeTimedOut(sessionId: sessionId)
        }
    }

    private func challengeTimedOut(sessionId: String) async {
        guard let s = session, s.id == sessionId, s.state == .challenged else { return }
        Log.session.notice("challenge timed out")
        await tearDown(reason: .error, notify: false)
    }

    private func handleSessionAuth(_ env: Envelope, _ p: SessionAuthPayload, connection: ConnectionID) async {
        guard var s = session, s.state == .challenged, env.session == s.id, env.from == s.deviceId,
              p.client_nonce == s.clientNonce, p.host_nonce == s.hostNonce
        else {
            Log.session.notice("SESSION_AUTH did not match the outstanding challenge")
            reject(env.from, .authFailed, connection: connection, session: env.session)
            if let s = session, s.deviceId == env.from { await tearDown(reason: .error, notify: false) }
            return
        }
        cancelTimer("challenge")
        s.state = .authenticated
        s.connection = connection
        s.lastActivity = now()
        deps.peers.touchSeen(env.from, at: now())
        // Before capture, not after it: a display that is off has nothing to capture.
        deps.power?.acquire()

        if let factory = deps.mediaFactory {
            do {
                let media = try factory()
                media.delegate = mediaBridge
                media.setPath(s.path)
                s.display = try await media.start()
                s.media = media
            } catch {
                Log.media.error("media start failed: \(String(describing: error), privacy: .public)")
                emit(.warning("Media could not start: \(error). Is Screen Recording granted?"))
                session = nil
                deps.power?.release()
                reject(env.from, .hostError, connection: connection, session: env.session)
                return
            }
        }
        session = s
        deps.input?.configure(display: s.display)

        let accept = SessionAcceptPayload(client_nonce: s.clientNonce, host_nonce: s.hostNonce, display: s.display.info, resume_window_s: Limits.resumeWindowSeconds)
        send(.sessionAccept(accept), to: s.deviceId, session: s.id, via: connection)
        emit(.sessionAuthenticated(deviceId: s.deviceId, deviceName: s.deviceName))
        scheduleHousekeeping()
    }

    private func handleSdpOffer(_ env: Envelope, _ p: SdpOfferPayload) async {
        guard let s = session, s.id == env.session, s.deviceId == env.from, s.state != .challenged else { return }
        touch()
        guard let media = s.media else {
            Log.session.notice("offer received but media is disabled")
            await tearDown(reason: .error, notify: true)
            return
        }
        do {
            let answer = try await media.answer(offer: p.sdp)
            send(.sdpAnswer(SdpAnswerPayload(sdp: answer)), to: s.deviceId, session: s.id, via: nil)
        } catch {
            Log.media.error("answer failed: \(String(describing: error), privacy: .public)")
            await tearDown(reason: .error, notify: true)
        }
    }

    private func handleIceCandidate(_ env: Envelope, _ p: IceCandidatePayload) {
        guard let s = session, s.id == env.session, s.deviceId == env.from, s.state != .challenged else { return }
        touch()
        s.media?.add(candidate: p)
    }

    private func handleSessionResume(_ env: Envelope, connection: ConnectionID) async {
        guard var s = session, s.id == env.session, s.deviceId == env.from, s.state != .challenged,
              now() < s.expiresAt, now() - s.lastActivity <= Int64(Limits.resumeWindowSeconds) * 1000,
              deps.peers.controller(env.from) != nil
        else {
            reject(env.from, .expired, connection: connection, session: env.session)
            return
        }
        cancelTimer("resume")
        s.connection = connection
        s.signalingUp = true
        s.lastActivity = now()
        session = s
        let accept = SessionAcceptPayload(client_nonce: s.clientNonce, host_nonce: s.hostNonce, display: s.display.info, resume_window_s: Limits.resumeWindowSeconds)
        send(.sessionAccept(accept), to: s.deviceId, session: s.id, via: connection)
        emit(.info("session resumed by \(s.deviceName)"))
    }

    private func handleSessionEnd(_ env: Envelope, _ p: SessionEndPayload) async {
        guard let s = session, s.id == env.session, s.deviceId == env.from else { return }
        await tearDown(reason: p.reason, notify: false)
    }

    // MARK: Media callbacks (from MediaBridge)

    func mediaCandidate(_ candidate: IceCandidatePayload) {
        guard let s = session else { return }
        send(.iceCandidate(candidate), to: s.deviceId, session: s.id, via: nil)
    }

    func mediaState(_ state: MediaConnectionState) async {
        guard var s = session else { return }
        switch state {
        case .connected(let path):
            s.mediaUp = true
            s.state = .connected
            s.lastActivity = now()
            session = s
            cancelTimer("resume")
            emit(.sessionConnected(deviceName: s.deviceName, path: path))
        case .disconnected, .failed:
            s.mediaUp = false
            session = s
            deps.input?.releaseAll()
            startResumeWindowIfNeeded()
        case .closed:
            s.mediaUp = false
            session = s
        case .connecting:
            break
        }
    }

    func mediaChannelOpened(_ label: ChannelLabel) {
        guard let s = session, label == .control else { return }
        s.media?.send(.displayInfo(s.display.info), ts: 0)
        // Start the controller from a known state rather than letting it assume.
        s.media?.send(.captureState(s.captureState, detail: nil), ts: 0)
        sendDisplayList()
    }

    /// Capture stopped or came back. A restarted capture can be a different size, so the display
    /// goes out again and input is remapped to it before anything else uses it.
    func mediaCaptureChanged(_ state: CaptureState, detail: String?, display: MediaDisplay?) {
        guard var s = session else { return }
        var displayChanged = false
        var switched = false
        if let display {
            // Announced on its own account, because an outage too short to report can still come
            // back at a different size.
            displayChanged = s.display.info != display.info
            switched = s.display.displayID != display.displayID
            s.display = display
            deps.input?.configure(display: display)
            if s.displayAsked == display.info.display_id {
                s.displayAsked = nil
                if switched, deps.config.inputEnabled { deps.input?.centrePointer() }
            }
        }
        let stateChanged = s.captureState != state
        s.captureState = state
        session = s
        if displayChanged { s.media?.send(.displayInfo(s.display.info), ts: now()) }
        if switched {
            sendDisplayList()
            let name = s.media?.displays.first { $0.id == s.display.info.display_id }?.name
            emit(.info("showing \(name ?? "another display")"))
        }
        guard stateChanged else { return }
        s.media?.send(.captureState(state, detail: detail), ts: now())
        switch state {
        case .active: emit(.info("screen capture resumed"))
        case .pausedLocked: emit(.info("screen capture paused: this Mac is locked"))
        case .pausedDisplayAsleep: emit(.info("screen capture paused: the display is asleep"))
        case .pausedError: emit(.warning("screen capture stopped: \(detail ?? "unknown reason")"))
        }
    }

    /// A display was plugged in, unplugged or rearranged.
    func mediaDisplaysChanged() {
        guard var s = session, let media = s.media else { return }
        // Gone before it could be shown. If it comes back it is shown then, but not as an answer.
        if let asked = s.displayAsked, !media.displays.contains(where: { $0.id == asked }) {
            s.displayAsked = nil
            session = s
        }
        sendDisplayList()
    }

    private func sendDisplayList() {
        guard let s = session, let displays = s.media?.displays, !displays.isEmpty else { return }
        s.media?.send(.displayList(displays, active: s.display.info.display_id), ts: now())
    }

    /// The controller asked for another display. The answer to one that can be shown comes with its
    /// first frame, in `mediaCaptureChanged`; anything else is answered now with things as they are,
    /// so the controller's menu does not go on showing a choice that came to nothing.
    private func selectDisplay(_ id: String) {
        guard var s = session, let media = s.media else { return }
        let alreadyShown = id == s.display.info.display_id && s.displayAsked == nil
        guard !alreadyShown, media.select(displayId: id) else { sendDisplayList(); return }
        s.displayAsked = id
        session = s
    }

    func mediaFrame(_ frame: DataChannelFrame, on label: ChannelLabel) async {
        guard var s = session else { return }
        let t = now()
        s.lastActivity = t
        switch frame.message {
        case .hello(let versions, _, _):
            session = s
            if !versions.contains(where: { Envelope.supportedVersions.contains($0) }) {
                await tearDown(reason: .error, notify: true)
            }
        case .ping(let nonce):
            session = s
            s.media?.send(.pong(nonce: nonce), ts: t)
        case .pong, .displayInfo, .captureState, .displayList:
            session = s
        case .selectDisplay(let id):
            session = s
            selectDisplay(id)
        case .clipboard(let text):
            // Only when the person on that device switched sync on: nothing arrives unasked.
            guard s.clipboardWanted, let clipboard = deps.clipboard else { session = s; return }
            s.clipboardSeen = clipboard.write(text)
            session = s
            emit(.info("clipboard from \(s.deviceName): \(text.count) characters"))
        case .clipboardSync(let enabled):
            s.clipboardWanted = enabled
            session = s
            clipboardSyncChanged()
        case .streamSettings(let maxHeight, let maxFps, let prefer):
            session = s
            s.media?.applyStreamSettings(maxHeight: maxHeight, maxFps: maxFps, preferLatency: prefer == .latency)
            emit(.info("stream settings: \(maxHeight.map { "\($0)p" } ?? "auto height"), \(maxFps.map { "\($0) fps" } ?? "auto fps"), \(prefer?.rawValue ?? "auto")"))
        case .bye(let reason):
            await tearDown(reason: reason, notify: false)
        case .mouseMove, .mouseMoveRel, .mouseDown, .mouseUp, .scroll, .keyDown, .keyUp, .text:
            s.lastInput = t
            session = s
            if deps.config.inputEnabled { deps.input?.inject(frame.message, sentAt: frame.ts, now: t) }
        }
    }

    // MARK: Clipboard sync

    /// The session's clipboard state changed: the controller switched sync on or off, or the
    /// switch here for that device moved. Tells the controller whether this Mac shares, and sends
    /// this Mac's clipboard straight away when it does, then on every change.
    private func clipboardSyncChanged() {
        guard var s = session else { return }
        let shares = deps.clipboard != nil && (deps.peers.peer(s.deviceId)?.sharesClipboard ?? false)
        s.media?.send(.clipboardSync(enabled: shares), ts: now())
        cancelTimer("clipboard")
        guard shares, s.clipboardWanted else { return }
        s.clipboardSeen = -1
        session = s
        sendClipboardIfChanged()
    }

    /// A device's "share this Mac's clipboard" switch moved here; tell it now if it is connected.
    public func clipboardSharingChanged(for deviceId: String) {
        guard session?.deviceId == deviceId else { return }
        clipboardSyncChanged()
    }

    /// Looks at the clipboard once a second while sharing, and sends it when it changed.
    private func sendClipboardIfChanged() {
        guard var s = session, s.clipboardWanted, let clipboard = deps.clipboard,
              deps.peers.peer(s.deviceId)?.sharesClipboard ?? false else { return }
        let count = clipboard.changeCount
        if count != s.clipboardSeen {
            s.clipboardSeen = count
            session = s
            if let text = clipboard.readText(), !text.isEmpty, text.unicodeScalars.count <= Limits.clipboardMaxCodePoints {
                s.media?.send(.clipboard(text), ts: now())
            }
        }
        schedule("clipboard", afterMs: 1000) { [weak self] in await self?.sendClipboardIfChanged() }
    }

    func mediaRejected(_ error: DataChannelError) async {
        guard var s = session else { return }
        let t = now()
        if t - s.malformedWindowStart >= 60_000 { s.malformedWindowStart = t; s.malformedCount = 0 }
        s.malformedCount += 1
        session = s
        if s.malformedCount >= Limits.malformedPerMinuteBeforeDisconnect {
            Log.session.error("too many malformed data channel messages")
            await tearDown(reason: .error, notify: true)
        }
    }

    // MARK: Session lifecycle

    private func touch() {
        session?.lastActivity = now()
    }

    private func startResumeWindowIfNeeded() {
        guard let s = session, !s.mediaUp, !s.signalingUp else { return }
        schedule("resume", afterMs: Int64(Limits.resumeWindowSeconds) * 1000) { [weak self] in
            guard let self, let s = await self.session, !s.mediaUp, !s.signalingUp else { return }
            await self.tearDown(reason: .error, notify: false)
        }
    }

    private func scheduleHousekeeping() {
        schedule("housekeeping", afterMs: 60_000) { [weak self] in await self?.housekeeping() }
    }

    private func housekeeping() async {
        guard let s = session else { return }
        let t = now()
        if t >= s.expiresAt {
            await tearDown(reason: .expired, notify: true)
            return
        }
        if t - s.lastInput >= Int64(deps.config.idleTimeout * 1000) {
            await tearDown(reason: .idleTimeout, notify: true)
            return
        }
        scheduleHousekeeping()
    }

    public func endSession(reason: SessionEndReason = .user) async {
        await tearDown(reason: reason, notify: true)
    }

    /// Ends the session only if it belongs to this device, as when its control is switched off.
    public func endSession(of deviceId: String, reason: SessionEndReason) async {
        guard session?.deviceId == deviceId else { return }
        await tearDown(reason: reason, notify: true)
    }

    private func tearDown(reason: SessionEndReason, notify: Bool) async {
        guard let s = session else { return }
        session = nil
        for key in ["challenge", "resume", "housekeeping", "clipboard"] { cancelTimer(key) }
        if notify {
            s.media?.send(.bye(reason), ts: now())
            send(.sessionEnd(SessionEndPayload(reason: reason)), to: s.deviceId, session: s.id, via: nil)
        }
        deps.input?.releaseAll()
        await s.media?.stop()
        deps.power?.release()
        receiver.forgetSession(from: s.deviceId, session: s.id)
        sender.forgetSession(to: s.deviceId, session: s.id)
        sender.forgetSession(to: s.deviceId, session: "")
        receiver.forgetSession(from: s.deviceId, session: "")
        emit(.sessionEnded(reason))
    }

    // MARK: Trust and kill switch

    /// Revoking removes the device and ends its session. It must pair again from scratch (spec
    /// section 20): between two Macs the directions are not separate permissions.
    public func revoke(deviceId: String) async {
        guard deps.peers.peer(deviceId) != nil else { return }
        _ = try? deps.peers.forget(deviceId)
        removeTerminalKeys(of: deviceId)
        receiver.forgetSender(deviceId)
        if let s = session, s.deviceId == deviceId {
            await tearDown(reason: .revoked, notify: true)
        }
        if let connection = deviceConnections[deviceId] { deps.transport.close(connection) }
        emit(.deviceRevoked(deviceId: deviceId))
    }

    /// A paired device removed the pairing on its side and asks us to do the same, so neither end
    /// keeps a trust the other has dropped. The envelope is signed with that device's own key, so
    /// nobody else can end its pairing.
    private func handleUnpair(_ env: Envelope, connection: ConnectionID) async {
        guard let peer = deps.peers.peer(env.from), env.ts > (lastUnpairTs[env.from] ?? 0) else {
            deps.transport.close(connection)
            return
        }
        lastUnpairTs[env.from] = env.ts
        if let s = session, s.deviceId == env.from {
            await tearDown(reason: .revoked, notify: true)
        }
        _ = try? deps.peers.forget(env.from)
        removeTerminalKeys(of: env.from)
        receiver.forgetSender(env.from)
        unpairReceiver.forgetSender(env.from)
        deps.transport.close(connection)
        emit(.deviceUnpaired(deviceId: env.from, deviceName: peer.name))
    }

    // MARK: Terminal keys

    private var authorizedKeys: AuthorizedKeys { AuthorizedKeys(file: deps.config.authorizedKeysFile ?? AuthorizedKeys.standardFile) }

    /// A paired device asks to open terminals on this Mac with its SSH key (spec section 7.7). A key
    /// already there is confirmed at once; a new one waits for a click here, one request at a time.
    private func handleTerminalKeyRequest(_ env: Envelope, _ p: TerminalKeyRequestPayload, connection: ConnectionID) {
        // Seq restarts at 1 with every attempt, so the timestamp is what keeps a copy from replaying.
        terminalKeyReceiver.forgetSender(env.from)
        guard let peer = deps.peers.peer(env.from), env.ts > (lastTerminalKeyTs[env.from] ?? 0) else {
            deps.transport.close(connection)
            return
        }
        lastTerminalKeyTs[env.from] = env.ts
        guard remoteAccessEnabled else {
            sendTerminalKeyResult(.denied, to: env.from, connection: connection)
            return
        }
        if authorizedKeys.contains(key: p.ssh_public_key) {
            sendTerminalKeyResult(.alreadyInstalled, to: env.from, connection: connection)
            return
        }
        if let pending = pendingTerminalKey, pending.deviceId != env.from {
            sendTerminalKeyResult(.busy, to: env.from, connection: connection)
            return
        }
        pendingTerminalKey = PendingTerminalKey(deviceId: env.from, deviceName: peer.name, key: p.ssh_public_key, connection: connection)
        let fingerprint = (try? DeviceID.fingerprint(deviceId: env.from)) ?? env.from
        emit(.terminalKeyRequest(deviceId: env.from, deviceName: peer.name, deviceFingerprint: fingerprint,
                                 keyFingerprint: AuthorizedKeys.fingerprint(of: p.ssh_public_key), username: AuthorizedKeys.username))
        schedule("terminal-key", afterMs: Pairing.ttlMs) { [weak self] in await self?.terminalKeyExpired() }
    }

    /// The decision made here, by a person, about the request on screen.
    public func resolveTerminalKey(approved: Bool) {
        guard let pending = pendingTerminalKey else { return }
        pendingTerminalKey = nil
        cancelTimer("terminal-key")
        var status: TerminalKeyStatus = .denied
        if approved {
            do {
                status = try authorizedKeys.install(key: pending.key, deviceId: pending.deviceId, deviceName: pending.deviceName) == .installed
                    ? .installed : .alreadyInstalled
            } catch {
                status = .failed
                emit(.warning("could not add \(pending.deviceName)'s key to authorized_keys: \(error.localizedDescription)"))
            }
        }
        sendTerminalKeyResult(status, to: pending.deviceId, connection: pending.connection)
        emit(.terminalKeyResolved(deviceName: pending.deviceName, status: status))
    }

    private func terminalKeyExpired() {
        guard let pending = pendingTerminalKey else { return }
        pendingTerminalKey = nil
        sendTerminalKeyResult(.expired, to: pending.deviceId, connection: pending.connection)
        emit(.terminalKeyResolved(deviceName: pending.deviceName, status: .expired))
    }

    /// Only a key that is in place comes with the account and this Mac's host keys.
    private func sendTerminalKeyResult(_ status: TerminalKeyStatus, to deviceId: String, connection: ConnectionID) {
        let granted = status == .installed || status == .alreadyInstalled
        let payload = TerminalKeyResultPayload(status: status,
                                               username: granted ? AuthorizedKeys.username : "",
                                               host_keys: granted ? Array(hostKeys().prefix(4)) : [])
        send(.terminalKeyResult(payload), to: deviceId, session: "", via: connection)
        sender.forgetSession(to: deviceId, session: "")
    }

    private func hostKeys() -> [String] {
        deps.config.sshHostKeysDirectory.map { AuthorizedKeys.hostKeys(directory: $0) } ?? AuthorizedKeys.hostKeys()
    }

    /// A device that is no longer paired loses the key OwnDesk put in for it.
    private func removeTerminalKeys(of deviceId: String) {
        if let removed = try? authorizedKeys.remove(deviceId: deviceId), removed > 0 {
            emit(.info("removed \(removed) terminal key\(removed == 1 ? "" : "s") of an unpaired device from authorized_keys"))
        }
        if pendingTerminalKey?.deviceId == deviceId {
            pendingTerminalKey = nil
            cancelTimer("terminal-key")
        }
    }

    public func setRemoteAccess(_ enabled: Bool) async {
        guard enabled != remoteAccessEnabled else { return }
        remoteAccessEnabled = enabled
        if !enabled {
            closePairing(reason: "remote access disabled")
            await tearDown(reason: .remoteAccessDisabled, notify: true)
        }
        emit(.remoteAccessChanged(enabled))
    }

    public func shutdown() async {
        closePairing(reason: nil)
        await tearDown(reason: .error, notify: true)
        for key in timers.keys { cancelTimer(key) }
    }

    // MARK: Helpers

    private func reject(_ deviceId: String, _ reason: SessionRejectReason, connection: ConnectionID, session: String = "") {
        send(.sessionReject(SessionRejectPayload(reason: reason)), to: deviceId, session: session, via: connection)
        if session.isEmpty { forgetAttempt(deviceId) }
        emit(.rejected(deviceId: deviceId, reason: reason))
    }

    /// A pairing attempt or a session attempt is one exchange in the empty session namespace.
    /// Both sides reset their `seq` state for it once the reply is sent (spec section 6).
    private func forgetAttempt(_ deviceId: String) {
        receiver.forgetSession(from: deviceId, session: "")
        sender.forgetSession(to: deviceId, session: "")
    }

    /// One signed rejection per unknown device per minute. Strangers get no other state (spec section 8.3).
    private func rateLimitedReject(deviceId: String, connection: ConnectionID) {
        let t = now()
        if let last = lastRejectAt[deviceId], t - last < 60_000 { return }
        lastRejectAt[deviceId] = t
        reject(deviceId, .untrusted, connection: connection)
    }

    private func send(_ payload: SignalingPayload, to deviceId: String, session: String, via connection: ConnectionID?) {
        guard let target = connection ?? deviceConnections[deviceId] else {
            Log.session.notice("no connection for \(deviceId.prefix(12), privacy: .public); dropping \(payload.type.rawValue, privacy: .public)")
            return
        }
        do {
            let env = try sender.build(payload, to: deviceId, session: session)
            deps.transport.send(String(decoding: try env.serialized(), as: UTF8.self), to: target)
        } catch {
            Log.session.error("failed to build \(payload.type.rawValue, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private func schedule(_ key: String, afterMs: Int64, _ action: @escaping @Sendable () async -> Void) {
        cancelTimer(key)
        timers[key] = Task { [afterMs] in
            try? await Task.sleep(nanoseconds: UInt64(max(afterMs, 0)) * 1_000_000)
            guard !Task.isCancelled else { return }
            await action()
        }
    }

    private func cancelTimer(_ key: String) {
        timers.removeValue(forKey: key)?.cancel()
    }
}

/// Hops media callbacks from WebRTC threads into the actor, preserving their order.
final class MediaBridge: MediaSessionDelegate, @unchecked Sendable {
    weak var coordinator: SessionCoordinator?
    private let queue = OrderedExecutor()

    func media(didGenerateCandidate candidate: IceCandidatePayload) {
        queue.enqueue { [weak self] in await self?.coordinator?.mediaCandidate(candidate) }
    }
    func media(didChangeState state: MediaConnectionState) {
        queue.enqueue { [weak self] in await self?.coordinator?.mediaState(state) }
    }
    func media(didOpenChannel label: ChannelLabel) {
        queue.enqueue { [weak self] in await self?.coordinator?.mediaChannelOpened(label) }
    }
    func media(didReceive frame: DataChannelFrame, on label: ChannelLabel) {
        queue.enqueue { [weak self] in await self?.coordinator?.mediaFrame(frame, on: label) }
    }
    func media(didRejectMessage error: DataChannelError) {
        queue.enqueue { [weak self] in await self?.coordinator?.mediaRejected(error) }
    }
    func media(didChangeCapture state: CaptureState, detail: String?, display: MediaDisplay?) {
        queue.enqueue { [weak self] in await self?.coordinator?.mediaCaptureChanged(state, detail: detail, display: display) }
    }
    func mediaDidChangeDisplays() {
        queue.enqueue { [weak self] in await self?.coordinator?.mediaDisplaysChanged() }
    }
}
