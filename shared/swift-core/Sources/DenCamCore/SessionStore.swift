import Foundation

public struct CorruptFile: Equatable, Sendable { public let file: String, bytes: Int64, reason: String
    public init(file: String, bytes: Int64, reason: String) { self.file = file; self.bytes = bytes; self.reason = reason }
}

public struct CameraSession: Equatable, Sendable, Identifiable {
    public let id: String, name: String, studioId: String, startedUtcMs: Int64, requestedStartMonoMs: Int64?, format: VideoFormat, rotation: Int
    public internal(set) var state = RecState.startPending
    public internal(set) var firstSampleMonoMs: Int64?
    public internal(set) var clips: [Clip] = []
    public internal(set) var corrupt: [CorruptFile] = []
    public internal(set) var verified: Set<String> = []
    public internal(set) var deleted: Set<String> = []
    var opened: Set<Int> = []

    public init(id: String, name: String, studioId: String, startedUtcMs: Int64, requestedStartMonoMs: Int64?, format: VideoFormat, rotation: Int) {
        self.id = id; self.name = name; self.studioId = studioId; self.startedUtcMs = startedUtcMs
        self.requestedStartMonoMs = requestedStartMonoMs; self.format = format; self.rotation = rotation
    }

    /// Clips whose media still exists on the phone.
    public var present: [Clip] { clips.filter { !deleted.contains($0.clipId) } }

    public var manifest: JSON {
        ["type": "MANIFEST", "sessionId": JSON(id), "sessionName": JSON(name), "studioId": JSON(studioId), "state": JSON(state.rawValue), "startedUtcMs": JSON(startedUtcMs),
         "firstSampleMonoMs": JSON(firstSampleMonoMs), "requestedStartMonoMs": JSON(requestedStartMonoMs), "clips": .array(present.map(\.json)),
         "corrupt": .array(corrupt.map { ["file": JSON($0.file), "bytes": JSON($0.bytes), "reason": JSON($0.reason)] })]
    }
}

public struct MediaProbe: Sendable { public let durationMs: Int64, width: Int, height: Int, rotation: Int, frames: Int64, audioCodec: String?
    public init(durationMs: Int64, width: Int, height: Int, rotation: Int, frames: Int64, audioCodec: String?) { self.durationMs = durationMs; self.width = width; self.height = height; self.rotation = rotation; self.frames = frames; self.audioCodec = audioCodec }
}

/// Append-only journal per session directory. Every line is on storage before the event counts as having happened, and
/// state is always rebuilt by replay, so a killed process loses at most an unfinished tail. Same rules as the Android app.
public final class SessionStore: @unchecked Sendable {
    public static let journal = "journal.jsonl"
    private let root: URL
    private let probe: (URL) -> MediaProbe?
    private let lock = NSRecursiveLock()
    private var sessions: [String: CameraSession] = [:]

    public init(root: URL, probe: @escaping (URL) -> MediaProbe?) {
        self.root = root
        self.probe = probe
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for dir in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            if let s = replay(dir) { sessions[s.id] = reconcile(dir, s) }
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    public var all: [CameraSession] { locked { sessions.values.sorted { $0.startedUtcMs > $1.startedUtcMs } } }
    public subscript(id: String?) -> CameraSession? { locked { id.flatMap { sessions[$0] } } }
    public func directory(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    public func file(_ id: String, _ clip: Clip) -> URL { directory(id).appendingPathComponent(clip.file) }

    public func begin(_ s: CameraSession) throws {
        try locked {
            guard DenCam.isUUID(s.id), sessions[s.id] == nil else { throw ProtocolError("STORAGE_ERROR", "Session id") }
            try FileManager.default.createDirectory(at: directory(s.id), withIntermediateDirectories: false)
            try append(s.id, ["e": "BEGIN", "id": JSON(s.id), "name": JSON(s.name), "studioId": JSON(s.studioId), "utc": JSON(s.startedUtcMs), "requested": JSON(s.requestedStartMonoMs),
                              "format": s.format.json(audio: false), "rotation": JSON(s.rotation)])
            sessions[s.id] = s
        }
    }

    public func firstSample(_ id: String, monoMs: Int64) throws { try update(id, ["e": "FIRST_SAMPLE", "mono": JSON(monoMs)]) }
    public func segmentOpened(_ id: String, seq: Int) throws { try update(id, ["e": "SEGMENT_OPEN", "seq": JSON(seq)]) }
    public func state(_ id: String, _ state: RecState) throws { try update(id, ["e": "STATE", "state": JSON(state.rawValue)]) }
    public func verified(_ id: String, _ clipId: String) throws { try update(id, ["e": "VERIFIED", "clipId": JSON(clipId)]) }
    public func corrupt(_ id: String, _ c: CorruptFile) throws { try update(id, ["e": "CORRUPT", "file": JSON(c.file), "bytes": JSON(c.bytes), "reason": JSON(c.reason)]) }

    /// Hashes a closed container, publishes it under its final name, then journals it.
    @discardableResult public func publish(_ id: String, partial: URL, _ clip: Clip) throws -> Clip {
        guard MP4.isComplete(partial) else { throw ProtocolError("FINALISE_ERROR", "Container is not complete") }
        var done = clip
        done.bytes = Storage.size(partial)
        done.sha256 = try Storage.hash(partial)
        try FileManager.default.moveItem(at: partial, to: file(id, clip)) // fails rather than overwrites
        try update(id, ["e": "CLIP", "clip": done.json])
        return done
    }

    /// Only clips Studio confirmed as verified can be removed.
    public func deleteVerified(_ id: String, _ clipIds: Set<String>) throws -> Bool {
        guard let s = self[id], s.verified.isSuperset(of: clipIds) else { return false }
        for c in s.present where clipIds.contains(c.clipId) {
            try update(id, ["e": "DELETED", "clipId": JSON(c.clipId)])
            try? FileManager.default.removeItem(at: file(id, c))
        }
        return true
    }

    private func update(_ id: String, _ event: JSON) throws {
        try locked {
            guard let s = sessions[id] else { throw ProtocolError("STORAGE_ERROR", "Unknown session") }
            try append(id, event)
            sessions[id] = Self.apply(s, event)
        }
    }

    private func append(_ id: String, _ event: JSON) throws { try Storage.append(event.data() + Data("\n".utf8), to: directory(id).appendingPathComponent(Self.journal)) }

    private func replay(_ dir: URL) -> CameraSession? {
        let url = dir.appendingPathComponent(Self.journal)
        guard let raw = try? Data(contentsOf: url), !raw.isEmpty else { return nil }
        if raw.last != 10 { try? Storage.append(Data("\n".utf8), to: url) } // torn last line after a crash
        let events = raw.split(separator: 10).compactMap { JSON.parse(Data($0)) }
        guard let b = events.first(where: { $0["e"].string == "BEGIN" }), let id = b["id"].string, id == dir.lastPathComponent else { return nil }
        let first = CameraSession(id: id, name: b["name"].string ?? "", studioId: b["studioId"].string ?? "", startedUtcMs: b["utc"].int ?? 0, requestedStartMonoMs: b["requested"].int,
                                  format: VideoFormat(b["format"]) ?? .standard, rotation: Int(b["rotation"].int ?? 0))
        return events.reduce(first, Self.apply)
    }

    private static func apply(_ s: CameraSession, _ e: JSON) -> CameraSession {
        var s = s
        switch e["e"].string {
        case "SEGMENT_OPEN": if let n = e["seq"].int { s.opened.insert(Int(n)) }
        case "FIRST_SAMPLE": s.firstSampleMonoMs = e["mono"].int; s.state = .recording
        case "STATE": if let v = e["state"].string.flatMap(RecState.init) { s.state = v }
        case "CLIP": if let c = Clip(e["clip"]) { s.clips = (s.clips + [c]).sorted { $0.seq < $1.seq } }
        case "CORRUPT": s.corrupt.append(CorruptFile(file: e["file"].string ?? "", bytes: e["bytes"].int ?? 0, reason: e["reason"].string ?? ""))
        case "VERIFIED": if let c = e["clipId"].string { s.verified.insert(c) }
        case "DELETED": if let c = e["clipId"].string { s.deleted.insert(c) }
        default: break
        }
        return s
    }

    /// Runs once per launch: salvage finished containers, label the unfinished tail, never claim success.
    private func reconcile(_ dir: URL, _ loaded: CameraSession) -> CameraSession {
        var s = loaded
        func log(_ e: JSON) { if (try? append(s.id, e)) != nil { s = Self.apply(s, e) } }
        // The app may have ended between noting a deletion and doing it.
        for c in s.clips where s.deleted.contains(c.clipId) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(c.file)) }
        let known = Set(s.clips.map(\.file) + s.corrupt.map(\.file))
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for f in files {
            let name = f.lastPathComponent
            guard ["mp4", "partial", "corrupt"].contains(f.pathExtension), let seq = Int(name.prefix(6)), name.count == 7 + f.pathExtension.count, !known.contains(name) else { continue }
            // The recorder keeps one file open ahead of time. Unused, it holds no media and is not a loss.
            if f.pathExtension == "partial", !s.opened.contains(seq), s.opened.contains(seq - 1), Storage.size(f) < 4096 { try? FileManager.default.removeItem(at: f); continue }
            let target = dir.appendingPathComponent(Clip.name(seq))
            guard !known.contains(target.lastPathComponent), MP4.isComplete(f), let found = probe(f) else {
                let bad = dir.appendingPathComponent(Clip.name(seq, "corrupt"))
                if f != bad { try? FileManager.default.moveItem(at: f, to: bad) }
                if !known.contains(bad.lastPathComponent) {
                    log(["e": "CORRUPT", "file": JSON(bad.lastPathComponent), "bytes": JSON(Storage.size(bad)), "reason": "Recording ended before this segment was finalised"])
                }
                continue
            }
            if name != target.lastPathComponent, (try? FileManager.default.moveItem(at: f, to: target)) == nil { continue }
            let previous = s.clips.last { $0.seq < seq }
            let start = previous.map { $0.startPtsUs + $0.durationMs * 1000 } ?? 0
            guard let sha = try? Storage.hash(target) else { continue }
            log(["e": "CLIP", "clip": Clip(seq: seq, bytes: Storage.size(target), sha256: sha, startPtsUs: start, startMonoMs: (s.firstSampleMonoMs ?? 0) + start / 1000, durationMs: found.durationMs,
                                          width: found.width, height: found.height, fps: s.format.fps, codec: s.format.codec, rotation: found.rotation, frames: found.frames, gapBeforeUs: 0,
                                          audioCodec: found.audioCodec, recovered: true).json])
        }
        if s.state.busy { log(["e": "STATE", "state": JSON(RecState.interrupted.rawValue)]) }
        return s
    }
}
