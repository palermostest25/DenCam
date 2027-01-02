@testable import DenCamCore
@testable import DenCamStudioKit
import Foundation
import Testing

/// Decodes with ffmpeg, so that everything around it can be tested on any computer.
struct FfmpegSound: SoundReader {
    func seconds(_ url: URL) async -> Double? { (try? JoinerTests.run("ffprobe", ["-v", "error", "-select_streams", "a", "-show_entries", "stream=duration", "-of", "csv=p=0", url.path])).flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
    func read(_ url: URL, monoRate: Double?, _ take: (UnsafeBufferPointer<Float>, Double, Double, Int) throws -> Bool) async throws {
        let info = try JoinerTests.run("ffprobe", ["-v", "error", "-select_streams", "a", "-show_entries", "stream=sample_rate,channels", "-of", "csv=p=0", url.path]).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Int($0) }
        guard info.count == 2 else { throw ProtocolError("NO_AUDIO", "No sound") }
        let rate = monoRate.map { Int($0) } ?? info[0], channels = monoRate == nil ? info[1] : 1
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: JoinerTests.ffmpeg! + "/ffmpeg")
        p.arguments = ["-v", "error", "-i", url.path, "-map", "0:a", "-ar", "\(rate)", "-ac", "\(channels)", "-f", "f32le", "-"]
        p.standardOutput = out
        try p.run()
        defer { p.terminate() }
        var rest = Data(), at = Double(try JoinerTests.run("ffprobe", ["-v", "error", "-select_streams", "a", "-show_entries", "stream=start_time", "-of", "csv=p=0", url.path]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        while true {
            let d = out.fileHandleForReading.availableData
            if d.isEmpty { break }
            rest.append(d)
            let n = rest.count / (4 * channels) * 4 * channels
            let values = [Float](unsafeUninitializedCapacity: n / 4) { b, c in _ = rest.prefix(n).copyBytes(to: b); c = n / 4 }
            rest = Data(rest.dropFirst(n))
            guard try values.withUnsafeBufferPointer({ try take($0, at, Double(rate), channels) }) else { return }
            at += Double(n / 4 / channels) / Double(rate)
        }
    }
}

/// Something with a beat that never repeats, as a stereo WAV file.
struct Music {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func random() -> Float { state = state &* 6364136223846793005 &+ 1442695040888963407; return Float(Double(state >> 33) / Double(1 << 31) * 2 - 1) }
    mutating func make(_ seconds: Int, rate: Int = 48_000) -> [Float] {
        var out = [Float](repeating: 0, count: seconds * rate), at = 0
        while at < out.count { let level = 0.2 + abs(random()) * 0.5; for i in 0..<min(3600, out.count - at) { out[at + i] += random() * level * exp(-Float(i) / 900) }; at += 5400 + Int(abs(random()) * 30_000) }
        return out
    }
    static func write(_ mono: [Float], _ url: URL, rate: Int = 48_000) throws {
        var b = Sound.header(rate: rate, channels: 2, data: mono.count * 6)
        for v in mono { let i = UInt32(bitPattern: Int32(max(-1, min(0.9999, v)) * 8_388_607)); for _ in 0..<2 { b += [UInt8(truncatingIfNeeded: i), UInt8(truncatingIfNeeded: i >> 8), UInt8(truncatingIfNeeded: i >> 16)] } }
        try Data(b).write(to: url)
    }
}

@MainActor @Suite(.serialized) struct EveningTests {
    /// Writes an evening as Studio would have left it after the copies, and opens Studio on it.
    final class Stage {
        let dir: URL, ssd: URL, data: URL
        var memos: [String: Studio.Memo] = [:], event: EventRecord
        init(_ name: String = "Perth DJ Hub") throws {
            dir = try JoinerTests.temp()
            (ssd, data) = (dir.appendingPathComponent("ssd"), dir.appendingPathComponent("studio"))
            try FileManager.default.createDirectory(at: ssd, withIntermediateDirectories: true)
            event = EventRecord(id: UUID().uuidString.lowercased(), name: name, folder: "2026-11-07 20.00 \(name)", started: Date().addingTimeInterval(-600))
        }
        func put<T: Encodable>(_ v: T, _ n: String) throws { try Storage.write(v, to: data.appendingPathComponent(n)) }

        /// A camera whose files were really recorded `truth` ms after the common start, while the clocks say `clock`.
        func camera(_ id: String, _ name: String, _ s: inout SessionRecord, sound: URL, at seconds: Double, length: Double, truth: Double, clock: Double?, size: String = "320x180", state: String = "COMPLETE") throws {
            var c = SessionCamera(deviceId: id, name: name, folder: "0\(s.cameras.count + 1)-\(name)", model: "m")
            (c.started, c.stopConfirmed, c.startOffsetMs, c.clockUncertaintyMs) = (true, true, clock, 30)
            let folder = ssd.appendingPathComponent("DenCam/\(s.folder)/cameras/\(c.folder)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try JoinerTests.run("ffmpeg", ["-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=s=\(size):r=30", "-ss", "\(seconds + truth / 1000)", "-i", sound.path, "-t", "\(length)", "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "30", "-pix_fmt", "yuv420p",
                                               "-c:a", "aac", "-ac", "1", "-ar", "48000", "-f", "segment", "-segment_time", "9.9", "-segment_start_number", "1", "-reset_timestamps", "1", folder.path + "/%06d.mp4"])
            let wh = size.split(separator: "x").map { Int($0)! }
            var clips: [Clip] = [], at: Int64 = 0
            for f in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
                let n = try JoinerTests.times(f).count, ms = Int64(n * 1000 / 30)
                let k = Clip(seq: clips.count + 1, bytes: Storage.size(f), sha256: try Storage.hash(f), startPtsUs: at, startMonoMs: 0, durationMs: ms, width: wh[0], height: wh[1], fps: 30, codec: "h264", rotation: 0, frames: Int64(n), gapBeforeUs: 0, audioCodec: "aac")
                clips.append(k)
                memos[k.clipId] = .init(state: "verified", path: f.path)
                at += ms * 1000
            }
            c.manifest = ["state": JSON(state), "clips": .array(clips.map(\.json))]
            s.cameras.append(c)
        }
        func set(_ n: Int, folder: String? = nil, after: Double = 0) -> SessionRecord {
            var s = SessionRecord(id: UUID().uuidString.lowercased(), name: event.name, started: event.started.addingTimeInterval(after))
            (s.event, s.set, s.folder, s.stopped) = (event.id, n, event.folder + "/Original files/" + (folder ?? "Set \(n)"), s.started.addingTimeInterval(20))
            return s
        }
        @MainActor func open(_ sessions: [SessionRecord], _ change: (inout StudioSettings) -> Void = { _ in }) async throws -> Studio {
            for s in sessions { try put(s, "sessions/\(s.id).json") }
            try put(event, "events/\(event.id).json")
            try put(memos, "transfers.json")
            let studio = Studio(data: data, fingerprint: String(repeating: "a", count: 64))
            studio.reader = FfmpegSound()
            change(&studio.settings)
            try await studio.chooseDestination(ssd)
            return studio
        }
        var top: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: ssd.path + "/DenCam/" + event.folder)) ?? []).sorted() }
        func file(_ n: String) -> URL { ssd.appendingPathComponent("DenCam/\(event.folder)/\(n)") }
        deinit { try? FileManager.default.removeItem(at: dir) }
    }

    /// How much later the same sound comes in `b` than in `a`, in milliseconds.
    static func shift(_ a: URL, _ b: URL) async throws -> Double {
        let r = FfmpegSound()
        let m = try #require(AudioAlign.find(master: try await Sound.envelope(r, b), clip: try await Sound.envelope(r, a)))
        #expect(m.confidence > AudioAlign.minimumConfidence)
        return m.offsetSeconds * 1000
    }

    @Test(.enabled(if: JoinerTests.ffmpeg != nil)) func anEveningBecomesOneFolderOfFilesThatStartTogether() async throws {
        let stage = try Stage(), fm = FileManager.default
        var music = Music(7)
        let wav = stage.dir.appendingPathComponent("room.wav"), exports = stage.dir.appendingPathComponent("exports")
        try Music.write(music.make(150), wav)
        try fm.createDirectory(at: exports, withIntermediateDirectories: true)
        // The clocks are wrong by up to 90 ms, as on bad Wi-Fi. Side stopped and started again within the first set.
        var one = stage.set(1), again = stage.set(1, folder: "Set 1 (2)", after: 12), two = stage.set(2, after: 120)
        try stage.camera("a", "Decks", &one, sound: wav, at: 30, length: 25, truth: 0, clock: 10)
        try stage.camera("b", "Front", &one, sound: wav, at: 30, length: 20, truth: 700, clock: 610)
        try stage.camera("c", "Side", &one, sound: wav, at: 30, length: 9, truth: 300, clock: 330, state: "INTERRUPTED")
        try stage.camera("c", "Side", &again, sound: wav, at: 30, length: 9, truth: 14_000, clock: 14_060)
        try stage.camera("a", "Decks", &two, sound: wav, at: 90, length: 20, truth: 40, clock: 20)
        two.title = "Anna"
        let studio = try await stage.open([one, again, two]) { ($0.soundSource, $0.djFolder) = ("folder", exports.path) }

        // A break: the first two sets are made, and nothing is said about packing up.
        while await studio.finishOnce() {}
        #expect(stage.top == ["Original files", "Set 1 - Decks.mp4", "Set 1 - Front.mp4", "Set 1 - Side.mp4", "Set 2 Anna - Decks.mp4"])
        #expect(studio.paused?.id == stage.event.id)
        #expect(studio.packUp?.done == true)
        for f in ["Front", "Side"] { let ms = try await Self.shift(stage.file("Set 1 - \(f).mp4"), stage.file("Set 1 - Decks.mp4")); #expect(abs(ms) <= 10, "\(f) is off by \(ms) ms") }
        #expect(try JoinerTests.times(stage.file("Set 1 - Side.mp4")).count == 540)

        // The clean sound is exported an hour later from a program Studio cannot control. It covers both sets, and another file is noise.
        var other = Music(99)
        try Music.write(other.make(100), exports.appendingPathComponent("other.wav"))
        try fm.copyItem(at: wav, to: exports.appendingPathComponent("Évening é.wav"))
        for f in ["other.wav", "Évening é.wav"] { try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: exports.appendingPathComponent(f).path) }
        studio.finishEvent()
        var told: [String] = []
        studio.finishedNotice = { told.append($0 + ": " + $1) }
        while await studio.finishOnce() {}
        #expect(stage.top == ["Edit files", "Original files", "Set 1 - Audio.wav", "Set 1 - Decks.mp4", "Set 1 - Front.mp4", "Set 1 - Side.mp4", "Set 2 Anna - Audio.wav", "Set 2 Anna - Decks.mp4"])
        for f in ["Set 1 - Decks", "Set 1 - Front", "Set 2 Anna - Decks"] {
            let ms = try await Self.shift(stage.file(f + ".mp4"), stage.file(String(f.prefix { $0 != "-" }) + "- Audio.wav"))
            #expect(abs(ms) <= 10, "\(f) is off by \(ms) ms")
        }
        let length = await studio.reader!.seconds(stage.file("Set 1 - Audio.wav"))!, video = try JoinerTests.times(stage.file("Set 1 - Decks.mp4")).max()!
        #expect(abs(length - video - 1.0 / 30) < 0.1)
        #expect(try fm.contentsOfDirectory(atPath: stage.file("Original files/Sound").path) == ["Évening é.wav"]) // one copy for both sets
        #expect(told.count == 1 && told[0].contains("The clean sound is cut to every set"), "\(told)")

        let edit = stage.file("Edit files"), folder = edit.appendingPathComponent(try #require(fm.contentsOfDirectory(atPath: edit.path).first))
        #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == ["DaVinci Resolve.fcpxml", "Final Cut Pro.fcpxml", "Premiere Pro.xml"])
        for f in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let t = try String(contentsOf: f, encoding: .utf8)
            for n in stage.top where n.hasPrefix("Set") { #expect(t.contains(n.replacingOccurrences(of: " ", with: "%20")), "\(n) is missing in \(f.lastPathComponent)") }
            #expect(!t.contains("000001.mp4"))
        }
        // Nothing is made twice, also after a restart.
        let second = await { let s = Studio(data: stage.data, fingerprint: String(repeating: "a", count: 64)); s.reader = FfmpegSound(); s.settings = studio.settings; await s.refreshDestination(); return s }() as Studio
        #expect(await second.finishOnce() == false)
        // Once more under other names: the old files stay.
        #expect(second.canMakeAgain(second.events[stage.event.id]!))
        second.settings.namePattern = "{camera} {set}"
        second.makeAgain(second.events[stage.event.id]!)
        while await second.finishOnce() {}
        #expect(stage.top.contains("Decks Set 1.mp4") && stage.top.contains("Audio Set 2 Anna.wav") && stage.top.contains("Set 1 - Decks.mp4"))
    }

    @Test(.enabled(if: JoinerTests.ffmpeg != nil)) func separateFilesGoOnlyWhenAskedAndOnlyAfterTheCheck() async throws {
        let stage = try Stage("Å/B: \"x\"?")
        stage.event.folder = "2026-11-07 20.00 " + FileNames.clean(stage.event.name)
        var music = Music(3), one = stage.set(1)
        let wav = stage.dir.appendingPathComponent("room.wav")
        try Music.write(music.make(60), wav)
        try stage.camera("a", "Decks", &one, sound: wav, at: 5, length: 25, truth: 0, clock: 0)
        let studio = try await stage.open([one]) { $0.keepPieces = false }
        while await studio.finishOnce() {}
        #expect(stage.top == ["Original files", "Set 1 - Decks.mp4"])
        #expect(studio.transferList.allSatisfy { $0.path == stage.file("Set 1 - Decks.mp4").path && $0.state == .verified })
        #expect(FileManager.default.enumerator(atPath: stage.file("Original files").path)!.allObjects.contains { ($0 as! String).hasSuffix(".mp4") } == false)
        // Sound that is added later still finds its place, from the finished file.
        let answer = await studio.addSound(wav, to: studio.events[stage.event.id]!)
        #expect(answer.contains("Set 1"), "\(answer)")
        while await studio.finishOnce() {}
        #expect(abs(try await Self.shift(stage.file("Set 1 - Decks.mp4"), stage.file("Set 1 - Audio.wav"))) <= 10)
        #expect(!studio.canMakeAgain(studio.events[stage.event.id]!))
    }

    @Test(.enabled(if: JoinerTests.ffmpeg != nil)) func soundIsCutExactlyPaddedAndStretched() async throws {
        let dir = try JoinerTests.temp(), r = FfmpegSound(), a = dir.appendingPathComponent("a.wav"), rate = 48_000
        defer { try? FileManager.default.removeItem(at: dir) }
        // A ramp, so that every sample says where it came from.
        try Music.write((0..<20 * rate).map { Float($0) / Float(20 * rate) }, a)
        func cut(_ from: Double, _ length: Double, _ drift: Double) async throws -> ([Float], Sound.Cut) {
            let out = dir.appendingPathComponent(UUID().uuidString + ".wav"), c = try await Sound.cut(r, a, from: from, length: length, drift: drift, to: out)
            var v: [Float] = []
            try await r.read(out, monoRate: nil) { s, _, _, n in for i in stride(from: 0, to: s.count, by: n) { v.append(s[i]) }; return true }
            #expect(v.count == Int(length * Double(rate)))
            return (v, c)
        }
        var (v, c) = try await cut(5, 10, 0)
        #expect(abs(v[0] - 0.25) < 1e-6 && abs(v[479_999] - Float(719_999) / 960_000) < 1e-6)
        #expect(c.covered == 10)
        (v, c) = try await cut(-2, 30, 0) // begins before and ends after the recording
        #expect(v[95_999] == 0 && abs(v[96_000 + 48_000] - 0.05) < 1e-6 && v[96_000 + 960_000] == 0 && c.covered == 20)
        (v, c) = try await cut(1, 15, 0.0015) // a recorder that runs 1500 ppm fast
        for t in [1.0, 7.5, 14.9] { #expect(abs(Double(v[Int(t * 48_000)]) - (1 + t * 1.0015) / 20) < 2e-6, "at \(t)") }
        let none = try await cut(100, 3, 0)
        #expect(none.1.peak == 0 && none.1.covered == 0)
    }

    @Test func namesAreSafeEverywhere() {
        #expect(FileNames.clean("a/b:c*?\"<>|  d. ") == "a b c d")
        #expect(FileNames.clean("../..") == "..".trimmingCharacters(in: ["."]) || !FileNames.clean("../..").contains("/"))
        #expect(FileNames.clean("con") == "_con" && FileNames.clean("…", "x") == "…" && FileNames.clean("//", "x") == "x")
        #expect(FileNames.clean(String(repeating: "é", count: 200)).utf8.count <= 100)
        let d = Date(timeIntervalSince1970: 0)
        #expect(FileNames.file("{set} - {camera}", event: "E", set: "Set 1", camera: "Decks", at: d) == "Set 1 - Decks")
        #expect(FileNames.file("{event}", event: "E", set: "Set 1", camera: "Decks", at: d) == "E - Set 1 - Decks")
        #expect(FileNames.file("", event: "E", set: "Set 1", camera: "Decks", at: d) == "Set 1 - Decks")
        #expect(FileNames.free("a", ".mp4") { ["a.mp4", "a (2).mp4"].contains($0) } == "a (3).mp4")
    }
}

/// A stand-in with the same behaviour by default. DENCAM_AUDACITY=real uses the Audacity 3 that is open on this computer.
@MainActor @Suite(.serialized) struct AudacityTests {
    nonisolated static let python = ProcessInfo.processInfo.environment["DENCAM_PYTHON"] ?? "/usr/bin/python3", real = ProcessInfo.processInfo.environment["DENCAM_AUDACITY"] == "real"
    final class Fake {
        let p = Process(), base: String, window: URL
        init(_ dir: URL, room: URL? = nil, _ extra: [String] = []) throws {
            (base, window) = ("/tmp/dencam-fake-\(UUID().uuidString.prefix(8))", dir.appendingPathComponent("window"))
            let out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env") // the name alone is enough in CI
            p.arguments = [AudacityTests.python, "-u", Repo.root.appendingPathComponent("tools/dencam_ref/fake_audacity.py").path, "--base", base, "--window", window.path] + (room.map { ["--room", $0.path] } ?? []) + extra
            p.standardOutput = out
            try p.run()
            _ = out.fileHandleForReading.availableData
        }
        func end() { guard p.processIdentifier > 0 else { return }; kill(p.processIdentifier, SIGKILL); p.waitUntilExit() } // a child here inherits a mask that blocks SIGTERM
        deinit { end(); for d in ["to", "from"] { unlink("\(base).\(d).\(getuid())") } }
    }
    /// Reads the header itself: WAV, or AIFF as Audacity writes it on a Mac.
    static func header(_ url: URL) throws -> (bits: Int, seconds: Double) {
        let b = [UInt8](try Data(contentsOf: url)), aiff = b.starts(with: Array("FORM".utf8))
        func number(_ i: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 | Int(b[i + $1]) << (8 * (aiff ? n - 1 - $1 : $1)) } }
        var at = 12, bits = 0, rate = 1
        while at + 8 <= b.count {
            let name = String(decoding: b[at..<at + 4], as: UTF8.self), size = number(at + 4, 4)
            if name == "fmt " { (rate, bits) = (number(at + 16, 4), number(at + 22, 2)) }
            if name == "data" { return (bits, Double(size) / Double(rate)) }
            if name == "COMM" { return (number(at + 14, 2), Double(number(at + 10, 4)) / Double(number(at + 18, 4) >> (31 - (number(at + 16, 2) - 16383)))) }
            at += 8 + size + size % 2
        }
        throw ProtocolError("SOUND", "No sound in \(b.count) bytes that begin with \(b.prefix(64))")
    }
    func until(_ seconds: Double, _ done: () -> Bool) async throws { let end = Date() + seconds; while !done() { try #require(Date() < end, "Timed out"); try await Task.sleep(for: .milliseconds(50)) } }

    @Test func recordsStopsAndExports() async throws {
        let dir = try JoinerTests.temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = Self.real ? nil : try Fake(dir), link = AudacityLink(base: fake?.base), out = dir.appendingPathComponent("é set.\(AudacityLink.fileType)")
        #expect(await link.present())
        let a = try await link.begin()
        for _ in 0..<2 { try await Task.sleep(for: .seconds(1)); try await link.keepGoing() } // does not interrupt it
        try await link.stop()
        let clips = try await link.recorded(a), c = try #require(clips.first)
        #expect(clips.count == 1 && c.end - c.start > 1.8, "\(clips)")
        #expect(try await link.find(c) == c)
        try await link.export(c, to: out)
        let b = try await link.begin()
        try await Task.sleep(for: .seconds(1))
        try await link.stop()
        try await link.stop() // harmless
        try await link.keepGoing() // starts again when it was stopped
        try await Task.sleep(for: .seconds(1))
        try await link.stop()
        #expect(try await link.recorded(b).count == 2)
        let got = try Self.header(out)
        #expect(got.bits == 24 && abs(got.seconds - (c.end - c.start)) < 0.1, "\(got)")
        #if os(macOS)
        #expect(abs((await MacSound().seconds(out) ?? 0) - got.seconds) < 0.01)
        if Self.real { // what the sound card played, 24 bits deep
            var peak: Float = 0
            try await MacSound().read(out, monoRate: nil) { s, _, _, _ in for v in s { peak = max(peak, abs(v)) }; return true }
            #expect(peak > 0.05, "\(peak)")
        }
        #endif
        if let fake {
            try Data().write(to: fake.window)
            await #expect(throws: (any Error).self) { _ = try await link.send("GetInfo: Type=Tracks", timeout: 0.5) }
            try FileManager.default.removeItem(at: fake.window)
            #expect(try await link.clips().count == 3) // the late answer about tracks is not taken for this one
            fake.end()
            await #expect(throws: (any Error).self) { _ = try await link.clips() }
            #expect(await link.present() == false)
        }
    }

    /// Two sets with a break, the first one recorded through a window that was open in Audacity, all by ear.
    @Test(.enabled(if: JoinerTests.ffmpeg != nil && !real)) func audacityFollowsTheSets() async throws {
        let stage = try EveningTests.Stage(), wav = stage.dir.appendingPathComponent("room.wav")
        var music = Music(5)
        try Music.write(music.make(90), wav)
        var one = stage.set(1), two = stage.set(2, after: 30)
        for (s, at) in [(0, 2.0), (1, 30.0)] {
            if s == 0 { try stage.camera("a", "Decks", &one, sound: wav, at: at, length: 18, truth: 0, clock: 0) } else { try stage.camera("a", "Decks", &two, sound: wav, at: at, length: 18, truth: 0, clock: 0) }
        }
        let studio = try await stage.open([one, two]) { $0.soundSource = "audacity" }
        let fake = try Fake(stage.dir, room: wav), born = Date()
        studio.audacity = AudacityLink(base: fake.base)
        try Data().write(to: fake.window)
        studio.update(one.id) { $0.active = true }
        studio.soundStart(one.id)
        try await until(10) { if case .problem = studio.sound { true } else { false } }
        #expect(studio.soundConditions().first?.message.contains("open window") == true)
        try FileManager.default.removeItem(at: fake.window)
        studio.soundCheckedAt = 0
        studio.watchSound(Clock.now)
        try await until(10) { studio.sound == .recording }
        #expect(studio.soundConditions().isEmpty)
        try await Task.sleep(for: .seconds(max(1, 21 - Date().timeIntervalSince(born))))
        studio.update(one.id) { $0.active = false }
        studio.soundEnd(one.id)
        try await until(10) { studio.sound == .off }
        // The next set starts at once. Its recording is a new clip.
        try await Task.sleep(for: .seconds(max(0, 28 - Date().timeIntervalSince(born))))
        studio.update(two.id) { $0.active = true }
        studio.soundStart(two.id)
        try await until(10) { studio.sound == .recording }
        try await Task.sleep(for: .seconds(max(1, 49 - Date().timeIntervalSince(born))))
        studio.update(two.id) { $0.active = false }
        studio.settings.soundSource = "off" // changed in the middle: what Studio started it still ends and fetches
        studio.finishEvent()
        try await until(10) { studio.sound == .off }
        while await studio.finishOnce() {}
        #expect(stage.top == ["Edit files", "Original files", "Set 1 - Audio.wav", "Set 1 - Decks.mp4", "Set 2 - Audio.wav", "Set 2 - Decks.mp4"])
        let sounds = [one.id, two.id].compactMap { studio.sessions[$0]?.sounds?.first }
        #expect(sounds.allSatisfy { $0.heard == true }, "\(sounds)")
        #expect(abs(try await EveningTests.shift(stage.file("Set 2 - Decks.mp4"), stage.file("Set 2 - Audio.wav"))) <= 10)
    }

    /// One recording for the whole evening. It survives the break, and dying once in between.
    @Test(.enabled(if: JoinerTests.ffmpeg != nil && !real)) func oneRecordingForAllSets() async throws {
        let stage = try EveningTests.Stage()
        let studio = try await stage.open([stage.set(1), stage.set(2, after: 30)]) { ($0.soundSource, $0.soundThroughBreaks) = ("audacity", true) }
        let fake = try Fake(stage.dir, ["--dead-after", "3"]), ids = studio.sessionList.reversed().map(\.id)
        studio.audacity = AudacityLink(base: fake.base)
        studio.update(ids[0]) { $0.active = true }
        studio.soundStart(ids[0])
        try await until(10) { studio.sound == .recording }
        try await Task.sleep(for: .seconds(4))
        for _ in 0..<2 { studio.soundCheckedAt = 0; studio.watchSound(Clock.now); await studio.soundWork?.value }
        #expect(studio.sound == .recording)
        #expect(studio.sessions[ids[0]]?.sounds?.count == 1)
        studio.update(ids[0]) { $0.active = false }
        studio.soundEnd(ids[0])
        await studio.soundWork?.value
        try await Task.sleep(for: .seconds(1))
        #expect(studio.sound == .recording) // goes on through the break
        studio.update(ids[1]) { $0.active = true }
        studio.soundStart(ids[1])
        #expect(studio.sessions[ids[1]]?.sounds?.first?.take == studio.sessions[ids[0]]?.sounds?.last?.take)
        studio.update(ids[1]) { $0.active = false }
        studio.events.keys.forEach { id in studio.update(event: id) { $0.closed = Date() } }
        studio.soundEnd(ids[1])
        try await until(10) { studio.sound == .off }
        // It died once, so the evening consists of two clips, and every set knows both.
        for id in ids { #expect(studio.sessions[id]?.sounds?.compactMap(\.clip).count == 2, "\(studio.sessions[id]?.sounds ?? [])") }
    }

    @Test(.enabled(if: JoinerTests.ffmpeg != nil && !real)) func theTestButtonSaysWhatIsWrong() async throws {
        let stage = try EveningTests.Stage(), wav = stage.dir.appendingPathComponent("room.wav"), studio = try await stage.open([]) { $0.soundSource = "audacity" }
        var music = Music(5)
        try Music.write(music.make(20), wav)
        studio.audacity = AudacityLink(base: "/tmp/dencam-nothing-here")
        #expect(await studio.testSound().text.contains("mod-script-pipe"))
        let deaf = try Fake(stage.dir)
        studio.audacity = AudacityLink(base: deaf.base)
        #expect(await studio.testSound().text.contains("hears nothing"))
        let good = try Fake(stage.dir, room: wav)
        studio.audacity = AudacityLink(base: good.base)
        let r = await studio.testSound()
        #expect(r.ok && r.text.contains("dB"), "\(r.text)")
    }
}
