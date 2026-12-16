import Foundation
import OwnDeskProtocol

public struct AgentConfig: Sendable {
    /// Shown to controllers and advertised over Bonjour. Not a secret.
    public var hostName: String
    /// 0 picks an ephemeral port (tests). The spec default is 47500.
    public var port: UInt16
    public var serviceType: String
    public var advertiseBonjour: Bool
    public var dataDirectory: URL
    public var keychainService: String
    public var rendezvousURL: String?
    public var idleTimeout: TimeInterval
    public var maxBitrateBps: Int
    public var maxFramerate: Int
    public var maxLongEdge: Int
    /// When false the agent runs signaling and sessions only, without screen capture or WebRTC.
    public var mediaEnabled: Bool
    /// When false, input messages are validated and counted but never injected.
    public var inputEnabled: Bool
    /// Development only. When set, the identity is a software key in this file instead of the Keychain,
    /// so every rebuilt ad-hoc-signed binary can read it without a Keychain prompt.
    public var identityFile: URL?
    /// Where the separate controller app used to keep its data, so its pairings can be imported once.
    public var legacyControllerDirectory: URL?
    /// TEST ONLY. Stream a generated pattern instead of the screen, so no Screen Recording permission is needed.
    public var syntheticScreen: Bool
    /// TEST ONLY. The generated pattern's size. A controller's H.264 level decides whether a host can
    /// send it at all, and 1280x720 is under every level a controller offers, so testing that needs
    /// the sizes real displays have.
    public var syntheticWidth = 1280
    public var syntheticHeight = 720
    /// TEST ONLY. How many displays the pattern pretends to be, so choosing one can be tested.
    public var syntheticDisplays = 1
    /// Where a paired device's terminal key goes once someone here allows it. Nil is this user's
    /// own `~/.ssh/authorized_keys`; the headless agent keeps a file in its data folder instead, so
    /// a test never touches the real one.
    public var authorizedKeysFile: URL?
    /// Where this Mac's SSH host keys are read from for a terminal key answer. Nil is /etc/ssh; a test
    /// that runs its own sshd points this at that server's keys.
    public var sshHostKeysDirectory: URL?

    public static let defaultPort: UInt16 = 47500
    public static let serviceType = "_owndesk._tcp"

    public init(
        hostName: String,
        port: UInt16 = AgentConfig.defaultPort,
        serviceType: String = AgentConfig.serviceType,
        advertiseBonjour: Bool = true,
        dataDirectory: URL,
        keychainService: String = "owndesk.agent.identity",
        rendezvousURL: String? = nil,
        idleTimeout: TimeInterval = TimeInterval(Limits.idleTimeoutMinutes * 60),
        maxBitrateBps: Int = 20_000_000,
        maxFramerate: Int = 60,
        maxLongEdge: Int = 1920,
        mediaEnabled: Bool = true,
        inputEnabled: Bool = true,
        identityFile: URL? = nil,
        syntheticScreen: Bool = false,
        legacyControllerDirectory: URL? = nil
    ) {
        self.hostName = hostName
        self.port = port
        self.serviceType = serviceType
        self.advertiseBonjour = advertiseBonjour
        self.dataDirectory = dataDirectory
        self.keychainService = keychainService
        self.rendezvousURL = rendezvousURL
        self.idleTimeout = idleTimeout
        self.maxBitrateBps = maxBitrateBps
        self.maxFramerate = maxFramerate
        self.maxLongEdge = maxLongEdge
        self.mediaEnabled = mediaEnabled
        self.inputEnabled = inputEnabled
        self.identityFile = identityFile
        self.syntheticScreen = syntheticScreen
        self.legacyControllerDirectory = legacyControllerDirectory
    }

    public static func standard() -> AgentConfig {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return AgentConfig(
            hostName: Host.current().localizedName ?? "Mac",
            dataDirectory: support.appendingPathComponent("OwnDesk", isDirectory: true),
            legacyControllerDirectory: support.appendingPathComponent("PRC Controller", isDirectory: true))
    }
}

public func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
