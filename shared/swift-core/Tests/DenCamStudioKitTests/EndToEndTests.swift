#if os(macOS)
import DenCamCore
@testable import DenCamStudioKit
import Foundation
import XCTest

/// Real TLS against the simulated cameras in tools/. Needs Python with the packages in tools/requirements.txt (DENCAM_PYTHON selects it).
@MainActor final class Rig {
    let dir: URL, label = "DenCam test \(UUID().uuidString)", identity: StudioIdentity
    var studio: Studio, server: StudioServer
    private var sim: Process?, input: FileHandle?

    init() async throws {
        dir = try Repo.temp()
        identity = try StudioIdentity.load(label: label)
        XCTAssertEqual(try StudioIdentity.load(label: label).fingerprint, identity.fingerprint) // stable across launches
        (studio, server) = Self.open(dir, identity, 0)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("ssd"), withIntermediateDirectories: true)
        try await studio.chooseDestination(dir.appendingPathComponent("ssd"))
        try await until("listening", 10) { self.studio.port != 0 }
    }

    static func open(_ dir: URL, _ identity: StudioIdentity, _ port: UInt16) -> (Studio, StudioServer) {
        let s = Studio(data: dir.appendingPathComponent("studio"), fingerprint: identity.fingerprint)
        // The older tests describe copying after the session; the ones about copying during it turn it on.
        (s.settings.port, s.settings.copyWhileRecording, s.settings.finishAutomatically) = (port, false, false)
        s.startTicking()
        let server = StudioServer(studio: s, identity: identity)
        server.start()
        return (s, server)
    }

    /// Studio "crashes" and comes back on the same port with the same data.
    func restart() async throws {
        let port = studio.port
        server.stop()
        studio.shutDown()
        try await Task.sleep(for: .milliseconds(700))
        (studio, server) = Self.open(dir, identity, port)
    }

    func startSim(_ count: Int, _ args: String...) async throws {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = [ProcessInfo.processInfo.environment["DENCAM_PYTHON"] ?? "python3", "-u", Repo.root.appendingPathComponent("tools/dencam_ref/simulator.py").path, "--stdin", "--data", dir.appendingPathComponent("phones").path] + args
        p.standardInput = pipe
        try p.run()
        (sim, input) = (p, pipe.fileHandleForWriting)
        for i in 1...count {
            try say("pair " + studio.pairing.create(hosts: ["127.0.0.1"], port: studio.port, fingerprint: studio.fingerprint, name: "Test").uri)
            try await until("camera \(i)", 25) { self.studio.cameras.filter { $0.connected && $0.state != nil && $0.health != nil && $0.clock != nil }.count == i }
        }
    }

    func say(_ line: String) throws { try input?.write(contentsOf: Data((line + "\n").utf8)) }

    func until(_ what: String, _ seconds: Double, _ done: () -> Bool) async throws {
        let end = Date() + seconds
        while !done() {
            if Date() > end { throw ProtocolError("TIMEOUT", "\(what)\n\(studio.logLines.suffix(20).joined(separator: "\n"))\n\(studio.serverProblem ?? "")") }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func close() { sim?.terminate(); server.stop(); studio.shutDown(); StudioIdentity.remove(label: label) }
}

final class EndToEndTests: XCTestCase {
    @MainActor func testFourCamerasRecordThroughOutageAndStudioRestartThenTransferVerified() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.startSim(4, "--segment", "1.5", "--clip-bytes", "9000000", "--fault", "2:drop-transfer", "--fault", "3:corrupt-chunk")
        let s = await rig.studio.record("Perth DJ Hub", rig.studio.cameras)
        for c in s.cameras {
            XCTAssertTrue(c.started, c.startMessage)
            XCTAssertTrue((-60...250).contains(c.startOffsetMs ?? 9999), "\(c.startOffsetMs ?? 9999)")
        }
        XCTAssertTrue(s.active)

        try rig.say("offline 1 3")
        let first = rig.studio.cameras[0]
        try await rig.until("offline noticed", 5) { !first.connected }
        try await rig.until("offline alert", 5) { rig.studio.alerts.has(first.deviceId + "/offline") }
        XCTAssertEqual(first.recState, .recording) // last known state is kept, link says offline
        XCTAssertEqual(first.link(), .offline)

        try await rig.restart()
        try await rig.until("cameras still recording after restart", 40) { rig.studio.cameras.filter { $0.connected && $0.recState == .recording }.count == 4 }
        XCTAssertEqual(rig.studio.activeSession?.id, s.id)
        XCTAssertFalse(rig.studio.transferList.contains { $0.state == .active })

        let stopped = await rig.studio.stop()
        XCTAssertEqual(stopped?.cameras.filter(\.stopConfirmed).count, 4)
        XCTAssertEqual(stopped?.active, false)
        try await rig.until("all verified", 90) { rig.studio.transfers.count >= 8 && rig.studio.transfers.values.allSatisfy { $0.state == .verified } }
        for t in rig.studio.transferList { XCTAssertEqual(try Storage.hash(URL(fileURLWithPath: t.path!)), t.clip.sha256) }
        let folder = try rig.studio.destination.resolve(s.folder)
        try await rig.until("session.json", 5) { Storage.exists(folder.appendingPathComponent("session.json")) }
        let files = FileManager.default.enumerator(atPath: folder.path)!.allObjects as! [String]
        XCTAssertEqual(files.filter { $0.hasSuffix("camera-manifest.json") }.count, 4)
        XCTAssertFalse(files.contains { $0.contains(".part") })
        XCTAssertFalse(rig.studio.diagnostics(version: "t").contains("127.0.0.1"))
    }

    @MainActor func testFailuresAreReportedPerCamera() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.startSim(3, "--segment", "2", "--fault", "2:fail-start", "--fault", "3:interrupt")
        let s = await rig.studio.record("Partial", rig.studio.cameras)
        XCTAssertEqual(s.cameras.map(\.started), [true, false, true])
        XCTAssertFalse(s.cameras[1].startMessage.isEmpty)
        let key = rig.studio.cameras[2].deviceId + "/state"
        try await rig.until("interruption alert", 10) { rig.studio.alerts.active.contains { $0.key == key && $0.severity == .critical } }
        let end = await rig.studio.stop()
        XCTAssertEqual(end?.active, false)
        XCTAssertEqual(end?.cameras[0].stopMessage, "")
        XCTAssertNotEqual(end?.cameras[2].stopMessage, "")
    }

    @MainActor func testStopReachesACameraThatWasOffline() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.startSim(1, "--segment", "2")
        let s = await rig.studio.record("Late stop", rig.studio.cameras)
        try rig.say("offline 1 3")
        try await rig.until("offline", 5) { !rig.studio.cameras[0].connected }
        let r = await rig.studio.stop()
        XCTAssertEqual(r?.active, true) // unconfirmed, so not presented as stopped
        try await rig.until("unconfirmed stop alert", 5) { rig.studio.alerts.active.contains { $0.key.hasSuffix("/stop") } }
        try await rig.until("stop on return", 20) { rig.studio.sessions[s.id]!.active == false && rig.studio.sessions[s.id]!.cameras[0].stopConfirmed }
    }

    @MainActor func testMissingDriveHoldsTheQueueAndResumes() async throws {
        let rig = try await Rig(), fm = FileManager.default
        defer { rig.close() }
        // A real volume, because a bookmark follows a folder that is merely renamed.
        let image = rig.dir.appendingPathComponent("ssd.dmg").path, volume = "DC\(Int.random(in: 100_000...999_999))"
        func hdiutil(_ args: String...) throws { let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = args; p.standardOutput = FileHandle.nullDevice; try p.run(); p.waitUntilExit(); XCTAssertEqual(p.terminationStatus, 0, args.joined(separator: " ")) }
        try hdiutil("create", "-size", "3g", "-fs", "ExFAT", "-volname", volume, "-type", "SPARSE", "-ov", image)
        try hdiutil("attach", image + ".sparseimage", "-nobrowse")
        let mount = "/Volumes/" + volume
        defer { try? hdiutil("detach", mount, "-force") }
        try await rig.studio.chooseDestination(URL(fileURLWithPath: mount))
        XCTAssertEqual(rig.studio.destinationStatus, .ready)
        try await rig.startSim(1, "--segment", "1", "--clip-bytes", "30000000")
        await rig.studio.record("Drive", rig.studio.cameras)
        try await Task.sleep(for: .seconds(2))
        try hdiutil("detach", mount, "-force")
        await rig.studio.stop()
        try await rig.until("waiting", 10) { !rig.studio.transfers.isEmpty && rig.studio.transfers.values.allSatisfy { $0.state == .waiting } }
        try await rig.until("drive alert", 5) { rig.studio.alerts.has("destination") }
        XCTAssertFalse(fm.fileExists(atPath: mount))
        try hdiutil("attach", image + ".sparseimage", "-nobrowse")
        try await rig.until("resumed", 60) { rig.studio.transfers.values.allSatisfy { $0.state == .verified } }
        XCTAssertTrue(rig.studio.transferList.allSatisfy { $0.path!.hasPrefix(mount) })
    }

    @MainActor func testCopyingDuringARecordingGivesWayToTheRecorder() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        rig.studio.settings.copyWhileRecording = true
        rig.studio.settings.copyLimitMBps = 20
        try await rig.startSim(2, "--segment", "1", "--clip-bytes", "3000000", "--fault", "2:hot")
        let s = await rig.studio.record("Live copy", rig.studio.cameras), (cool, hot) = (rig.studio.cameras[0], rig.studio.cameras[1])
        try await rig.until("copied while recording", 30) { rig.studio.transferList.contains { $0.deviceId == cool.deviceId && $0.state == .verified } }
        XCTAssertEqual(cool.recState, .recording)
        XCTAssertTrue(rig.studio.recordingNow)
        try await rig.until("held", 10) { rig.studio.transferList.contains { $0.deviceId == hot.deviceId && $0.detail.contains("The phone is hot") } }
        XCTAssertFalse(rig.studio.transferList.contains { $0.deviceId == hot.deviceId && [.verified, .active, .failed].contains($0.state) })

        let cue = await rig.studio.syncCue(sound: true)
        XCTAssertEqual(cue.components(separatedBy: "flashed").count, 3, cue)
        XCTAssertEqual(rig.studio.sessions[s.id]?.cues?.count, 1)
        XCTAssertGreaterThan(rig.studio.sessions[s.id]?.cues?.first ?? 0, 3000)

        await rig.studio.stop()
        try await rig.until("everything verified after the stop", 60) { rig.studio.transferList.allSatisfy { $0.state == .verified } }
        let e = await rig.studio.writeEditFiles(try XCTUnwrap(s.event))
        let names = try FileManager.default.contentsOfDirectory(atPath: XCTUnwrap(e.folder).path).sorted()
        XCTAssertEqual(names, ["DaVinci Resolve.fcpxml", "Final Cut Pro.fcpxml", "Premiere Pro.xml"])
        let report = await rig.studio.report(version: "t")
        XCTAssertTrue(report.contains("Sim 1: simulated log line"))
    }

    /// Phone 1 has little storage: its files leave it during the recording. The other phone copies too, but steps aside when phone 1 falls behind.
    @MainActor func testPhoneWithLittleStorageSendsStraightHereAndGoesFirst() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        let studio = rig.studio
        (studio.settings.copyWhileRecording, studio.lagSeconds) = (true, 6)
        try await rig.startSim(2, "--segment", "2", "--clip-bytes", "2000000", "--fault", "1:lose-receipt", "--fault", "1:hot")
        let small = studio.cameras.first { $0.name == "Sim 1" }!, other = studio.cameras.first { $0.name == "Sim 2" }!
        let on = await studio.setDirect(small, true)
        XCTAssertTrue(on.ok)
        try await rig.until("setting reported", 5) { small.direct }
        func safe(_ c: Camera) -> Int { studio.transferList.filter { $0.deviceId == c.deviceId && $0.state == .verified }.count }
        func listed() -> Int { small.manifests.values.reduce(0) { $0 + $1["clips"].array.count } }

        let s = await studio.record("Small phone", studio.cameras)
        try await rig.until("both copied while recording", 60) { safe(small) >= 5 && safe(other) >= 3 }
        XCTAssertEqual(small.recState, .recording)
        XCTAssertLessThan(listed(), studio.transferList.filter { $0.deviceId == small.deviceId }.count)
        XCTAssertNil(studio.packUp)

        try rig.say("offline 1 12")
        try await rig.until("offline alert", 8) { studio.alerts.has(small.deviceId + "/offline") }
        XCTAssertTrue(studio.alerts.active.first { $0.key == small.deviceId + "/offline" }!.message.contains("stores the footage itself"))
        var before = safe(other)
        try await rig.until("the other phone goes on meanwhile", 12) { safe(other) > before }
        try await rig.until("the other phone steps aside", 25) { studio.transferList.contains { $0.deviceId == other.deviceId && $0.detail == "Waits for Sim 1, which has little storage" } }
        try await rig.until("caught up", 60) { studio.waitingSeconds(small) <= 2 }
        before = safe(other)
        try await rig.until("the other phone copies again", 20) { safe(other) > before }

        await studio.stopAll()
        try await rig.until("says what is left", 5) { studio.packUp != nil }
        let event = try XCTUnwrap(s.event)
        try await rig.until("all here", 60) { studio.complete(studio.events[event]!) }
        try await rig.until("phone is empty, also after a lost receipt", 40) { listed() == 0 }
        let clips = studio.sessions[s.id]!.cameras.first { $0.deviceId == small.deviceId }!.clips
        XCTAssertEqual(clips.map(\.seq), Array(1...clips.count)) // the timing of every file is still known
        try await rig.until("drive checked", 10) { studio.destinationStatus == .ready }
        while await studio.finishOnce() {}
        XCTAssertEqual(studio.packUp?.done, true)
        XCTAssertTrue(studio.packUp?.text.contains("All footage is on the drive and checked") == true, studio.packUp?.text ?? "")
        let top = try FileManager.default.contentsOfDirectory(atPath: studio.destination.resolve(studio.events[event]!.folder).path).sorted()
        XCTAssertEqual(top, ["Edit files", "Original files", "Set 1 - Sim 1.mp4", "Set 1 - Sim 2.mp4"])
        XCTAssertEqual(studio.sessions[s.id]!.made?.first { $0.deviceId == small.deviceId }?.clips.count, clips.count)
    }

    /// Two sets with a break and Audacity; one camera dies in the first set and goes on in it.
    @MainActor func testAnEveningWithABreakAndACameraThatStartsAgain() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        let studio = rig.studio, fake = try AudacityTests.Fake(rig.dir)
        (studio.settings.copyWhileRecording, studio.settings.soundSource) = (true, "audacity")
        studio.audacity = AudacityLink(base: fake.base)
        try await rig.startSim(3, "--segment", "2", "--clip-bytes", "1000000", "--fault", "3:interrupt")
        for c in studio.cameras.prefix(2) { await studio.command(c, "DISARM") }
        try await rig.until("off", 5) { studio.cameras.filter(\.armed).count == 1 }
        await studio.wake(studio.cameras)
        XCTAssertEqual(studio.cameras.filter { $0.recState == .ready }.count, 3)

        let one = await studio.record("Hub", studio.cameras), weak = studio.cameras.first { $0.name == "Sim 3" }!
        XCTAssertEqual(one.cameras.filter(\.started).count, 3)
        try await rig.until("Audacity records", 10) { studio.sound == .recording }
        try await rig.until("interrupted", 15) { weak.recState == .interrupted }
        try await rig.until("alert", 5) { studio.alerts.has(weak.deviceId + "/state") }
        let again = await studio.record("", [weak])
        XCTAssertNotEqual(again.id, one.id)
        XCTAssertEqual(again.set, 1)
        XCTAssertGreaterThan(again.cameras[0].startOffsetMs ?? 0, 2000) // counted from the beginning of the set, not from its own
        XCTAssertEqual(studio.expected.count, 3)
        try await rig.until("no alert about the first attempt", 5) { !studio.alerts.has(weak.deviceId + "/state") || weak.recState == .interrupted }
        await studio.stop()
        XCTAssertNil(studio.activeSession)
        XCTAssertEqual(studio.paused?.id, one.event)

        let two = await studio.record("ignored during a break", Array(studio.cameras.prefix(2)), title: "Anna")
        XCTAssertEqual(two.event, one.event)
        XCTAssertEqual(two.set, 2)
        try await rig.until("Audacity records again", 10) { studio.sound == .recording }
        try await Task.sleep(for: .seconds(3))
        await studio.stopAll()
        let event = try XCTUnwrap(one.event)
        try await rig.until("all here", 60) { studio.complete(studio.events[event]!) && studio.sound == .off }
        while await studio.finishOnce() {}
        let top = try FileManager.default.contentsOfDirectory(atPath: studio.destination.resolve(studio.events[event]!.folder).path).sorted()
        XCTAssertEqual(top, ["Edit files", "Original files", "Set 1 - Audio.wav", "Set 1 - Sim 1.mp4", "Set 1 - Sim 2.mp4", "Set 1 - Sim 3.mp4", "Set 2 Anna - Audio.wav", "Set 2 Anna - Sim 1.mp4", "Set 2 Anna - Sim 2.mp4"], studio.logLines.joined(separator: "\n"))
        let freed = await studio.freePhones(studio.events[event]!)
        XCTAssertEqual(freed.components(separatedBy: "done").count, 4, freed)
        try await rig.until("phones are empty", 10) { studio.cameras.allSatisfy { c in c.manifests.values.allSatisfy { $0["clips"].array.isEmpty } } }
    }

    @MainActor func testSavedSetupReturnsEveryCameraToItsOwnFormat() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.startSim(2)
        let (a, b) = (rig.studio.cameras[0], rig.studio.cameras[1]), hdr = VideoFormat(width: 3840, height: 2160, fps: 30, codec: "hevc", bitrate: 45_000_000, dynamicRange: "hlg")
        await rig.studio.command(a, "SET_FORMAT", hdr.json(audio: true))
        try await rig.until("format reported", 5) { VideoFormat(a.state?["format"] ?? .null) == hdr }
        rig.studio.saveSetup("Hub")
        await rig.studio.command(a, "SET_FORMAT", VideoFormat.standard.json(audio: true))
        try await rig.until("changed", 5) { VideoFormat(a.state?["format"] ?? .null) == .standard }
        let result = await rig.studio.apply(rig.studio.settings.setups[0])
        XCTAssertTrue(result.contains("4K30 HEVC HDR"), result)
        try await rig.until("restored", 5) { VideoFormat(a.state?["format"] ?? .null) == hdr && VideoFormat(b.state?["format"] ?? .null) == .standard }
    }

    @MainActor func testObsRemoteControlAndPictureFeed() async throws {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = [ProcessInfo.processInfo.environment["DENCAM_PYTHON"] ?? "python3", "-u", Repo.root.appendingPathComponent("tools/dencam_ref/fake_obs.py").path]
        p.standardOutput = out
        try p.run()
        defer { p.terminate() }
        let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self), port = try XCTUnwrap(UInt16(line.split(whereSeparator: \.isWhitespace).last ?? ""))
        let rig = try await Rig(), obs = ObsLink()
        defer { obs.disconnect(); rig.close() }
        obs.connect(host: "127.0.0.1", port: port, password: "wrong")
        try await rig.until("password refused", 10) { obs.state == .failed("OBS refused the password") }
        obs.connect(host: "127.0.0.1", port: port, password: "secret")
        try await rig.until("connected", 10) { obs.state == .connected }
        let on = await obs.record(true)
        XCTAssertTrue(on.ok)
        try await rig.until("recording event", 5) { obs.recording }
        let live = await obs.stream(true), off = await obs.record(false)
        XCTAssertTrue(live.ok && off.ok)
        try await rig.until("events", 5) { obs.streaming && !obs.recording }

        try await rig.startSim(1)
        rig.studio.settings.feedPort = 0
        let feed = PictureFeed(studio: rig.studio), camera = rig.studio.cameras[0]
        feed.start()
        defer { feed.stop() }
        try await rig.until("feed", 5) { feed.port != 0 }
        let added = await obs.addScenes([(camera.name, feed.url(camera))]), again = await obs.addScenes([(camera.name, feed.url(camera))])
        XCTAssertTrue(added.contains("scene added"), added)
        XCTAssertTrue(again.contains("already there"), again)
        let page = try await URLSession.shared.data(from: URL(string: feed.url(camera))!)
        XCTAssertTrue(String(decoding: page.0, as: UTF8.self).contains("<canvas>"))
        var seen: Set<String> = []
        for _ in 0..<5 {
            let (jpeg, r) = try await URLSession.shared.data(from: URL(string: feed.url(camera) + "frame?after=\(seen.max { Int($0)! < Int($1)! } ?? "0")")!)
            let h = r as! HTTPURLResponse
            guard h.statusCode == 200 else { continue }
            XCTAssertTrue(jpeg.starts(with: [0xFF, 0xD8]))
            seen.insert(h.value(forHTTPHeaderField: "X-Seq")!)
        }
        XCTAssertGreaterThan(seen.count, 2)
        try await rig.until("faster picture requested", 8) { camera.state?["preview"]["mode"].string == "live" }
        let wrong = try await URLSession.shared.data(from: URL(string: feed.url(camera).replacingOccurrences(of: rig.studio.settings.feedToken, with: String(repeating: "0", count: 32)))!)
        XCTAssertEqual((wrong.1 as! HTTPURLResponse).statusCode, 404)
        try await rig.until("back to the small picture", 12) { camera.state?["preview"]["mode"].string == "grid" }
    }

    @MainActor func testRevokedCameraIsRefused() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.startSim(1)
        await rig.studio.unpair(rig.studio.cameras[0])
        try await rig.until("refused", 10) { rig.studio.logLines.contains { $0.contains("NOT_PAIRED") } }
        XCTAssertTrue(rig.studio.cameras.isEmpty)
    }
}
#endif
