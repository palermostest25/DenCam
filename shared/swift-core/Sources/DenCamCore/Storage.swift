import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public enum Storage {
    /// SHA-256 over data that arrives in parts.
    public struct Hasher {
        private var h = SHA256()
        public init() {}
        public mutating func update(_ d: Data) { h.update(data: d) }
        public func hex() -> String { h.finalize().hex }
    }

    public static func hash(_ url: URL) throws -> String {
        let f = try FileHandle(forReadingFrom: url)
        defer { try? f.close() }
        var h = SHA256()
        while true {
            let more: Bool = try pool {
                guard let d = try f.read(upToCount: 1 << 20), !d.isEmpty else { return false }
                h.update(data: d)
                return true
            }
            if !more { break }
        }
        return h.finalize().hex
    }

    static func pool<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    public static func size(_ url: URL) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0 }
    public static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        try e.encode(value).write(to: url, options: .atomic)
    }

    /// A damaged file is set aside, not overwritten.
    public static func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        if let v = try? d.decode(type, from: data) { return v }
        let aside = url.appendingPathExtension("damaged")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: url, to: aside)
        return nil
    }

    /// Appends and forces the bytes to storage before returning.
    public static func append(_ data: Data, to url: URL) throws {
        if !exists(url) { guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) } }
        let f = try FileHandle(forWritingTo: url)
        defer { try? f.close() }
        try f.seekToEnd()
        try f.write(contentsOf: data)
        try f.synchronize()
    }
}

/// A playable file has non-empty moov and mdat boxes and its boxes fill the file exactly.
/// A small text log on disk, so the reason for a crash or a lost take survives it. Rotates at 2 MB.
public enum LogFile {
    public static func append(_ line: String, to file: URL) {
        let fm = FileManager.default, old = file.deletingPathExtension().appendingPathExtension("old.log")
        if Storage.size(file) > 2_000_000 { try? fm.removeItem(at: old); try? fm.moveItem(at: file, to: old) }
        if !Storage.exists(file) { try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true); fm.createFile(atPath: file.path, contents: nil) }
        guard let f = try? FileHandle(forWritingTo: file) else { return }
        _ = try? f.seekToEnd()
        try? f.write(contentsOf: Data("\(Date().ISO8601Format()) \(line)\n".utf8))
        try? f.close()
    }
    public static func tail(_ file: URL, _ count: Int) -> [String] {
        guard let f = try? FileHandle(forReadingFrom: file), let end = try? f.seekToEnd() else { return [] }
        try? f.seek(toOffset: end > 60_000 ? end - 60_000 : 0)
        return String(decoding: (try? f.readToEnd()) ?? Data(), as: UTF8.self).split(separator: "\n").suffix(count).map(String.init)
    }
}

public enum MP4 {
    public static func isComplete(_ url: URL) -> Bool {
        guard let f = try? FileHandle(forReadingFrom: url), let length = try? f.seekToEnd() else { return false }
        defer { try? f.close() }
        var at: UInt64 = 0
        var moov = false, mdat = false
        while at < length {
            guard length - at >= 8, (try? f.seek(toOffset: at)) != nil, let raw = try? f.read(upToCount: 16), raw.count >= 8 else { return false }
            let b = [UInt8](raw)
            var size = b[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }, header: UInt64 = 8
            let type = String(decoding: b[4..<8], as: UTF8.self)
            if size == 1 {
                guard b.count == 16 else { return false }
                size = b[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                header = 16
            }
            guard size >= header, size <= length - at else { return false }
            if type == "moov" { moov = size > header }
            if type == "mdat" { mdat = mdat || size > header }
            at += size
        }
        return moov && mdat
    }
}

public struct Clip: Codable, Equatable, Sendable, Identifiable {
    public var clipId: String, seq: Int, file: String, bytes: Int64, sha256: String
    public var startPtsUs: Int64, startMonoMs: Int64, durationMs: Int64
    public var width: Int, height: Int, fps: Int, codec: String, rotation: Int
    public var frames: Int64, gapBeforeUs: Int64, audioCodec: String?, recovered: Bool, dynamicRange: String?
    public var id: String { clipId }

    public init(clipId: String = UUID().uuidString.lowercased(), seq: Int, bytes: Int64 = 0, sha256: String = "", startPtsUs: Int64, startMonoMs: Int64, durationMs: Int64,
                width: Int, height: Int, fps: Int, codec: String, rotation: Int, frames: Int64, gapBeforeUs: Int64, audioCodec: String?, recovered: Bool = false, dynamicRange: String? = nil) {
        self.clipId = clipId; self.seq = seq; file = Clip.name(seq); self.bytes = bytes; self.sha256 = sha256
        self.startPtsUs = startPtsUs; self.startMonoMs = startMonoMs; self.durationMs = durationMs
        self.width = width; self.height = height; self.fps = fps; self.codec = codec; self.rotation = rotation
        self.frames = frames; self.gapBeforeUs = gapBeforeUs; self.audioCodec = audioCodec; self.recovered = recovered; self.dynamicRange = dynamicRange == "sdr" ? nil : dynamicRange
    }

    public static func name(_ seq: Int, _ ext: String = "mp4") -> String { String(format: "%06d.", seq) + ext }

    /// Nil when a peer sends something that does not follow the protocol.
    public init?(_ j: JSON) {
        guard let id = j["clipId"].string, DenCam.isUUID(id), let file = j["file"].string, DenCam.isClipFile(file), let sha = j["sha256"].string, DenCam.isHex(sha, 64),
              let bytes = j["bytes"].int, bytes > 0, let seq = j["seq"].int, seq > 0, seq < 1_000_000 else { return nil }
        self.init(clipId: id, seq: Int(seq), bytes: bytes, sha256: sha, startPtsUs: j["startPtsUs"].int ?? 0, startMonoMs: j["startMonoMs"].int ?? 0, durationMs: j["durationMs"].int ?? 0,
                  width: Int(j["width"].int ?? 0), height: Int(j["height"].int ?? 0), fps: Int(j["fps"].int ?? 0), codec: j["codec"].string ?? "h264", rotation: Int(j["rotation"].int ?? 0),
                  frames: j["frames"].int ?? 0, gapBeforeUs: j["gapBeforeUs"].int ?? 0, audioCodec: j["audioCodec"].string, recovered: j["recovered"].bool ?? false, dynamicRange: j["dynamicRange"].string)
        self.file = file
    }

    public var json: JSON {
        ["clipId": JSON(clipId), "seq": JSON(seq), "file": JSON(file), "bytes": JSON(bytes), "sha256": JSON(sha256), "startPtsUs": JSON(startPtsUs), "startMonoMs": JSON(startMonoMs),
         "durationMs": JSON(durationMs), "width": JSON(width), "height": JSON(height), "fps": JSON(fps), "codec": JSON(codec), "rotation": JSON(rotation), "frames": JSON(frames),
         "gapBeforeUs": JSON(gapBeforeUs), "audioCodec": JSON(audioCodec), "recovered": JSON(recovered), "dynamicRange": JSON(dynamicRange ?? "sdr")]
    }

    public static func all(in manifest: JSON) -> [Clip] { manifest["clips"].array.compactMap(Clip.init).sorted { $0.seq < $1.seq } }
}
