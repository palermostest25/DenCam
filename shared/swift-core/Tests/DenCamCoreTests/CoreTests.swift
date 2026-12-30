@testable import DenCamCore
import Foundation
import XCTest

enum Repo {
    static let root: URL = {
        var u = URL(fileURLWithPath: #filePath)
        while !FileManager.default.fileExists(atPath: u.appendingPathComponent("VERSION").path) { u.deleteLastPathComponent() }
        return u
    }()
    static func vector(_ name: String) throws -> JSON { try JSONDecoder().decode(JSON.self, from: Data(contentsOf: root.appendingPathComponent("protocol/conformance/\(name).json"))) }
    static func temp() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("dencam-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    /// A real MP4, optionally padded with a valid free box.
    static func clip(extra: Int = 0) throws -> Data {
        var d = try Data(contentsOf: root.appendingPathComponent("tools/fixtures/clip.mp4"))
        if extra > 0 {
            withUnsafeBytes(of: UInt32(extra).bigEndian) { d.append(contentsOf: $0) }
            d.append(contentsOf: "free".utf8)
            d.append(contentsOf: (0..<extra - 8).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        }
        return d
    }
}

func bytes(_ hex: String) -> Data {
    let h = Array(hex)
    return Data(stride(from: 0, to: h.count, by: 2).map { UInt8(String(h[$0...$0 + 1]), radix: 16)! })
}

final class CoreTests: XCTestCase {
    func testFramesMatchVectorsAndLimitsHold() throws {
        for v in try Repo.vector("frames").array {
            let raw = bytes(v["frameHex"].string!), (h, b) = try Frame.lengths(raw.prefix(8), .postAuth)
            let f = try Frame.decode(header: raw.dropFirst(8).prefix(h), body: raw.dropFirst(8 + h))
            XCTAssertEqual(f.header, v["header"])
            XCTAssertEqual(f.body.hex, v["bodyHex"].string)
            XCTAssertEqual(b, f.body.count)
            let mine = f.encoded(), (mh, _) = try Frame.lengths(mine.prefix(8), .postAuth) // key order is not part of the protocol
            XCTAssertEqual(try Frame.decode(header: mine.dropFirst(8).prefix(mh), body: mine.dropFirst(8 + mh)).header, v["header"])
        }
        XCTAssertThrowsError(try Frame.lengths(bytes("ffffffff00000000"), .postAuth))
        XCTAssertThrowsError(try Frame.lengths(bytes("0000000000000000"), .postAuth))
        XCTAssertThrowsError(try Frame.lengths(bytes("0000000500000001"), .preAuth))
        XCTAssertThrowsError(try Frame.decode(header: Data("[]".utf8), body: Data()))
    }

    func testNamesSignaturesAndLinksMatchVectors() throws {
        for v in try Repo.vector("sanitise").array { XCTAssertEqual(DenCam.sanitise(v["input"].string!), v["output"].string) }
        let h = try Repo.vector("handshake")
        func check(_ hello: JSON, _ nonce: String? = nil, _ fp: String? = nil) -> Bool { DenCam.verify(hello: hello, nonce: nonce ?? h["nonce"].string!, fingerprint: fp ?? h["fingerprint"].string!) }
        XCTAssertTrue(check(h))
        XCTAssertFalse(check(h.with("channel", h["wrongChannel"])))
        XCTAssertFalse(check(h, "AAAA"))
        XCTAssertFalse(check(h, nil, String(repeating: "0", count: 64)))
        XCTAssertFalse(check(h.with("deviceId", JSON(String(repeating: "0", count: 32)))))
        let p = try Repo.vector("pairing")
        for v in p["valid"].array {
            let o = try XCTUnwrap(PairOffer(v["uri"].string!))
            XCTAssertEqual(o.hosts, v["hosts"].array.compactMap(\.string))
            XCTAssertEqual(o.uri, v["uri"].string)
            XCTAssertEqual(o.name, v["name"].string)
        }
        for v in p["invalid"].array { XCTAssertNil(PairOffer(v.string!), v.string!) }
        for v in p["codes"].array { XCTAssertEqual(DenCam.normalise(code: v["input"].string!), v["output"].string) }
    }

    func testStateMachineMatchesVectors() throws {
        let v = try Repo.vector("state-machine")
        XCTAssertEqual(Set(v["states"].array.compactMap(\.string)), Set(RecState.allCases.map(\.rawValue)))
        for s in RecState.allCases { XCTAssertEqual(Set(v["transitions"][s.rawValue].array.compactMap(\.string)), Set(RecState.transitions[s]!.map(\.rawValue)), s.rawValue) }
    }

    func testContainerCheck() throws {
        let dir = try Repo.temp(), url = dir.appendingPathComponent("a.mp4"), whole = try Repo.clip()
        try whole.write(to: url)
        XCTAssertTrue(MP4.isComplete(url))
        try whole.dropLast(500).write(to: url)
        XCTAssertFalse(MP4.isComplete(url))
        try Data().write(to: url)
        XCTAssertFalse(MP4.isComplete(url))
    }

    private let probe: (URL) -> MediaProbe? = { _ in MediaProbe(durationMs: 2000, width: 320, height: 180, rotation: 0, frames: 30, audioCodec: "aac") }
    private func session() -> CameraSession { CameraSession(id: UUID().uuidString.lowercased(), name: "Test", studioId: "s", startedUtcMs: 1, requestedStartMonoMs: 5, format: .standard, rotation: 0) }
    private func clip(_ seq: Int) -> Clip { Clip(seq: seq, startPtsUs: Int64(seq - 1) * 2_000_000, startMonoMs: 0, durationMs: 2000, width: 320, height: 180, fps: 15, codec: "h264", rotation: 0, frames: 30, gapBeforeUs: 0, audioCodec: nil) }

    func testKilledRecordingIsLabelledAndSalvaged() throws {
        let root = try Repo.temp(), s = session(), data = try Repo.clip()
        do {
            let store = SessionStore(root: root, probe: probe)
            try store.begin(s)
            try store.firstSample(s.id, monoMs: 100)
            let dir = store.directory(s.id)
            try data.write(to: dir.appendingPathComponent("000001.partial"))
            let c = try store.publish(s.id, partial: dir.appendingPathComponent("000001.partial"), clip(1))
            XCTAssertEqual(c.sha256, DenCam.sha256(data))
            try data.write(to: dir.appendingPathComponent("000002.partial"))               // closed, but the process died before the journal line
            try data.dropLast(400).write(to: dir.appendingPathComponent("000003.partial"))  // cut off mid-write
            for n in 1...3 { try store.segmentOpened(s.id, seq: n) }
            try Data(count: 36).write(to: dir.appendingPathComponent("000004.partial"))     // opened ahead of time, never used
            try Storage.append(Data("{\"e\":\"CLI".utf8), to: dir.appendingPathComponent(SessionStore.journal))
        }
        for _ in 0..<2 { // the second launch must not change anything
            let again = try XCTUnwrap(SessionStore(root: root, probe: probe)[s.id])
            XCTAssertEqual(again.state, .interrupted)
            XCTAssertEqual(again.clips.map(\.seq), [1, 2])
            XCTAssertEqual(again.clips.map(\.recovered), [false, true])
            XCTAssertEqual(again.corrupt.map(\.file), ["000003.corrupt"])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(s.id).path).sorted(), ["000001.mp4", "000002.mp4", "000003.corrupt", SessionStore.journal])
        }
    }

    func testOnlyVerifiedClipsCanBeDeletedAndNothingIsOverwritten() throws {
        let store = SessionStore(root: try Repo.temp(), probe: probe), s = session()
        try store.begin(s)
        XCTAssertThrowsError(try store.begin(s))
        let part = store.directory(s.id).appendingPathComponent("000001.partial")
        try Repo.clip().write(to: part)
        let c = try store.publish(s.id, partial: part, clip(1))
        try Repo.clip().write(to: part)
        XCTAssertThrowsError(try store.publish(s.id, partial: part, clip(1)))
        XCTAssertFalse(try store.deleteVerified(s.id, [c.clipId]))
        try store.verified(s.id, c.clipId)
        XCTAssertTrue(try store.deleteVerified(s.id, [c.clipId]))
        XCTAssertFalse(Storage.exists(store.file(s.id, c)))
        XCTAssertTrue(store[s.id]!.present.isEmpty)
    }

    func testManifestSurvivesTheWire() throws {
        var s = session()
        s.clips = [Clip(seq: 1, bytes: 10, sha256: String(repeating: "a", count: 64), startPtsUs: 0, startMonoMs: 1, durationMs: 2, width: 3, height: 4, fps: 5, codec: "hevc", rotation: 90, frames: 6, gapBeforeUs: 7, audioCodec: "aac")]
        XCTAssertEqual(Clip.all(in: try XCTUnwrap(JSON.parse(s.manifest.data()))), s.clips)
        XCTAssertNil(Clip(s.clips[0].json.with("file", "../../x.mp4")))
        XCTAssertNil(Clip(s.clips[0].json.with("clipId", "../x")))
    }

    func testPreviewIsSmoothUnlessThePhoneNeedsHelp() {
        func p(_ mode: String = "grid", _ quality: String = "auto", dimmed: Bool = false, heat: String = "nominal", struggling: Bool = false, slow: Bool = false) -> PreviewLimits { .of(mode: mode, quality: quality, dimmed: dimmed, heat: heat, struggling: struggling, slow: slow) }
        XCTAssertEqual(p(), PreviewLimits(15, 640))
        XCTAssertEqual(p("focus", dimmed: true), PreviewLimits(30, 960))
        XCTAssertEqual(p(dimmed: true).fps, 8)
        XCTAssertEqual(p("grid", "smooth", dimmed: true), PreviewLimits(30, 960))
        XCTAssertEqual(p("grid", "saver", heat: "serious"), PreviewLimits(5, 480))
        XCTAssertEqual(p("live", heat: "critical", struggling: true), PreviewLimits(2, 480, "The phone is overheating"))
        XCTAssertEqual(p("focus", struggling: true).fps, 5)
        XCTAssertEqual(p("live", slow: true).width, 480)
        XCTAssertEqual(p("off").fps, 0)
    }
}
