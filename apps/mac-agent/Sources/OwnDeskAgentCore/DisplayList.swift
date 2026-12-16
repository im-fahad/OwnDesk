import AppKit
import CoreGraphics
import Foundation
import OwnDeskProtocol

/// The displays a controller can choose between, and which one to capture.
///
/// Kept apart from `ScreenCapturer` so the rules can be tested on a Mac with one display, which is
/// most of them.
public enum DisplayList {
    /// What the system says about one display, before it is put into words for a controller.
    public struct Found: Sendable, Equatable {
        public var id: CGDirectDisplayID
        public var name: String
        /// Global points, top-left origin.
        public var bounds: CGRect
        public var scale: CGFloat

        public init(id: CGDirectDisplayID, name: String, bounds: CGRect, scale: CGFloat) {
            self.id = id; self.name = name; self.bounds = bounds; self.scale = scale
        }
    }

    /// The displays attached now. A mirror shows what another display shows, so only the one it
    /// copies is listed.
    public static func attached() -> [Found] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        let screens = NSScreen.screens
        return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.map { id in
            let screen = screens.first { ScreenCapturer.displayID(of: $0) == id }
            return Found(id: id, name: screen?.localizedName ?? "", bounds: CGDisplayBounds(id), scale: screen?.backingScaleFactor ?? 1)
        }
    }

    /// As a controller is told of them: in the order they stand on the desk, left to right and then
    /// top to bottom, each with a name of its own short enough for the message.
    public static func choices(from found: [Found], main: CGDirectDisplayID) -> [DisplayChoice] {
        let ordered = found.sorted { ($0.bounds.minX, $0.bounds.minY, $0.id) < ($1.bounds.minX, $1.bounds.minY, $1.id) }
            .prefix(Limits.maxDisplays)
        var taken: Set<String> = []
        return ordered.map { d in
            let pixels = CGSize(width: d.bounds.width * d.scale, height: d.bounds.height * d.scale)
            return DisplayChoice(id: String(d.id), name: distinct(d.name, &taken), widthPx: Int(pixels.width),
                                 heightPx: Int(pixels.height), isMain: d.id == main)
        }
    }

    /// Two monitors of one model have one name between them, so the second becomes "name 2".
    private static func distinct(_ name: String, _ taken: inout Set<String>) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var n = 1
        while true {
            let suffix = n == 1 ? "" : " \(n)"
            let candidate = cut(base.isEmpty ? "Display" : base, to: Limits.displayNameMaxCodePoints - suffix.count) + suffix
            if taken.insert(candidate).inserted { return candidate }
            n += 1
        }
    }

    private static func cut(_ s: String, to count: Int) -> String {
        s.unicodeScalars.count <= count ? s : String(String.UnicodeScalarView(s.unicodeScalars.prefix(count)))
    }

    /// The display to capture. The one asked for, for as long as it is attached; the main one while
    /// it is not, so unplugging a monitor leaves a picture rather than an error.
    public static func pick(wanted: CGDirectDisplayID?, main: CGDirectDisplayID, available: [CGDirectDisplayID]) -> CGDirectDisplayID? {
        if let wanted, available.contains(wanted) { return wanted }
        return available.contains(main) ? main : available.first
    }
}
