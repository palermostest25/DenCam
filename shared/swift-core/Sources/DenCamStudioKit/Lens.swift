import DenCamCore
import Foundation

/// A zoom button such as 0.5× or 1×: the lens and the zoom that show it.
public struct ZoomStop: Equatable, Sendable, Identifiable {
    public let shown: Double, lensId: String, zoom: Double, selected: Bool
    /// Needs another lens, which a phone changes only while it is not recording.
    public let otherLens: Bool
    public var id: Double { shown }
    public var label: String { Self.text(shown) }
    public static func text(_ v: Double) -> String { (abs(v - v.rounded()) < 0.05 ? String(Int(v.rounded())) : String(format: "%.1f", v)) + "×" }
}

/// Size of the recorded files compared with the standard for a format.
public enum VideoQuality: Double, CaseIterable, Sendable {
    case small = 0.6, standard = 1, high = 1.6, best = 2.5
    public var label: String { switch self { case .small: "Smaller files"; case .standard: "Standard"; case .high: "High"; case .best: "Best" } }
    public static func of(_ f: VideoFormat) -> VideoQuality {
        let r = Double(f.bitrate) / Double(max(1, VideoFormat.bitrate(width: f.width, height: f.height, fps: f.fps, codec: f.codec)))
        return allCases.min { abs($0.rawValue - r) < abs($1.rawValue - r) }!
    }
    public func applied(to f: VideoFormat) -> VideoFormat {
        var f = f
        f.bitrate = min(120_000_000, Int(Double(VideoFormat.bitrate(width: f.width, height: f.height, fps: f.fps, codec: f.codec)) * rawValue))
        return f
    }
}

extension Camera {
    public var lens: JSON { capabilities?["lenses"].array.first { $0["id"].string == state?["lensId"].string } ?? .null }
    /// Zoom 1 of the lens in use compared with the main camera.
    public var lensFactor: Double { lens["factor"].double ?? 1 }

    public var zoomStops: [ZoomStop] {
        let active = lens, all = capabilities?["lenses"].array ?? [], zoom = state?["zoom"].double ?? 1, busy = busy
        guard active["id"].string != nil else { return [] }
        let near = all.filter { $0["facing"].string == active["facing"].string }
        func factor(_ l: JSON) -> Double { l["factor"].double ?? 1 }
        func zoomFor(_ l: JSON, _ v: Double) -> Double? {
            let z = v / factor(l), low = l["minZoom"].double ?? 1, high = l["maxZoom"].double ?? 1
            return z >= low * 0.96 && z <= high * 1.02 ? min(max(z, low), high) : nil
        }
        func round(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        let widest = near.map { factor($0) * ($0["minZoom"].double ?? 1) }.min() ?? 1
        let values = Set(near.map { round(factor($0)) } + [round(widest), 1, 2]).filter { $0 >= round(widest) }.sorted()
        return values.prefix(6).compactMap { v in
            let own = zoomFor(active, v), optical = near.first { $0["combined"].bool != true && abs(factor($0) - v) < 0.05 }
            // Otherwise the lens that has to magnify least.
            let other = near.filter { zoomFor($0, v) != nil }.max { factor($0) < factor($1) }
            let target: JSON
            if own != nil, active["combined"].bool == true || busy || optical == nil { target = active } else if let l = optical ?? other { target = l } else { return nil }
            guard let id = target["id"].string, let z = zoomFor(target, v) else { return nil }
            return ZoomStop(shown: v, lensId: id, zoom: z, selected: abs(zoom * factor(active) - v) < 0.05, otherLens: id != active["id"].string)
        }
    }
}
