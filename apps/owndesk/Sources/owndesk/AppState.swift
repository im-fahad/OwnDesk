import AppKit
import Combine
import Foundation
import Network
import OwnDeskAgentCore
import OwnDeskControllerCore
import OwnDeskIdentity
import OwnDeskLocalControl
import OwnDeskPeers
import OwnDeskProtocol
import OwnDeskTerminal
import UserNotifications
import WebRTC

/// What the user can ask for when the link cannot carry everything. Fewer pixels per frame is the
/// most direct way to cut delay on a narrow link.
enum QualityPreset: String, CaseIterable, Identifiable {
    case auto, p1080, p720, p540, p360

    var id: String { rawValue }

    var maxHeight: Int? {
        switch self {
        case .auto: nil
        case .p1080: 1080
        case .p720: 720
        case .p540: 540
        case .p360: 360
        }
    }

    var label: String {
        switch self {
        case .auto: "Automatic"
        case .p1080: "1080p"
        case .p720: "720p"
        case .p540: "540p"
        case .p360: "360p"
        }
    }
}

/// Both cores export a `nowMs`, so this app uses its own to keep call sites unambiguous.
func currentMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

/// One model for both halves of the app. A Mac can host, control, or do both, and the two share an
/// identity and a peer list so everyone else sees a single device.
@MainActor
final class AppState: ObservableObject {

    // MARK: Hosting, the incoming half

    struct IncomingSession: Equatable {
        var deviceName: String
        var phase: String
        var path: String?
        var since: Date
    }

    struct PendingRequest: Equatable {
        var deviceId: String
        var name: String
        var type: DeviceType
        var fingerprint: String
    }

    struct PairingInvite {
        var qr: QRPayload
        var payloadText: String
        var image: NSImage?
        var expiresAt: Date
    }

    @Published var hosting = false
    @Published var hostPort: UInt16 = 0
    @Published var hostAddresses: [String] = []
    @Published var incoming: IncomingSession?
    /// A request to compare and approve must never sit behind the full-screen code.
    /// A paired device asking to open terminals here, waiting for Allow or Deny.
    @Published var terminalKeyRequest: TerminalKeyRequest?
    @Published var pendingRequest: PendingRequest? {
        didSet { if pendingRequest != nil { PairingCodeWindow.close() } }
    }
    /// The full-screen code shows this invite, so it goes when the invite does.
    @Published var invite: PairingInvite? {
        didSet { if invite == nil { PairingCodeWindow.close() } }
    }
    @Published var pairingOutcome: String?
    /// The device a pairing just finished with, on either side. The pairing sheet confirms it
    /// briefly and then closes, so the sidebar listing the new device is what the user sees.
    @Published var justPaired: String?
    @Published var screenRecording = Permissions.screenRecordingGranted
    @Published var accessibility = Permissions.accessibilityGranted

    // MARK: Controlling, the outgoing half

    @Published var peerList: [Peer] = []
    @Published var discovered: [HostDiscovery.DiscoveredHost] = []
    @Published var selectedPeerId: String?
    @Published var state: SessionClient.State = .idle
    @Published var rtt: Double?
    @Published var display: DisplayInfo?
    /// The controlled Mac's displays, and the one being shown. Empty until it says, and always for a
    /// host too old to.
    @Published var displays: [DisplayChoice] = []
    @Published var shownDisplay = ""
    /// What the host says about its own screen capture. A paused capture leaves the last frame on
    /// screen, which is indistinguishable from a still desktop unless we say so.
    @Published var captureState: CaptureState = .active
    @Published var videoSize: CGSize = .zero
    @Published var quality: QualityPreset = .auto { didSet { applyStreamSettings() } }
    @Published var smoothMotion = false { didSet { applyStreamSettings() } }
    @Published var sendInput = true
    /// Clipboard sync with the Mac being controlled, remembered between sessions. Off by default.
    @Published var clipboardSync = UserDefaults.standard.bool(forKey: "clipboardSync") {
        didSet { clipboardSyncChanged() }
    }
    /// Whether the controlled Mac shares its own clipboard with this one; nil until it says.
    @Published var hostSharesClipboard: Bool?
    /// The local clipboard counter last sent or written, so neither side echoes the other.
    var pasteboardSeen = -1
    var clipboardTimer: Timer?
    /// A one-off address for the next connection, set only by the control channel's `connect`.
    /// What a person chooses is kept per Mac, in `addressPins`.
    var manualAddress = ""
    /// The address each Mac is tried at first, by device id, as chosen in its address sheet. A Mac
    /// without one uses whichever of its addresses answers.
    @Published private(set) var addressPins: [String: String] =
        UserDefaults.standard.dictionary(forKey: "addressPins") as? [String: String] ?? [:]
    /// The Mac whose address sheet is open.
    @Published var choosingAddress: Peer?
    @Published var textToSend = ""

    // MARK: Pairing input, shared

    @Published var pairingText = ""
    @Published var pairingAddress = ""
    @Published var pairingStatus = ""
    @Published var isPairing = false

    // MARK: Chrome

    @Published var showSidebar = true
    @Published var showLog = false
    @Published var showTextField = false
    @Published var log: [String] = []
    @Published var lastMessage = ""

    let config: AppConfiguration
    let identity: any SigningIdentity
    let peers: PeerStore
    /// This Mac's SSH key for the terminal. Separate from its OwnDesk identity: the two sign for
    /// different protocols, and nothing signed for one can be replayed as the other.
    let sshKey: SSHDeviceKey
    /// Each Mac's SSH host key, pinned the first time a terminal is opened on it.
    let knownHosts: KnownHosts
    /// How to log in to each Mac's terminal, by device id.
    @Published var terminalSettings: [String: TerminalSettings] = [:]
    /// The Mac whose terminal settings are being asked for or edited.
    @Published var terminalSetup: Peer?
    private(set) var agent: Agent?
    private var agentEvents: Task<Void, Never>?
    private var session: SessionClient?
    private var sessionEvents: Task<Void, Never>?
    private let discovery: HostDiscovery
    private var control: LocalControlServer?
    private var permissionTimer: Timer?
    private var pendingRenderer: RTCVideoRenderer?
    private var lastMoveAt: TimeInterval = 0
    private var pendingMove: DataChannelMessage?
    private var moveFlush: DispatchWorkItem?
    private let notificationsAvailable = Bundle.main.bundleIdentifier != nil

    var fingerprint: String { identity.fingerprint }
    var isConnected: Bool { if case .connected = state { return true } else { return false } }
    var isBusy: Bool {
        switch state {
        case .idle, .ended: false
        default: true
        }
    }

    init(config: AppConfiguration) {
        // Before touching the data folder. A second copy that got as far as opening its control
        // channel would overwrite the running copy's control file on its way out.
        AppDelegate.exitIfAlreadyRunning()
        self.config = config
        do {
            identity = try config.loadIdentity()
            peers = try PeerStore(directory: config.dataDirectory)
        } catch {
            let alert = NSAlert()
            alert.messageText = "OwnDesk cannot start"
            alert.informativeText = "\(error)"
            alert.runModal()
            exit(1)
        }
        var startupNotes: [String] = []
        sshKey = Self.loadSSHKey(at: config.dataDirectory.appendingPathComponent("ssh-key.json"), notes: &startupNotes)
        knownHosts = KnownHosts(url: config.dataDirectory.appendingPathComponent("known-hosts.json"))
        terminalSettings = Self.loadTerminalSettings()
        // Whichever of the two old apps ran on this Mac, its pairings come forward.
        PeerMigration.importLegacy(into: peers, agentDirectory: config.legacyAgentDirectory,
                                   controllerDirectory: config.legacyControllerDirectory, now: currentMs())
        discovery = HostDiscovery(serviceType: AgentConfig.serviceType)
        peerList = peers.all
        selectedPeerId = peers.hosts.first?.deviceId
        let ownId = identity.deviceId
        discovery.onUpdate = { [weak self] found in
            // This Mac hears its own advertisement, including over loopback, and would otherwise
            // list itself as a stranger nearby.
            let others = found.filter { $0.deviceId != ownId }
            Task { @MainActor in
                guard let self else { return }
                self.discovered = others
                // A paired Mac's Tailscale addresses, kept for when this Mac is away from it.
                var learned = false
                for host in others where !host.elsewhere.isEmpty && self.peers.peer(host.deviceId) != nil {
                    if self.peers.noteAddresses(host.deviceId, host.elsewhere) {
                        learned = true
                        self.append("learned where \(host.name) is reachable away from home: \(host.elsewhere.joined(separator: ", "))")
                    }
                }
                if learned { self.refreshPeers() }
            }
        }
        discovery.start()
        append("identity \(identity.fingerprint) ready")
        for note in startupNotes { append(note) }

        if notificationsAvailable {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.screenRecording = Permissions.screenRecordingGranted
                self?.accessibility = Permissions.accessibilityGranted
            }
        }
        let server = LocalControlServer(controlFile: config.dataDirectory.appendingPathComponent("control.json")) { [weak self] request in
            guard let self else { return .failure("app is shutting down") }
            return await self.handleControl(request)
        }
        try? server.start()
        control = server

        if config.hostingEnabled { setHosting(true) }
    }

    func append(_ line: String) {
        log.insert("\(Self.timeFormatter.string(from: Date()))  \(line)", at: 0)
        if log.count > 300 { log.removeLast() }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: Hosting

    /// The agent is built only when hosting is first switched on, so a Mac used purely as a
    /// controller never touches screen capture and is never asked for those permissions.
    func setHosting(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: AppConfiguration.hostingDefaultsKey)
        guard on != hosting || (on && agent == nil) else { return }
        if on {
            do {
                let agent = try agent ?? makeAgent()
                self.agent = agent
                hosting = true
                append("hosting on")
                requestHostPermissions()
                // setRemoteAccess, not start: switching off disables the coordinator as well as
                // stopping the listener, and only this puts both back.
                Task {
                    do { try await agent.setRemoteAccess(true) } catch {
                        lastMessage = "Could not start hosting: \(error)"
                        append(lastMessage)
                        hosting = false
                    }
                }
            } catch {
                lastMessage = "Could not start hosting: \(error)"
                append(lastMessage)
                hosting = false
            }
        } else {
            let agent = self.agent
            hosting = false
            incoming = nil
            invite = nil
            pendingRequest = nil
            append("hosting off")
            Task { try? await agent?.setRemoteAccess(false) }
        }
    }

    private func makeAgent() throws -> Agent {
        let agent = try Agent(config: config.agentConfig(), identity: identity, peers: peers)
        let stream = agent.events
        agentEvents?.cancel()
        agentEvents = Task { [weak self] in
            for await event in stream { self?.handleAgent(event) }
        }
        return agent
    }

    private func requestHostPermissions() {
        if !config.syntheticScreen, !Permissions.screenRecordingGranted { Permissions.requestScreenRecording() }
        if !Permissions.accessibilityGranted { Permissions.requestAccessibility() }
    }

    private func handleAgent(_ event: AgentEvent) {
        switch event {
        case .listening(let port, let addresses):
            hostPort = port
            hostAddresses = addresses
        case .pairingOpened(let qr):
            let data = (try? JSONEncoder().encode(qr)) ?? Data()
            invite = PairingInvite(qr: qr, payloadText: String(decoding: data, as: UTF8.self),
                                   image: Self.qrImage(data),
                                   expiresAt: Date(timeIntervalSince1970: Double(qr.expires_at) / 1000))
            pendingRequest = nil
            pairingOutcome = nil
        case .pairingRequest(let deviceId, let name, let type, let fingerprint):
            pendingRequest = PendingRequest(deviceId: deviceId, name: name, type: type, fingerprint: fingerprint)
            NSApp.activate(ignoringOtherApps: true)
            notify("Pairing request", "\(name) wants to pair. Compare fingerprints, then approve or deny.")
        case .pairingCompleted(_, let name):
            refreshPeers()
            pairingOutcome = "Paired with \(name)."
            pendingRequest = nil
            justPaired = name
            append("paired with \(name)")
        case .pairingFailed(let reason):
            pairingOutcome = "Pairing not completed: \(reason)."
            pendingRequest = nil
        case .pairingClosed:
            invite = nil
            pendingRequest = nil
        case .sessionRequested(_, let name):
            incoming = IncomingSession(deviceName: name, phase: "authenticating", path: nil, since: Date())
        case .sessionAuthenticated(_, let name):
            incoming = IncomingSession(deviceName: name, phase: "negotiating", path: nil, since: incoming?.since ?? Date())
            refreshPeers()
        case .sessionConnected(let name, let path):
            incoming = IncomingSession(deviceName: name, phase: "connected", path: path, since: incoming?.since ?? Date())
            notify("Someone is controlling this Mac", "\(name) (\(path))")
            append("\(name) is controlling this Mac: \(path)")
        case .sessionEnded(let reason):
            if let s = incoming { notify("Remote session ended", "\(s.deviceName): \(reason.rawValue)") }
            incoming = nil
            append("incoming session ended: \(reason.rawValue)")
        case .rejected(let deviceId, let reason):
            append("rejected \(String(deviceId.prefix(12)))…: \(reason.rawValue)")
        case .remoteAccessChanged(let on):
            hosting = on
            if !on { incoming = nil }
        case .deviceRevoked:
            refreshPeers()
        case .terminalKeyRequest(let deviceId, let name, let deviceFingerprint, let keyFingerprint, let username):
            terminalKeyRequest = TerminalKeyRequest(deviceId: deviceId, deviceName: name, deviceFingerprint: deviceFingerprint,
                                                    keyFingerprint: keyFingerprint, username: username)
            AppDelegate.showExistingWindow()
            notify("Terminal access", "\(name) asks to open terminals on this Mac. Allow or deny it in OwnDesk.")
        case .terminalKeyResolved(let name, let status):
            terminalKeyRequest = nil
            append(Self.describeTerminalKey(status, device: name))
        case .deviceUnpaired(let deviceId, let name):
            refreshPeers()
            if selectedPeerId == deviceId { selectedPeerId = peers.hosts.first?.deviceId }
            append("\(name) unpaired itself from this Mac")
            notify("\(name) unpaired", "It removed its pairing with this Mac. Pair again to use it.")
        case .warning(let text), .info(let text):
            lastMessage = text
            append(text)
        }
    }

    func refreshPeers() {
        peerList = peers.all
        if selectedPeerId == nil { selectedPeerId = peers.hosts.first?.deviceId }
    }

    var hostablePeers: [Peer] { peerList.filter(\.isHostForUs) }
    /// Paired devices that can drive this Mac but that we cannot open a session to: every phone,
    /// and any Mac whose permission we revoked in that direction.
    /// Devices that can only control this Mac, such as a phone, including one whose control is
    /// switched off: it is still paired, and the switch is on its row.
    var inboundOnlyPeers: [Peer] { peerList.filter { !$0.isHostForUs } }

    func discoveredPeer(for deviceId: String) -> HostDiscovery.DiscoveredHost? {
        discovered.first { $0.deviceId == deviceId }
    }

    // MARK: Addresses

    /// Chooses the address a Mac is tried at first, or clears the choice when the text is blank.
    func setAddressPin(_ address: String?, for deviceId: String) {
        let clean = address?.trimmingCharacters(in: .whitespaces) ?? ""
        let before = addressPins[deviceId]
        addressPins[deviceId] = clean.isEmpty ? nil : clean
        guard addressPins[deviceId] != before else { return }
        UserDefaults.standard.set(addressPins, forKey: "addressPins")
        if let name = peers.peer(deviceId)?.name {
            append(clean.isEmpty ? "\(name) will use whichever address answers" : "\(name) will use \(clean)")
        }
    }

    /// Where a Mac answers on this network right now, as host:port, when Bonjour has found it.
    func liveAddress(of peer: Peer) async -> String? {
        guard let found = discoveredPeer(for: peer.deviceId),
              let url = await Endpoints.resolve(found.endpoint), let host = url.host,
              // A link-local IPv6 address only works with its interface attached, and means nothing
              // to read or to keep, so it is not offered.
              !host.lowercased().hasPrefix("fe80") else { return nil }
        let shown = host.contains(":") ? "[\(host)]" : host
        return url.port.map { "\(shown):\($0)" } ?? shown
    }

    /// What an address is for, since the choice between them is really a choice of route.
    static func routeNote(for address: String, live: String?) -> String {
        if address == live { return "on this network now" }
        let host = Endpoints.url(for: address)?.host ?? address
        if PathClassifier.isOverlay(host) { return "Tailscale, reaches it from anywhere" }
        if PathClassifier.isPrivate(host) || host.hasSuffix(".local") { return "local network" }
        return "elsewhere"
    }

    // MARK: Pairing, either direction

    /// Show a code for another device to scan or paste. Only a hosting Mac can offer one, because
    /// pairing runs over the agent's signalling endpoint.
    func offerPairing() {
        guard hosting, let agent else {
            pairingStatus = "Turn on hosting first: a pairing code is served by the hosting half."
            return
        }
        Task { _ = await agent.coordinator.openPairing() }
    }

    func cancelPairing() {
        guard let agent else { return }
        Task { await agent.coordinator.cancelPairing() }
    }

    func approvePairing() {
        guard let agent else { return }
        Task { await agent.coordinator.resolvePairing(approved: true) }
    }

    func denyPairing() {
        guard let agent else { return }
        Task { await agent.coordinator.resolvePairing(approved: false) }
    }

    /// Use a code shown by another Mac.
    func usePairingCode() {
        guard !isPairing else { return }
        let qr: QRPayload
        do { qr = try PairingClient.parse(pairingText) } catch { pairingStatus = "\(error)"; return }
        isPairing = true
        pairingStatus = "Approve on \(qr.host_name) if it shows this Mac's fingerprint \(fingerprint)."
        let client = PairingClient(identity: identity, deviceName: config.deviceName)
        let preferred = pairingAddress
        Task {
            do {
                let outcome = try await client.pair(qr: qr, preferredAddress: preferred.isEmpty ? nil : preferred)
                let h = outcome.host
                try peers.pair(deviceId: h.deviceId, publicKey: h.publicKey, name: h.name, type: h.type,
                               mayControlUs: h.mayControlUs, weMayControl: h.weMayControl,
                               addresses: h.addresses, rendezvousURL: h.rendezvousURL, now: currentMs())
                refreshPeers()
                selectedPeerId = h.deviceId
                pairingStatus = "Paired with \(h.name)."
                pairingText = ""
                justPaired = h.name
                append("paired with \(h.name)")
            } catch {
                pairingStatus = "Pairing failed: \(error)"
                append("pairing failed: \(error)")
            }
            isPairing = false
        }
    }

    func forget(_ deviceId: String) {
        setAddressPin(nil, for: deviceId)
        try? peers.forget(deviceId)
        forgetTerminal(deviceId)
        // Also when hosting is off and the host half is not there to do it.
        _ = try? AuthorizedKeys().remove(deviceId: deviceId)
        refreshPeers()
        if selectedPeerId == deviceId { selectedPeerId = peers.hosts.first?.deviceId }
    }

    /// "Allow it to control this Mac", per device. Off keeps the pairing and ends that device's
    /// session if it has one; the device is told why the next time it tries.
    /// "Share this Mac's clipboard with it", per device: a click here, never a script.
    func setShareClipboard(_ deviceId: String, _ shared: Bool) {
        try? peers.setShareClipboard(deviceId, shared)
        refreshPeers()
        if let agent { Task { await agent.coordinator.clipboardSharingChanged(for: deviceId) } }
    }

    // MARK: Clipboard sync, while controlling

    private func clipboardSyncChanged() {
        UserDefaults.standard.set(clipboardSync, forKey: "clipboardSync")
        // On switching on, what is on the clipboard now goes over at the next look.
        pasteboardSeen = -1
        if let session { Task { await session.setClipboardSync(clipboardSync) } }
        if !clipboardSync { hostSharesClipboard = nil }
        append("clipboard sync \(clipboardSync ? "on" : "off")")
    }

    /// Looks at this Mac's clipboard once a second during a session and sends it when it changed.
    private func startClipboardWatch() {
        clipboardTimer?.invalidate()
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self, let session = self.session else { timer.invalidate(); return }
                guard self.isConnected else { return }
                guard self.clipboardSync else { return }
                let board = NSPasteboard.general
                guard board.changeCount != self.pasteboardSeen else { return }
                self.pasteboardSeen = board.changeCount
                if let text = board.string(forType: .string), !text.isEmpty {
                    await session.sendClipboard(text)
                }
            }
        }
    }

    /// The other Mac's clipboard, put on this one's. Its counter is noted so it is not sent back.
    private func receivedClipboard(_ text: String, from name: String) {
        guard clipboardSync else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
        pasteboardSeen = board.changeCount
        append("clipboard from \(name): \(text.count) characters")
    }

    func setMayControlUs(_ deviceId: String, _ allowed: Bool) {
        try? peers.setMayControlUs(deviceId, allowed)
        refreshPeers()
        if !allowed, let agent { Task { await agent.coordinator.endSession(of: deviceId, reason: .revoked) } }
    }

    /// Removes a pairing on both sides, so both must pair again. Another Mac is told with a signed
    /// UNPAIR when it can be reached. A phone never listens, so it finds out the next time it tries to
    /// connect: this Mac turns it away, and the phone drops the pairing itself.
    func unpair(_ deviceId: String) {
        guard let peer = peers.peer(deviceId) else { return }
        if selectedPeerId == deviceId, isBusy { disconnect() }
        let found = discoveredPeer(for: deviceId)
        Task {
            if let agent { await agent.coordinator.revoke(deviceId: deviceId) }
            forget(deviceId)
            guard peer.type == .mac else {
                append("unpaired \(peer.name); it must pair again to connect")
                return
            }
            var urls: [URL] = []
            if let found, let url = await Endpoints.resolve(found.endpoint) { urls.append(url) }
            urls += peer.addresses.compactMap { Endpoints.url(for: $0) }
            if await UnpairClient.send(to: deviceId, urls: urls, identity: identity) {
                append("unpaired \(peer.name) on both Macs")
            } else {
                append("unpaired \(peer.name) here, but it could not be reached: unpair this Mac on it too")
                notify("\(peer.name) was not told", "It could not be reached, so it still lists this Mac. Unpair this Mac on it too.")
            }
        }
    }

    /// A Mac we tried to control answered, with its own signature, that it does not know this Mac any
    /// more: it was unpaired there, while this Mac could not be told. Drop it here too, so both must
    /// pair again, instead of offering a connection it can only refuse.
    private func turnedAway(by peer: Peer) {
        _ = try? peers.forget(peer.deviceId)
        forgetTerminal(peer.deviceId)
        refreshPeers()
        if selectedPeerId == peer.deviceId { selectedPeerId = peers.hosts.first?.deviceId }
        let text = "\(peer.name) no longer has this Mac paired, so it was removed here too. Pair again to use it."
        lastMessage = text
        append(text)
    }

    func endIncoming() {
        guard let agent else { return }
        Task { await agent.coordinator.endSession(reason: .user) }
    }

    // MARK: Controlling

    func connect() {
        guard let id = selectedPeerId, let peer = peers.host(id), !isBusy else { return }
        state = .connecting
        rtt = nil
        display = nil
        displays = []
        captureState = .active
        videoSize = .zero
        Task { await connect(to: peer) }
    }

    private func connect(to peer: Peer) async {
        var url: URL?
        var addressUsed: String?
        let oneOff = manualAddress
        manualAddress = ""
        if !oneOff.isEmpty {
            url = Endpoints.url(for: oneOff)
            addressUsed = oneOff
            if url == nil { append("bad address: \(oneOff)"); state = .ended("bad address"); return }
        } else {
            // The chosen address first; when it does not answer, the usual search still runs, so
            // a Mac chosen by its Tailscale address is still found at home with Tailscale off.
            if let pin = addressPins[peer.deviceId] {
                if let pinned = Endpoints.url(for: pin), await Endpoints.firstReachable([pinned]) != nil {
                    url = pinned
                    addressUsed = pin
                } else {
                    append("\(peer.name)'s chosen address \(pin) did not answer, trying the others")
                }
            }
            if url == nil, let found = discoveredPeer(for: peer.deviceId) {
                append("resolving \(Endpoints.describe(found.endpoint))")
                url = await Endpoints.resolve(found.endpoint)
            }
        }
        if url == nil {
            let candidates = peer.addresses.compactMap { Endpoints.url(for: $0) }
            if candidates.count > 1 { append("trying \(candidates.count) known addresses") }
            url = await Endpoints.firstReachable(candidates)
            addressUsed = url.map { u in peer.addresses.first { Endpoints.url(for: $0) == u } ?? u.absoluteString }
            if url == nil, !candidates.isEmpty { append("none of \(peer.name)'s known addresses answered") }
        }
        guard let url else { append("no address for \(peer.name)"); state = .ended("no address"); return }
        append("connecting to \(peer.name) \(peer.fingerprint) at \(url.absoluteString)")

        let session = SessionClient(.init(identity: identity, host: peer, config: config.controllerConfig()))
        self.session = session
        hostSharesClipboard = nil
        if clipboardSync { await session.setClipboardSync(true) }
        let stream = session.events
        sessionEvents?.cancel()
        sessionEvents = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                switch event {
                case .state(let s):
                    self.state = s
                    self.append(Self.describe(s))
                    if case .ended(let reason) = s {
                        if reason == "rejected: \(SessionRejectReason.untrusted.rawValue)" {
                            self.turnedAway(by: peer)
                        } else {
                            self.lastMessage = Self.explainEnd(reason, peer: peer.name)
                        }
                    }
                    if case .connected = s {
                        self.peers.touchConnected(peer.deviceId, at: currentMs(), address: addressUsed)
                        self.refreshPeers()
                        self.applyStreamSettings()
                        self.startClipboardWatch()
                    }
                case .rtt(let ms): self.rtt = ms
                case .display(let d): self.display = d
                case .displays(let all, let active):
                    // Said when it changes, not each time the list is confirmed.
                    if active != self.shownDisplay, !self.displays.isEmpty, let name = all.first(where: { $0.id == active })?.name {
                        self.append("showing \(name)")
                    }
                    self.displays = all
                    self.shownDisplay = active
                case .capture(let capture, let detail):
                    self.captureState = capture
                    self.append(Self.describeCapture(capture, detail: detail))
                case .remoteVideo: self.append("video track received")
                case .log(let text): self.append(text)
                case .clipboard(let text): self.receivedClipboard(text, from: peer.name)
                case .clipboardShared(let shared):
                    self.hostSharesClipboard = shared
                    if self.clipboardSync {
                        self.append(shared ? "\(peer.name) shares its clipboard with this Mac"
                                           : "\(peer.name) keeps its clipboard to itself; what you copy here still goes there. Switch on \"Share this Mac's clipboard with it\" on \(peer.name) for the other way.")
                    }
                }
            }
        }
        if let renderer = pendingRenderer { await session.attach(renderer: renderer) }
        await session.connect(url: url)
    }

    func disconnect() {
        guard let session else { return }
        Task { await session.disconnect() }
    }

    func attach(renderer: RTCVideoRenderer) {
        pendingRenderer = renderer
        if let session { Task { await session.attach(renderer: renderer) } }
    }

    /// Shown in the log and, for the paused states, over the frozen picture.
    static func describeCapture(_ state: CaptureState, detail: String? = nil) -> String {
        switch state {
        case .active: return "screen capture resumed"
        case .pausedLocked: return "the other Mac is locked — its screen is frozen until it is unlocked"
        case .pausedDisplayAsleep: return "the other Mac's display is asleep — its screen is frozen"
        case .pausedError: return "the other Mac stopped capturing its screen\(detail.map { " (\($0))" } ?? "") — retrying"
        }
    }

    static func describe(_ s: SessionClient.State) -> String {
        switch s {
        case .idle: "idle"
        case .connecting: "connecting"
        case .authenticating: "authenticating"
        case .negotiating: "negotiating WebRTC"
        case .connected(let path): "connected: \(path)"
        case .reconnecting(let why): "reconnecting (\(why))"
        case .ended(let reason): "ended: \(reason)"
        }
    }

    var stateSummary: String {
        switch state {
        case .idle: "idle"
        case .connecting: "connecting"
        case .authenticating: "authenticating"
        case .negotiating: "negotiating"
        case .connected(let path): path
        case .reconnecting: "reconnecting"
        case .ended: "disconnected"
        }
    }

    var placeholderTitle: String {
        switch state {
        case .connected: "Connected"
        case .idle: hostablePeers.isEmpty ? "No Macs paired yet" : "Not connected"
        case .ended: "Disconnected"
        default: Self.describe(state)
        }
    }

    /// Why a connection ended, in words that say what to do about it. The controller reports terse
    /// reasons; the refusals are the ones a person can act on, so they name the other Mac and the
    /// switch to change there.
    static func explainEnd(_ reason: String, peer name: String) -> String {
        switch reason {
        case "rejected: \(SessionRejectReason.revoked.rawValue)":
            "\(name) has turned off control for this Mac. On \(name), right-click this Mac in the sidebar and switch on “Allow it to control this Mac”."
        case "rejected: \(SessionRejectReason.remoteAccessDisabled.rawValue)":
            "\(name) is not letting others control it. On \(name), switch on “Let others control it”."
        case "rejected: \(SessionRejectReason.untrusted.rawValue)":
            "\(name) no longer has this Mac paired, so it was removed here too. Pair again to use it."
        case "no address":
            "Could not reach \(name). It may be asleep or offline, or “Let others control it” may be off on it. If it is on another network, click the address next to Connect and choose its Tailscale address."
        case "disconnected":
            "You disconnected."
        default:
            reason.hasPrefix("host ended the session") ? "\(name) ended the session." : reason
        }
    }

    var placeholderDetail: String? {
        switch state {
        case .ended(let reason): Self.explainEnd(reason, peer: selectedPeerId.flatMap { peers.peer($0)?.name } ?? "The other Mac")
        case .reconnecting(let why): why
        case .idle where hostablePeers.isEmpty: "Pair with the Mac you want to control, using the button in the sidebar."
        default: nil
        }
    }

    func applyStreamSettings() {
        guard let session, isConnected else { return }
        let prefer: StreamPreference? = smoothMotion ? .latency : .quality
        append("quality: \(quality.label)\(smoothMotion ? ", smooth motion" : "")")
        Task { await session.send(.streamSettings(maxHeight: quality.maxHeight, maxFps: smoothMotion ? 30 : nil, prefer: prefer)) }
    }

    func selectDisplay(_ id: String) {
        guard let session, isConnected else { return }
        Task { await session.selectDisplay(id) }
    }

    // MARK: Input

    func send(_ message: DataChannelMessage) {
        guard sendInput, isConnected, let session else { return }
        if case .mouseMove = message {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastMoveAt < 0.004 {
                pendingMove = message
                if moveFlush == nil {
                    let item = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.moveFlush = nil
                        if let m = self.pendingMove { self.pendingMove = nil; self.send(m) }
                    }
                    moveFlush = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(4), execute: item)
                }
                return
            }
            lastMoveAt = now
        }
        Task { await session.send(message) }
    }

    func sendText() {
        let text = textToSend
        guard !text.isEmpty, let session else { return }
        textToSend = ""
        Task { await session.send(.text(text)) }
    }

    func sendShortcut(_ code: String, modifiers: [Modifier]) {
        guard let session else { return }
        let codes = modifiers.map { m -> String in
            switch m {
            case .meta: "MetaLeft"
            case .shift: "ShiftLeft"
            case .control: "ControlLeft"
            case .alt: "AltLeft"
            case .capslock: "CapsLock"
            }
        }
        Task {
            var held: [Modifier] = []
            for (m, c) in zip(modifiers, codes) {
                held.append(m)
                await session.send(.keyDown(code: c, modifiers: held, repeat: false))
            }
            await session.send(.keyDown(code: code, modifiers: modifiers, repeat: false))
            await session.send(.keyUp(code: code, modifiers: modifiers))
            for (m, c) in zip(modifiers, codes).reversed() {
                held.removeAll { $0 == m }
                await session.send(.keyUp(code: c, modifiers: held))
            }
        }
    }

    // MARK: Misc

    // MARK: Local control, for scripts and tests

    private func waitUntil(_ ms: Int, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(ms) / 1000)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    var statusData: [String: String] {
        var d: [String: String] = [
            "fingerprint": fingerprint,
            "device_id": identity.deviceId,
            "hosting": hosting ? "on" : "off",
            "host_port": String(hostPort),
            "host_addresses": hostAddresses.joined(separator: ","),
            "peers": String(peerList.count),
            "controllable": String(hostablePeers.count),
            "state": Self.describe(state),
            "screen_recording": screenRecording ? "granted" : "missing",
            "accessibility": accessibility ? "granted" : "missing",
        ]
        if let i = incoming { d["incoming"] = "\(i.deviceName): \(i.path ?? i.phase)" }
        if let rtt { d["rtt_ms"] = String(Int(rtt)) }
        if let display { d["display"] = "\(display.width_px)x\(display.height_px)" }
        if videoSize != .zero { d["video"] = "\(Int(videoSize.width))x\(Int(videoSize.height))" }
        if let id = selectedPeerId, let p = peers.peer(id) { d["selected"] = p.name }
        return d
    }

    /// Nothing on this channel may make this Mac more reachable or trust anyone new: any program
    /// running as this user can read the token, and OwnDesk holds Screen Recording and Accessibility.
    /// Switching hosting on, pairing in either direction, approving, and granting control are clicks only.
    func handleControl(_ request: ControlRequest) async -> ControlResponse {
        switch request.command {
        case "status":
            return ControlResponse(ok: true, message: "hosting \(hosting ? "on" : "off"), \(Self.describe(state))", data: statusData)
        case "peers":
            let lines = peerList.map { p in
                "\(p.fingerprint)  \(p.name)  \(p.deviceId)  \(p.mayControlUs ? "may-control-us " : "")\(p.weMayControl ? "we-may-control" : "")"
            }
            return ControlResponse(ok: true, message: lines.isEmpty ? "none" : lines.joined(separator: "\n"), data: ["count": String(peerList.count)])
        case "hosting":
            guard request.args.first == "off" else { return .failure("hosting can only be switched off from here; switch it on in the app") }
            setHosting(false)
            _ = await waitUntil(4000, { !hosting })
            return ControlResponse(ok: true, message: "hosting \(hosting ? "on" : "off")", data: statusData)
        case "pending":
            guard await waitUntil(Int(request.args.first ?? "") ?? 120_000, { pendingRequest != nil || invite == nil }), let p = pendingRequest else {
                return .failure(invite == nil ? "pairing window closed" : "no request yet")
            }
            return ControlResponse(ok: true, message: "\(p.name) fingerprint \(p.fingerprint)", data: ["name": p.name, "fingerprint": p.fingerprint, "device_id": p.deviceId])
        case "deny":
            guard pendingRequest != nil else { return .failure("no pending pairing request") }
            pairingOutcome = nil
            denyPairing()
            _ = await waitUntil(5000, { pairingOutcome != nil })
            return ControlResponse(ok: true, message: pairingOutcome ?? "no outcome")
        case "connect":
            guard let needle = request.args.first else { return .failure("connect needs a peer name or id prefix") }
            guard let peer = hostablePeers.first(where: { $0.deviceId.hasPrefix(needle.lowercased()) || $0.name == needle || $0.fingerprint.hasPrefix(needle.uppercased()) }) else {
                return .failure("no peer this Mac may control matches \(needle)")
            }
            selectedPeerId = peer.deviceId
            manualAddress = request.args.count > 1 ? request.args[1] : ""
            connect()
            _ = await waitUntil(30_000, { if case .connected = state { return true }; if case .ended = state { return true }; return false })
            return ControlResponse(ok: isConnected, message: Self.describe(state), data: statusData)
        case "stats":
            guard let session, isConnected else { return .failure("not connected") }
            guard let v = await session.videoStats() else { return .failure("no video statistics yet") }
            return ControlResponse(ok: true,
                message: "\(v.width)x\(v.height) at \(String(format: "%.0f", v.fps)) fps, \(String(format: "%.0f", v.kbps)) kbps, buffered \(String(format: "%.0f", v.jitterBufferMs)) ms",
                data: ["width": String(v.width), "height": String(v.height), "fps": String(format: "%.1f", v.fps),
                       "kbps": String(format: "%.0f", v.kbps), "packets_lost": String(v.packetsLost),
                       "freezes": String(v.freezeCount), "jitter_buffer_ms": String(format: "%.0f", v.jitterBufferMs),
                       "jitter_ms": String(format: "%.1f", v.jitterMs), "quality": quality.label])
        case "probe-input":
            guard let session, isConnected, let d = display else { return .failure("not connected") }
            await session.send(.mouseMove(displayId: d.display_id, x: 0.5, y: 0.5))
            try? await Task.sleep(nanoseconds: 150_000_000)
            await session.send(.mouseMove(displayId: d.display_id, x: 0.52, y: 0.5))
            return ControlResponse(ok: true, message: "sent two absolute moves to the centre of \(d.display_id)")
        case "disconnect":
            disconnect()
            _ = await waitUntil(5000, { !isBusy })
            return ControlResponse(ok: !isBusy, message: Self.describe(state), data: statusData)
        case "end-incoming":
            endIncoming()
            _ = await waitUntil(5000, { incoming == nil })
            return ControlResponse(ok: incoming == nil, message: incoming == nil ? "incoming session ended" : "still active")
        case "allow":
            // Only off: control is granted by a click in the app, never from a script.
            guard request.args.count == 2, request.args[1] == "off",
                  let peer = peerList.first(where: { $0.deviceId.hasPrefix(request.args[0].lowercased()) || $0.fingerprint.hasPrefix(request.args[0].uppercased()) }) else {
                return .failure("allow needs <peer> off; control is switched on in the app")
            }
            setMayControlUs(peer.deviceId, false)
            return ControlResponse(ok: true, message: "\(peer.name) may no longer control this Mac")
        case "unpair":
            guard let needle = request.args.first, let peer = peerList.first(where: { $0.deviceId.hasPrefix(needle.lowercased()) || $0.fingerprint.hasPrefix(needle.uppercased()) }) else {
                return .failure("unpair needs a peer id or fingerprint prefix")
            }
            unpair(peer.deviceId)
            _ = await waitUntil(8000, { log.first?.contains("unpaired \(peer.name)") == true })
            return ControlResponse(ok: true, message: log.first ?? "unpaired \(peer.name)")
        case "forget":
            guard let needle = request.args.first, let peer = peerList.first(where: { $0.deviceId.hasPrefix(needle.lowercased()) || $0.fingerprint.hasPrefix(needle.uppercased()) }) else {
                return .failure("forget needs a peer id or fingerprint prefix")
            }
            forget(peer.deviceId)
            return ControlResponse(ok: true, message: "forgot \(peer.name)")
        case "panels":
            guard let arg = request.args.first else {
                return ControlResponse(ok: true, message: panelSummary, data: ["sidebar": String(showSidebar), "log": String(showLog), "text": String(showTextField)])
            }
            switch arg {
            case "sidebar": showSidebar.toggle()
            case "log": showLog.toggle()
            case "text": showTextField.toggle()
            default: return .failure("unknown panel \(arg)")
            }
            return ControlResponse(ok: true, message: panelSummary)
        case "quality":
            guard let arg = request.args.first, let preset = QualityPreset(rawValue: arg) else {
                return .failure("quality needs one of: \(QualityPreset.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            quality = preset
            if request.args.count > 1 { smoothMotion = request.args[1] == "smooth" }
            return ControlResponse(ok: true, message: "quality \(preset.label)\(smoothMotion ? ", smooth motion" : ", sharp text")")
        case "quit":
            Task { quit() }
            return ControlResponse(ok: true, message: "quitting")
        default:
            return .failure("unknown command \(request.command)")
        }
    }

    var panelSummary: String {
        "sidebar \(showSidebar ? "on" : "off"), log \(showLog ? "on" : "off"), text \(showTextField ? "on" : "off")"
    }

    func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }

    func copyInvite() {
        guard let invite else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(invite.payloadText, forType: .string)
        // A pairing code is a secret. Clipboard managers that keep a history skip items marked as
        // concealed, the convention described at nspasteboard.org.
        NSPasteboard.general.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }

    func quit() {
        let agent = self.agent
        Task {
            await agent?.stop()
            NSApp.terminate(nil)
        }
    }

    private func notify(_ title: String, _ body: String) {
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    static func qrImage(_ data: Data, scale: CGFloat = 6) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
