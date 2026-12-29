#if canImport(Darwin)
import Foundation

/// Reads the public release list. Nothing is downloaded or changed here.
public struct Release: Sendable, Equatable {
    public struct Asset: Sendable, Equatable { public let name: String, url: URL }
    public static let page = URL(string: "https://github.com/palermostest25/DenCam/releases/latest")!
    public let version: String, assets: [Asset]

    public init?(_ j: JSON) {
        guard let tag = j["tag_name"].string, tag.hasPrefix("v") else { return nil }
        version = String(tag.dropFirst())
        assets = j["assets"].array.compactMap { a in
            guard let n = a["name"].string, let u = a["browser_download_url"].string.flatMap(URL.init), u.scheme == "https", u.host == "github.com" else { return nil }
            return Asset(name: n, url: u)
        }
    }

    public func isNewer(than current: String) -> Bool { version.compare(current, options: .numeric) == .orderedDescending }

    public static func latest() async -> Release? {
        var r = URLRequest(url: URL(string: "https://api.github.com/repos/palermostest25/DenCam/releases/latest")!, timeoutInterval: 8)
        r.setValue("DenCam", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: r) else { return nil } // offline is normal at a gig
        return JSON.parse(d).flatMap(Release.init)
    }

    /// The published SHA-256 of one file, from a `sha256sum` list.
    public static func checksum(of name: String, in list: String) -> String? {
        for line in list.split(whereSeparator: \.isNewline) {
            let p = line.split(separator: " ", maxSplits: 1).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " *")) }
            if p.count == 2, p[1] == name || p[1].hasSuffix("/" + name), DenCam.isHex(p[0].lowercased(), 64) { return p[0].lowercased() }
        }
        return nil
    }
}
#endif
