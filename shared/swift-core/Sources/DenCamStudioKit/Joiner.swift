import DenCamCore
import Foundation

/// Joins the files of one take into a single MP4 without touching a picture: every encoded frame is copied as it is and the
/// container is written anew. Each piece keeps its measured time, so a gap stays a gap and the sound stays with the picture.
public enum Joiner {
    public struct Piece: Sendable {
        public var url: URL, startUs: Int64, durationUs: Int64
        public init(url: URL, startUs: Int64, durationUs: Int64) { self.url = url; self.startUs = startUs; self.durationUs = durationUs }
    }
    public struct Result: Sendable, Equatable { public var frames: Int, durationUs: Int64, bytes: Int64 }

    static let videoScale: Int64 = 90_000
    /// One AAC-LC packet of silence, for one and for two channels.
    static let silence: [Int: [UInt8]] = [1: [0x01, 0x18, 0x20, 0x07], 2: [0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C]]

    // MARK: Reading

    struct Box { let type: String, body: Range<Int> }

    static func u32(_ d: [UInt8], _ i: Int) -> Int64 { Int64(d[i]) << 24 | Int64(d[i + 1]) << 16 | Int64(d[i + 2]) << 8 | Int64(d[i + 3]) }
    static func u64(_ d: [UInt8], _ i: Int) -> Int64 { u32(d, i) << 32 | u32(d, i + 4) }
    static func i32(_ d: [UInt8], _ i: Int) -> Int64 { Int64(Int32(truncatingIfNeeded: u32(d, i))) }
    static func damaged(_ what: String) -> ProtocolError { ProtocolError("JOIN", "A file has an unexpected structure (\(what))") }

    static func boxes(_ d: [UInt8], _ range: Range<Int>) throws -> [Box] {
        var out: [Box] = [], at = range.lowerBound
        while at + 8 <= range.upperBound {
            var size = Int(u32(d, at)), head = 8
            if size == 1 { guard at + 16 <= range.upperBound else { throw damaged("size") }; size = Int(u64(d, at + 8)); head = 16 } else if size == 0 { size = range.upperBound - at }
            guard size >= head, size <= range.upperBound - at else { throw damaged("box") }
            out.append(Box(type: String(decoding: d[at + 4..<at + 8], as: UTF8.self), body: at + head..<at + size))
            at += size
        }
        return out
    }

    struct Sample { var offset: Int64, size: Int, dts: Int64, cts: Int64, key: Bool }
    struct Track {
        var scale: Int64 = 1, entry: [UInt8] = [], config: [UInt8] = [], samples: [Sample] = [], chunks: [Range<Int>] = []
        var head: [UInt8] = [], mediaTime: Int64 = 0, channels = 1, packet: Int64 = 1024, reordered = false
    }
    struct Movie { var video: Track, audio: Track? }

    static func open(_ url: URL) throws -> Movie {
        let f = try FileHandle(forReadingFrom: url)
        defer { try? f.close() }
        let length = Int64(try f.seekToEnd())
        var at: Int64 = 0, moov: [UInt8]?
        while at + 8 <= length {
            try f.seek(toOffset: UInt64(at))
            guard let raw = try f.read(upToCount: 16), raw.count >= 8 else { break }
            let b = [UInt8](raw)
            var size = u32(b, 0), head: Int64 = 8
            if size == 1, b.count == 16 { size = u64(b, 8); head = 16 } else if size == 0 { size = length - at }
            guard size >= head, size <= length - at else { throw damaged("box") }
            if b[4..<8].elementsEqual("moov".utf8) {
                guard size < 200_000_000 else { throw damaged("moov") }
                try f.seek(toOffset: UInt64(at + head))
                moov = [UInt8](try f.read(upToCount: Int(size - head)) ?? Data())
                guard moov!.count == Int(size - head) else { throw damaged("moov") }
            }
            at += size
        }
        guard let d = moov else { throw damaged("no moov") }
        var video: Track?, audio: Track?, movieScale: Int64 = 1000
        let top = try boxes(d, d.indices)
        if let h = top.first(where: { $0.type == "mvhd" }) { movieScale = max(1, u32(d, h.body.lowerBound + (d[h.body.lowerBound] == 1 ? 20 : 12))) }
        for t in top where t.type == "trak" {
            guard let (kind, track) = try trak(d, t.body, movieScale) else { continue }
            if kind == "vide", video == nil { video = track } else if kind == "soun", audio == nil { audio = track }
        }
        guard let video, !video.samples.isEmpty else { throw damaged("no video") }
        for s in video.samples + (audio?.samples ?? []) where s.offset < 0 || s.offset + Int64(s.size) > length { throw damaged("sample outside the file") }
        return Movie(video: video, audio: audio?.samples.isEmpty == false ? audio : nil)
    }

    private static func trak(_ d: [UInt8], _ range: Range<Int>, _ movieScale: Int64) throws -> (String, Track)? {
        func child(_ r: Range<Int>, _ type: String) throws -> Range<Int>? { try boxes(d, r).first { $0.type == type }?.body }
        guard let head = try child(range, "tkhd"), let mdia = try child(range, "mdia"), let mdhd = try child(mdia, "mdhd"), let hdlr = try child(mdia, "hdlr"),
              let minf = try child(mdia, "minf"), let stbl = try child(minf, "stbl"), let stsd = try child(stbl, "stsd"), let stts = try child(stbl, "stts"),
              let stsz = try child(stbl, "stsz"), let stsc = try child(stbl, "stsc") else { return nil }
        let kind = String(decoding: d[hdlr.lowerBound + 8..<hdlr.lowerBound + 12], as: UTF8.self)
        guard kind == "vide" || kind == "soun" else { return nil }
        var t = Track()
        t.scale = u32(d, mdhd.lowerBound + (d[mdhd.lowerBound] == 1 ? 20 : 12))
        guard t.scale > 0, head.count >= 84 else { throw damaged("timescale") }
        t.head = Array(d[head.upperBound - 44..<head.upperBound]) // matrix, width and height end the box in both versions

        let entries = try boxes(d, stsd.lowerBound + 8..<stsd.upperBound)
        guard entries.count == 1, let e = entries.first else { throw damaged("sample description") }
        t.entry = Array(d[e.body.lowerBound - 8..<e.body.upperBound])
        if kind == "vide" {
            guard e.body.count > 78, let c = try boxes(d, e.body.lowerBound + 78..<e.body.upperBound).first(where: { ["avcC", "hvcC"].contains($0.type) }) else { throw damaged("video codec") }
            t.config = Array(e.type.utf8) + d[c.body]
        } else {
            guard e.type == "mp4a", e.body.count > 28 else { throw damaged("audio codec") }
            t.channels = Int(d[e.body.lowerBound + 16]) << 8 | Int(d[e.body.lowerBound + 17])
            t.config = Array("\(t.channels)/\(t.scale)".utf8)
        }

        var count = Int(u32(d, stsz.lowerBound + 8))
        let same = Int(u32(d, stsz.lowerBound + 4))
        guard count < 50_000_000, same > 0 || stsz.count >= 12 + count * 4 else { throw damaged("stsz") }
        var sizes = (0..<count).map { same > 0 ? same : Int(u32(d, stsz.lowerBound + 12 + $0 * 4)) }
        var dts: [Int64] = [], cts = [Int64](repeating: 0, count: count), key = [Bool](repeating: true, count: count)
        dts.reserveCapacity(count)
        var now: Int64 = 0
        for i in 0..<Int(u32(d, stts.lowerBound + 4)) {
            let p = stts.lowerBound + 8 + i * 8
            guard p + 8 <= stts.upperBound else { throw damaged("stts") }
            let n = Int(u32(d, p)), step = u32(d, p + 4)
            for _ in 0..<min(n, count - dts.count) { dts.append(now); now += step }
        }
        guard dts.count == count else { throw damaged("stts") }
        if let c = try child(stbl, "ctts") {
            var k = 0
            for i in 0..<Int(u32(d, c.lowerBound + 4)) {
                let p = c.lowerBound + 8 + i * 8
                guard p + 8 <= c.upperBound else { throw damaged("ctts") }
                let v = i32(d, p + 4)
                for _ in 0..<min(Int(u32(d, p)), count - k) { cts[k] = v; k += 1 }
            }
            t.reordered = cts.contains { $0 != cts[0] }
        }
        if let s = try child(stbl, "stss") {
            key = [Bool](repeating: false, count: count)
            for i in 0..<Int(u32(d, s.lowerBound + 4)) {
                guard s.lowerBound + 12 + i * 4 <= s.upperBound else { throw damaged("stss") }
                let n = Int(u32(d, s.lowerBound + 8 + i * 4)) - 1
                if key.indices.contains(n) { key[n] = true }
            }
        }
        var offsets: [Int64] = []
        if let c = try child(stbl, "stco") {
            let n = Int(u32(d, c.lowerBound + 4))
            guard c.count >= 8 + n * 4 else { throw damaged("stco") }
            offsets = (0..<n).map { u32(d, c.lowerBound + 8 + $0 * 4) }
        } else if let c = try child(stbl, "co64") {
            let n = Int(u32(d, c.lowerBound + 4))
            guard c.count >= 8 + n * 8 else { throw damaged("co64") }
            offsets = (0..<n).map { u64(d, c.lowerBound + 8 + $0 * 8) }
        }
        // An empty last sample only says how long the final frame lasts.
        while count > 0, sizes[count - 1] == 0 { count -= 1; sizes.removeLast() }
        let runs = (0..<Int(u32(d, stsc.lowerBound + 4))).compactMap { i -> (Int, Int)? in
            let p = stsc.lowerBound + 8 + i * 12
            return p + 12 <= stsc.upperBound ? (Int(u32(d, p)), Int(u32(d, p + 4))) : nil
        }
        var n = 0, run = 0
        for (c, offset) in offsets.enumerated() {
            while run + 1 < runs.count, runs[run + 1].0 <= c + 1 { run += 1 }
            guard run < runs.count else { throw damaged("stsc") }
            var at = offset
            let first = n
            for _ in 0..<runs[run].1 where n < count {
                t.samples.append(Sample(offset: at, size: sizes[n], dts: dts[n], cts: cts[n], key: key[n]))
                at += Int64(sizes[n])
                n += 1
            }
            if n > first { t.chunks.append(first..<n) }
        }
        guard n == count else { throw damaged("chunks") }

        // What the edit list cuts from the front (encoder delay), and a pause it puts there.
        if let edts = try child(range, "edts"), let elst = try child(edts, "elst") {
            let wide = d[elst.lowerBound] == 1, step = wide ? 20 : 12
            for i in 0..<Int(u32(d, elst.lowerBound + 4)) {
                let p = elst.lowerBound + 8 + i * step
                guard p + step <= elst.upperBound else { throw damaged("elst") }
                let length = wide ? u64(d, p) : u32(d, p), media = wide ? u64(d, p + 8) : i32(d, p + 4)
                if media < 0 { t.mediaTime -= length * t.scale / movieScale; continue }
                t.mediaTime += media
                break
            }
        }
        return (kind, t)
    }

    /// When the first picture of a file is shown, in seconds from the beginning of the file.
    static func firstPicture(_ url: URL) throws -> Double {
        let v = try open(url).video
        return Double(v.samples.map { $0.dts + $0.cts }.min()! - v.mediaTime) / Double(v.scale)
    }

    // MARK: Writing

    /// Writes a new file and never replaces one. `leadUs` is how much later than the common start this camera began: its first
    /// picture stands still for that long, so all files of a set can be laid on a timeline at the same place.
    public static func join(_ pieces: [Piece], leadUs: Int64 = 0, created: Date? = nil, to out: URL, stop: () -> Bool = { false }) throws -> Result {
        guard !pieces.isEmpty else { throw ProtocolError("JOIN", "There is nothing to join") }
        guard !Storage.exists(out) else { throw ProtocolError("FILE_EXISTS", "A file with this name already exists") }
        let temp = out.deletingLastPathComponent().appendingPathComponent("." + out.lastPathComponent + ".part")
        try? FileManager.default.removeItem(at: temp)
        do {
            let r = try write(pieces, max(0, leadUs), created, temp, stop)
            try FileManager.default.moveItem(at: temp, to: out)
            return r
        } catch { try? FileManager.default.removeItem(at: temp); throw error }
    }

    private struct Out { var sizes: [UInt32] = [], dts: [Int64] = [], cts: [Int32] = [], keys: [UInt32] = [], chunks: [(offset: Int64, samples: Int, entry: Int)] = [] }

    private static func write(_ pieces: [Piece], _ lead: Int64, _ created: Date?, _ temp: URL, _ stop: () -> Bool) throws -> Result {
        let movies = try pieces.map { try open($0.url) }
        var entries: [(config: [UInt8], entry: [UInt8])] = []
        for m in movies where !entries.contains(where: { $0.config == m.video.config }) { entries.append((m.video.config, m.video.entry)) }
        let sound = movies.lazy.compactMap(\.audio).first
        guard movies.allSatisfy({ $0.audio == nil || $0.audio!.config == sound!.config }) else { throw ProtocolError("JOIN", "The sound changes its format between files") }
        let reordered = movies.contains { $0.video.reordered }

        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let sink = try Sink(temp)
        defer { sink.close() }
        try sink.put(be32(24) + tag("ftyp") + tag("isom") + be32(512) + tag("isom") + tag("mp42"))
        let mdat = sink.position
        try sink.put(be32(1) + tag("mdat") + be64(0))
        let media = sink.position

        var video = Out(), audio = Out(), cursor: Int64 = 0, lastTarget: Int64?, end = lead, shown = Int64.min
        for (p, m) in zip(pieces, movies) {
            guard !stop() else { throw ProtocolError("STOPPED", "Joining was interrupted") }
            lastTarget = nil // The sound is packed in 21 ms steps, so every file brings a small error. Where files meet it is put right, or a long set would drift.
            let base = lead + p.startUs, entry = entries.firstIndex { $0.config == m.video.config }! + 1
            let file = try FileHandle(forReadingFrom: p.url)
            defer { try? file.close() }
            func read(_ s: Sample) throws -> Data {
                try file.seek(toOffset: UInt64(s.offset))
                guard let d = try file.read(upToCount: s.size), d.count == s.size else { throw damaged("sample") }
                return d
            }
            // Files that overlap by a hair would show their pictures in the wrong order. The later one moves, as a whole.
            let t = m.video.scale, origin = (base * videoScale + 500_000) / 1_000_000
            let times = m.video.samples.map { ($0.dts + $0.cts - m.video.mediaTime) * videoScale / t }
            // A piece begins with its first picture. Its sound can begin a little earlier, which the container writes as an empty stretch of video.
            let first = times.min()!
            let place = (shown == .min ? origin : max(origin, shown + 1)) - first
            shown = max(shown, place + times.max()!)
            var work = m.video.chunks.map { (m.video.samples[$0.lowerBound].offset, true, $0) }
            if let a = m.audio { work += a.chunks.map { (a.samples[$0.lowerBound].offset, false, $0) } }
            work.sort { $0.0 < $1.0 }
            for (_, isVideo, range) in work {
                let start = sink.position, before = isVideo ? video.sizes.count : audio.sizes.count
                if isVideo {
                    // One read for the whole chunk: its samples lie next to each other.
                    let first = m.video.samples[range.lowerBound], bytes = m.video.samples[range].reduce(0) { $0 + $1.size }
                    try sink.put([UInt8](try read(Sample(offset: first.offset, size: bytes, dts: 0, cts: 0, key: true))))
                    for s in m.video.samples[range] {
                        let presented = place + ((s.dts + s.cts - m.video.mediaTime) * videoScale + t / 2) / t
                        var at = reordered ? place + ((s.dts - m.video.mediaTime) * videoScale + t / 2) / t : presented
                        if video.dts.isEmpty { at = min(at, 0) } else { at = max(at, video.dts.last! + 1) }
                        video.keys += s.key ? [UInt32(video.sizes.count + 1)] : []
                        video.sizes.append(UInt32(s.size))
                        video.cts.append(Int32(clamping: reordered ? (video.dts.isEmpty ? min(presented, 0) : presented) - at : 0))
                        video.dts.append(at)
                    }
                } else if let a = m.audio {
                    for s in a.samples[range] {
                        let target = base * a.scale / 1_000_000 + s.dts - a.mediaTime - first * a.scale / videoScale, limit = (base + p.durationUs) * a.scale / 1_000_000
                        // The encoder's run-in and run-out lie outside the piece and would push everything after them.
                        if target + a.packet <= base * a.scale / 1_000_000 || target >= limit || target + a.packet / 2 < 0 { continue }
                        let jump = lastTarget.map { abs(target - $0 - a.packet) > a.scale * 3 / 100 } ?? true, off = target - cursor
                        // A hole is filled with silence at once. A slow drift between the clocks is left alone until it could be noticed.
                        if jump || abs(off) > a.scale * 4 / 100 {
                            if off < -a.packet * 3 / 4 { continue }
                            if off > a.packet * 3 / 4 {
                                guard let quiet = silence[a.channels] else { throw damaged("audio channels") }
                                for _ in 0..<(off + a.packet / 2) / a.packet { try sink.put(quiet); audio.sizes.append(UInt32(quiet.count)); cursor += a.packet }
                            }
                        }
                        lastTarget = target
                        try sink.put([UInt8](try read(s)))
                        audio.sizes.append(UInt32(s.size))
                        cursor += a.packet
                    }
                }
                let n = (isVideo ? video.sizes.count : audio.sizes.count) - before
                if n > 0 { if isVideo { video.chunks.append((start, n, entry)) } else { audio.chunks.append((start, n, 1)) } }
            }
            end = max(end, base + p.durationUs)
        }
        let size = sink.position - media
        let digest = try sink.finishMedia()

        // Movie header
        let shift = reordered ? max(0, -(video.dts.first ?? 0)) : 0, length = end * videoScale / 1_000_000
        for i in video.dts.indices { video.dts[i] += shift }
        let stamp = UInt32(clamping: Int64((created ?? Date()).timeIntervalSince1970) + 2_082_844_800), head = movies[0].video.head
        func trak(_ id: Int, _ kind: String, _ o: Out, _ scale: Int64, _ duration: Int64, _ entries: [[UInt8]], _ tail: [UInt8], _ edit: Int64) -> [UInt8] {
            var steps: [(Int, Int64)] = []
            if kind == "vide" {
                for i in o.dts.indices { let d = (i + 1 < o.dts.count ? o.dts[i + 1] : max(o.dts[i] + 1, duration + shift)) - o.dts[i]; if steps.last?.1 == d { steps[steps.count - 1].0 += 1 } else { steps.append((1, d)) } }
            } else { steps = [(o.sizes.count, 1024)] }
            var table = full("stsd", 0, 0, be32(entries.count) + entries.flatMap { $0 })
            table += full("stts", 0, 0, be32(steps.count) + steps.flatMap { be32($0.0) + be32(Int($0.1)) })
            if o.cts.contains(where: { $0 != 0 }) {
                var c: [(Int, Int32)] = []
                for v in o.cts { if c.last?.1 == v { c[c.count - 1].0 += 1 } else { c.append((1, v)) } }
                table += full("ctts", 1, 0, be32(c.count) + c.flatMap { be32($0.0) + be32(Int(UInt32(bitPattern: $0.1))) })
            }
            if kind == "vide", o.keys.count < o.sizes.count { table += full("stss", 0, 0, be32(o.keys.count) + o.keys.flatMap { be32(Int($0)) }) }
            var runs: [(Int, Int, Int)] = []
            for (i, c) in o.chunks.enumerated() where runs.last.map({ $0.1 != c.samples || $0.2 != c.entry }) ?? true { runs.append((i + 1, c.samples, c.entry)) }
            table += full("stsc", 0, 0, be32(runs.count) + runs.flatMap { be32($0.0) + be32($0.1) + be32($0.2) })
            table += full("stsz", 0, 0, be32(0) + be32(o.sizes.count) + o.sizes.flatMap { be32(Int($0)) })
            table += full("co64", 0, 0, be32(o.chunks.count) + o.chunks.flatMap { be64($0.offset) })
            let movieLength = kind == "vide" ? duration : duration * videoScale / scale
            let tkhd = full("tkhd", 0, 3, be32(Int(stamp)) + be32(Int(stamp)) + be32(id) + be32(0) + be32(Int(movieLength)) + be64(0) + be16(0) + be16(0) + be16(kind == "soun" ? 0x0100 : 0) + be16(0) + tail)
            let edts = edit > 0 ? box("edts", full("elst", 0, 0, be32(1) + be32(Int(movieLength)) + be32(Int(edit)) + be32(0x10000))) : []
            let mdhd = full("mdhd", 0, 0, be32(Int(stamp)) + be32(Int(stamp)) + be32(Int(scale)) + be32(Int(duration + edit)) + be16(0x55C4) + be16(0))
            let hdlr = full("hdlr", 0, 0, be32(0) + tag(kind) + [UInt8](repeating: 0, count: 12) + Array((kind == "vide" ? "Video" : "Sound").utf8) + [0])
            let dinf = box("dinf", full("dref", 0, 0, be32(1) + full("url ", 0, 1, [])))
            return box("trak", tkhd + edts + box("mdia", mdhd + hdlr + box("minf", (kind == "vide" ? full("vmhd", 0, 1, [UInt8](repeating: 0, count: 8)) : full("smhd", 0, 0, be32(0))) + dinf + box("stbl", table))))
        }
        let unity = be32(0x10000) + be32(0) + be32(0) + be32(0) + be32(0x10000) + be32(0) + be32(0) + be32(0) + be32(0x4000_0000)
        var tracks = trak(1, "vide", video, videoScale, length, entries.map(\.entry), head, shift)
        if let sound, !audio.sizes.isEmpty { tracks += trak(2, "soun", audio, sound.scale, cursor, [sound.entry], unity + be64(0), 0) }
        let mvhd = full("mvhd", 0, 0, be32(Int(stamp)) + be32(Int(stamp)) + be32(Int(videoScale)) + be32(Int(length)) + be32(0x10000) + be16(0x0100) + be16(0) + be64(0) + unity + [UInt8](repeating: 0, count: 24) + be32(3))
        try sink.put(box("moov", mvhd + tracks))
        try sink.patch(be64(size + 16), at: mdat + 8)
        try sink.sync()

        // Read everything back from the drive before anyone relies on it.
        guard try check(temp, media, size) == digest else { throw ProtocolError("JOIN", "The joined file does not match what was written") }
        let back = try open(temp)
        guard back.video.samples.count == video.sizes.count, back.audio?.samples.count ?? 0 == audio.sizes.count, video.sizes.count == movies.reduce(0, { $0 + $1.video.samples.count }) else { throw ProtocolError("JOIN", "The joined file is incomplete") }
        return Result(frames: video.sizes.count, durationUs: end, bytes: Storage.size(temp))
    }

    private static func check(_ url: URL, _ from: Int64, _ size: Int64) throws -> String {
        let f = try FileHandle(forReadingFrom: url)
        defer { try? f.close() }
        #if canImport(Darwin)
        _ = fcntl(f.fileDescriptor, F_NOCACHE, 1)
        #endif
        try f.seek(toOffset: UInt64(from))
        var h = Storage.Hasher(), left = size
        while left > 0 {
            guard let d = try f.read(upToCount: Int(min(left, 4_194_304))), !d.isEmpty else { throw damaged("short file") }
            h.update(d)
            left -= Int64(d.count)
        }
        return h.hex()
    }

    /// Collects small writes and hashes what goes into the media part.
    private final class Sink {
        private let file: FileHandle
        private var held = Data(), hasher: Storage.Hasher? = Storage.Hasher(), skipped = false
        private(set) var position: Int64 = 0
        init(_ url: URL) throws { file = try FileHandle(forWritingTo: url) }
        func put(_ b: [UInt8]) throws { held.append(contentsOf: b); position += Int64(b.count); if held.count > 8_388_608 { try flush() } }
        private func flush() throws {
            guard !held.isEmpty else { return }
            if skipped { hasher?.update(held) } else { hasher?.update(held.dropFirst(40)); skipped = true } // ftyp and the mdat header
            try file.write(contentsOf: held)
            held.removeAll(keepingCapacity: true)
        }
        func finishMedia() throws -> String { try flush(); defer { hasher = nil }; return hasher!.hex() }
        func patch(_ b: [UInt8], at: Int64) throws { try flush(); try file.seek(toOffset: UInt64(at)); try file.write(contentsOf: Data(b)); try file.seekToEnd() }
        func sync() throws {
            try flush()
            try file.synchronize()
            #if canImport(Darwin)
            _ = fcntl(file.fileDescriptor, F_FULLFSYNC)
            #endif
        }
        func close() { try? file.close() }
    }

    static func be16(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
    static func be32(_ v: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: v >> 24), UInt8(truncatingIfNeeded: v >> 16), UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)] }
    static func be64(_ v: Int64) -> [UInt8] { be32(Int(v >> 32)) + be32(Int(v & 0xFFFF_FFFF)) }
    static func tag(_ s: String) -> [UInt8] { Array(s.utf8) }
    static func box(_ type: String, _ body: [UInt8]) -> [UInt8] { be32(body.count + 8) + tag(type) + body }
    static func full(_ type: String, _ version: UInt8, _ flags: Int, _ body: [UInt8]) -> [UInt8] { box(type, [version] + be32(flags).dropFirst() + body) }
}
