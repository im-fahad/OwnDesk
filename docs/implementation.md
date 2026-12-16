# OwnDesk as built

What exists today, how it works, and the things that were learned the hard way. The design this
follows is [spec.md](spec.md); where the two differ, this file describes reality and the spec has
been amended to match.

Written 2026-09-09 and brought up to date 2026-10-02. Tag `v0.1.0` is the last state where the
agent and the controller were separate apps. The project was called PRC until 2026-09-25.
[../README.md](../README.md) is the guided tour: the technology, the flow, and how to use it. This
file is the record of decisions and traps.

---

## 1. What it does

One Mac shows its screen to another and accepts its mouse and keyboard. It works on a LAN with no
server at all, and across the Internet over a Tailscale tailnet. Every message that sets up a
session is signed by a per-device key, so neither the network nor a relay can impersonate either
side or read anything.

As of v0.2 a single app fills both roles: a Mac can control, be controlled, or both. The Android
app is a controller only, and it is finished enough to use daily: it pairs by scanning the Mac's
code, shows the screen in H.264, and drives the pointer and keyboard with the gestures the
established remote desktop apps settled on.

An iPhone app controls too. It is not a third implementation of the protocol: it links the Mac
controller's own core, so pairing, the signed handshake, negotiation, keepalive and reconnection are
the code a MacBook runs, and what is new is the screen, the fingers and the keyboard. It is built and
tested in the Simulator against a real host, and needs a Mac running this version to pair with.

Since 2026-09-28 every controller also opens a terminal on a paired Mac. That is the Mac's own SSH
server with OwnDesk as the client: nothing in OwnDesk's protocol carries a command, each device has
an SSH key of its own for it, and the Mac's host key is pinned after the first connection. The Mac
and the iPhone draw it with SwiftTerm over `packages/terminal`; the Android app has an emulator of
its own over JSch, with text selection like the rest of the phone.

Since 2026-10-02 (v0.3.0 and after) every controller can also sync the clipboard with the Mac,
text only and off on both sides until switched on: a device's copies reach the Mac once it switches
sync on, and the Mac's reach a device only if that Mac shares with it, a per-device switch that is
off by default. A Mac also announces its Tailscale addresses in its Bonjour record, so a device that
has been home with it can find it from elsewhere even if it was paired while Tailscale was off.

## 2. Repository map

```text
docs/                      spec.md (the design), this file
packages/protocol          the single source of truth for the wire format
  schemas/                 JSON Schema for every message, split by transport
  keycodes/                key code tables for macOS, Android and USB HID (the iPhone's keyboards)
  vectors/                 shared test vectors, run by TypeScript and Swift alike
  src/                     the TypeScript reference implementation
  scripts/                 codegen (types + the Swift key table) and vector generation
packages/swift             Swift libraries used by both halves
  OwnDeskIdentity          P-256 keys, Secure Enclave, encodings, code-signing check
  OwnDeskProtocol          envelopes, receiver rules, payloads, data channel codec, pairing
  OwnDeskPeers             the peer list: who is paired, and whether it can host
  OwnDeskLocalControl      a same-user control channel so scripts can drive OwnDesk.app
packages/terminal          OwnDeskTerminal: the SSH client under the terminal, its device key and pinned host keys
apps/owndesk               the Mac app: menu bar plus a window, hosts and controls, a terminal window
apps/android               the Android app: controls only, with video, touch input and its own terminal
apps/ios                   the iPhone app: controls only, on OwnDeskControllerCore
  OwnDeskTouch             its gestures, pointer mapping and key tables, tested with swift test
apps/mac-agent             hosting half (OwnDeskAgentCore) plus the headless owndesk-agent CLI
apps/mac-controller        controlling half (OwnDeskControllerCore) plus owndesk-controller-cli
tools/e2e                  headless end-to-end test driving the real agent binary from Node
tools/web-harness          browser controller, development only
scripts/                   build, install, uninstall, draw the app icons, test the phone apps
assets/                    AppIcon.icns, which the build copies into every bundle
```

The icon is drawn, not painted: `scripts/make-app-icon.swift` renders it as vectors at each size
and packs the result with `iconutil`. The same drawing, full-bleed and opaque because iOS cuts its
own corners, becomes the iPhone app's 1024-pixel icon. Run it only when the artwork changes, since the build uses
the committed `assets/AppIcon.icns`.

The v0.1 SwiftUI app targets in `apps/mac-agent` and `apps/mac-controller` were removed once
`apps/owndesk` replaced them; their libraries and CLIs stay.

## 3. How a session happens

1. **Discovery.** The host advertises `_owndesk._tcp` over Bonjour with its device id, and its
   Tailscale addresses as `via`, in the TXT record. Away from the LAN the controller uses a stored
   address instead, and tries every address it knows in parallel, taking the first that answers.
2. **Signalling.** The host serves a WebSocket on port 47500. There is no server in the middle;
   the design keeps room for one but Tailscale has made it unnecessary.
3. **Authentication.** Request, challenge, auth, accept. Both sides sign, both check the other's
   nonce. Only then is SDP exchanged, and because the SDP travels inside a signed envelope the
   DTLS fingerprint is signed too.
4. **Media.** The controller offers, the host answers. Video is H.264 from ScreenCaptureKit
   through VideoToolbox. Three data channels carry input and control, clipboard sync included.
5. **Input.** The controller maps pointer positions to normalised coordinates, the host turns them
   back into Quartz events.

The controller's side of it, as a state machine (spec section 10 has the full rules):

```mermaid
stateDiagram-v2
    [*] --> Finding: Connect
    Finding --> Authenticating: an address answers
    Finding --> Ended: nothing answers in 15 s
    Authenticating --> Negotiating: SESSION_ACCEPT, both signed
    Authenticating --> Ended: rejected, unpaired, or not allowed
    Negotiating --> Connected: DTLS up, video arrives
    Connected --> Reconnecting: media or signalling lost
    Reconnecting --> Connected: ICE restart, or SESSION_RESUME
    Reconnecting --> Authenticating: resume refused
    Reconnecting --> Ended: 60 s without success
    Connected --> Ended: bye, or the person ends it
    Ended --> [*]
```

## 4. The parts, and why they are shaped that way

### packages/protocol

JSON Schema is the source of truth, not the code. `npm run codegen` emits TypeScript types *and*
the Swift key code table, so the table cannot drift between platforms. `npm run vectors` writes
signing inputs, envelopes, pairing proofs and TURN credentials that both the TypeScript and Swift
test suites consume, which is what proves a message signed on one platform verifies on the other.

### Envelopes

Every signalling message is a signed envelope. The signature covers a fixed context label and eight
fields joined by newline, with the payload as base64 of the exact JSON bytes the sender produced,
so no canonical JSON is needed across three languages. Receiver rules run in a fixed order and any
failure is final: size, version, recipient, known sender, signature, clock skew, replay, schema.

`seq` restarts at 1 per session. In the empty session namespace it restarts per *attempt*: one
pairing exchange, or one session request and its answer. Both sides reset after the reply, so a
retry starts again at 1.

### OwnDeskPeers

One record per peer holding the key once and two flags: **may control us** and **we may control
it**. Key lookups are gated on the relevant flag, so a record without it fails verification closed
rather than relying on a check at the call site.

Between two Macs a pairing grants both. **We may control it** is always set for a Mac: whether it
lets us in is that Mac's decision, not ours. An earlier build had a switch for it on each side, and
that was a trap: switching control off on one Mac also switched it off on the other the first time
it was refused, and switching it back on then needed both Macs, with nothing saying so. **May control
us** is the one switch, "Allow it to control this Mac", on after pairing. Off keeps the pairing, and
the device's next request gets `SESSION_REJECT revoked` rather than `untrusted`, so it says why
instead of dropping the pairing. For that the agent now verifies any paired device's envelopes and
checks the switch at `SESSION_REQUEST`; nothing starts without one. What ends a pairing is
unpairing, on either side. A phone has only **may control us**, because it cannot host.

### The app

`apps/owndesk` runs as a menu bar item with a window on demand. Hosting is off by default and turning
it on is what constructs the hosting half, so a Mac used only as a controller never touches screen
capture and is never asked for those permissions.

### The phone

One identity per phone, an ECDSA P-256 key generated in the Android Keystore and never exportable,
which is the same promise the Macs get from the Secure Enclave. The protocol layer is a direct
translation of the TypeScript reference and is checked against the same vectors, so the three
implementations agree by construction rather than by inspection. Pairing and the session handshake
work, and so do video and input: the phone offers, the Mac answers, and the picture arrives on the
same socket the handshake used. Pairing is done by scanning the QR the Mac draws, decoded on the
phone from the camera's brightness plane with no Play Services and nothing uploaded. Touches are
absolute rather than trackpad-relative, because on a phone the whole desktop is visible at once, so
putting the pointer where the finger lands is both quicker and easier to aim. Pinching magnifies the
picture on the phone alone and asks the Mac for nothing, which costs no bandwidth and keeps working
on a poor link; the arithmetic that keeps the pointer exact under magnification lives in
`PointerMapping` and is tested without a phone. The controls live on a sidebar drawn over the black
bar beside the picture, so they cost no part of the Mac's screen: touch or trackpad, the keyboard,
session info, and end. The icons have no labels and name themselves when held, which is where
Android puts the name of a control that has no caption. The info panel reports what the connection
is actually doing, read from `getStats` rather than guessed, and that panel is what found the two
codec bugs below. A debug build can be driven by intent extras, the way the Mac app can be driven by
its control CLI, which is how the flow is tested without typing on the phone.

### The iPhone

The iPhone app is small because most of it already existed. `packages/swift` and
`OwnDeskControllerCore` build for iOS as they are: the only macOS-only pieces were the code-signing
check and the `NSEvent` helpers, now behind `#if`. The controller core learned two settings, what to
call itself in `hello` and what device type to pair as, and the Mac host needed only the new enum
values: a phone was already a device that controls and is never controlled.

What is new: a SwiftUI home screen and sheets in the Mac app's palette, a UIKit session screen with
the picture in an `RTCMTLVideoView`, and `OwnDeskTouch`, a package with no UIKit in it holding the
Android app's gesture rules and pointer arithmetic, ported case for case with their tests, plus the
keyboard tables. Its identity is a Secure Enclave key; the file in its sandbox holds only the
enclave's opaque handle, and is excluded from backups because no other device could use it. The
Simulator has no enclave and gets a software key.

Signing stays personal. The project carries no team: `apps/ios/Config/Base.xcconfig` optionally
includes `Local.xcconfig`, which git ignores, and that is where a developer's team ID and bundle
identifier go. The Simulator needs neither.

### The terminal

The owner wanted a terminal "like Termius" beside the screen, and the shape was decided before a
line was written: OwnDesk is an SSH **client** to the Mac's own Remote Login, never a command
channel of its own. Section 13.3 of the spec forbids that, and for a good reason: OpenSSH's
authentication, pseudo-terminal and shell are audited by more people than will ever read this repo.

`packages/terminal` is that client for the Apple platforms, on SwiftNIO SSH: one connection, a PTY
request, a shell request, bytes both ways, a window-change on resize, the exit status. The device
key is a second P-256 key, in the Secure Enclave where there is one, kept apart from the OwnDesk
identity so that nothing signed for one protocol can be replayed as the other. Login offers it
first and asks for the password only if the Mac says no. The host key is shown by fingerprint and
trusted once, then pinned by the Mac's device id, and a different key is refused rather than asked
about. Its tests start the Mac's own `sshd` as the user on a spare port with a throwaway host key,
so they prove the real thing without touching Remote Login.

The Mac app opens the terminal in a window of its own (`TerminalWindow.swift`), several at once if
wanted, with SwiftTerm drawing it and NSAlert sheets asking about the host key or a password. The
iPhone does the same full screen. Both are pinned to SwiftTerm 1.11: later releases want a trusted
build plugin and a separately downloaded Metal toolchain.

Android has neither SwiftNIO nor SwiftTerm, and the choices were: Termux's terminal view, which is
GPL and not on Maven Central; xterm.js in a WebView, which fights the soft keyboard; or an emulator
of the app's own. It is the last, in `terminal/TerminalEmulator.kt`: the xterm subset a Mac's
shells and editors use with `TERM=xterm-256color`, from cursor movement and scrolling regions to
the alternate screen, 256 and true colour, wide characters and combining marks, with the queries
answered that `zsh` themes and `vim` send. It has no Android in it, so it is tested on the JVM
with a set of sequence cases, and was replayed against a captured shell session while it was
written. `TerminalView` draws it on a Canvas and asks the keyboard for raw keys the way Termux
does, with a `TYPE_NULL` input connection, so autocorrect stays out of the shell. A selection is
held as emulator rows counted from the oldest scrollback line, so it stays on the same text while
output pushes the screen into the history; the emulator turns it into text (`textBetween`, joining
lines the shell wrapped), and the view draws it with handles and the system's floating action mode.
The release that ends a handle drag goes to the gesture detector as a cancel, since it would
otherwise count as a tap and clear the selection. `SshShell` is
JSch (the maintained mwiede fork), chosen because it is pure Java and takes an `Identity` of its
own, which is how the phone's Keystore key signs the login without ever being exported:
`DeviceSshKey` encodes the public key and the signature the way RFC 5656 wants them.
`TerminalStore` keeps the settings and the pinned host keys as small JSON files and adapts them to
JSch's `HostKeyRepository`.

Asking a Mac for access is `TERMINAL_KEY_REQUEST` (spec 7.7), built like `UNPAIR`: a receiver of
its own on the host, accepting any paired device, with the timestamp as the replay guard. The host
side is `AuthorizedKeys` in `OwnDeskAgentCore`, which builds each line itself from a bare key, tags
it `owndesk-<device id prefix>`, appends with `O_APPEND` rather than rewriting, and on unpairing
removes only the tagged lines, rewriting the file in place so its mode and any link survive. The
answer carries the Mac's host keys from `/etc/ssh`, which the device pins all of, since which one a
connection uses depends on negotiation: the Macs settled on ed25519 with SwiftNIO SSH and on ECDSA
with JSch. The headless agent writes to `<data-dir>/authorized_keys` unless told otherwise, and test
hosts are pointed at a temporary file, so no test can change who logs in to the machine it runs on.

### Testing without hardware

- `--synthetic-screen` streams a generated pattern, so video paths can be exercised with no Screen
  Recording permission and no display.
- `OwnDeskLocalControl` gives the app a loopback port and a token in its data folder, so a script can
  read state, connect, measure, and take access away. It cannot switch hosting on, pair, approve,
  or grant a permission: any program running as the user can read the token, and the app holds
  Screen Recording and Accessibility, so those stay clicks.
- `tools/e2e` spawns the real agent binary and drives it from Node using werift, a WebRTC
  implementation independent of libwebrtc, which is a genuine interoperability check.
- `--print-input` makes the agent print each input message instead of injecting it, so a
  controller's taps can be checked for where they land without the host's pointer moving and
  without Accessibility. Typed text is printed as a count of characters, never as text.
- `scripts/test-ios-simulator.sh` runs the iPhone app's UI tests in the Simulator against that
  agent: it opens a pairing window, hands the code to the test, approves the request, and then
  checks the host received each gesture as the right event.

## 5. Building, installing, testing

```sh
npm install
npm test                                   # protocol package
npm run e2e                                # end to end against the real agent binary
npm run android-frames                     # the phone's frames against the real schemas
(cd packages/swift && swift test)
(cd packages/terminal && swift test)           # against the Mac's own sshd, on a spare port
(cd apps/mac-agent && swift test)
(cd apps/mac-controller && swift test)
(cd apps/android && ANDROID_HOME=~/Library/Android/sdk ./gradlew :app:testDebugUnitTest)
(cd apps/ios/OwnDeskTouch && swift test)
scripts/test-ios-simulator.sh                  # the iPhone app in the Simulator, against a real host
scripts/test-android-device.sh                 # the Android app on a phone over adb, against a real host

scripts/build-apps.sh owndesk                  # dist/OwnDesk.app, ad-hoc signed
scripts/install-owndesk.sh                     # ~/Applications, menu bar, starts at login
scripts/install-owndesk.sh --stage             # copy only, for a Mac you are away from
scripts/install-owndesk.sh --replace-agent     # also remove an old v0.1 "PRC Agent"

cd apps/android && ANDROID_HOME=~/Library/Android/sdk ./gradlew :app:assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk

xcodebuild -project apps/ios/OwnDesk.xcodeproj -scheme OwnDesk \
  -destination 'platform=iOS Simulator,name=iPhone 17' build
```

**Releasing.** Push a tag such as `v0.4.0`. `.github/workflows/release.yml` then builds the Mac app
on a macOS runner, signed ad hoc like every other build, packs it with
`scripts/package-release.sh` into a zip that holds the app, the install and uninstall scripts and
an `INSTALL.txt`, builds the Android APK signed with the release key, and leaves a **draft** release
with both and their SHA-256 sums, to be read and published by hand. Bump `versionCode` and
`versionName` in `apps/android/app/build.gradle.kts` first; the Mac app takes its version from the
tag. Release builds come from the runner and never from a developer's Mac, since a local build
carries its builder's home folder path in the binary. The Android release key is in the repository's
secrets (`OWNDESK_KEYSTORE_B64`, `OWNDESK_KEYSTORE_PASSWORD`, `OWNDESK_KEY_ALIAS`,
`OWNDESK_KEY_PASSWORD`) and in one offline copy kept by the owner; it is never in the repository.
Losing it would mean phones cannot update the app in place, only reinstall and pair again. Running
the workflow from the Actions tab builds the same files as artifacts, with no release.

A real iPhone needs a team: README section 6.4 walks through it with a free Apple ID. Xcode 27 has
no Simulator app of its own; a simulated iPhone shows in DeviceHub, in `Xcode.app/Contents/Applications`.

Suite sizes, all passing on 2026-12-16: protocol 28, packages/swift 37, packages/terminal 9,
agent 73, controller 33, android 125, OwnDeskTouch 33, end to end 17 steps, android frames 17, the
Android device script 18 checks, on an emulator that day, and the iPhone's UI tests in the Simulator,
5 with 18 checks on the host, the clipboard and terminal stages included.

## 6. Things that cost time, so they should not cost it twice

**Never change the app's activation policy at runtime.** Switching between accessory and regular
leaves an existing Metal-backed video view drawing nothing: frames still decode and the renderer
still reports their size, so everything looks healthy while the picture is black. The policy is set
once at launch.

**Never close the window to hide it.** Closing destroys the scene's views and the replacement
window gets a dead video view, with the same symptom. Order it out and back in instead.

**Ad-hoc signatures change every build.** macOS ties Screen Recording and Accessibility to the
signature, so after reinstalling, the switch in System Settings can read as on while the new build
has nothing. The install script clears the stale entry with `tccutil reset`. A free local signing
identity would end this, but the owner chose no certificates.

**Declare the real network path.** The controller used to claim `lan` always, so the host seeded a
LAN bitrate on a relayed link and the encoder collapsed to a soft picture. Tailscale addresses are
private but may be relayed, so they count as cloud.

**A desktop is text.** Degradation preference is `maintainResolution`: an idle screen sends almost
nothing, which starves the bandwidth estimate, and under `balanced` the encoder answers by
shrinking the picture. Measured over the same relay, `balanced` settled at 960x540 and
`maintainResolution` at 1920x1080.

**Absolute pointer moves need a timestamp gate.** They travel on an unordered channel with no
retransmits, so on a relayed link a reordered pair snaps the cursor backwards. The host ignores a
move older than the newest applied. Relative moves need no gate, being additive.

**One offer at a time.** The reconnect loop used to issue a fresh ICE restart every half second; on
a link with a 600 ms round trip a second offer left before the first was answered, and the late
answer killed the session. An offer is outstanding for ten seconds and late answers are ignored.

**A custom header is not a title bar.** The window draws its content under a transparent title
bar, so the app's own header covers it and AppKit never sees those clicks: dragging the window and
double clicking to zoom both stop working. The header's background view now does both itself, and
SwiftUI decides what counts as empty space, because it routes a click down to that view only when
none of the header's own controls wants it. Two approaches that do not work: AppKit hit testing
cannot tell blank header space from a SwiftUI button, since SwiftUI answers with one hosting view
for the whole area; and making the background refuse clicks gives native dragging but puts the
double click out of reach.

**Synthetic clicks need a mouse move first.** A test that posts a click at a point the cursor is
not already at makes the window jump by that distance during a drag, which reads as a broken
gesture. The event also needs its click count set, and the traffic lights are only twelve points
wide, so an aim a pixel out looks like a dead button. Getting this wrong sent several hours after
imaginary bugs.

**Codec names are upper case on the wire.** The phone's first session request was dropped in
silence: the schema lists the codec enum as `H264`, the phone sent `h264`, and a payload that fails
validation is refused without a reply, which looks exactly like a Mac that is asleep. When a
message vanishes, check it against the schema before checking the network.

**A video view told to fill the screen will stretch.** The renderer sizes its surface to the frame
and lets the compositor scale it to the view, so a 16:9 desktop across a 20:9 phone came out
stretched, and the pointer landed a quarter of a screen from the finger. The view has to measure
itself to the frame's shape and let the black bars fall where they will. The mapping was proved by
tapping known points and reading the Mac's real cursor, not by looking.

**Check the phone's frames against the schemas.** `npm run android-frames` validates every data
channel frame the Android app can send, using the same validator the host uses. It caught four
frames the Mac would have dropped in silence: the wrong application name in `hello`, an invented
`prefer` value, and a missing `nonce` and `reason` on `ping` and `bye`.

**Relative pointer moves must accumulate, not re-read the cursor.** Adding each delta to wherever
the system says the cursor is loses most of a fast drag, because the window server has not applied
the previous move yet. Measured from a phone in trackpad mode, between a third and a half of the
distance vanished, and raising the speed made it worse rather than better. The host now adds each
delta to the position it last asked for, and resynchronises only after a pause long enough to mean
the user let go.

**The Dock icon follows the window, and the policy change costs the video.** The app is an
accessory while it lives in the menu bar, and a normal app while a window is open, so a Mac started
at login adds no Dock icon and an open window can take keyboard focus. Changing the activation
policy leaves an existing Metal-backed video view drawing nothing, so every change now posts a
notification and the video view is rebuilt with a fresh id. The close button is redirected to put
the window away rather than close it, because closing destroys the scene's views and SwiftUI's
replacement window comes back black. Quit really quits: the launch agent restarts the app only
after a crash, never after the owner chose Quit.

**State an H.264 level the picture actually fits in.** Android offers level 3.1, whose ceiling is
1280x720. A Mac that cannot meet the level in the offer does not complain: it quietly encodes VP8,
and the only symptoms are a picture costing ten to twenty times the bandwidth and arriving at a
third of the frame rate. Raising the offer to 4.2 fixed a 1080p Mac and still failed on a 1920x1200
one, because that resolution needs more macroblocks than 4.2 allows. The phone now asks its own
decoder what it supports and offers that, capped at 5.2: libwebrtc's parser knows no level above
5.2, and claiming 6.2 makes the Mac discard the H.264 line entirely and the session dies during
negotiation. Measured against a 1920x1200 desktop: VP8 at 3000 kbps became H.264 at 120 kbps, same
resolution, same thirty frames a second.

**Say which codec you want, or you will get VP8.** Neither side stated a preference, so the phone's
offer listed VP8 first, the Mac agreed, and a Mac with a hardware H.264 encoder spent its time
encoding VP8 in software: eight to seventeen frames a second, where H.264 gives full motion. The
phone now puts H.264 first in its offer, and the host names H.264 constrained baseline as its
preferred codec rather than accepting whatever the factory lists first. The phone's session panel is
what found this, which is the argument for showing real numbers instead of a spinner.

**A pairing code is decoded on the phone.** Scanning uses the camera's brightness plane and a
barcode reader compiled into the app: no Play Services, no upload, nothing kept. Typing that code
by hand is the worst part of pairing, and the Mac already draws it as a QR.

**A scanner needs resolution and focus, and CameraX gives neither by default.** The first build
looked alive — preview moving, frames arriving — and never read a code. Analysis frames default to
640x480, which is not enough pixels for a QR holding a public key hash and several addresses, and
nothing ever asked the camera to focus, so the picture stayed soft at the distance a phone is
naturally held from a screen. The first fix asked for 1920x1080 analysis frames, a focus on open
and on tap, and the reader's `TRY_HARDER` hint.

That was not the end of it, and on a Redmi K80 it still read nothing. Three more things, found by
pulling the phone's own preview over adb and feeding it to decoders on a Mac:

- *Refocusing kills focus.* It also re-triggered autofocus every thirty empty frames, a little over
  a second at full rate, so the lens was always searching. Continuous autofocus left alone settles.
- *A phone cannot focus on a code small enough to fill its frame.* The Mac's code is a few
  centimetres wide, and a main camera will not focus much closer than ten. A 2x zoom lets it be held
  15 to 25 cm away with the code still large.
- *A bright screen eats the black.* Metered on a dark window, the white of the code burns out and
  bleeds into the black modules until the finder patterns lose their 1:1:3:1:1 shape and zxing
  cannot even locate the code, although Apple's Vision could still read the same picture. The
  scanner now meters on the middle of the code at -2 EV, and each frame is also tried with its dark
  areas grown back by one to three pixels, which is what made a captured failing frame read.

The Mac helps from its side too: the code is drawn at 300 points on a white margin of about four
modules, the quiet zone a QR needs and `CIQRCodeGenerator` does not add.

**Probe every address at once.** A Mac advertises a local address and a tailnet address, and trying
them in turn means waiting out a timeout on the wrong network before the right one is attempted at
all, which reads as a phone that cannot connect from a cafe. Both halves now probe in parallel and
use the first that answers, remembering it for next time. The phone can also pin one by hand, which
is the answer when only Tailscale will reach a Mac.

**Copy the gestures people already know.** The phone's controls follow what Microsoft, Chrome
Remote Desktop, Splashtop and Jump Desktop settled on, including the one that looks odd until it is
explained: a drag with the button held has to be entered deliberately, because a plain finger drag has
to stay free to point at things. Until after 0.4.1 the only way in was tapping twice and holding, and
to someone who had not read about it the phone simply could not move a window. Holding still and then
moving drags now as well, and the right click a hold used to give waits for the finger to lift
without having moved. The logic lives in `Gestures`, away from Android's event
classes, because multi-touch cannot be synthesised over the debugging bridge and this is the only
way to test it at all.

**A stream that keeps sending is not a stream that is working.** ScreenCaptureKit stops on display
sleep, screen lock and display reconfiguration, and never restarts. The agent used to declare
`onStopped` and never assign it, so the failure was logged and dropped; meanwhile the static-screen
repeat timer went on re-sending the last frame for ever. The result was the worst kind of bug:
frames arriving at a healthy rate, bitrate low because identical frames encode to almost nothing,
WebRTC's own freeze counters at zero, input still working — and a frozen picture that never came
back, not even after unlocking. Now `CaptureSupervisor` retries until capture both starts and
delivers a frame, and `capture_state` tells the controller which it is.

**Two signals, never one, when deciding capture is dead.** A motionless desktop produces no
complete frames either, so silence alone would have the agent restarting its own capture every few
seconds on an idle Mac. Liveness is measured from sample buffers of *any* status — an idle stream
still delivers them — and silence only counts when the window server agrees the screen is locked or
the display is asleep. `CaptureRepeatPolicy` holds that rule and is unit tested from both sides.

**Restarting is not recovering.** At the lock screen ScreenCaptureKit opens a stream quite happily
and then produces nothing. Reporting that as recovery puts the frozen picture back with no
explanation, so the supervisor waits for an actual frame before saying `active`.

**A Mac that is locked must still let its owner in.** All of the above was about a session already
open. A *new* one called `start` directly, and any error there refused it with `host_error`. A locked
Mac whose display is off has no displays at all as far as ScreenCaptureKit is concerned, so a Mac that
was wide awake turned away every phone and every other Mac. A Mac mini was seen to switch its display
off two seconds after locking; with something holding the display on, such as AirPlay to another Mac,
it stays on and nothing goes wrong, which is why this came and went. Keeping the display awake did not
help, because that was asked for after capture had started, and it does not wake a display that is
already off. Now the display is woken first, and a start with nothing to capture hands over to the
same supervisor. Waking it is itself announced by macOS, in the middle of that start, so the
supervisor counts the start as its own: otherwise it would start a second capture underneath the first
and lose track of one of them.

Measured on macOS 27 with the display on: the lock screen is captured like anything else, at the full
frame rate. From a locked Mac with its display off, a phone had a running capture 0.4 s after it connected.

**A waking display stops capture two or three more times before it settles.** Found by running the
real thing: `pmset displaysleepnow` during a live session, then `caffeinate -u`. Capture came back,
delivered a frame, and ScreenCaptureKit stopped it again within a second with "Failed to find any
displays or windows to capture" while the display list churned — three pause/resume cycles in four
seconds, flickering the controller's banner. Two rules came out of that, and both are load-bearing:
a freshly started capture is given `settleAfterStartMs` before anything may call it dead, and an
outage is not announced to the controller until it has lasted `reportAfterMs`. Restarting through a
blip is right; narrating it is not.

**The phone had been throwing the control channel away.** `WebRTCClient`'s data channel observer
registered an `onMessage` with an empty body, so every message the Mac sent was discarded. That
made `capture_state` invisible, and it also meant a `display_info` sent mid-session never landed:
pointer mapping kept using the size learned at SESSION_ACCEPT, so a host display that changed size
would have put every touch in the wrong place. `DataChannel.parse` now decodes the three messages
the phone acts on and returns null for everything else, because a newer Mac is allowed to send
types this build has never heard of and dropping the session over that would be worse.

**Permission is not the same as capability.** Pairing records both directions, which is right for
two Macs and wrong for a phone: an Android controller runs no hosting half and has no address to
reach, so `weMayControl` on it produced a row under "Macs you can control" whose dot could never go
green. It read as a Mac that was offline. `Peer.canHost` now says what a device is able to do and
`isHostForUs` combines it with permission; the phone moves to the section for devices that drive
this Mac, where no reachability dot is drawn because there is nothing to reach. `hostKey` is gated
the same way, so a phone's key can never pass as a host's. Old records need no migration, because
the rule is computed rather than stored.

**A Mac hears its own advertisement.** Bonjour returns this Mac's own service, over loopback as
well as the LAN, so it listed itself under "Nearby, not paired" as though it were a stranger. The
discovery sink filters on its own device id.

**A stored address is a guess about the past.** The phone kept the addresses each Mac advertised at
pairing time, and a router that moves a lease makes them wrong: the MacBook paired at .50 answered
at .51, the mini paired at .55 answered at .52. With Tailscale off, nothing reachable was left in
the list, so a Mac sitting on the same Wi-Fi showed a grey dot and could only be reached by typing
an address by hand. The phone now browses `_owndesk._tcp` with `NsdManager` and matches the
`id` in the TXT record against its peer list, which is the Mac saying where it is now. The answer
goes to the front of `addresses`, capped at six, so the dot, the connect path and the address
dialog all get it at once — everything funnels through `Peer.candidates()`. Two details: NsdManager
resolves one service at a time and a second request while one is in flight is simply lost, so they
queue; and discovery is a convenience, never a requirement, because a network that forbids
multicast must still fall back to the stored list.

**A `lateinit` that nothing assigns is a crash waiting for the gesture that reads it.** `holdMark`,
the circle shown while a drag holds the mouse button down, was declared and never created: three
reads, no assignment, and the compiler is happy because that is what `lateinit` promises. Every
tap-twice-and-hold — the gesture for selecting text and dragging windows — killed the app, and
because `buttonDown` is sent just before the read, it did so with the Mac's left button held. Two
of these sat in the phone's dropbox from 2026-09-10 and nobody had looked. Worth an occasional
`adb shell dumpsys dropbox --print` and a sweep of `~/Library/Logs/DiagnosticReports`: the devices
keep a record of every crash, whether or not anyone was watching when it happened.

**Verify this one by watching frames, not the connection.** The proof that the fix works is the
frame rate going to **0** for the length of the outage. Before the fix it stayed at ~30 fps on a
frozen picture, because the repeat timer kept feeding the encoder the same frame — which is exactly
why nothing downstream noticed.

**The press and the drag travel on different channels.** A press is on the reliable channel and the
moves after it on the lossy one, so nothing orders them. A move that overtakes its press takes the
pointer off the title bar before the button goes down, and the drag takes hold of whatever is there
instead. Both phones hold the moves back for 40 ms after the press, and send the last one before the
release, so that a window lands where the finger did.

**`ScaleGestureDetector` has a drag of its own.** Android's pinch detector also treats a double tap
followed by a drag as a one-finger zoom, switched on by default, so tapping twice and dragging
magnified the phone's picture while it dragged on the Mac. `isQuickScaleEnabled = false`.

**Autoresizing a transformed view shrinks it for good.** The iPhone magnifies by setting the video
view's transform, and let autoresizing fit the view to the screen. Autoresizing works on the frame,
which is the size *after* the transform, so turning the phone while magnified wrote a wrong size into
the bounds, and the picture stayed small after zooming out. The layout code sets the bounds and the
centre itself now.

**A display switch is only true once a frame of it exists.** The host answers `select_display` from the
first captured frame of the new display, not from the request, so the controllers never map a tap onto
a picture they are not showing yet. Absolute moves carry the display they were aimed at, and the host
drops one aimed at the display just left.

**The Macs offered too low an H.264 level as well.** The Android app's level bug turned out to be
the Mac controller's too: libwebrtc offers level 3.1 on macOS, which stops at 1280x720, so a
1920x1080 or 1920x1200 desktop reached a Mac controller, and the iPhone app on the same core, as
VP8 encoded in software. It stayed hidden because every headless test streamed the 1280x720
synthetic screen, which fits 3.1. `--synthetic-size` now sets the pattern to a real display's size,
and a controller test streams 1920x1080 and 1920x1200 and requires H.264. `SdpPreference` in the
controller core raises the offered level to 5.2, as the Android app does, and puts H.264 first.

**A pairing window outlives nothing.** The Simulator test first opened the host's pairing window and
then ran every UI test, and the home screen tests alone took about as long as the window's 120
seconds, so the code had expired before the session test used it. The app checks the expiry before
it connects, so the host saw nothing at all, which looks exactly like an unreachable host. The
script now builds and boots first, runs the other tests, and opens the window just before the one
that needs it.

**The Team ID is not in the certificate's name.** `security find-identity` shows
`Apple Development: Name (XXXXXXXXXX)`, and the ten characters there look like a team ID but
identify the person. The Team ID is the certificate's `OU`, which is what the README tells
people to read.

**Measure, do not squint.** Stream statistics (`app stats`) and a pixel-brightness check on
screenshots settled several questions that eyes could not.

**NIOSSH takes "no offer" as "wait".** Answering its authentication callback with nil does not fail
the login, it parks the connection until the server's login grace runs out, which reads as a hang.
When every method has been tried, fail the promise. Two smaller ones from the same package: a
promise left unfulfilled traps a debug build the moment it is released, so a handler that may
never be added still has to be settled; and OpenSSH 10's `PerSourcePenalties` starts resetting a
client that probes it repeatedly in quick succession, which a test suite does, so the private
`sshd` the tests start turns that off.

**A child `sshd` that inherits the test runner's pipes hangs `swift test`.** The tests start the
Mac's own `sshd` as the user on a spare port; started with the test process's stdout and stderr, it
kept them open after the tests had finished and the runner waited on them for ever. It gets pipes
of its own.

**Android forbids the network on the main thread, and JSch's channel flush is the network.** A key
press arrives on the main thread; writing it straight to the SSH channel threw
`NetworkOnMainThreadException` inside JSch, the wrapper caught it as any write failure and closed
the session, and the phone said the connection had closed on the first key typed. Every write,
resize and close now goes through one writer thread, in order.

**The host key question must read the key this connection saw.** The first build made a fresh
repository object when the SSH library asked "trust it?", found no verdict there, and refused in
silence. The activity keeps the repository it handed to the connection and reads the verdict from
that one.

**Remote Login cannot read Documents until told.** A shell over SSH on a Mac gets
`Operation not permitted` for Documents, Desktop and Downloads, and so does `git status` in a
project there. It is macOS's privacy protection, not the terminal: "Allow full disk access for
remote users", behind the ⓘ next to Remote Login, is the switch, and it is per Mac.

**A terminal window is not the main window.** The app puts its main window away rather than
closing it, redirects the close button to do that, and reopens whichever window it finds first.
Every one of those loops used to run over all windows, which would have hidden a terminal with its
shell still running and no way back. They now run over the main windows only, ⌘W closes a terminal
for good, and ⌘K, which connects and disconnects the screen, is ignored while a terminal is in
front.

**An old address can be the other Mac.** A router that moves its leases handed one Mac's old
address to the other, and both answer on port 22, so the terminal reached the wrong Mac. The pinned
key refused it, but the first build then gave up, and with nothing pinned yet it would have asked
the person to trust the other Mac's key under this one's name. Every app now puts the Mac's live
Bonjour address first, probes all of them at once and tries them one by one in that order
(`Endpoints.reachable`, `reachableInOrder` on Android), and passes over an address whose key is not
the pinned one; "the key has changed" is said only when no address has the right key. Away from
Wi-Fi the phone skips the lookup and tries the tailnet addresses first, which took a terminal over
mobile data from seven seconds to one.

**JSch refuses a changed host key without asking.** With `StrictHostKeyChecking=ask` it never calls
the prompt for a changed key, it ends the connection, so the phone said "not trusted". The shell
now reports a changed key as its own error, with the fingerprint it saw.

**⌘W was bound to nothing.** SwiftUI silently dropped the Close Window command's shortcut, because
the system's own Window > Close claims ⌘W, and that one carried none either. A local key monitor in
the app delegate now closes a terminal or puts the main window away, and steps aside while the
pointer is over the remote screen, where every key belongs to the other Mac. A related one: when an
`NSAlert` sheet closes, its window does not become key again by itself, so typing and ⌘W went
nowhere until a click. The sheet handlers make it key.

**Sideways, the keyboard leaves a phone terminal two rows.** In landscape the header and the status
bar now make way, which gives seven.

**A blinking caret keeps an iPhone app from ever going idle.** XCUITest waits for the app to idle
before every step, up to a minute, and SwiftTerm's blinking cursor animates for ever, so the
terminal's UI test took seven and a half minutes and looked hung. The iPhone terminal now starts
with a steady cursor, which a shell can still change; the test takes twenty-three seconds.

**An AsyncStream has one reader.** A test that iterated the host's event stream alongside the
harness's own reader took the pairing requests away from the reader that approves them, and every
pairing timed out. Tests answer from the harness's record of events instead. A related one: the
pairing client checks one host at a time through a shared slot, so tests that pair must not run in
parallel suites; the terminal key tests live in the serialized end-to-end suite.

**A Mac paired without Tailscale was unreachable away from home.** A device knew only the addresses
a Mac had at pairing, plus where Bonjour heard it on the same network; a MacBook paired while its
Tailscale was off had given none, so from mobile data nothing reached it until its tailnet address
was pinned by hand. Adding the addresses to a signed message would have broken older Android
builds, which reject unknown fields, so the Mac instead lists its overlay addresses in a `via` entry
of its Bonjour record, which older apps ignore, and devices at home append them to that Mac's
known addresses. Only overlay addresses are taken, and on Android they are the last to go when the
list hits its cap of six. Seen working: the phone, its MacBook record stripped of tailnet
addresses, learned both back within seconds of opening the app at home.

**Clipboard sync needed one larger message, and one switch.** Clipboard text rides the control
channel as one `clipboard` message of up to 32768 code points, the only data channel message
allowed past 4 KB (160 KB); every decoder, and the Android WebRTC layer's send check, had the 4 KB
limit built in before it knew the type. A device's copies reach the Mac on the device's own say-so,
since it could type the same text, but the Mac's clipboard goes out only to devices it was told to
share with, because whatever anyone copies there, passwords included, would otherwise leave the
Mac unasked. Each side notes the clipboard counter of text it was just given, so nothing echoes.
The phones read the clipboard only when OwnDesk comes back to the front, which is all Android and
iOS allow. Tests never touch a real clipboard: the in-process host takes a memory clipboard, and the
headless agent with `--print-input` a printed one that starts with a known line.

**JSch on Android has no ed25519 host keys.** It offers ECDSA and RSA only, so an SSH server with
nothing but an ed25519 host key turns the phone away with "no matching host key type". Every Mac
has ECDSA and RSA host keys as well, so it never shows on a real Mac; it did show on a test server
that had only ed25519, which is why the Android test's server carries an ECDSA key too.

**A test that types must know where the keys go.** The first run of the Android test typed its
command after the terminal had failed to open; the phone was back on its home screen, Enter opened
the first Mac in its list, a real one, and the next line went to that Mac's screen session. The
script now types only while OwnDesk's terminal is in front, taps only once the session is with its
own test host, refuses to run without the test host's fingerprint (an empty prefix matches every
paired Mac), and stops otherwise.

**Drive the phone from the computer, and read the phone's own log.** The terminal was tested on
the real phone from a Mac: a debug intent opens a terminal on a named Mac, `uiautomator dump` finds
the Trust button's position for `input tap`, `input text` types (`%s` for a space, one argument),
`exec-out screencap` shows the result, and `logcat -s 'OwnDesk:*'` says why something ended. The
main-thread bug above was invisible from the screen and obvious in the log.

## 7. Where it runs today

The author's own setup: a Mac mini and a MacBook, each running only `~/Applications/OwnDesk.app`
under its LaunchAgent with hosting on, each holding the other in both directions, and an Android
phone running the debug build as a controller, reaching both Macs on the LAN and over the tailnet.

Both Macs kept their identities through the move from the split apps and through the rename from
PRC, so neither needed pairing again. The phone pairs once more after the rename, because its new
application id gives it a new Keystore key.

The iPhone app has run in the Simulator on this MacBook, against the headless agent with a
1920x1080 synthetic screen: it paired as an iPhone, connected directly on the LAN, received H.264,
and each gesture the test drives arrived at the host as the right event: tap, two-finger tap,
hold, hold and then drag, pinch (which sends nothing), a trackpad drag, typing, and the key bar's
Escape and ⌘C. A two-finger scroll and a tap-then-drag cannot be synthesised there, so only the unit
tests cover those. It has not yet run on an iPhone.

Choosing between displays was tested on 2026-12-16 against generated ones (`--synthetic-displays 2`), by
the Mac controller core's tests and by both phone apps. The scripts cannot cover what
ScreenCaptureKit does when the displays are real. The drag and the key bar were tested the same day,
on an Android emulator and in the iPhone Simulator.

Both Macs were reinstalled from this version on 2026-09-26, so they accept an iPhone's pairing and
receive full-size desktops from each other as H.264; as after every reinstall, Screen Recording and
Accessibility had to be granted again. An older `OwnDesk.app` ignores an iPhone's request to pair
without a word.

On 2026-09-28 both Macs were reinstalled again, this time with the terminal, and the phone got the
same build. Each Mac has opened a shell on the other through the app, with their Secure Enclave
keys in each other's `authorized_keys` and each other's host keys pinned; the phone has opened one
on the Mac mini, run `top`, and sent Ctrl-C from its key bar. Screen Recording and Accessibility had
to be granted again, as after every reinstall.

On 2026-09-30 the phone asked the MacBook for terminal access, someone there clicked Allow, and the
phone's terminal opened with no password and no host key question; asked of the Mac mini, which
already had the key, the answer came back at once with its host keys. With Wi-Fi off, over mobile
data and Tailscale, the phone opened terminals on both Macs in about two seconds, once the MacBook,
paired while its Tailscale was off, had its tailnet address pinned by hand. The two Macs asked each
other the same way.

On 2026-10-02 clipboard sync was tried on every controller: between the two Macs in the app, both
ways with nothing echoed back; on the phone against the real agent, both ways; and in the iPhone
Simulator, where the paste question iOS asks had to be answered and a clipboard sent before the
host heard sync was on was found being dropped, now fixed by sending them in order. The phone's
terminal selected, copied and pasted text on a real shell the same day.

Measured: LAN 1920x1080 at 52 to 58 fps with 8 to 12 ms round trip. Over Tailscale, when it cannot
connect the two directly, it relays and the round trip becomes several hundred milliseconds at
under a megabit; the picture stays sharp and the frame rate gives way. `tailscale netcheck` shows
why a direct path is unavailable: on this network the home router offers no port mapping.

## 8. Not built

- The rendezvous server and TURN. Deferred in favour of Tailscale; the protocol still describes
  them.
- Audio from host to controller. Possible, but this WebRTC build can only take audio from a real
  input device on macOS, so it means carrying encoded audio on a data channel of our own.
- File transfer, two displays side by side in one session, local cursor rendering. Clipboard sync is text only.
- Waking a sleeping host. The Mac mini has `womp 1` on AC power, so a magic packet on the LAN would
  work; from outside the LAN it cannot, because a magic packet does not route over a tailnet.
- Cancelling an attempt while it is connecting, on either controller.
- The iPhone app has not run on an iPhone yet, only in the Simulator. A hardware keyboard key held
  down reaches the Mac once, not repeated, since iOS sends no repeat events for it. While the app is
  in the background iOS suspends it, so a session there survives only if the app comes back within
  the reconnect window.
- The Android terminal has no mouse reporting. The iPhone's terminal has run only in the Simulator.
- The Android phone ignores `pong`, so it has no round trip time of its own from the control channel (the
  info panel takes one from `getStats` instead), there is no ping keepalive from it, and it does
  not reconnect by itself when the network changes. It does now read `display_info`,
  `capture_state` and `bye`.

## 9. Conventions

Ask before committing. Keep `packages/protocol` as the source of truth and regenerate after
changing a schema or the key table. For local smoke runs use `--file-identity`, a temporary
`--data-dir`, and `--synthetic-screen`, so nothing prompts and nothing lands in the real
Application Support folder. For work across both Macs, copy the tree to the other machine and keep
its data outside the copied folder, since a sync with delete would erase it.
