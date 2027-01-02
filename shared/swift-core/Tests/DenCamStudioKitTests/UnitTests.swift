#if os(macOS)
import AVFoundation
#endif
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
        // A steady tone in several files: where the files meet is not a sound to compare.
        func hum(_ first: Int) -> [Float] {
            var b = AudioAlign.EnvelopeBuilder(sampleRate: Double(rate))
            for i in 0..<rate * 12 { let k = i % (rate * 4); if i > 0, k == 0 { b.seam() }; b.add(i > 0 && k < 40 ? 0 : Float(sin(Double(i + first) * 0.345))) }
            return b.finish()
        }
        XCTAssertLessThan(AudioAlign.find(master: hum(0), clip: hum(7), near: 0, within: 0.15)?.confidence ?? 99, AudioAlign.minimumConfidence)
    }

    @MainActor func testOldSettingsFilesStillLoad() async throws {
        let s = try JSONDecoder().decode(StudioSettings.self, from: Data(#"{"port": 5000, "future": 1}"#.utf8))
        XCTAssertEqual(s.port, 5000)
        XCTAssertEqual(s.plannedMinutes, 120)
        // Copying during a recording became the normal way once; turning it off afterwards stays.
        var old = try JSONDecoder().decode(StudioSettings.self, from: Data(#"{"copyWhileRecording": false, "copyLimitMBps": 3, "parallelTransfers": 2}"#.utf8))
        XCTAssertTrue(old.copyWhileRecording && old.copyLimitMBps == 0 && old.parallelTransfers == 4)
        old.copyWhileRecording = false
        XCTAssertFalse(try JSONDecoder().decode(StudioSettings.self, from: JSONEncoder().encode(old)).copyWhileRecording)
    }

    #if os(macOS)
    /// A ramp, so that every sample says where it came from.
    private func ramp(_ url: URL, seconds: Int) throws {
        let f = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 2)!, b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(seconds * 8000))!
        b.frameLength = b.frameCapacity
        for c in 0..<2 { for i in 0..<Int(b.frameLength) { b.floatChannelData![c][i] = Float(i) / Float(b.frameLength) } }
        try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]).write(from: b)
    }

    func testMacReadsAndCutsARecordingExactly() async throws {
        let dir = try Repo.temp(), a = dir.appendingPathComponent("set.wav"), out = dir.appendingPathComponent("cut.wav"), r = MacSound()
        try ramp(a, seconds: 100)
        let length = await r.seconds(a), none = await r.seconds(Repo.root.appendingPathComponent("VERSION"))
        XCTAssertEqual(length ?? 0, 100, accuracy: 0.001)
        XCTAssertNil(none)
        let c = try await Sound.cut(r, a, from: 20, length: 30, drift: 0, to: out)
        XCTAssertEqual(c.covered, 30)
        let f = try AVAudioFile(forReading: out), b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
        try f.read(into: b)
        XCTAssertEqual(f.length, 240_000)
        XCTAssertEqual(f.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int, 24)
        XCTAssertEqual(b.floatChannelData![1][0], 0.2, accuracy: 1e-5)
        XCTAssertEqual(b.floatChannelData![0][239_999], 0.5, accuracy: 1e-5)
    }
    #endif

    /// The same evening as in the Windows test; both Studios must place every file on the same frame.
    func testEditorTimeline() throws {
        func item(_ n: String, _ start: Double, _ length: Double, _ upright: Bool = false, _ range: String? = nil, width: Int = 1920) -> EditTimeline.Item {
            .init(path: "/Volumes/My SSD/DenCam/\(n)", name: n, start: start, length: length, width: width == 0 ? 0 : upright ? 1080 : 1920, height: width == 0 ? 0 : upright ? 1920 : 1080, fps: 30, range: range, audio: n != "s1.mp4")
        }
        let one = EditTimeline.SetPlan(title: "Set 1", length: 61_000.4, tracks: [.init(name: "Decks", items: [item("a1.mp4", 0, 61_000)]), .init(name: "Front", items: [item("b1.mp4", 0, 60_500, true)]), .init(name: "Side", items: [item("s1.mp4", 125, 20_000, false, "hlg"), item("s2.mp4", 20_140, 20_000)])],
                                       sounds: [item("a1.wav", 0, 61_000, width: 0)], markers: [(5000, "Sync flash")])
        let two = EditTimeline.SetPlan(title: "Set 2 Anna", length: 10_500, tracks: [.init(name: "Side", items: [item("s3.mp4", 40, 9000)]), .init(name: "Decks", items: [item("a2.mp4", 0, 10_500)]), .init(name: "Empty", items: [])], sounds: [], markers: [])
        XCTAssertNil(EditTimeline("x", sets: [.init(title: "Set 1", length: 0, tracks: [], sounds: [], markers: [])]))
        let with = EditTimeline("Perth & <DJ> Hub", sets: [one, two])!, without = EditTimeline("Perth & <DJ> Hub", sets: [two])!
        XCTAssertEqual(with.tracks.map(\.name), ["Decks", "Front", "Side"])
        XCTAssertEqual(with.tracks.map { with.placed($0).map(\.start) }, [[0, 1860], [0], [4, 604, 1861]])
        XCTAssertEqual(with.placed(with.tracks[2]).map(\.length), [600, 600, 270])
        XCTAssertEqual(with.frames, 2175)
        XCTAssertEqual(with.markers.map { "\(Int($0.at)) \($0.text)" }, ["0 Set 1", "5000 Sync flash", "62000 Set 2 Anna"])
        XCTAssertEqual(with.masters.map(\.length), [61_000])
        XCTAssertTrue(without.markers.isEmpty)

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

    @MainActor func testZoomButtonsChooseTheRightLens() async {
        func lens(_ id: String, _ factor: Double, _ low: Double, _ high: Double, combined: Bool = false, facing: String = "back") -> JSON { ["id": JSON(id), "facing": JSON(facing), "factor": JSON(factor), "minZoom": JSON(low), "maxZoom": JSON(high), "combined": JSON(combined)] }
        func stops(_ lenses: [JSON], _ id: String, _ zoom: Double, _ state: String = "READY") -> [ZoomStop] {
            let c = Camera(PairedCamera(deviceId: "a", publicKey: "", name: "A", model: "", platform: "ios", pairedAt: Date()))
            c.capabilities = ["lenses": .array(lenses)]
            _ = c.accept(["seq": 1, "lensId": JSON(id), "zoom": JSON(zoom), "state": JSON(state)])
            return c.zoomStops
        }
        let phone = [lens("wide", 1, 1, 8), lens("ultra", 0.5, 1, 8), lens("tele", 3, 1, 8), lens("all", 0.5, 1, 16, combined: true), lens("front", 1, 1, 4, facing: "front")]
        var s = stops(phone, "wide", 1)
        XCTAssertEqual(s.map(\.label), ["0.5×", "1×", "2×", "3×"])
        XCTAssertEqual(s.map(\.lensId), ["ultra", "wide", "wide", "tele"])
        XCTAssertEqual(s.map(\.selected), [false, true, false, false])
        s = stops(phone, "wide", 1, "RECORDING") // digital zoom instead of a lens change
        XCTAssertEqual(s.map(\.lensId), ["ultra", "wide", "wide", "wide"])
        XCTAssertEqual(s.map(\.otherLens), [true, false, false, false])
        s = stops(phone, "all", 2, "RECORDING") // one zoom across all cameras
        XCTAssertEqual(s.map(\.zoom), [1, 2, 4, 6])
        XCTAssertFalse(s.contains { $0.otherLens })
        XCTAssertTrue(s[1].selected)
        XCTAssertEqual(stops([lens("0", 1, 0.6, 10, combined: true)], "0", 1).map(\.label), ["0.6×", "1×", "2×"]) // an Android phone with one id for all
        XCTAssertEqual(stops([lens("wide", 1, 1, 8), lens("ultra", 0.5, 1, 2)], "ultra", 1).map(\.lensId), ["ultra", "wide", "wide"])
        XCTAssertEqual(stops(phone, "front", 1).map(\.lensId), ["front", "front"])

        XCTAssertEqual(VideoQuality.of(.standard), .standard)
        XCTAssertEqual(VideoQuality.of(VideoQuality.best.applied(to: .standard)), .best)
    }
}
