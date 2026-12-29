#if os(macOS)
import AVFoundation
import DenCamCore

/// Lines each angle up with the clean DJ recording. Runs off the main thread and never during a take.
public enum MasterAudio {
    /// Decodes any supported file as mono and reduces it to an onset envelope.
    static func envelope(_ files: [URL]) async throws -> [Float] {
        var all: [Float] = []
        for url in files {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw ProtocolError("NO_AUDIO", "No audio") }
            let reader = try AVAssetReader(asset: asset), rate = 16_000.0
            let out = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
            reader.add(out)
            guard reader.startReading() else { throw reader.error ?? ProtocolError("NO_AUDIO", "Unreadable audio") }
            var builder = AudioAlign.EnvelopeBuilder(sampleRate: rate)
            while let s = out.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(s) else { continue }
                let n = CMBlockBufferGetDataLength(block)
                var values = [Float](repeating: 0, count: n / 4)
                _ = values.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n / 4 * 4, destination: $0.baseAddress!) }
                for v in values { builder.add(v) }
            }
            guard reader.status == .completed else { throw reader.error ?? ProtocolError("NO_AUDIO", "Unreadable audio") }
            all += builder.finish()
        }
        return all
    }

    @MainActor public static func importFile(_ studio: Studio, _ sid: String, _ source: URL) async -> String {
        guard let s = studio.sessions[sid] else { return "The session is gone." }
        let destination = studio.destination, name = "dj-master." + source.pathExtension.lowercased()
        do {
            return try await Task.detached {
                guard destination.check(needed: Storage.size(source)).status == .ready else { return "The footage drive is not ready." }
                let target = try destination.resolve(s.folder, "audio", name), folder = target.deletingLastPathComponent(), temp = target.appendingPathExtension("part")
                if Storage.exists(target) { return "This session already has a master recording. Move it away first; DenCam never replaces it." }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: temp)
                try FileManager.default.copyItem(at: source, to: temp)
                try FileManager.default.moveItem(at: temp, to: target)
                await studio.update(sid) { $0.masterAudio = name }
                await studio.writeSessionFile(sid)
                return "Imported."
            }.value
        } catch { return "The recording was not imported: \(error.localizedDescription)" }
    }

    @MainActor public static func align(_ studio: Studio, _ sid: String) async -> String {
        guard let s = studio.sessions[sid], let file = s.masterAudio, let master = try? studio.destination.resolve(s.folder, "audio", file) else { return "Import the DJ recording first." }
        guard Storage.exists(master) else { return "The footage drive is not connected." }
        struct Piece: Sendable { let url: URL, clip: Clip }
        let work = s.cameras.map { c in (c, studio.transferList.filter { $0.sessionId == sid && $0.deviceId == c.deviceId && $0.state == .verified }.compactMap { t in t.path.map { Piece(url: URL(fileURLWithPath: $0), clip: t.clip) } }) }
        let results: [(String, String, Double?, Double?, Double?)]
        do {
            results = try await Task.detached {
                let reference = try await envelope([master])
                func probe(_ p: [Piece]) async throws -> AudioAlign.Match? { AudioAlign.find(master: reference, clip: try await envelope(p.map(\.url))) }
                var out: [(String, String, Double?, Double?, Double?)] = []
                for (c, pieces) in work {
                    guard let start = pieces.first, let tail = pieces.last else { out.append((c.deviceId, "\(c.name): no copied footage yet", nil, nil, nil)); continue }
                    let head = pieces.filter { $0.clip.startPtsUs - start.clip.startPtsUs < 180_000_000 }
                    guard let first = try? await probe(head) else { out.append((c.deviceId, "\(c.name): no readable scratch audio", nil, nil, nil)); continue }
                    guard first.confidence >= AudioAlign.minimumConfidence else { out.append((c.deviceId, "\(c.name): no clear match. Set the offset by hand.", nil, nil, nil)); continue }
                    let offset = ((first.offsetSeconds - Double(start.clip.startPtsUs) / 1e6) * 10_000).rounded() / 10, span = Double(tail.clip.startPtsUs - start.clip.startPtsUs) / 1e6
                    var drift: Double?
                    if span > 600, tail.clip.durationMs > 10_000, let last = try? await probe([tail]), last.confidence >= AudioAlign.minimumConfidence { drift = ((last.offsetSeconds - first.offsetSeconds - span) / span * 1e7).rounded() / 10 }
                    out.append((c.deviceId, String(format: "%@: starts %.3f s into the master (±5 ms)", c.name, offset / 1000) + (drift.map { ", drift \($0) ppm" } ?? ""), offset, (first.confidence * 10).rounded() / 10, drift))
                }
                return out
            }.value
        } catch { return "The DJ recording could not be read: \(error.localizedDescription)" }
        for r in results where r.2 != nil { studio.edit(sid, camera: r.0) { ($0.audioOffsetMs, $0.audioConfidence, $0.audioDriftPpm) = (r.2, r.3, r.4) } }
        studio.writeSessionFile(sid)
        return results.map(\.1).joined(separator: "\n")
    }

    /// Writes the edit files with the DJ recording cut to the footage.
    @MainActor public static func export(_ studio: Studio, _ sid: String) async -> (message: String, folder: URL?) {
        guard let s = studio.sessions[sid], let file = s.masterAudio, let u = try? studio.destination.resolve(s.folder, "audio", file), Storage.exists(u), let d = try? await AVURLAsset(url: u).load(.duration)
        else { return await studio.exportForEditors(sid, master: nil) }
        return await studio.exportForEditors(sid, master: (u.path, d.seconds * 1000)) { try cut(u, from: $0, length: $1, to: $2) }
    }

    /// Copies one piece, in milliseconds, into a new 24-bit WAV file. The recording itself is never changed.
    static func cut(_ source: URL, from: Double, length: Double, to: URL) throws {
        let input = try AVAudioFile(forReading: source), f = input.processingFormat
        let output = try AVAudioFile(forWriting: to, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: f.sampleRate, AVNumberOfChannelsKey: f.channelCount, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false],
                                     commonFormat: f.commonFormat, interleaved: f.isInterleaved)
        input.framePosition = min(input.length, AVAudioFramePosition((from * f.sampleRate / 1000).rounded()))
        var left = min(input.length - input.framePosition, AVAudioFramePosition((length * f.sampleRate / 1000).rounded()))
        guard left > 0, let buffer = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 65_536) else { throw ProtocolError("NO_AUDIO", "Nothing to cut") }
        while left > 0 {
            try input.read(into: buffer, frameCount: AVAudioFrameCount(min(left, 65_536)))
            guard buffer.frameLength > 0 else { throw ProtocolError("NO_AUDIO", "The recording ended early") }
            try output.write(from: buffer)
            left -= AVAudioFramePosition(buffer.frameLength)
        }
    }

    public static let extensions: Set<String> = ["wav", "aif", "aiff", "flac", "mp3", "m4a"]

    /// The recording in this folder that covers most of the session, and at least half of it. A file ends when it was last changed;
    /// one that changed in the last ten seconds may still be growing.
    static func find(in folder: URL, from: Date, to: Date) -> URL? {
        guard let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var best: (url: URL, seconds: Double)?
        for case let u as URL in all where extensions.contains(u.pathExtension.lowercased()) {
            guard let end = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, end > from, Date().timeIntervalSince(end) > 10,
                  let f = try? AVAudioFile(forReading: u), f.fileFormat.sampleRate > 0 else { continue }
            let start = end.addingTimeInterval(-Double(f.length) / f.fileFormat.sampleRate), common = min(end, to).timeIntervalSince(max(start, from))
            if common >= to.timeIntervalSince(from) / 2, common > best?.seconds ?? 0 { best = (u, common) }
        }
        return best?.url
    }
}
#endif
