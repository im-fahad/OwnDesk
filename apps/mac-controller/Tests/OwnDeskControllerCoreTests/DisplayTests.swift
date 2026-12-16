import CoreGraphics
import Foundation
import OwnDeskAgentCore
import OwnDeskIdentity
import OwnDeskPeers
import OwnDeskProtocol
import Testing
import WebRTC
@testable import OwnDeskControllerCore

/// Counts frames and remembers the size of the last one, so a test can see a switch in the picture
/// itself and not only in what the host says about it.
private final class SizeRenderer: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let lock = NSLock()
    private var last = CGSize.zero
    var size: CGSize { lock.withLock { last } }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.withLock { last = CGSize(width: Int(frame.width), height: Int(frame.height)) }
    }
}

/// Choosing between a host's displays over a real session. The synthetic host's second display is
/// 4:3 where its first is 16:9. Part of the serialized end-to-end suite, since it pairs.
extension ControllerEndToEndTests {
    @Test func anotherDisplayCanBeChosenAndComesBackAfterReconnecting() async throws {
        let (agent, agentEvents) = try await E2E.startAgent(media: true, displays: 2)
        let address = "127.0.0.1:\(agent.port)"
        let identity = SoftwareIdentity()
        let outcome = try await PairingClient(identity: identity, deviceName: "Test Phone")
            .pair(qr: await agent.coordinator.openPairing(), preferredAddress: address)
        let session = SessionClient(.init(identity: identity, host: outcome.host,
                                          config: ControllerConfig(deviceName: "Test Phone", dataDirectory: E2E.tempDir())))
        let lists = Box<[[DisplayChoice]]>([])
        let active = Box<[String]>([])
        let shown = Box<DisplayInfo?>(nil)
        let connections = Box(0)
        let stream = session.events
        Task {
            for await e in stream {
                switch e {
                case .displays(let all, let id): lists.update { $0.append(all) }; active.update { $0.append(id) }
                case .display(let d): shown.update { $0 = d }
                case .state(.connected): connections.update { $0 += 1 }
                default: break
                }
            }
        }
        let renderer = SizeRenderer()
        await session.attach(renderer: renderer)
        await session.connect(url: Endpoints.url(for: address)!)

        try await E2E.waitUntil(timeoutMs: 20000, "the host lists its displays") { active.get() == ["0"] }
        #expect(lists.get().last?.map(\.name) == ["Test Display 1", "Test Display 2"])
        try await E2E.waitUntil(timeoutMs: 20000, "a 16:9 picture") { renderer.size.width * 9 == renderer.size.height * 16 && renderer.size.width > 0 }

        await session.selectDisplay("1")
        try await E2E.waitUntil("the host shows the second") { active.get().last == "1" && shown.get()?.display_id == "1" }
        #expect(shown.get()?.width_px == 960)
        try await E2E.waitUntil(timeoutMs: 20000, "a 4:3 picture") { renderer.size.width * 3 == renderer.size.height * 4 }

        // One it does not have: told how things stand, and the picture stays.
        let before = active.get().count
        await session.selectDisplay("7")
        try await E2E.waitUntil("an answer") { active.get().count > before }
        #expect(active.get().last == "1")
        await session.selectDisplay("1")

        // Ended and opened again, the host starts at its main display; the choice is made again by itself.
        await session.disconnect()
        try await E2E.waitUntil("the host ends the session") {
            agentEvents.get().contains { if case .sessionEnded = $0 { return true } else { return false } }
        }
        active.update { $0 = [] }
        await session.connect(url: Endpoints.url(for: address)!)
        try await E2E.waitUntil(timeoutMs: 20000, "back on the second display") { active.get() == ["0", "1"] }
        #expect(connections.get() >= 2)

        await session.disconnect()
        await agent.stop()
    }
}
