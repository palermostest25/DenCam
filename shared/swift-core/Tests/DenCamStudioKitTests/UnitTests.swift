import DenCamCore
@testable import DenCamStudioKit
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import XCTest

enum Repo {
    static let root: URL = {
        var u = URL(fileURLWithPath: #filePath)
        while !FileManager.default.fileExists(atPath: u.appendingPathComponent("VERSION").path) { u.deleteLastPathComponent() }
        return u
    }()
    static func temp() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("dencam-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static func clip(extra: Int = 0) throws -> Data {
        var d = try Data(contentsOf: root.appendingPathComponent("tools/fixtures/clip.mp4"))
        if extra > 0 {
            withUnsafeBytes(of: UInt32(extra).bigEndian) { d.append(contentsOf: $0) }
            d.append(contentsOf: "free".utf8)
            d.append(contentsOf: (0..<extra - 8).map { UInt8(truncatingIfNeeded: ($0 &* 31) >> 3) })
        }
        return d
    }
}

final class UnitTests: XCTestCase {
    @MainActor func testOfferIsSingleUseLimitedAndExpires() async throws {
        let book = PairingBook(url: try Repo.temp().appendingPathComponent("c.json")), fp = String(repeating: "a", count: 64)
        var o = book.create(hosts: ["1.2.3.4"], port: 1, fingerprint: fp, name: "x")
        XCTAssertNotNil(PairOffer(o.uri))
        XCTAssertTrue(book.redeem(token: nil, code: " \(o.code.prefix(4).lowercased())-\(o.code.dropFirst(4))"))
        XCTAssertFalse(book.redeem(token: o.token, code: nil))
        o = book.create(hosts: ["1.2.3.4"], port: 1, fingerprint: fp, name: "x")
        for _ in 0..<5 { XCTAssertFalse(book.redeem(token: nil, code: "WRONG234")) }
        XCTAssertFalse(book.redeem(token: o.token, code: nil))
        o = book.create(hosts: ["1.2.3.4"], port: 1, fingerprint: fp, name: "x")
        book.now = { Date() + 360 }
        XCTAssertFalse(book.redeem(token: o.token, code: nil))
    }

    private func info(_ d: Data) -> Clip { Clip(seq: 1, bytes: Int64(d.count), sha256: DenCam.sha256(d), startPtsUs: 0, startMonoMs: 0, durationMs: 1000, width: 1, height: 1, fps: 1, codec: "h264", rotation: 0, frames: 1, gapBeforeUs: 0, audioCodec: nil) }
    @MainActor private func code(_ body: () async throws -> Void) async -> String? { do { try await body(); return nil } catch { return (error as? ProtocolError)?.code ?? "\(error)" } }

    @MainActor func testPartialFileResumesAndDistrustsDamagedStaging() async throws {
        let data = try Repo.clip(extra: 5_000_000), url = try Repo.temp().appendingPathComponent("a/000001.mp4"), n = 1_000_000
        func send(_ p: PartialFile, _ count: Int) async throws {
            for _ in 0..<count {
                let at = Int(await p.offset), piece = data[at..<min(at + n, data.count)]
                try await p.append(at: Int64(at), Data(piece), sha256: DenCam.sha256(Data(piece)))
            }
        }
        var p = try await PartialFile(final: url, clip: info(data))
        try await send(p, 3)
        let first = p
        let bad = await code { try await first.append(at: 0, data.prefix(n), sha256: "x") }, hash = await code { try await first.append(at: 3_000_000, data.prefix(n), sha256: String(repeating: "0", count: 64)) }
        XCTAssertEqual([bad, hash], ["BAD_OFFSET", "CHUNK_HASH"])
        await p.close()
        let f = try FileHandle(forUpdating: url.appendingPathExtension("part")) // bit rot in the second chunk
        try f.seek(toOffset: UInt64(n + 5))
        try f.write(contentsOf: Data([data[n + 5] ^ 1]))
        try f.close()
        p = try await PartialFile(final: url, clip: info(data))
        let offset = await p.offset
        XCTAssertEqual(offset, Int64(n))
        try await send(p, 5)
        try await p.finish()
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["000001.mp4"])
    }

    @MainActor func testTruncatedMediaIsNeverPublished() async throws {
        let data = Data(try Repo.clip().dropLast(500)), url = try Repo.temp().appendingPathComponent("000001.mp4")
        let p = try await PartialFile(final: url, clip: info(data))
        try await p.append(at: 0, data, sha256: DenCam.sha256(data))
        let result = await code { try await p.finish() }
        XCTAssertEqual(result, "FILE_HASH")
        XCTAssertFalse(Storage.exists(url))
    }

    @MainActor func testDestinationRejectsAnotherDriveAtTheSamePathAndPathEscapes() async throws {
        let dir = try Repo.temp(), ssd = dir.appendingPathComponent("ssd"), away = dir.appendingPathComponent("away"), fm = FileManager.default
        try fm.createDirectory(at: ssd, withIntermediateDirectories: true)
        let d = Destination(settings: dir.appendingPathComponent("d.json"))
        XCTAssertEqual(d.check().status, .notChosen)
        try d.choose(ssd)
        XCTAssertEqual(d.check().status, .ready)
        XCTAssertEqual(d.check(needed: .max / 2).status, .lowSpace)
        XCTAssertThrowsError(try d.resolve("..", "x"))
        XCTAssertThrowsError(try d.resolve("s", "../../../x"))
        // A copy elsewhere keeps the marker; a new folder at the old path does not have it.
        try fm.moveItem(at: ssd, to: away)
        #if !os(macOS)
        XCTAssertEqual(d.check().status, .missing)
        #endif
        try fm.createDirectory(at: ssd, withIntermediateDirectories: true)
        #if os(macOS)
        XCTAssertNotEqual(d.folder?.standardizedFileURL, d.check().status == .ready ? ssd.standardizedFileURL : nil) // the bookmark may follow the real folder, never the impostor
        #else
        XCTAssertEqual(d.check().status, .wrongDrive)
        #endif
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: ssd.path), [])
        try fm.removeItem(at: ssd)
        try fm.moveItem(at: away, to: ssd)
        XCTAssertEqual(Destination(settings: dir.appendingPathComponent("d.json")).check().status, .ready)
    }

    @MainActor func testAlertsDeduplicateEscalateRepeatAndClear() async {
        let board = AlertBoard()
        board.repeatMs = 1000
        var sent: [Severity] = []
        board.notify = { sent.append($0.severity) }
        func c(_ s: Severity) -> [Condition] { [Condition("k", "Cam", s, "m")] }
        board.update(c(.warning), now: 0)
        board.update(c(.warning), now: 5000)
        XCTAssertEqual(sent, [.warning])
        board.update(c(.critical), now: 5100)
        board.update(c(.critical), now: 5200)
        XCTAssertEqual(sent.count, 2)
        board.update(c(.critical), now: 6200)
        XCTAssertEqual(sent.count, 3)
        board.acknowledge("k")
        board.update(c(.critical), now: 9000)
        XCTAssertEqual(sent.count, 3)
        board.update([], now: 9100)
        XCTAssertTrue(board.active.isEmpty)
    }

    @MainActor func testAlignmentFindsOffsetInNoiseAndRejectsUnrelatedAudio() async {
        var seed: UInt64 = 7
        func random() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(Double(seed >> 33) / Double(1 << 31) * 2 - 1) }
        let rate = 8000
        func music(_ seconds: Int) -> [Float] {
            var out = [Float](repeating: 0, count: seconds * rate), at = 0
            while at < out.count { let level = 0.3 + abs(random()) * 0.7; for i in 0..<min(600, out.count - at) { out[at + i] += random() * level * exp(-Float(i) / 150) }; at += 900 + Int(abs(random()) * 5000) }
            return out
        }
        let master = music(120), start = 41 * rate + 1234
        let clip = master[start..<start + 30 * rate].map { $0 * 0.2 + random() * 0.03 }
        let m = AudioAlign.find(master: AudioAlign.envelope(master, sampleRate: Double(rate)), clip: AudioAlign.envelope(clip, sampleRate: Double(rate)))
        XCTAssertEqual(m?.offsetSeconds ?? 0, Double(start) / Double(rate), accuracy: 0.011)
        XCTAssertGreaterThan(m?.confidence ?? 0, AudioAlign.minimumConfidence)
        let other = AudioAlign.find(master: AudioAlign.envelope(master, sampleRate: Double(rate)), clip: AudioAlign.envelope(music(30), sampleRate: Double(rate)))
        XCTAssertLessThan(other?.confidence ?? 99, AudioAlign.minimumConfidence)
    }

    @MainActor func testOldSettingsFilesStillLoad() async throws {
        let s = try JSONDecoder().decode(StudioSettings.self, from: Data(#"{"port": 5000, "future": 1}"#.utf8))
        XCTAssertEqual(s.port, 5000)
        XCTAssertEqual(s.plannedMinutes, 120)
        XCTAssertFalse(s.copyWhileRecording)
    }

    /// The same session as in the Windows test; both Studios must place every clip on the same frame.
    @MainActor func testEditorTimeline() async throws {
        func clip(_ camera: Int, _ seq: Int, _ start: Int64, _ length: Int64, _ gap: Int64 = 0, _ range: String? = nil) -> Clip {
            Clip(clipId: String(format: "00000000-0000-4000-8000-%06d%06d", camera, seq), seq: seq, bytes: 1, sha256: String(repeating: "a", count: 64), startPtsUs: start * 1000, startMonoMs: 0, durationMs: length, width: 1920, height: 1080, fps: 30,
                 codec: "hevc", rotation: camera == 2 ? 90 : 0, frames: 1, gapBeforeUs: gap, audioCodec: camera == 3 ? nil : "aac", dynamicRange: range)
        }
        func camera(_ n: Int, _ name: String, _ clips: [Clip]) -> SessionCamera {
            var c = SessionCamera(deviceId: "\(n)", name: name, folder: "0\(n)", model: "m")
            c.manifest = ["clips": .array(clips.map(\.json))]
            return c
        }
        var s = SessionRecord(id: "00000000-0000-4000-8000-000000000000", name: "Perth & <DJ> Hub", started: Date(timeIntervalSince1970: 0))
        s.cameras = [camera(1, "Decks", [clip(1, 1, 0, 60_000), clip(1, 2, 60_000, 60_000), clip(1, 3, 125_000, 10_000, 5_000_000)]), camera(2, "Front", [clip(2, 1, 0, 60_000), clip(2, 2, 60_000, 60_000)]), camera(3, "Side", [clip(3, 1, 0, 60_000, 0, "hlg")])]
        (s.cameras[0].startOffsetMs, s.cameras[0].audioOffsetMs, s.cameras[0].audioDriftPpm) = (20, 90_020, 100)
        (s.cameras[1].startOffsetMs, s.cameras[1].manualOffsetMs) = (50, 100)
        s.cues = [5000]
        var files = Dictionary(uniqueKeysWithValues: s.cameras.flatMap { c in c.clips.map { ($0.clipId, "/Volumes/My SSD/DenCam/\(c.folder)/\($0.file)") } })
        XCTAssertNil(EditTimeline(s, files: [:], master: nil))

        let with = EditTimeline(s, files: files, master: ("/Volumes/My SSD/DenCam/audio/dj-master.wav", 600_000))!
        XCTAssertEqual(with.tracks.map { with.placed($0).map(\.start) }, [[2701, 4501, 6451], [2705, 4505], [2700]]) // Side has no match and sits at the common start
        XCTAssertEqual(with.placed(with.tracks[0]).map(\.length), [1800, 1800, 300])
        XCTAssertEqual(with.frames, 18_000)
        XCTAssertEqual(with.markers.map { Int($0.at) }, [95_000, 215_032])

        files[s.cameras[2].clips[0].clipId] = nil // not copied yet
        let without = EditTimeline(s, files: files, master: nil)!
        XCTAssertEqual(without.tracks.map(\.name), ["Decks", "Front"])
        XCTAssertEqual(without.placed(without.tracks[1]).map(\.start), [4, 1804])

        let texts = [with.fcpxml(multicam: false), with.fcpxml(multicam: true), with.premiere(), without.fcpxml(multicam: true)]
        for t in texts {
            XCTAssertTrue(XMLParser(data: Data(t.utf8)).parse(), t)
            XCTAssertTrue(t.contains("Perth &amp; &lt;DJ&gt; Hub"))
            XCTAssertTrue(t.contains("My%20SSD"))
        }
        if let out = ProcessInfo.processInfo.environment["DENCAM_EXPORT_SAMPLES"] {
            for (n, t) in zip(["resolve-timeline.fcpxml", "final-cut-multicam.fcpxml", "premiere.xml"], texts) { try Data(t.utf8).write(to: URL(fileURLWithPath: out).appendingPathComponent(n)) }
        }
    }
}
