/// How many preview pictures a phone makes, and how large. The table is in the protocol; the recorder always comes first.
public struct PreviewLimits: Equatable, Sendable {
    public let fps: Int, width: Int, limited: String?
    public init(_ fps: Int, _ width: Int, _ limited: String? = nil) { self.fps = fps; self.width = width; self.limited = limited }

    public static func of(mode: String, quality: String, dimmed: Bool, heat: String, struggling: Bool, slow: Bool) -> PreviewLimits {
        let want: PreviewLimits
        switch (mode, quality) {
        case ("off", _): return .init(0, 480)
        case ("live", "saver"): want = .init(15, 960)
        case ("live", _), ("focus", "smooth"): want = .init(30, 1280)
        case ("focus", "saver"): want = .init(12, 640)
        case ("focus", _), (_, "smooth"): want = .init(30, 960)
        case (_, "saver"): want = .init(5, 480)
        default: want = .init(15, 640)
        }
        func atMost(_ fps: Int, _ width: Int, _ why: String) -> PreviewLimits { want.fps <= fps && want.width <= width ? want : .init(min(want.fps, fps), min(want.width, width), why) }
        if heat == "critical" { return atMost(2, 480, "The phone is overheating") }
        if struggling { return atMost(5, 480, "Frames were dropped a moment ago") }
        if heat == "serious" { return atMost(8, 480, "The phone is hot") }
        if slow { return atMost(15, 480, "The Wi-Fi is slow") }
        if dimmed, mode == "grid", quality == "auto" { return atMost(8, 640, "The phone saves power while its screen is dimmed") }
        return want
    }
}
