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
        s.settings.port = port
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
        let image = rig.dir.appendingPathComponent("ssd.dmg").path, volume = "DenCamTest\(Int.random(in: 1000...9999))"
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
