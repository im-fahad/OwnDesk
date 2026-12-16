import Foundation
import OwnDeskAgentCore
import OwnDeskProtocol

/// Headless development runner for the agent. The menu bar app arrives in a later step; until then this
/// prints events and takes pairing approvals and commands on stdin.
@main
enum OwnDeskAgentCLI {
    static let usage = """
    owndesk-agent [options]                run the headless agent

      --name <text>       Host name shown to controllers (default: this Mac's name)
      --port <n>          Signaling port (default 47500, 0 = ephemeral)
      --data-dir <path>   Where trusted devices are stored
      --no-media          Signaling and sessions only, no capture or WebRTC
      --no-input          Never inject input, just validate it
      --no-bonjour        Do not advertise on the LAN
      --file-identity     DEV ONLY: keep the identity in <data-dir>/identity.json instead of the Keychain
      --synthetic-screen  TEST ONLY: stream a generated pattern instead of the screen (no Screen Recording needed)
      --synthetic-size <w>x<h>  TEST ONLY: the pattern's size (default 1280x720)
      --synthetic-displays <n>  TEST ONLY: how many displays the pattern pretends to be (default 1)
      --print-input       TEST ONLY: print each input message instead of injecting it (no Accessibility needed).
                          Typed text is printed as a character count, never as the text itself.
      --authorized-keys <path>  Where an allowed terminal key goes (default: <data-dir>/authorized_keys,
                          never ~/.ssh, so running this never changes who can log in to this Mac)
      --ssh-host-keys <dir>  TEST ONLY: the SSH host keys to vouch for (default /etc/ssh), for a test's own sshd
      --help

    Commands while running:
      pair                Open a 120 s pairing window and print the QR payload text
      cancel              Close the pairing window
      y | n               Approve or deny the pending pairing request
      key y | key n       Allow or refuse the pending terminal key request
      devices             List trusted devices
      revoke <prefix>     Revoke a trusted device by device id prefix
      share <prefix> on|off  Share this host's clipboard with a device (with --print-input, a test clipboard)
      access on|off       Remote Access kill switch
      end                 End the active session
      status              Show permissions and state
      quit
    """

    static func main() async throws {
        // Line-buffer stdout so a parent process (the headless test, a UI wrapper) sees events as they happen.
        setlinebuf(stdout)
        var config = AgentConfig.standard()
        var useFileIdentity = false
        var printInput = false
        var args = Array(CommandLine.arguments.dropFirst())
        while !args.isEmpty {
            let arg = args.removeFirst()
            switch arg {
            case "--name": config.hostName = args.isEmpty ? config.hostName : args.removeFirst()
            case "--port": config.port = UInt16(args.isEmpty ? "" : args.removeFirst()) ?? config.port
            case "--data-dir": if !args.isEmpty { config.dataDirectory = URL(fileURLWithPath: args.removeFirst(), isDirectory: true) }
            case "--no-media": config.mediaEnabled = false
            case "--no-input": config.inputEnabled = false
            case "--no-bonjour": config.advertiseBonjour = false
            case "--file-identity": useFileIdentity = true
            case "--synthetic-screen": config.syntheticScreen = true
            case "--synthetic-size":
                let size = (args.isEmpty ? "" : args.removeFirst()).split(separator: "x").compactMap { Int($0) }
                guard size.count == 2, (2...8192).contains(size[0]), (2...8192).contains(size[1]) else { print("--synthetic-size wants <width>x<height>"); exit(2) }
                config.syntheticWidth = size[0]
                config.syntheticHeight = size[1]
            case "--synthetic-displays":
                guard let count = Int(args.isEmpty ? "" : args.removeFirst()), (1...Limits.maxDisplays).contains(count) else { print("--synthetic-displays wants 1 to \(Limits.maxDisplays)"); exit(2) }
                config.syntheticDisplays = count
            case "--print-input": printInput = true; config.inputEnabled = true
            case "--authorized-keys": if !args.isEmpty { config.authorizedKeysFile = URL(fileURLWithPath: args.removeFirst()) }
            case "--ssh-host-keys": if !args.isEmpty { config.sshHostKeysDirectory = URL(fileURLWithPath: args.removeFirst(), isDirectory: true) }
            case "--help", "-h": print(usage); return
            default: print("unknown option \(arg)\n\(usage)"); exit(2)
            }
        }

        // Resolved after parsing so --data-dir applies regardless of flag order.
        if useFileIdentity { config.identityFile = config.dataDirectory.appendingPathComponent("identity.json") }
        if config.authorizedKeysFile == nil { config.authorizedKeysFile = config.dataDirectory.appendingPathComponent("authorized_keys") }

        let agent = try Agent(config: config, input: printInput ? PrintedInput() : nil,
                              clipboard: printInput ? PrintedClipboard() : nil)
        print("OwnDesk agent")
        print("  host name    \(config.hostName)")
        print("  device id    \(agent.identity.deviceId)")
        print("  fingerprint  \(agent.identity.fingerprint)")
        print("  data dir     \(config.dataDirectory.path)")
        print("  media        \(config.mediaEnabled ? "on" : "off")   input \(printInput ? "PRINTED, not injected" : config.inputEnabled ? "on" : "off")   bonjour \(config.advertiseBonjour ? "on" : "off")")
        print("  identity     \(config.identityFile == nil ? "Keychain / Secure Enclave" : "DEV FILE \(config.identityFile!.path)")")
        printPermissions(config)
        if config.syntheticScreen { print("  screen        SYNTHETIC PATTERN (test only)") }
        if config.mediaEnabled, !config.syntheticScreen, !Permissions.screenRecordingGranted {
            print("  requesting Screen Recording permission (grant it in System Settings > Privacy & Security, then restart)")
            Permissions.requestScreenRecording()
        }
        if config.inputEnabled, !printInput, !Permissions.accessibilityGranted {
            print("  requesting Accessibility permission (grant it in System Settings > Privacy & Security)")
            Permissions.requestAccessibility()
        }

        let eventTask = Task {
            for await event in agent.events { printEvent(event) }
        }
        try agent.start()
        print("type 'help' for commands\n")

        let stdinTask = Task.detached {
            while let line = readLine() {
                let parts = line.split(separator: " ").map(String.init)
                guard let command = parts.first else { continue }
                switch command {
                case "help": print(usage)
                case "pair":
                    let qr = await agent.coordinator.openPairing()
                    if let data = try? JSONEncoder().encode(qr), let text = String(data: data, encoding: .utf8) {
                        print("pairing open for 120 s. Paste this into the controller:\n\(text)\n")
                    }
                case "cancel": await agent.coordinator.cancelPairing()
                case "y", "yes": await agent.coordinator.resolvePairing(approved: true)
                case "n", "no": await agent.coordinator.resolvePairing(approved: false)
                case "key":
                    guard parts.count == 2, ["y", "n"].contains(parts[1]) else { print("key y | key n"); continue }
                    await agent.coordinator.resolveTerminalKey(approved: parts[1] == "y")
                case "devices":
                    let devices = await agent.coordinator.trustedDevices
                    if devices.isEmpty { print("no trusted devices") }
                    for d in devices {
                        let seen = d.lastSeen.map { Date(timeIntervalSince1970: Double($0) / 1000).description } ?? "never"
                        print("  \(d.fingerprint)  \(d.name) (\(d.type.rawValue))  id \(d.deviceId.prefix(16))…  last seen \(seen)")
                    }
                case "share":
                    // The device's name may have spaces: everything between "share" and on/off.
                    guard parts.count >= 3, let state = parts.last, ["on", "off"].contains(state) else { print("usage: share <device id prefix or name> on|off"); continue }
                    let who = parts.dropFirst().dropLast().joined(separator: " ")
                    let matches = agent.peers.all.filter { $0.deviceId.hasPrefix(who) || $0.name == who }
                    guard matches.count == 1 else { print("\(matches.count) devices match; be more specific"); continue }
                    try? agent.peers.setShareClipboard(matches[0].deviceId, state == "on")
                    await agent.coordinator.clipboardSharingChanged(for: matches[0].deviceId)
                    print("clipboard \(state == "on" ? "shared with" : "not shared with") \(matches[0].name)")
                case "revoke":
                    guard parts.count > 1 else { print("usage: revoke <device id prefix>"); continue }
                    let matches = await agent.coordinator.trustedDevices.filter { $0.deviceId.hasPrefix(parts[1]) }
                    if matches.count == 1 { await agent.coordinator.revoke(deviceId: matches[0].deviceId) } else { print("\(matches.count) devices match; be more specific") }
                case "access":
                    guard parts.count > 1, ["on", "off"].contains(parts[1]) else { print("usage: access on|off"); continue }
                    try? await agent.setRemoteAccess(parts[1] == "on")
                case "end": await agent.coordinator.endSession(reason: .user)
                case "status":
                    printPermissions(config)
                    print("  remote access \(await agent.coordinator.remoteAccessEnabled ? "on" : "off"), session \(await agent.coordinator.hasActiveSession ? "active" : "none"), port \(agent.port)")
                case "quit", "exit":
                    await agent.stop()
                    exit(0)
                default: print("unknown command; type 'help'")
                }
            }
        }

        _ = await stdinTask.value
        eventTask.cancel()
        await agent.stop()
    }

    static func printPermissions(_ config: AgentConfig) {
        print("  screen recording \(Permissions.screenRecordingGranted ? "granted" : "NOT granted")   accessibility \(Permissions.accessibilityGranted ? "granted" : "NOT granted")")
    }

    static func printEvent(_ event: AgentEvent) {
        switch event {
        case .listening(let port, let addresses):
            print("listening on port \(port): \(addresses.joined(separator: ", "))")
        case .pairingOpened(let qr):
            print("pairing window open until \(Date(timeIntervalSince1970: Double(qr.expires_at) / 1000))")
        case .pairingRequest(_, let name, let type, let fingerprint):
            print("\nPAIRING REQUEST from \"\(name)\" (\(type.rawValue))\n  controller fingerprint: \(fingerprint)\n  compare with the fingerprint shown on that device, then type y or n\n")
        case .pairingCompleted(_, let name):
            print("paired \"\(name)\"")
        case .pairingFailed(let reason):
            print("pairing: \(reason)")
        case .pairingClosed:
            print("pairing window closed")
        case .sessionRequested(_, let name):
            print("session requested by \"\(name)\", challenge sent")
        case .sessionAuthenticated(_, let name):
            print("\"\(name)\" authenticated, waiting for WebRTC offer")
        case .sessionConnected(let name, let path):
            print("\"\(name)\" connected: \(path)")
        case .sessionEnded(let reason):
            print("session ended: \(reason.rawValue)")
        case .rejected(let deviceId, let reason):
            print("rejected \(deviceId.prefix(12))…: \(reason.rawValue)")
        case .remoteAccessChanged(let on):
            print("remote access \(on ? "ON" : "OFF")")
        case .deviceRevoked(let deviceId):
            print("revoked \(deviceId.prefix(12))…")
        case .deviceUnpaired(let deviceId, let name):
            print("\"\(name)\" unpaired itself (\(deviceId.prefix(12))…)")
        case .terminalKeyRequest(_, let name, let device, let key, let user):
            print("\nTERMINAL KEY REQUEST from \"\(name)\" (\(device))\n  key \(key), to log in as \(user)\n  type key y or key n\n")
        case .terminalKeyResolved(let name, let status):
            print("terminal key of \"\(name)\": \(status.rawValue)")
        case .warning(let text):
            print("warning: \(text)")
        case .info(let text):
            print(text)
        }
    }
}

/// Stands in for the input injector when testing a controller: every message the host would have
/// applied is printed instead, so a test can check where a tap landed without the host's pointer
/// moving and without Accessibility. Typed text is reduced to its length, because input contents
/// are never logged (spec section 24), not even by a test tool.
final class PrintedInput: InputSink, @unchecked Sendable {
    func configure(display: MediaDisplay) {
        print("input display \(display.info.display_id) \(display.info.width_px)x\(display.info.height_px)")
    }

    @discardableResult
    func inject(_ message: DataChannelMessage, sentAt: Int64, now: Int64) -> Bool {
        let line: String
        switch message {
        case .mouseMove(_, let x, let y): line = String(format: "mouse_move %.4f %.4f", x, y)
        case .mouseMoveRel(let dx, let dy): line = String(format: "mouse_move_rel %.1f %.1f", dx, dy)
        case .mouseDown(let button): line = "mouse_down \(button.rawValue)"
        case .mouseUp(let button): line = "mouse_up \(button.rawValue)"
        case .scroll(let dx, let dy, _, _): line = String(format: "scroll %.1f %.1f", dx, dy)
        case .keyDown(let code, let modifiers, _): line = "key_down \(code) \(modifiers.map(\.rawValue).joined(separator: "+"))"
        case .keyUp(let code, let modifiers): line = "key_up \(code) \(modifiers.map(\.rawValue).joined(separator: "+"))"
        case .text(let text): line = "text \(text.count) characters"
        case .hello, .displayInfo, .captureState, .streamSettings, .ping, .pong, .bye, .clipboard, .clipboardSync,
             .displayList, .selectDisplay: return true
        }
        print("input \(line)")
        return true
    }

    func releaseAll() {}
    func centrePointer() { print("input centre_pointer") }
}

/// Stands in for this Mac's clipboard when testing a controller: it starts with a known line, so a
/// test can see the host's clipboard arrive, and what a controller sends is printed as a count of
/// characters, never as text (spec section 24). The real clipboard is never read or written.
final class PrintedClipboard: ClipboardBridge, @unchecked Sendable {
    private let lock = NSLock()
    private var text = "owndesk-host-clipboard-42"
    private var count = 1

    var changeCount: Int { lock.withLock { count } }

    func readText() -> String? { lock.withLock { text } }

    func write(_ newText: String) -> Int {
        print("clipboard \(newText.count) characters")
        return lock.withLock {
            text = newText
            count += 1
            return count
        }
    }
}
