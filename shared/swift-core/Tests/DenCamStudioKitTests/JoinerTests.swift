import DenCamCore
@testable import DenCamStudioKit
import Foundation
import Testing

/// Real files, real decoder: ffmpeg makes the pieces and reads the result.
@Suite struct JoinerTests {
    static let ffmpeg = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].first { FileManager.default.isExecutableFile(atPath: $0 + "/ffmpeg") }

    static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ffmpeg! + "/" + tool)
        p.arguments = args
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, "\(tool) \(args.joined(separator: " "))")
        return String(decoding: d, as: UTF8.self)
    }

    /// Cuts one continuous recording into files of two seconds, like a phone does.
    static func pieces(_ dir: URL, codec: [String] = ["-c:v", "libx264", "-bf", "0"], extra: [String] = []) throws -> [Joiner.Piece] {
        _ = try run("ffmpeg", ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=30:d=6", "-f", "lavfi", "-i", "sine=f=440:r=48000:d=6"] + codec + ["-pix_fmt", "yuv420p", "-g", "30", "-c:a", "aac", "-ac", "1"] + extra
            + ["-f", "segment", "-segment_time", "1.9", "-reset_timestamps", "1", dir.path + "/%d.mp4"])
        return (0..<3).map { .init(url: dir.appendingPathComponent("\($0).mp4"), startUs: Int64($0) * 2_000_000, durationUs: 2_000_000) }
    }

    static func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func hashes(_ u: URL) throws -> [String] { try run("ffmpeg", ["-v", "error", "-i", u.path, "-map", "0:v", "-fps_mode", "passthrough", "-f", "framemd5", "-"]).split(separator: "\n").filter { !$0.hasPrefix("#") }.map { String($0.split(separator: ",").last!).trimmingCharacters(in: .whitespaces) } }
    static func times(_ u: URL, _ stream: String = "v") throws -> [Double] { try run("ffprobe", ["-v", "error", "-select_streams", stream, "-show_entries", "packet=pts_time", "-of", "csv=p=0", u.path]).split(whereSeparator: { "\n,".contains($0) }).compactMap { Double($0) } }

    @Test(.enabled(if: ffmpeg != nil), arguments: [["-c:v", "libx264", "-bf", "0"], ["-c:v", "libx264", "-bf", "2"], ["-c:v", "libx265", "-bf", "0", "-tag:v", "hvc1", "-x265-params", "log-level=none"]])
    func everyPictureSurvives(codec: [String]) throws {
        let dir = try Self.temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        var p = try Self.pieces(dir, codec: codec)
        for i in 1..<3 { p[i].startUs = p[i - 1].startUs + Int64((try Self.times(p[i - 1].url).max()! - Self.times(p[i - 1].url).min()! + 1.0 / 30) * 1e6) } // what a phone measures
        let out = dir.appendingPathComponent("out.mp4")
        let r = try Joiner.join(p, to: out)
        #expect(r.frames == 180)
        #expect(MP4.isComplete(out))
        let before = try p.flatMap { try Self.hashes($0.url) }, after = try Self.hashes(out)
        #expect(before == after)
        // Every picture is shown when its own file says so, counted from the first picture in that file.
        let want = try p.flatMap { q in let o = try Self.times(q.url).sorted(); return o.map { $0 - o[0] + Double(q.startUs) / 1e6 } }, t = try Self.times(out).sorted()
        #expect(t.count == 180 && t[0] == 0)
        #expect(t.indices.dropFirst().allSatisfy { abs(t[$0] - want[$0]) < 0.002 })
        #expect(throws: (any Error).self) { try Joiner.join(p, to: out) } // never replaces a file
    }

    @Test(.enabled(if: ffmpeg != nil)) func leadAndGapKeepTheirTime() throws {
        let dir = try Self.temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        var p = try Self.pieces(dir)
        p[2].startUs += 1_500_000 // something was lost before the last file
        let out = dir.appendingPathComponent("out.mp4"), r = try Joiner.join(p, leadUs: 250_000, to: out)
        #expect(r.durationUs == 7_750_000)
        let t = try Self.times(out)
        #expect(t[0] == 0)
        #expect(abs(t[1] - (0.25 + 1.0 / 30)) < 0.023)
        #expect(abs(t[120] - 5.75) < 0.023)
        // The sound starts after the same quarter of a second and after the same hole, to within one packet.
        let wav = dir.appendingPathComponent("a.wav")
        _ = try Self.run("ffmpeg", ["-v", "error", "-y", "-i", out.path, "-ac", "1", "-c:a", "pcm_s16le", "-f", "s16le", wav.path])
        let raw = try Data(contentsOf: wav), s = raw.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        func loud(_ at: Double) -> Bool { let i = Int(at * 48000); return s[i..<min(s.count, i + 480)].contains { abs(Int($0)) > 1000 } }
        #expect(!loud(0.1)); #expect(!loud(0.2)); #expect(loud(0.3)); #expect(loud(4.1)); #expect(!loud(4.4)); #expect(!loud(5.6)); #expect(loud(5.85)); #expect(loud(7.5))
    }

    @Test func refusesWhatIsNotAVideo() throws {
        let dir = try Self.temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bad = dir.appendingPathComponent("1.mp4"), out = dir.appendingPathComponent("out.mp4")
        try Data("not a video at all, not even close".utf8).write(to: bad)
        #expect(throws: (any Error).self) { try Joiner.join([.init(url: bad, startUs: 0, durationUs: 1)], to: out) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["1.mp4"])
    }
}
