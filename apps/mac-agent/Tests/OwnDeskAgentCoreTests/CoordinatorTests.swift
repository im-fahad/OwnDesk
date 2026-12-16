import Foundation
import OwnDeskIdentity
import OwnDeskPeers
import OwnDeskProtocol
import Testing
@testable import OwnDeskAgentCore

@Suite struct PairingTests {
    @Test func pairingApprovedStoresTheDevice() async throws {
        let h = Harness()
        let qr = await h.coordinator.openPairing()
        try qr.validate()
        #expect(qr.host_device_id == h.hostId)
        let code = try #require(qr.pairingCodeBytes)

        let proof = Pairing.proof(pairingCode: code, pairingSessionId: qr.pairing_session_id, controllerDeviceId: h.controller.deviceId)
        let request = PairRequestPayload(public_key: h.controller.identity.publicKeyB64, device_name: "Browser", device_type: .web, pairing_session_id: qr.pairing_session_id, proof: proof)
        let replies = try await h.send(.pairRequest(request))
        #expect(replies.isEmpty, "nothing is sent before the user approves")
        try await waitUntil("pairing request event") { h.events.get().contains { if case .pairingRequest = $0 { return true } else { return false } } }

        await h.coordinator.resolvePairing(approved: true)
        let results = try h.controller.accept(h.transport.drain(h.controller.connection))
        guard results.count == 1, case .pairResult(let result) = results[0].1 else { Issue.record("expected PAIR_RESULT"); return }
        #expect(result.approved)
        #expect(result.reason == nil)
        #expect(result.host_public_key == h.hostIdentity.publicKeyB64)
        #expect(try DeviceID.deviceId(publicKeyRaw: #require(Base64URL.decode(result.host_public_key))) == qr.host_key_hash)
        #expect(h.peers.controller(h.controller.deviceId)?.name == "Browser")
        #expect(h.peers.controller(h.controller.deviceId)?.type == .web)
    }

    @Test func badProofsAreCountedAndCloseTheWindow() async throws {
        let h = Harness()
        let qr = await h.coordinator.openPairing()
        for attempt in 1...3 {
            let request = PairRequestPayload(public_key: h.controller.identity.publicKeyB64, device_name: "Browser", device_type: .web, pairing_session_id: qr.pairing_session_id, proof: Base64URL.encode(Data(repeating: UInt8(attempt), count: 32)))
            let replies = try await h.send(.pairRequest(request))
            guard replies.count == 1, case .pairResult(let r) = replies[0].1 else { Issue.record("expected PAIR_RESULT on attempt \(attempt)"); return }
            #expect(r.approved == false && r.reason == .badProof)
        }
        // Window is now closed: the receiver no longer accepts PAIR_REQUEST at all.
        let code = try #require(qr.pairingCodeBytes)
        let good = PairRequestPayload(public_key: h.controller.identity.publicKeyB64, device_name: "Browser", device_type: .web, pairing_session_id: qr.pairing_session_id, proof: Pairing.proof(pairingCode: code, pairingSessionId: qr.pairing_session_id, controllerDeviceId: h.controller.deviceId))
        let after = try await h.send(.pairRequest(good))
        #expect(after.isEmpty)
        #expect(h.peers.controller(h.controller.deviceId) == nil)
    }

    @Test func deniedPairingSendsDenied() async throws {
        let h = Harness()
        let qr = await h.coordinator.openPairing()
        let code = try #require(qr.pairingCodeBytes)
        let request = PairRequestPayload(public_key: h.controller.identity.publicKeyB64, device_name: "Browser", device_type: .web, pairing_session_id: qr.pairing_session_id, proof: Pairing.proof(pairingCode: code, pairingSessionId: qr.pairing_session_id, controllerDeviceId: h.controller.deviceId))
        _ = try await h.send(.pairRequest(request))
        await h.coordinator.resolvePairing(approved: false)
        let results = try h.controller.accept(h.transport.drain(h.controller.connection))
        guard results.count == 1, case .pairResult(let r) = results[0].1 else { Issue.record("expected PAIR_RESULT"); return }
        #expect(r.approved == false && r.reason == .denied)
        #expect(h.peers.controllers.isEmpty)
    }

    @Test func pairRequestWithoutOpenWindowIsIgnored() async throws {
        let h = Harness()
        let request = PairRequestPayload(public_key: h.controller.identity.publicKeyB64, device_name: "Browser", device_type: .web, pairing_session_id: "AAECAwQFBgcICQoLDA0ODw", proof: Base64URL.encode(Data(count: 32)))
        let replies = try await h.send(.pairRequest(request))
        #expect(replies.isEmpty)
        #expect(h.peers.controllers.isEmpty)
    }
}

@Suite struct SessionTests {
    @Test func fullSessionFlowWithMedia() async throws {
        let h = Harness()
        h.trustController()
        let (sessionId, accept) = try await h.authenticate()
        #expect(accept.display.display_id == "7")
        #expect(accept.display.width_px == 3840)
        #expect(accept.resume_window_s == 600)
        let media = try #require(h.media.get())
        #expect(media.started)
        #expect(media.path == .lan)
        #expect(h.input.displays.last?.displayID == 7)

        let answers = try await h.send(.sdpOffer(SdpOfferPayload(sdp: "v=0\r\noffer\r\n", ice_restart: false)), session: sessionId)
        guard answers.count == 1, case .sdpAnswer(let answer) = answers[0].1 else { Issue.record("expected SDP_ANSWER"); return }
        #expect(answer.sdp.contains("answer-for"))
        #expect(media.offers.count == 1)

        _ = try await h.send(.iceCandidate(IceCandidatePayload(candidate: "candidate:1 1 udp 1 10.0.0.2 5000 typ host", sdp_mid: "0", sdp_mline_index: 0)), session: sessionId)
        #expect(media.candidates.count == 1)

        // Host-side ICE candidate travels back as a signed envelope.
        await h.coordinator.mediaCandidate(IceCandidatePayload(candidate: "candidate:2 1 udp 1 10.0.0.1 6000 typ host", sdp_mid: "0", sdp_mline_index: 0))
        let outbound = try h.controller.accept(h.transport.drain(h.controller.connection))
        #expect(outbound.count == 1 && outbound[0].0.type == "ICE_CANDIDATE" && outbound[0].0.session == sessionId)

        await h.coordinator.mediaState(.connected(path: "Direct (LAN)"))
        await h.coordinator.mediaChannelOpened(.control)
        #expect(media.sent.contains(.displayInfo(FakeMediaSession.display.info)))

        await h.coordinator.mediaFrame(DataChannelFrame(ts: 1, message: .ping(nonce: 42)), on: .control)
        #expect(media.sent.contains(.pong(nonce: 42)))

        await h.coordinator.mediaFrame(DataChannelFrame(ts: 2, message: .mouseMove(displayId: "7", x: 0.5, y: 0.5)), on: .inputLossy)
        await h.coordinator.mediaFrame(DataChannelFrame(ts: 3, message: .keyDown(code: "KeyA", modifiers: [.meta], repeat: false)), on: .inputReliable)
        #expect(h.input.injected == [.mouseMove(displayId: "7", x: 0.5, y: 0.5), .keyDown(code: "KeyA", modifiers: [.meta], repeat: false)])

        await h.coordinator.mediaFrame(DataChannelFrame(ts: 4, message: .bye(.user)), on: .control)
        #expect(media.stopped)
        #expect(h.input.released >= 1)
        #expect(await h.coordinator.hasActiveSession == false)
        try await waitUntil("session ended event") { h.events.get().contains { if case .sessionEnded(.user) = $0 { return true } else { return false } } }
    }

    @Test func streamSettingsReachTheEncoder() async throws {
        let h = Harness()
        h.trustController()
        _ = try await h.authenticate()
        let media = try #require(h.media.get())

        await h.coordinator.mediaFrame(DataChannelFrame(ts: 1, message: .streamSettings(maxHeight: 720, maxFps: 30, prefer: .latency)), on: .control)
        #expect(media.streamSettings?.maxHeight == 720)
        #expect(media.streamSettings?.maxFps == 30)
        #expect(media.streamSettings?.preferLatency == true)

        // Automatic again: nils clear the caps rather than being ignored.
        await h.coordinator.mediaFrame(DataChannelFrame(ts: 2, message: .streamSettings(maxHeight: nil, maxFps: nil, prefer: .quality)), on: .control)
        #expect(media.streamSettings?.maxHeight == nil)
        #expect(media.streamSettings?.preferLatency == false)
    }

    @Test func unknownDeviceGetsOneSignedRejectPerMinute() async throws {
        let h = Harness()
        let first = try await h.send(Harness.request)
        guard first.count == 1, case .sessionReject(let r) = first[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .untrusted)
        // Same stranger again: silence.
        let second = try await h.send(Harness.request)
        #expect(second.isEmpty)
        h.clock.advance(ms: 61_000)
        let third = try await h.send(Harness.request)
        #expect(third.count == 1)
    }

    @Test func wrongNonceFailsAuthentication() async throws {
        let h = Harness()
        h.trustController()
        let replies = try await h.send(Harness.request)
        guard case .sessionChallenge(let challenge) = replies[0].1 else { Issue.record("expected challenge"); return }
        let bad = SignalingPayload.sessionAuth(SessionAuthPayload(client_nonce: challenge.client_nonce, host_nonce: "AAAAAAAAAAAAAAAAAAAAAA"))
        let result = try await h.send(bad, session: challenge.session_id)
        guard result.count == 1, case .sessionReject(let r) = result[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .authFailed)
        #expect(await h.coordinator.hasActiveSession == false)
        #expect(h.media.get() == nil, "media never started")
    }

    @Test func secondControllerIsBusy() async throws {
        let h = Harness()
        h.trustController()
        _ = try await h.authenticate()
        let other = TestController(hostPublicKey: h.hostIdentity.publicKeyRaw, now: h.clock.now)
        h.trustController(other)
        let replies = try await h.send(Harness.request, from: other)
        guard replies.count == 1, case .sessionReject(let r) = replies[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .busy)
    }

    @Test func remoteAccessOffRejectsAndEndsSessions() async throws {
        let h = Harness()
        h.trustController()
        let (sessionId, _) = try await h.authenticate()
        await h.coordinator.setRemoteAccess(false)
        let ended = try h.controller.accept(h.transport.drain(h.controller.connection))
        #expect(ended.contains { $0.0.type == "SESSION_END" && $0.0.session == sessionId })
        if case .sessionEnd(let e)? = ended.first(where: { $0.0.type == "SESSION_END" })?.1 { #expect(e.reason == .remoteAccessDisabled) }
        #expect(h.media.get()?.stopped == true)

        let replies = try await h.send(Harness.request)
        guard replies.count == 1, case .sessionReject(let r) = replies[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .remoteAccessDisabled)
    }

    @Test func hostingCanBeSwitchedOffAndOnAgain() async throws {
        let h = Harness()
        h.trustController()

        await h.coordinator.setRemoteAccess(false)
        let refused = try await h.send(Harness.request)
        guard refused.count == 1, case .sessionReject(let r) = refused[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .remoteAccessDisabled)

        // Switching back on must re-enable the coordinator, not just restart the listener.
        await h.coordinator.setRemoteAccess(true)
        #expect(await h.coordinator.remoteAccessEnabled)
        let replies = try await h.send(Harness.request)
        guard replies.count == 1, case .sessionChallenge = replies[0].1 else {
            Issue.record("expected a challenge after hosting came back, got \(replies.map { $0.0.type })"); return
        }
    }

    @Test func revocationEndsTheSessionAndBlocksReconnect() async throws {
        let h = Harness()
        h.trustController()
        _ = try await h.authenticate()
        await h.coordinator.revoke(deviceId: h.controller.deviceId)
        let ended = try h.controller.accept(h.transport.drain(h.controller.connection))
        if case .sessionEnd(let e)? = ended.last?.1 { #expect(e.reason == .revoked) } else { Issue.record("expected SESSION_END revoked") }
        #expect(h.transport.closed.contains(h.controller.connection))
        #expect(h.peers.controller(h.controller.deviceId) == nil)
        let replies = try await h.send(Harness.request)
        guard replies.count == 1, case .sessionReject(let r) = replies[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .untrusted)
    }

    @Test func resumeWithinWindowAndRejectAfterwards() async throws {
        let h = Harness()
        h.trustController()
        let (sessionId, _) = try await h.authenticate()
        await h.coordinator.connectionClosed(h.controller.connection)

        h.clock.advance(ms: 30_000)
        let resumed = try await h.send(.sessionResume(SessionResumePayload()), session: sessionId)
        guard resumed.count == 1, case .sessionAccept(let accept) = resumed[0].1 else { Issue.record("expected SESSION_ACCEPT on resume"); return }
        #expect(accept.display.display_id == "7")

        let bogus = try await h.send(.sessionResume(SessionResumePayload()), session: "ICEiIyQlJicoKSorLC0uLw")
        guard bogus.count == 1, case .sessionReject(let r) = bogus[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .expired)
    }

    @Test func mediaStartFailureIsReportedAsHostError() async throws {
        let h = Harness(failMediaStart: true)
        h.trustController()
        let replies = try await h.send(Harness.request)
        guard case .sessionChallenge(let challenge) = replies[0].1 else { Issue.record("expected challenge"); return }
        let result = try await h.send(.sessionAuth(SessionAuthPayload(client_nonce: challenge.client_nonce, host_nonce: challenge.host_nonce)), session: challenge.session_id)
        guard result.count == 1, case .sessionReject(let r) = result[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .hostError)
        #expect(await h.coordinator.hasActiveSession == false)
        #expect(!h.power.held, "nobody got in, so nothing keeps the display on")
    }

    /// A display that is off has nothing to capture, so waking it comes first.
    @Test func theDisplayIsWokenBeforeCaptureStartsAndLetGoAfterwards() async throws {
        let h = Harness()
        h.trustController()
        let (sessionId, _) = try await h.authenticate()
        #expect(h.media.get()?.startedAwake == true)
        #expect(h.power.held)
        _ = try await h.send(.sessionEnd(SessionEndPayload(reason: .user)), session: sessionId)
        #expect(!h.power.held)
    }

    @Test func signalingOnlyModeEndsSessionOnOffer() async throws {
        let h = Harness(mediaEnabled: false)
        h.trustController()
        let (sessionId, _) = try await h.authenticate()
        let replies = try await h.send(.sdpOffer(SdpOfferPayload(sdp: "v=0", ice_restart: false)), session: sessionId)
        guard replies.count == 1, case .sessionEnd(let e) = replies[0].1 else { Issue.record("expected SESSION_END"); return }
        #expect(e.reason == .error)
    }

    @Test func tamperedEnvelopeClosesTheConnection() async throws {
        let h = Harness()
        h.trustController()
        var env = try h.controller.sender.build(Harness.request, to: h.hostId, session: "")
        env.payload = Envelope.encodePayload(json: Data("{}".utf8))
        await h.coordinator.handleText(String(decoding: try env.serialized(), as: UTF8.self), from: h.controller.connection)
        #expect(h.transport.closed.contains(h.controller.connection))
        #expect(h.transport.drain(h.controller.connection).isEmpty)
    }

    @Test func malformedDataChannelFloodEndsSession() async throws {
        let h = Harness()
        h.trustController()
        _ = try await h.authenticate()
        for _ in 0..<Limits.malformedPerMinuteBeforeDisconnect { await h.coordinator.mediaRejected(.malformed) }
        #expect(await h.coordinator.hasActiveSession == false)
        #expect(h.media.get()?.stopped == true)
    }
}

@Suite struct AgentPeerStoreTests {
    @Test func pairingRecordsBothDirectionsAndRevokingRemovesTheDevice() async throws {
        let h = Harness()
        let qr = await h.coordinator.openPairing()
        let code = try #require(qr.pairingCodeBytes)
        let proof = Pairing.proof(pairingCode: code, pairingSessionId: qr.pairing_session_id, controllerDeviceId: h.controller.deviceId)
        _ = try await h.send(.pairRequest(PairRequestPayload(public_key: h.controller.identity.publicKeyB64, device_name: "MacBook",
                                                            device_type: .mac, pairing_session_id: qr.pairing_session_id, proof: proof)))
        try await waitUntil("request") { h.events.get().contains { if case .pairingRequest = $0 { return true } else { return false } } }
        await h.coordinator.resolvePairing(approved: true)

        let peer = try #require(h.peers.peer(h.controller.deviceId))
        #expect(peer.mayControlUs, "it may control this Mac")
        #expect(peer.weMayControl, "and this Mac may control it, once that Mac enables hosting")

        // Revoking removes the device in both directions: it must pair again.
        await h.coordinator.revoke(deviceId: h.controller.deviceId)
        #expect(h.peers.peer(h.controller.deviceId) == nil)
        #expect(h.peers.controllerKey(h.controller.deviceId) == nil, "verification fails closed once revoked")
    }
}

@Suite struct UnpairTests {
    private func unpaired(_ h: Harness, _ deviceId: String) -> Bool {
        h.events.get().contains { if case .deviceUnpaired(let id, _) = $0 { return id == deviceId } else { return false } }
    }

    @Test func aDeviceThatUnpairsIsForgottenAndCannotReconnect() async throws {
        let h = Harness()
        h.trustController()
        let replies = try await h.send(.unpair(UnpairPayload()))
        #expect(replies.isEmpty)
        #expect(h.peers.peer(h.controller.deviceId) == nil)
        #expect(h.transport.closed.contains(h.controller.connection))
        try await waitUntil("unpaired event") { unpaired(h, h.controller.deviceId) }

        let after = try await h.send(Harness.request)
        guard after.count == 1, case .sessionReject(let r) = after[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .untrusted)
    }

    @Test func aMacWeControlButThatCannotControlUsCanUnpairToo() async throws {
        let h = Harness()
        try h.peers.pair(deviceId: h.controller.deviceId, publicKey: h.controller.identity.publicKeyB64, name: "Other Mac", type: .mac,
                         mayControlUs: false, weMayControl: true, now: h.clock.now())
        _ = try await h.send(.unpair(UnpairPayload()))
        #expect(h.peers.peer(h.controller.deviceId) == nil)
        try await waitUntil("unpaired event") { unpaired(h, h.controller.deviceId) }
    }

    @Test func nobodyElseCanUnpairADevice() async throws {
        let h = Harness()
        h.trustController()
        let stranger = TestController(hostPublicKey: h.hostIdentity.publicKeyRaw, now: h.clock.now)
        // Unknown to the host: refused.
        await h.coordinator.handleText(try stranger.text(.unpair(UnpairPayload()), to: h.hostId, session: ""), from: stranger.connection)
        // Claiming to be the paired device, signed with the wrong key: refused.
        let forged = try stranger.text(.unpair(UnpairPayload()), to: h.hostId, session: "")
            .replacingOccurrences(of: stranger.deviceId, with: h.controller.deviceId)
        await h.coordinator.handleText(forged, from: stranger.connection)
        #expect(h.peers.peer(h.controller.deviceId) != nil)
        #expect(!unpaired(h, h.controller.deviceId))
        #expect(h.transport.closed.contains(stranger.connection))
    }

    @Test func aReplayedUnpairDoesNotEndAPairingMadeAgain() async throws {
        let h = Harness()
        h.trustController()
        let unpair = try h.controller.text(.unpair(UnpairPayload()), to: h.hostId, session: "")
        await h.coordinator.handleText(unpair, from: h.controller.connection)
        #expect(h.peers.peer(h.controller.deviceId) == nil)
        h.trustController()
        await h.coordinator.handleText(unpair, from: h.controller.connection)
        #expect(h.peers.peer(h.controller.deviceId) != nil, "the same UNPAIR again must not undo the new pairing")
    }

    @Test func unpairingDuringASessionEndsIt() async throws {
        let h = Harness()
        h.trustController()
        _ = try await h.authenticate()
        #expect(await h.coordinator.hasActiveSession)
        _ = try await h.send(.unpair(UnpairPayload()))
        #expect(await h.coordinator.hasActiveSession == false)
        #expect(h.peers.peer(h.controller.deviceId) == nil)
    }
}

@Suite struct DisplayChoiceTests {
    static let sidecar = MediaDisplay(displayID: 8, pointBounds: CGRect(x: 1920, y: 0, width: 1194, height: 834), scale: 2,
                                      pixelSize: CGSize(width: 2388, height: 1668), captureSize: CGSize(width: 1920, height: 1340))

    /// A session with its control channel open, and what was sent so far put aside.
    private func connected() async throws -> (Harness, FakeMediaSession) {
        let h = Harness()
        h.trustController()
        _ = try await h.authenticate()
        let media = try #require(h.media.get())
        await h.coordinator.mediaChannelOpened(.control)
        return (h, media)
    }

    private func ask(_ h: Harness, _ id: String) async {
        await h.coordinator.mediaFrame(DataChannelFrame(ts: 1, message: .selectDisplay(displayId: id)), on: .control)
    }

    @Test func theControllerIsToldOfEveryDisplayWhenItConnects() async throws {
        let (_, media) = try await connected()
        #expect(media.sent.last == .displayList(media.displays, active: "7"))
    }

    @Test func choosingADisplayIsAnsweredWhenItIsOnScreen() async throws {
        let (h, media) = try await connected()
        media.sent = []
        await ask(h, "8")
        #expect(media.selected == ["8"])
        #expect(media.sent.isEmpty, "not shown yet, so nothing is claimed yet")
        #expect(h.input.displays.last?.displayID == 7, "taps still land on the display in the picture")

        await h.coordinator.mediaCaptureChanged(.active, detail: nil, display: Self.sidecar)
        #expect(media.sent == [.displayInfo(Self.sidecar.info), .displayList(media.displays, active: "8")])
        #expect(h.input.displays.last?.displayID == 8)
        #expect(h.input.centred == 1, "the pointer comes along, or there is nothing to steer")
    }

    @Test func aDisplayThisMacDoesNotHaveLeavesThingsAsTheyAre() async throws {
        let (h, media) = try await connected()
        media.sent = []
        await ask(h, "99")
        #expect(media.selected.isEmpty)
        #expect(media.sent == [.displayList(media.displays, active: "7")], "the controller's menu goes back to the truth")
    }

    @Test func changingOnesMindBeforeTheSwitchIsStillHeard() async throws {
        let (h, media) = try await connected()
        await ask(h, "7")
        #expect(media.selected.isEmpty, "already shown")
        await ask(h, "8")
        await ask(h, "7")
        #expect(media.selected == ["8", "7"], "shown now, but about to be replaced by 8")
    }

    @Test func pluggingInADisplayIsAnnounced() async throws {
        let (h, media) = try await connected()
        media.sent = []
        media.displays.append(DisplayChoice(id: "9", name: "LG UltraFine", widthPx: 5120, heightPx: 2880, isMain: false))
        await h.coordinator.mediaDisplaysChanged()
        #expect(media.sent == [.displayList(media.displays, active: "7")])
        #expect(media.displays.count == 3)
    }

    /// The fallback when the display being shown is unplugged: told of it, but the pointer is whoever's
    /// is at the Mac, and is left where it is.
    @Test func aDisplayNobodyAskedForDoesNotMoveThePointer() async throws {
        let (h, media) = try await connected()
        media.sent = []
        await h.coordinator.mediaCaptureChanged(.active, detail: nil, display: Self.sidecar)
        #expect(media.sent == [.displayInfo(Self.sidecar.info), .displayList(media.displays, active: "8")])
        #expect(h.input.centred == 0)
    }
}

@Suite struct ControlSwitchTests {
    @Test func aDeviceWhoseControlIsSwitchedOffIsToldSoAndStaysPaired() async throws {
        let h = Harness()
        h.trustController()
        try h.peers.setMayControlUs(h.controller.deviceId, false)
        let replies = try await h.send(Harness.request)
        guard replies.count == 1, case .sessionReject(let r) = replies[0].1 else { Issue.record("expected SESSION_REJECT"); return }
        #expect(r.reason == .revoked, "not untrusted: it is paired, and must not drop the pairing")
        #expect(h.peers.peer(h.controller.deviceId) != nil)

        try h.peers.setMayControlUs(h.controller.deviceId, true)
        h.controller.receiver.forgetSession(from: h.hostId, session: "")
        let (_, accept) = try await h.authenticate()
        #expect(accept.display.width_px > 0, "switched on again, it connects with no new pairing")
    }

    @Test func switchingOffEndsOnlyThatDevicesSession() async throws {
        let h = Harness()
        h.trustController()
        _ = try await h.authenticate()
        await h.coordinator.endSession(of: String(repeating: "f", count: 64), reason: .revoked)
        #expect(await h.coordinator.hasActiveSession, "another device's switch leaves this session alone")
        await h.coordinator.endSession(of: h.controller.deviceId, reason: .revoked)
        #expect(await h.coordinator.hasActiveSession == false)
    }
}
