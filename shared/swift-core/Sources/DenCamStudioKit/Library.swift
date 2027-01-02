import DenCamCore
import Foundation

public struct SessionCamera: Codable, Sendable, Equatable, Identifiable {
    public var deviceId: String, name: String, folder: String, model: String
    public var started = false, startMessage = ""
    public var stopRequested = false, stopConfirmed = false, stopMessage = ""
    /// First frame relative to the common requested start, in studio time.
    public var startOffsetMs: Double?, clockUncertaintyMs: Double?
    public var manualOffsetMs = 0.0
    public var audioOffsetMs: Double?, audioConfidence: Double?, audioDriftPpm: Double?
    /// The same start, corrected by what the phones heard together. Better than the clocks when the Wi-Fi was slow.
    public var heardOffsetMs: Double?
    public var manifest: JSON?
    public var id: String { deviceId }
    public var clips: [Clip] { manifest.map(Clip.all(in:)) ?? [] }

    /// Clips that already left the phone stay in the record, which is the only place that knows their timing.
    static func merged(_ old: JSON?, _ new: JSON) -> JSON {
        let listed = Set(new["clips"].array.compactMap { $0["clipId"].string })
        let gone = (old?["clips"].array ?? []).filter { c in c["clipId"].string.map { !listed.contains($0) } ?? false }
        return gone.isEmpty ? new : new.with("clips", .array((gone + new["clips"].array).sorted { ($0["seq"].int ?? 0) < ($1["seq"].int ?? 0) }))
    }

    public init(deviceId: String, name: String, folder: String, model: String) { self.deviceId = deviceId; self.name = name; self.folder = folder; self.model = model }
}

public struct SessionRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String, name: String, folder: String, started: Date
    public var stopped: Date?
    public var active = false, plannedMinutes = 0
    public var masterAudio: String?
    /// Sync flashes in milliseconds after the common start.
    public var cues: [Double]?
    public var cameras: [SessionCamera] = []
    /// Which evening and which of its sets this is. Older recordings have neither.
    public var event: String?, set: Int?, title: String?
    /// The common start on Studio's clock, shared by every recording of the set; and where the finished files begin, in milliseconds from it.
    public var startClock: Double?, zeroMs: Double?
    /// How many cameras had been compared by ear when that was done last.
    public var listened: Int?
    /// Finished files and clean sound of the set. Kept in the first recording of the set.
    public var made: [MadeFile]?, sounds: [SetSound]?

    public init(id: String, name: String, started: Date) { self.id = id; self.name = name; self.started = started; folder = Self.folderName(name, started, id) }

    public static func folderName(_ name: String, _ at: Date, _ id: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmm"
        return "\(f.string(from: at))_\(DenCam.sanitise(name))_\(id.prefix(8))"
    }
}

public enum DestinationStatus: Sendable, Equatable {
    case notChosen, missing, wrongDrive, notWritable, lowSpace, ready
    public var blocks: String? {
        switch self {
        case .ready: nil
        case .notChosen: "Choose where to save footage"
        case .missing: "The drive is not connected"
        case .wrongDrive: "A different drive is connected"
        case .notWritable: "The folder is not writable"
        case .lowSpace: "The drive is full"
        }
    }
}

/// The chosen media folder. Identity is a marker file inside the folder, not the path or volume name, so another drive
/// that happens to mount at the same place is never written to. All methods may block on a slow drive: call them off the main thread.
public final class Destination: @unchecked Sendable {
    struct Saved: Codable { var path: String, markerId: String, bookmark: Data? }
    struct Marker: Codable { let id: String }
    public static let reserve: Int64 = 1_000_000_000
    static let marker = "DenCam/.dencam-destination.json"

    private let settings: URL
    private let lock = NSRecursiveLock()
    private var saved: Saved?
    private var scoped: URL?

    public init(settings: URL) { self.settings = settings; saved = Storage.read(Saved.self, settings) }

    private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    public var folder: URL? { locked { scoped ?? saved.map { URL(fileURLWithPath: $0.path, isDirectory: true) } } }
    public var root: URL? { folder?.appendingPathComponent("DenCam", isDirectory: true) }

    public func choose(_ folder: URL) throws {
        try locked {
            Self.access(folder, true)
            let url = folder.appendingPathComponent(Self.marker)
            var id = Storage.read(Marker.self, url)?.id
            if id == nil { id = UUID().uuidString.lowercased(); try Storage.write(Marker(id: id!), to: url) } // also proves the folder is writable
            if let old = scoped, old != folder { Self.access(old, false) }
            scoped = folder
            saved = Saved(path: folder.path, markerId: id!, bookmark: Self.bookmark(folder))
            try Storage.write(saved, to: settings)
        }
    }

    private static func access(_ url: URL, _ on: Bool) {
        #if canImport(Darwin)
        if on { _ = url.startAccessingSecurityScopedResource() } else { url.stopAccessingSecurityScopedResource() }
        #endif
    }

    static func bookmark(_ url: URL) -> Data? {
        #if os(macOS)
        return (try? url.bookmarkData(options: .withSecurityScope)) ?? (try? url.bookmarkData())
        #else
        return nil
        #endif
    }

    /// Follows the bookmark so the same drive is found again when it mounts under another name.
    private func relocate() {
        #if os(macOS)
        guard let s = saved, let data = s.bookmark, scoped.map({ !matches($0) }) ?? true else { return }
        var stale = false
        guard let url = (try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)) else { return }
        let access = url.startAccessingSecurityScopedResource()
        guard matches(url) else { if access { url.stopAccessingSecurityScopedResource() }; return }
        scoped?.stopAccessingSecurityScopedResource()
        scoped = url
        if stale || url.path != s.path {
            saved = Saved(path: url.path, markerId: s.markerId, bookmark: Self.bookmark(url) ?? data)
            try? Storage.write(saved, to: settings)
        }
        #endif
    }

    private func matches(_ folder: URL) -> Bool {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.marker)) else { return false }
        return (try? JSONDecoder().decode(Marker.self, from: data))?.id == saved?.markerId
    }

    public func check(needed: Int64 = 0) -> (status: DestinationStatus, free: Int64) {
        locked {
            guard saved != nil else { return (.notChosen, 0) }
            relocate()
            guard let folder, Storage.exists(folder) else { return (.missing, 0) }
            guard matches(folder) else { return (.wrongDrive, 0) }
            guard FileManager.default.isWritableFile(atPath: folder.appendingPathComponent("DenCam").path) else { return (.notWritable, 0) }
            let free = Self.free(folder)
            return (free - Self.reserve < needed ? .lowSpace : .ready, free)
        }
    }

    private static func free(_ url: URL) -> Int64 {
        #if os(macOS)
        // Purgeable space counts only on the boot volume; external drives report zero here.
        if let v = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, v > 0 { return v }
        #endif
        return ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    public var fileSystem: String? {
        #if os(macOS)
        return folder.flatMap { try? $0.resourceValues(forKeys: [.volumeLocalizedFormatDescriptionKey]).volumeLocalizedFormatDescription }
        #else
        return nil
        #endif
    }

    /// Joins sanitised components and refuses anything that would leave the DenCam folder.
    public func resolve(_ parts: String...) throws -> URL {
        guard let root = root?.standardizedFileURL else { throw ProtocolError("DESTINATION", "No destination") }
        let full = parts.reduce(root) { $0.appendingPathComponent($1) }.standardizedFileURL
        guard full.path.hasPrefix(root.path + "/") else { throw ProtocolError("BAD_REQUEST", "Path leaves the destination") }
        return full
    }
}

/// Receives one clip into a .part file with a per-chunk hash checkpoint, then publishes it atomically.
public actor PartialFile {
    struct Checkpoint: Codable { let bytes: Int64, sha256: String, chunks: [Piece] }
    struct Piece: Codable { let length: Int, sha256: String }

    private let final: URL, part: URL, checkpoint: URL, clip: Clip
    private var chunks: [Piece] = []
    private let file: FileHandle
    public private(set) var offset: Int64 = 0

    public init(final: URL, clip: Clip) async throws {
        self.final = final
        self.clip = clip
        part = final.appendingPathExtension("part")
        checkpoint = final.appendingPathExtension("part.json")
        try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !Storage.exists(part), !FileManager.default.createFile(atPath: part.path, contents: nil) { throw CocoaError(.fileWriteUnknown) }
        file = try FileHandle(forUpdating: part)
        try restore()
    }

    /// Never trust staged bytes after a crash: re-hash each chunk and stop at the first one that does not match.
    private func restore() throws {
        if let saved = Storage.read(Checkpoint.self, checkpoint), saved.bytes == clip.bytes, saved.sha256 == clip.sha256 {
            for p in saved.chunks {
                guard p.length > 0, p.length <= DenCam.maxChunk, let d = try file.read(upToCount: p.length), d.count == p.length, DenCam.sha256(d) == p.sha256 else { break }
                chunks.append(p)
                offset += Int64(p.length)
            }
        }
        try file.truncate(atOffset: UInt64(offset))
        try file.seek(toOffset: UInt64(offset))
    }

    @discardableResult public func append(at position: Int64, _ data: Data, sha256: String) throws -> Int64 {
        guard position == offset else { throw ProtocolError("BAD_OFFSET", "Expected offset \(offset)") }
        guard !data.isEmpty, data.count <= DenCam.maxChunk, offset + Int64(data.count) <= clip.bytes else { throw ProtocolError("BAD_CHUNK", "Chunk size") }
        guard DenCam.sha256(data) == sha256 else { throw ProtocolError("CHUNK_HASH", "Chunk was damaged on the way") }
        try file.seek(toOffset: UInt64(offset))
        try file.write(contentsOf: data)
        try file.synchronize()
        chunks.append(Piece(length: data.count, sha256: sha256))
        try Storage.write(Checkpoint(bytes: clip.bytes, sha256: clip.sha256, chunks: chunks), to: checkpoint)
        offset += Int64(data.count)
        return offset
    }

    /// Whole-file hash and container check, then rename. Only after this may VERIFIED be sent.
    public func finish() throws {
        guard offset == clip.bytes else { throw ProtocolError("INCOMPLETE", "File is incomplete") }
        #if canImport(Darwin)
        _ = fcntl(file.fileDescriptor, F_FULLFSYNC) // through the drive's own cache
        #endif
        try file.close()
        let hash = try Storage.hash(part)
        guard hash == clip.sha256, MP4.isComplete(part) else {
            try? FileManager.default.removeItem(at: part)
            try? FileManager.default.removeItem(at: checkpoint)
            throw ProtocolError("FILE_HASH", hash != clip.sha256 ? "File hash does not match" : "File is not a complete MP4")
        }
        try FileManager.default.moveItem(at: part, to: final) // fails rather than overwrites
        try? FileManager.default.removeItem(at: checkpoint)
    }

    public func close() { try? file.close() }
}
