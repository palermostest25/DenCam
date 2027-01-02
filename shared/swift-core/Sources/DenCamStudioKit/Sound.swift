import DenCamCore
import Foundation

/// Decoding differs on every platform; everything done with the samples does not.
public protocol SoundReader: Sendable {
    /// Gives the whole recording as interleaved floats, at its own rate and channels, or as mono at `monoRate`.
    /// `at` is the time of the first sample of each block within the file. Return false to stop early.
    func read(_ url: URL, monoRate: Double?, _ take: (_ samples: UnsafeBufferPointer<Float>, _ at: Double, _ rate: Double, _ channels: Int) throws -> Bool) async throws
    /// Length in seconds, or nil when this is not a readable recording.
    func seconds(_ url: URL) async -> Double?
}

enum Sound {
    static let extensions: Set<String> = ["wav", "aif", "aiff", "flac", "mp3", "m4a"]
    static let head = 180.0

    /// The onset envelope of a recording, or of `limit` seconds of it after the first `skip`.
    static func envelope(_ r: SoundReader, _ url: URL, skip: Double = 0, limit: Double = .infinity) async throws -> [Float] {
        let rate = 16_000.0, first = (skip * rate).rounded(), most = first + limit * rate
        var b = AudioAlign.EnvelopeBuilder(sampleRate: rate), n = 0.0
        try await r.read(url, monoRate: rate) { s, _, _, _ in
            for v in s { if n >= most { return false }; if n >= first { b.add(v) }; n += 1 }
            return true
        }
        return b.finish()
    }

    /// The first minutes of what a phone heard, over as many files as it takes, and how long after the first picture that begins, in seconds.
    /// `starts` says when the first picture of each file was taken, in seconds. Every file is put there, so nothing a decoder adds or leaves
    /// out at a seam adds up.
    static func head(_ r: SoundReader, _ files: [URL], starts: [Double]? = nil) async throws -> (sound: [Float], after: Double) {
        let rate = 16_000.0, most = head * rate
        var b = AudioAlign.EnvelopeBuilder(sampleRate: rate), n = 0.0, begin: Double?
        for (i, u) in files.enumerated() where n < most {
            var fresh = true, skip = 0.0
            let shift = (starts.map { $0[i] - $0[0] } ?? 0) - (try Joiner.firstPicture(u))
            try await r.read(u, monoRate: rate) { s, at, _, _ in
                if fresh {
                    fresh = false
                    if begin == nil { begin = at + shift }
                    if i > 0 {
                        b.seam()
                        skip = starts == nil ? 0 : n - ((at + shift - begin!) * rate).rounded()
                        while skip < 0, n < most { b.add(0); skip += 1; n += 1 }
                        if n >= most { return false }
                    }
                }
                for v in s { if n >= most { return false }; if skip > 0 { skip -= 1; continue }; b.add(v); n += 1 }
                return true
            }
        }
        return (b.finish(), begin ?? 0)
    }

    struct Cut: Sendable { var peak: Float, covered: Double }

    /// Writes exactly `length` seconds as a 24-bit WAV file, beginning `from` seconds into the recording. What the recording does not
    /// cover is silence. `drift` is how much faster the recorder's clock ran than the phones'; a difference nobody can hear or see is left alone.
    static func cut(_ r: SoundReader, _ source: URL, from: Double, length: Double, drift: Double, to out: URL) async throws -> Cut {
        var file: FileHandle?, bytes: [UInt8] = [], made = 0, total = 0, rate = 0.0, channels = 0, index = 0, peak: Float = 0, covered = 0
        var held: [Float] = [], heldAt = 0 // frames around the read position, and the number of the first of them
        let stretch = abs(drift) * length > 0.010 && abs(drift) < 0.002 ? 1 + drift : 1
        let taps = 32, phases = 512
        // A windowed sinc, tabulated between the samples.
        let table: [Float] = (0...phases).flatMap { p -> [Float] in
            let f = Double(p) / Double(phases), w = (0..<taps).map { i -> Double in
                let x = Double(i - taps / 2 + 1) - f
                return (x == 0 ? 1 : sin(.pi * x) / (.pi * x)) * (0.5 + 0.5 * cos(.pi * x / Double(taps / 2 + 1)))
            }
            let sum = w.reduce(0, +)
            return w.map { Float($0 / sum) }
        }
        func put(_ v: Float) {
            peak = max(peak, abs(v))
            let i = UInt32(bitPattern: Int32(max(-8_388_608, min(8_388_607, (Double(v) * 8_388_608).rounded()))))
            bytes.append(UInt8(truncatingIfNeeded: i)); bytes.append(UInt8(truncatingIfNeeded: i >> 8)); bytes.append(UInt8(truncatingIfNeeded: i >> 16))
        }
        func flush() throws { try file!.write(contentsOf: Data(bytes)); bytes.removeAll(keepingCapacity: true) }
        /// Writes frames for as long as everything they need has been read. At the end of the recording the rest is silence.
        func advance(_ ended: Bool) throws {
            let have = heldAt + held.count / channels
            while made < total {
                let at = from * rate + Double(made) * stretch, whole = Int(at.rounded(.down))
                if stretch == 1 {
                    let i = Int((from * rate).rounded()) + made
                    if i >= have { if !ended { break }; for _ in 0..<channels { put(0) } } else if i < 0 || i < heldAt { for _ in 0..<channels { put(0) } } else { for c in 0..<channels { put(held[(i - heldAt) * channels + c]) }; covered += 1 }
                } else {
                    if whole + taps / 2 >= have, !ended { break }
                    if whole < 0 || whole >= have { for _ in 0..<channels { put(0) } } else {
                        let part = (at - Double(whole)) * Double(phases), row = Int(part), mix = Float(part - Double(row))
                        for c in 0..<channels {
                            var v: Float = 0
                            for k in 0..<taps {
                                let i = whole + k - taps / 2 + 1
                                guard i >= heldAt, i < have else { continue }
                                v += held[(i - heldAt) * channels + c] * (table[row * taps + k] * (1 - mix) + table[min(row + 1, phases) * taps + k] * mix)
                            }
                            put(v)
                        }
                        covered += 1
                    }
                }
                made += 1
                if bytes.count > 4_000_000 { try flush() }
            }
            let need = Int((from * rate + Double(made) * stretch).rounded(.down)) - taps, drop = min(held.count / channels, max(0, need - heldAt))
            if drop > 0 { held.removeFirst(drop * channels); heldAt += drop }
        }
        defer { try? file?.close() }
        try await r.read(source, monoRate: nil) { s, _, hz, n in
            if file == nil {
                (rate, channels) = (hz, n)
                total = Int((length * rate).rounded())
                guard total > 0, total * channels * 3 < 4_290_000_000 else { throw ProtocolError("SOUND", "The set is too long for one WAV file") }
                guard FileManager.default.createFile(atPath: out.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                file = try FileHandle(forWritingTo: out)
                bytes = header(rate: Int(rate), channels: channels, data: total * channels * 3)
            }
            index += s.count / channels
            // Nothing before the first wanted sample has to be kept.
            let first = Int((from * rate).rounded(.down)) - taps
            if index < first { heldAt = index; held.removeAll(); return true }
            held.append(contentsOf: s)
            if heldAt + held.count / channels != index { heldAt = index - held.count / channels }
            try advance(false)
            return made < total
        }
        guard file != nil else { throw ProtocolError("SOUND", "The recording is empty") }
        try advance(true)
        if total * channels % 2 == 1 { bytes.append(0) }
        try flush()
        try file!.synchronize()
        return Cut(peak: peak, covered: Double(covered) / rate)
    }

    static func header(rate: Int, channels: Int, data: Int) -> [UInt8] {
        func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } }
        return Array("RIFF".utf8) + le(36 + data + data % 2, 4) + Array("WAVEfmt ".utf8) + le(16, 4) + le(1, 2) + le(channels, 2) + le(rate, 4) + le(rate * channels * 3, 4) + le(channels * 3, 2) + le(24, 2) + Array("data".utf8) + le(data, 4)
    }
}
