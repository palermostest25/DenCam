#if os(macOS)
import AVFoundation
import CoreImage
@testable import DenCamCameraKit
import DenCamCore
import DenCamStudioKit
import XCTest

@MainActor private final class TestFacts: DeviceFacts {
    let info = DeviceInfo(model: "Test phone", osVersion: "0", appVersion: "1", simulated: true)
    var batteryPercent: Int? = 80, charging: Bool? = false, lowPower = false, cameraAllowed = true, microphoneAllowed = true
    var beeps = 0
    func beep() { beeps += 1 }
    func finishInBackground() -> () -> Void { {} }
}

/// The real camera controller, recorder and network client against the real Studio over TLS. Only the picture is drawn.
final class CameraTests: XCTestCase {
    /// Apps signed with a third-party tool may have no Keychain. The key must then survive in a file.
    func testKeyWithoutKeychain() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "dencam-\(UUID().uuidString)/device.key")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        XCTAssertEqual(try DeviceIdentity.load(file: file).deviceId, try DeviceIdentity.load(file: file).deviceId)
    }

    @MainActor private final class Rig {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dencam-\(UUID().uuidString)"), label = "DenCam camera test \(UUID().uuidString)"
        let studio: Studio, server: StudioServer, source = SyntheticSource(), defaults = UserDefaults(suiteName: "dencam-\(UUID().uuidString)")!, identity = DeviceIdentity()
        var phone: CameraController

        init(segment: Double = 2) async throws {
            let id = try StudioIdentity.load(label: label)
            studio = Studio(data: dir.appendingPathComponent("studio"), fingerprint: id.fingerprint)
            (studio.settings.port, studio.settings.copyWhileRecording, studio.settings.finishAutomatically) = (0, false, false)
            studio.startTicking()
            server = StudioServer(studio: studio, identity: id)
            server.start()
            let ssd = dir.appendingPathComponent("ssd")
            try FileManager.default.createDirectory(at: ssd, withIntermediateDirectories: true)
            try await studio.chooseDestination(ssd)
            phone = CameraController(root: dir.appendingPathComponent("phone"), defaults: defaults, identity: identity, facts: TestFacts(), source: source)
            phone.update { $0.segmentSeconds = segment; $0.onboarded = true }
            try await until("listening") { self.studio.port != 0 }
        }

        func pair() async throws {
            phone.setVisible(true)
            try await phone.pair(PairOffer(studio.pairing.create(hosts: ["127.0.0.1"], port: studio.port, fingerprint: studio.fingerprint, name: "Test").uri)!)
            try await until("paired and ready") { self.camera?.recState == .ready && self.camera?.clock != nil && self.camera?.health != nil }
        }
        var camera: Camera? { studio.cameras.first { $0.connected } }

        func until(_ what: String, _ seconds: Double = 20, _ done: () -> Bool) async throws {
            let end = Date() + seconds
            while !done() {
                if Date() > end {
                    // XCTest may show an unrelated error for a thrown one, so print the state too.
                    let state = "Timed out: \(what)\nPHONE \(phone.state) dropped \(phone.stats.dropped) \(phone.copyHold ?? "") \(phone.error?.message ?? "")\n\(phone.logLines.joined(separator: "\n"))\nSTUDIO \(studio.transferList.map { "\($0.state) \($0.detail)" })\n\(studio.logLines.joined(separator: "\n"))"
                    print(state)
                    throw ProtocolError("TIMEOUT", state)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func close() { phone.shutDown(); server.stop(); studio.shutDown(); StudioIdentity.remove(label: label) }
    }

    /// Reads a file back completely: decoded frames, their times, and audio length.
    private func inspect(_ url: URL) async throws -> (times: [Double], audio: Double, duration: Double, size: CGSize) {
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset)
        let v = try await asset.loadTracks(withMediaType: .video)[0], a = try await asset.loadTracks(withMediaType: .audio).first
        let out = AVAssetReaderTrackOutput(track: v, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(out)
        XCTAssertTrue(reader.startReading())
        var times: [Double] = []
        while let s = out.copyNextSampleBuffer() { if CMSampleBufferGetNumSamples(s) > 0 { times.append(CMSampleBufferGetPresentationTimeStamp(s).seconds) } }
        XCTAssertEqual(reader.status, .completed, "\(reader.error?.localizedDescription ?? "")")
        let audio = try await a?.load(.timeRange).duration.seconds ?? 0
        return (times, audio, try await asset.load(.duration).seconds, try await v.load(.naturalSize))
    }

    /// When each tick of the simulated microphone begins, in seconds.
    private func ticks(_ url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset), a = try await asset.loadTracks(withMediaType: .audio)[0]
        let out = AVAssetReaderTrackOutput(track: a, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        reader.add(out)
        XCTAssertTrue(reader.startReading())
        var sound: [Int16] = []
        while let s = out.copyNextSampleBuffer() {
            guard let b = CMSampleBufferGetDataBuffer(s) else { continue }
            var part = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(b) / 2)
            _ = part.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(b, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            sound += part
        }
        var found: [Double] = [], last = -48_000
        for (i, v) in sound.enumerated() where abs(Int(v)) > 3000 { if i - last > 9600 { found.append(Double(i) / 48_000) }; last = i }
        return found
    }

    func testPairingCodeIsReadFromACameraFrame() throws {
        let link = PairOffer(hosts: ["192.168.1.20", "10.0.0.5"], port: 47800, fingerprint: String(repeating: "ab", count: 32), token: String(repeating: "0f", count: 16), name: "Booth Mac").uri
        let filter = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(link.utf8), "inputCorrectionLevel": "M"])!
        // A code that fills a third of a 1080p frame, slightly rotated, on grey: roughly a phone held at a laptop.
        let code = filter.outputImage!, scale = 420 / code.extent.width
        let image = code.transformed(by: CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(rotationAngle: 0.15)).concatenating(CGAffineTransform(translationX: 800, y: 300)))
            .composited(over: CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4)).cropped(to: CGRect(x: 0, y: 0, width: 1920, height: 1080)))
        var pixels: CVPixelBuffer?, format: CMVideoFormatDescription?, sample: CMSampleBuffer?
        CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        CIContext().render(image, to: pixels!)
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample)
        let reader = CodeReader(), read = expectation(description: "read")
        reader.offer(sample!) // closed scanner: ignored
        reader.onCode { text in if PairOffer(text)?.hosts.count == 2 { read.fulfill() } }
        reader.offer(sample!)
        wait(for: [read], timeout: 20)
    }

    /// Shared test machines freeze now and then. A take is repeated only if the machine did not draw frames or its encoder
    /// refused them, at most twice, so a recorder that loses frames by itself still fails.
    @MainActor private func disturbed(_ rig: Rig, _ stats: RecorderStats, _ attempt: Int) -> Bool {
        guard attempt < 3, rig.source.skipped > 0 || stats.refused > 0 else { return false }
        print("This computer stalled (\(rig.source.skipped) frames not drawn, \(stats.refused) refused by the encoder). Repeating the take.")
        return true
    }

    @MainActor func testSegmentsAreContiguousPlayableAndCopiedVerified() async throws { try await segments(1) }
    @MainActor private func segments(_ attempt: Int) async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.pair()
        let camera = rig.camera!
        XCTAssertTrue(camera.simulated)
        try await rig.until("preview") { camera.preview != nil }
        let s = await rig.studio.record("Take", [camera])
        XCTAssertTrue(s.cameras[0].started, s.cameras[0].startMessage)
        XCTAssertTrue((-5...60).contains(s.cameras[0].startOffsetMs ?? 999), "first frame \(s.cameras[0].startOffsetMs ?? 999) ms from target")
        XCTAssertEqual(rig.phone.state, .recording)

        // Studio disappears mid-take; the phone must not notice in its recording.
        rig.server.stop()
        rig.studio.dropConnections()
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(rig.phone.state, .recording)
        rig.server.start()
        try await rig.until("reconnected") { rig.camera?.recState == .recording }
        try await Task.sleep(for: .seconds(2))
        let samples = rig.phone.stats
        let end = await rig.studio.stop()
        XCTAssertEqual(end?.cameras[0].stopMessage, "")
        XCTAssertEqual(end?.active, false)
        if disturbed(rig, samples, attempt) { return try await segments(attempt + 1) }
        XCTAssertEqual(samples.dropped, 0)

        try await rig.until("verified", 40) { !rig.studio.transfers.isEmpty && rig.studio.transfers.values.allSatisfy { $0.state == .verified } }
        let clips = rig.studio.sessions[s.id]!.cameras[0].clips
        // Every full segment has the configured length, so no rollover was late.
        XCTAssertGreaterThanOrEqual(clips.count, 3)
        for c in clips.dropLast() { XCTAssertEqual(Double(c.durationMs), rig.phone.settings.segmentSeconds * 1000, accuracy: 40, "segment \(c.seq)") }
        XCTAssertEqual(clips.map(\.seq), Array(1...clips.count))
        for (i, c) in clips.enumerated() {
            let f = try await inspect(URL(fileURLWithPath: rig.studio.transfers[c.clipId]!.path!))
            XCTAssertEqual(Int64(f.times.count), c.frames, "segment \(c.seq)")
            XCTAssertEqual(f.size, CGSize(width: 1920, height: 1080))
            for (a, b) in zip(f.times, f.times.dropFirst()) { XCTAssertEqual(b - a, 1 / 30, accuracy: 0.004, "segment \(c.seq)") }
            XCTAssertEqual(f.duration, Double(c.durationMs) / 1000, accuracy: 0.05)
            XCTAssertEqual(f.audio, f.duration, accuracy: 0.08, "audio of segment \(c.seq)")
            if i > 0 { // no missing frame between files
                XCTAssertEqual(c.gapBeforeUs, 0)
                XCTAssertEqual(Double(clips[i - 1].startPtsUs + clips[i - 1].durationMs * 1000), Double(c.startPtsUs), accuracy: 1000)
            }
        }
        // One video out of the files this recorder really writes: every picture, and the sound of a tick every half second goes on across the cuts.
        let joined = rig.dir.appendingPathComponent("joined.mp4")
        let whole = try Joiner.join(clips.map { .init(url: URL(fileURLWithPath: rig.studio.transfers[$0.clipId]!.path!), startUs: $0.startPtsUs - clips[0].startPtsUs, durationUs: $0.durationMs * 1000) }, to: joined)
        XCTAssertEqual(Int64(whole.frames), clips.reduce(0) { $0 + $1.frames })
        let all = try await inspect(joined)
        XCTAssertEqual(all.times.count, whole.frames)
        for (a, b) in zip(all.times, all.times.dropFirst()) { XCTAssertEqual(b - a, 1 / 30, accuracy: 0.004) }
        let ticks = try await ticks(joined)
        print("ticks", ticks)
        XCTAssertGreaterThanOrEqual(ticks.count, Int(all.duration / 0.5) - 1)
        for (a, b) in zip(ticks, ticks.dropFirst()) { XCTAssertEqual(b - a, 0.5, accuracy: 0.03, "\(ticks)") }
        XCTAssertEqual(ticks.last! - ticks[0], 0.5 * Double(ticks.count - 1), accuracy: 0.018, "the error does not add up")

        try await rig.until("receipts") { rig.phone.sessions[0].verified.count == clips.count }
        let deleted = await rig.studio.deleteVerified(camera, s.id)
        XCTAssertTrue(deleted.ok, deleted.message ?? "")
        XCTAssertTrue(rig.phone.sessions[0].present.isEmpty)
    }

    @MainActor func testLeavingTheScreenEndsTheTakeHonestly() async throws { try await leaving(1) }
    @MainActor private func leaving(_ attempt: Int) async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.pair()
        let camera = rig.camera!, s = await rig.studio.record("Background", [camera])
        XCTAssertTrue(s.cameras[0].started)
        try await Task.sleep(for: .seconds(3))
        rig.phone.mayLeaveScreen() // the file is closed early and the take goes on
        try await rig.until("early file") { rig.phone.sessions[0].clips.contains { $0.durationMs < 1950 } }
        XCTAssertEqual(rig.phone.state, .recording)
        try await Task.sleep(for: .milliseconds(700))
        let stats = rig.phone.stats
        rig.phone.leftScreen()
        rig.source.close()
        if disturbed(rig, stats, attempt) { return try await leaving(attempt + 1) }
        try await rig.until("interrupted") { camera.recState == .interrupted }
        try await rig.until("alert") { rig.studio.alerts.active.contains { $0.key.hasSuffix("/state") && $0.severity == .critical } }
        XCTAssertTrue(rig.phone.sessions[0].corrupt.isEmpty)
        let clips = rig.phone.sessions[0].clips
        XCTAssertGreaterThanOrEqual(clips.count, 3)
        for (a, b) in zip(clips, clips.dropFirst()) { XCTAssertLessThan(abs(a.startPtsUs + a.durationMs * 1000 - b.startPtsUs), 2000, "no frame may be lost at the early cut") }
        rig.phone.setVisible(true)
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(rig.phone.state.busy, "must not resume by itself")
        let stop = await rig.studio.stop()
        XCTAssertNotEqual(stop?.cameras[0].stopMessage, "")
        XCTAssertEqual(stop?.active, false)
    }

    /// Pictures that come before the camera says it is open left the phone "not armed" until the app was opened again.
    @MainActor func testArmingASlowCameraAlwaysEndsReady() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        rig.source.openingTakes = 0.4
        rig.phone.update { $0.autoArm = false }
        rig.phone.setVisible(true)
        rig.phone.arm()
        rig.phone.arm() // twice, as an impatient hand does
        try await rig.until("ready", 10) { rig.phone.state == .ready }
        rig.phone.disarm()
        XCTAssertEqual(rig.phone.state, .notArmed)
        rig.phone.arm()
        try await Task.sleep(for: .milliseconds(150))
        rig.phone.disarm() // while the camera is still starting
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(rig.phone.state, .notArmed)
        XCTAssertFalse(rig.source.isRunning, "the camera stays off")
        rig.phone.arm()
        try await Task.sleep(for: .milliseconds(150))
        rig.phone.disarm()
        rig.phone.arm()
        try await rig.until("ready again", 10) { rig.phone.state == .ready }
        XCTAssertFalse(rig.phone.logLines.contains { $0.contains("Ignored transition") }, rig.phone.logLines.joined(separator: "\n"))
    }

    @MainActor func testCommandsAreIdempotentAndRefusalsAreClear() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.pair()
        let camera = rig.camera!
        func run(_ a: String, _ args: JSON = [:], _ sid: String? = nil) async -> String? { let o = await rig.studio.command(camera, a, args, session: sid); return o.ok ? "ok" : o.code }
        let sid = UUID().uuidString.lowercased()
        var results: [String?] = []
        results.append(await run("SET_FORMAT", ["width": 999, "height": 1, "fps": 30, "codec": "h264", "bitrate": 1, "audio": true]))
        results.append(await run("SET_FORMAT", ["width": 1280, "height": 720, "fps": 60, "codec": "hevc", "bitrate": 8_000_000, "audio": false]))
        XCTAssertEqual(results, ["UNSUPPORTED", "ok"])
        try await rig.until("ready again") { camera.recState == .ready }
        results = [await run("STOP", [:], sid), await run("START_AT", ["sessionName": "A"], sid), await run("START_AT", ["sessionName": "A"], sid)]
        results.append(await run("START_AT", ["sessionName": "B"], UUID().uuidString.lowercased()))
        results.append(await run("STOP", [:], UUID().uuidString.lowercased()))
        results.append(await run("SET_ORIENTATION", ["degrees": 90], nil))
        try await Task.sleep(for: .seconds(1))
        results.append(await run("STOP", [:], sid))
        results.append(await run("STOP", [:], sid))
        results.append(await run("START_AT", ["sessionName": "A"], sid))
        XCTAssertEqual(results, ["WRONG_SESSION", "ok", "ok", "SESSION_ACTIVE", "WRONG_SESSION", "RECORDING", "ok", "ok", "SESSION_CLOSED"])
        let clip = rig.phone.sessions[0].clips[0], f = try await inspect(rig.phone.file(rig.phone.sessions[0], clip))
        XCTAssertEqual(f.size, CGSize(width: 1280, height: 720))
        XCTAssertEqual(clip.codec, "hevc")
        XCTAssertEqual(f.audio, 0)
        results = [await run("DELETE_VERIFIED", ["clipIds": [JSON(clip.clipId)]], sid)]
        XCTAssertNotNil(results[0]) // verified or not depends on how fast the copy was; the file rule is covered in CoreTests
    }

    @MainActor func testCueAndCopyingWhileRecording() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.pair()
        let camera = rig.camera!
        let short = await rig.studio.command(camera, "SET_SEGMENT", ["seconds": 5])
        XCTAssertEqual(short.code, "UNSUPPORTED")
        try await rig.until("ready again") { camera.recState == .ready }
        rig.phone.simulatedCalmMs = 2000 // the full minute is covered by the stall test
        rig.studio.settings.copyWhileRecording = true
        rig.studio.settings.copyLimitMBps = 20
        let s = await rig.studio.record("Copy", [camera])
        XCTAssertTrue(s.cameras[0].started, s.cameras[0].startMessage)
        try await rig.until("held at first", 10) { rig.studio.transferList.contains { $0.detail.contains("just starting") } }
        let cue = await rig.studio.syncCue(sound: true)
        XCTAssertTrue(cue.contains("flashed"), cue)
        XCTAssertEqual((rig.phone.facts as! TestFacts).beeps, 1)
        try await rig.until("copied while recording", 100) { rig.studio.transferList.contains { $0.state == .verified } }
        XCTAssertEqual(rig.phone.state, .recording)
        await rig.studio.stop()
        let log = await rig.studio.command(camera, "DIAGNOSTICS")
        XCTAssertFalse(log.data["lines"].array.isEmpty)
    }

    /// For a phone with little storage: finished files leave it during the take, and only after Studio verified them.
    @MainActor func testDirectModeEmptiesThePhoneWhileRecording() async throws {
        let old = try JSONDecoder().decode(CameraSettings.self, from: JSONEncoder().encode(CameraSettings()))
        XCTAssertFalse(old.direct) // settings from 1.1 have no such key
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.pair()
        let camera = rig.camera!
        rig.phone.simulatedCalmMs = 2000
        let on = await rig.studio.setDirect(camera, true)
        XCTAssertTrue(on.ok, on.message ?? "")
        try await rig.until("setting reported") { camera.direct && camera.recState == .ready }
        let s = await rig.studio.record("Small phone", [camera])
        XCTAssertTrue(s.cameras[0].started, s.cameras[0].startMessage)
        try await rig.until("files left the phone during the take", 100) { (rig.phone.sessions.first?.deleted.count ?? 0) >= 2 }
        XCTAssertEqual(rig.phone.state, .recording)
        // Studio goes away: files stay on the phone. It comes back: they leave.
        rig.server.stop()
        rig.studio.dropConnections()
        try await Task.sleep(for: .seconds(5))
        XCTAssertGreaterThanOrEqual(rig.phone.sessions[0].present.count, 1)
        rig.server.start()
        await rig.studio.stop()
        try await rig.until("phone is empty", 60) { rig.phone.state == .complete || rig.phone.state == .ready }
        try await rig.until("phone is empty", 60) { rig.phone.sessions[0].present.isEmpty }
        let clips = rig.studio.sessions[s.id]!.cameras[0].clips
        XCTAssertEqual(clips.map(\.seq), Array(1...rig.phone.sessions[0].clips.count)) // Studio still knows the timing of every file
        for c in clips { _ = try await inspect(URL(fileURLWithPath: rig.studio.transfers[c.clipId]!.path!)) }
        for c in rig.phone.sessions[0].clips { XCTAssertFalse(FileManager.default.fileExists(atPath: rig.phone.file(rig.phone.sessions[0], c).path)) }
    }

    /// Separate from copying: virtual Macs encode 10-bit HEVC on the CPU and may drop frames, which holds a copy back.
    @MainActor func testHdrFilesAreTenBitAndLabelled() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.pair()
        let camera = rig.camera!
        let hdr = VideoFormat(width: 1920, height: 1080, fps: 30, codec: "hevc", bitrate: 12_000_000, dynamicRange: "hlg")
        let format = await rig.studio.command(camera, "SET_FORMAT", hdr.json(audio: true))
        XCTAssertTrue(format.ok, format.message ?? "")
        try await rig.until("ready again") { camera.recState == .ready }
        let s = await rig.studio.record("HDR", [camera])
        XCTAssertTrue(s.cameras[0].started, s.cameras[0].startMessage)
        try await rig.until("first file") { rig.phone.sessions.first?.clips.isEmpty == false }
        await rig.studio.stop()
        let clip = rig.phone.sessions[0].clips[0], track = try await AVURLAsset(url: rig.phone.file(rig.phone.sessions[0], clip)).loadTracks(withMediaType: .video)[0]
        XCTAssertEqual(clip.dynamicRange, "hlg")
        let d = try await track.load(.formatDescriptions)[0]
        XCTAssertEqual(CMFormatDescriptionGetExtension(d, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        XCTAssertEqual(CMFormatDescriptionGetExtension(d, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int, 10)
    }

    @MainActor func testStallIsCountedOnceAndHoldsCopiesBack() async throws {
        let rig = try await Rig(segment: 4)
        defer { rig.close() }
        try await rig.pair()
        let s = await rig.studio.record("Stall", [rig.camera!])
        XCTAssertTrue(s.cameras[0].started, s.cameras[0].startMessage)
        let before = rig.phone.stats.dropped
        rig.source.simulateStall(1.5)
        try await rig.until("the gap is counted") { rig.phone.stats.dropped > before + 30 }
        try await Task.sleep(for: .seconds(2))
        XCTAssertLessThan(rig.phone.stats.dropped - before, 60, "45 frames fit into the stall")
        XCTAssertLessThan(Mono.now - Mono.ms(rig.phone.stats.lastPts), 1000, "the picture is current again")
        XCTAssertEqual(rig.phone.state, .recording)
        try await rig.until("copies wait") { rig.phone.copyHold == "Frames were dropped a moment ago" }
        XCTAssertTrue(rig.phone.logLines.contains { $0.contains("Lost") })
        await rig.studio.stop()
        for c in rig.phone.sessions[0].clips { _ = try await inspect(rig.phone.file(rig.phone.sessions[0], c)) } // every file still plays
    }

    @MainActor func testManualPairingShowsTheCertificateBeforeSendingTheCode() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        let offer = rig.studio.pairing.create(hosts: ["127.0.0.1"], port: rig.studio.port, fingerprint: rig.studio.fingerprint, name: "Test")
        let seen = try await rig.phone.client.fingerprint(host: "127.0.0.1", port: rig.studio.port)
        XCTAssertEqual(seen, rig.studio.fingerprint)
        do { try await rig.phone.pair(hosts: ["127.0.0.1"], port: rig.studio.port, fingerprint: String(repeating: "0", count: 64), name: "x", secret: ["code": JSON(offer.code)]); XCTFail("a wrong pin must not connect") } catch {}
        XCTAssertNotNil(rig.studio.pairing.current, "the code was not used up")
        try await rig.phone.pair(hosts: ["127.0.0.1"], port: rig.studio.port, fingerprint: seen, name: "Test", secret: ["code": JSON(offer.code)])
        try await rig.until("connected") { rig.camera != nil }
    }

    /// Everything a camera app offers, asked for by Studio and reported back by the phone.
    @MainActor func testControlsLensesAndPreview() async throws {
        let rig = try await Rig()
        defer { rig.close() }
        try await rig.pair()
        let c = rig.camera!, source = rig.source
        func send(_ action: String, _ args: JSON) async { let o = await rig.studio.command(c, action, args); XCTAssertTrue(o.ok, "\(action): \(o.message ?? "")") }
        try await rig.until("this lens is described after the camera opened") { c.capabilities?["controls"]["isoMax"].double == 3200 }
        await send("SET_EXPOSURE", ["mode": "manual"]) // keeps what the camera measured
        XCTAssertEqual([source.applied.iso, source.applied.shutterUs], [400, 10_000])
        await send("SET_EXPOSURE", ["mode": "manual", "iso": 99_999, "shutterUs": 20_000])
        XCTAssertEqual([source.applied.iso, source.applied.shutterUs], [3200, 20_000])
        await send("SET_FOCUS", ["mode": "manual", "distance": 0.25])
        await send("SET_WHITE_BALANCE", ["mode": "manual", "temperature": 4300])
        await send("SET_TORCH", ["on": true])
        await send("SET_STABILISATION", ["on": true])
        XCTAssertEqual(source.applied.distance, 0.25)
        XCTAssertEqual(source.applied.temperature, 4300)
        XCTAssertTrue(source.applied.torch && source.applied.stabilised)
        try await rig.until("reported") { c.state?["controls"]["torch"].bool == true && c.state?["controls"]["stabilised"].bool == true && c.state?["controls"]["iso"].double == 3200 }

        // The joined lens starts at 1× and zooms to 0.5× while recording.
        await send("SET_CAMERA", ["lensId": "sim-all"])
        XCTAssertEqual(source.applied.zoom, 2)
        try await rig.until("ready again") { c.recState == .ready && c.zoomStops.first?.label == "0.5×" && c.zoomStops[1].selected }
        let s = await rig.studio.record("Zoom", [c])
        XCTAssertTrue(s.cameras[0].started, s.cameras[0].startMessage)
        XCTAssertFalse(c.zoomStops[0].otherLens)
        await send("SET_CAMERA", ["zoom": JSON(c.zoomStops[0].zoom)])
        XCTAssertEqual(source.applied.zoom, 1)
        let refused = await rig.studio.command(c, "SET_CAMERA", ["lensId": "sim-wide"])
        XCTAssertEqual(refused.code, "RECORDING")
        await rig.studio.stop()

        // Slow test computers draw fewer pictures, so only what no old version could do is asked for: it made 2.5 per second.
        try await rig.until("smooth overview") { c.previewRate > 5 }
        rig.studio.watch(c, true)
        try await rig.until("better picture") { c.state?["preview"]["width"].int == 960 || c.state?["preview"]["limited"].string != nil }
        rig.studio.watch(c, false)
        rig.phone.dimmed = true
        try await rig.until("saves power when dimmed") { (c.state?["preview"]["fps"].int ?? 99) <= 8 }
        rig.studio.settings.previewQuality = "saver"
        try await rig.until("quality chosen in Studio") { c.state?["preview"]["quality"].string == "saver" && (c.state?["preview"]["fps"].int ?? 99) <= 5 }
    }
}
#endif
