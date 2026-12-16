import CoreGraphics
import CoreVideo
import Foundation
import OwnDeskProtocol
import Testing
@testable import OwnDeskAgentCore

@Suite("Display list")
struct DisplayListTests {
    private func found(_ id: UInt32, _ name: String, x: CGFloat, y: CGFloat = 0, scale: CGFloat = 2) -> DisplayList.Found {
        DisplayList.Found(id: id, name: name, bounds: CGRect(x: x, y: y, width: 1920, height: 1080), scale: scale)
    }

    /// The system lists displays in an order of its own. A menu that runs the way the desk does can
    /// be read without trying each one.
    @Test func displaysAreListedAsTheyStandOnTheDesk() {
        let list = DisplayList.choices(from: [found(1, "Built-in", x: 0), found(3, "Right", x: 1920, scale: 1),
                                              found(2, "Left", x: -1920), found(4, "Above", x: 0, y: -1080)], main: 1)
        #expect(list.map(\.name) == ["Left", "Above", "Built-in", "Right"])
        #expect(list.map(\.isMain) == [false, false, true, false])
        #expect(list.map(\.id) == ["2", "4", "1", "3"])
        #expect(list[0].widthPx == 3840 && list[3].widthPx == 1920, "pixels, not points")
    }

    @Test func twoMonitorsOfOneModelCanBeToldApart() {
        let list = DisplayList.choices(from: [found(1, "DELL U2720Q", x: 0), found(2, "DELL U2720Q", x: 1920), found(3, "", x: 3840)], main: 1)
        #expect(list.map(\.name) == ["DELL U2720Q", "DELL U2720Q 2", "Display"])
    }

    @Test func namesAndCountsStayWithinWhatAMessageMayHold() throws {
        let long = String(repeating: "屏", count: 60)
        let list = DisplayList.choices(from: (1...40).map { found($0, long, x: CGFloat($0) * 1920) }, main: 1)
        #expect(list.count == Limits.maxDisplays)
        #expect(Set(list.map(\.name)).count == list.count)
        #expect(list.allSatisfy { $0.name.unicodeScalars.count <= Limits.displayNameMaxCodePoints })
        let data = try DataChannelCodec.encode(.displayList(list, active: "1"), ts: nowMs())
        #expect(try DataChannelCodec.decode(data).message == .displayList(list, active: "1"))
    }

    @Test func theChosenDisplayIsShownWheneverItIsThere() {
        #expect(DisplayList.pick(wanted: nil, main: 1, available: [2, 1]) == 1)
        #expect(DisplayList.pick(wanted: 2, main: 1, available: [1, 2]) == 2)
        #expect(DisplayList.pick(wanted: 2, main: 1, available: [1]) == 1, "unplugged: a picture, not an error")
        #expect(DisplayList.pick(wanted: 2, main: 1, available: [3]) == 3)
        #expect(DisplayList.pick(wanted: 2, main: 1, available: []) == nil)
    }
}

@Suite("Synthetic displays")
struct SyntheticDisplayTests {
    @Test func eachCanBeShownInTurn() async throws {
        let widths = LockedValue<[Int]>([])
        let source = SyntheticFrameSource(frameHandler: { buffer, _ in widths.set(widths.get() + [CVPixelBufferGetWidth(buffer)]) }, displays: 2)
        #expect(source.displays.map(\.id) == ["0", "1"])
        #expect(try await source.start(maxLongEdge: 1920, fps: 30).info.display_id == "0")
        try await waitUntil("a frame of the first") { widths.get().last == 1280 }

        source.want(displayId: "1")
        #expect(source.isOutOfDate)
        let second = try await source.restart()
        #expect(second.info.display_id == "1")
        #expect(second.info.width_px == 960)
        #expect(!source.isOutOfDate)
        try await waitUntil("a frame of the second") { widths.get().last == 960 }

        source.want(displayId: "5")
        #expect(!source.isOutOfDate, "there is no such display")
        await source.stop()
    }
}
