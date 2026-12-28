import Foundation

/// Durations and sizes as both apps show them.
public enum Readable {
    public static func clock(_ ms: Double) -> String { let s = Int(max(0, ms) / 1000); return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60) }
    public static func size(_ b: Double) -> String { b >= 1e12 ? String(format: "%.1f TB", b / 1e12) : b >= 1e9 ? String(format: "%.1f GB", b / 1e9) : String(format: "%.0f MB", b / 1e6) }
    public static func minutes(_ m: Int64) -> String { m > 120 ? "\(m / 60) h" : "\(m) min" }
}
