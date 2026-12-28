import Foundation
import Observation

public enum Severity: Int, Comparable, Codable, Sendable {
    case info, warning, critical
    public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
}

public struct Condition: Sendable {
    public let key: String, source: String, severity: Severity, message: String
    public init(_ key: String, _ source: String, _ severity: Severity, _ message: String) { self.key = key; self.source = source; self.severity = severity; self.message = message }
}

public struct StudioAlert: Identifiable, Sendable {
    public let key: String, source: String, since: Date
    public fileprivate(set) var severity: Severity, message: String, acknowledged = false
    fileprivate var notifiedAt: Int64
    public var id: String { key }
}

/// Turns per-tick conditions into alerts: raised once, updated in place, repeated only when they get worse or stay
/// critical and unacknowledged, and removed when the condition ends.
@MainActor @Observable public final class AlertBoard {
    private var board: [String: StudioAlert] = [:]
    @ObservationIgnored public var repeatMs: Int64 = 120_000
    @ObservationIgnored public var notify: ((StudioAlert) -> Void)?
    nonisolated public init() {}

    public var active: [StudioAlert] { board.values.sorted { ($1.severity, $0.since, $0.key) < ($0.severity, $1.since, $1.key) } }
    public func has(_ key: String) -> Bool { board[key] != nil }
    public func acknowledge(_ key: String) { board[key]?.acknowledged = true }

    public func update(_ conditions: [Condition], now: Int64) {
        let keys = Set(conditions.map(\.key))
        for gone in board.keys where !keys.contains(gone) { board[gone] = nil }
        for c in conditions {
            guard var a = board[c.key] else {
                let a = StudioAlert(key: c.key, source: c.source, since: Date(), severity: c.severity, message: c.message, notifiedAt: now)
                board[c.key] = a
                if c.severity > .info { notify?(a) }
                continue
            }
            let worse = c.severity > a.severity
            if a.severity == c.severity, a.message == c.message, !(a.severity == .critical && !a.acknowledged && now - a.notifiedAt >= repeatMs) { continue }
            a.severity = c.severity
            a.message = c.message
            if worse { a.acknowledged = false }
            let again = worse || (a.severity == .critical && !a.acknowledged && now - a.notifiedAt >= repeatMs)
            if again { a.notifiedAt = now }
            board[c.key] = a
            if again { notify?(a) }
        }
    }
}
