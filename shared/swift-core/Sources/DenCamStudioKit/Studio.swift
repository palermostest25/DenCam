import DenCamCore
import Foundation
import Observation

/// Keeps writes to the media drive in order and off the main thread.
actor DriveWriter {
    func write<T: Encodable & Sendable>(_ value: T, _ destination: Destination, _ parts: [String]) -> String? {
        do {
            guard [.ready, .lowSpace].contains(destination.check().status), let root = destination.root else { return nil }
            _ = root
            try Storage.write(value, to: try destination.resolve(parts.joined(separator: "/")))
            return nil
        } catch { return error.localizedDescription }
    }
}

func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T { try await Task.detached(priority: .userInitiated, operation: work).value }

/// The session coordinator: camera state, group start/stop, verified transfers and alerts. Transport is supplied by Server.swift.
@MainActor @Observable public final class Studio {
    struct Memo: Codable { var state: String, path: String? }

    public private(set) var cameras: [Camera] = []
    public private(set) var transfers: [String: Transfer] = [:]
    public private(set) var sessions: [String: SessionRecord] = [:]
    public private(set) var transfersPaused = false
    public private(set) var destinationStatus = DestinationStatus.notChosen
    public private(set) var destinationFree: Int64 = 0
    public private(set) var logLines: [String] = []
    public internal(set) var port: UInt16 = 0
    public internal(set) var serverProblem: String?
    public var settings: StudioSettings { didSet { if settings != oldValue { save(settings, "settings.json") } } }

    @ObservationIgnored public let fingerprint: String
    @ObservationIgnored public let pairing: PairingBook
    @ObservationIgnored public let destination: Destination
    public let alerts = AlertBoard()
    @ObservationIgnored let data: URL
    @ObservationIgnored private var memory: [String: Memo]
    @ObservationIgnored private var battery: [String: Severity] = [:]
    @ObservationIgnored private var stopping: Set<String> = []
    @ObservationIgnored private var checking = false
    @ObservationIgnored private let writer = DriveWriter()
    @ObservationIgnored private var ticker: Task<Void, Never>?
    public var studioId: String { String(fingerprint.prefix(32)) }

    public init(data: URL, fingerprint: String) {
        self.data = data
        self.fingerprint = fingerprint
        settings = Storage.read(StudioSettings.self, data.appendingPathComponent("settings.json")) ?? StudioSettings()
        pairing = PairingBook(url: data.appendingPathComponent("cameras.json"))
        destination = Destination(settings: data.appendingPathComponent("destination.json"))
        memory = Storage.read([String: Memo].self, data.appendingPathComponent("transfers.json")) ?? [:]
        cameras = pairing.all.map(Camera.init)
        let folder = data.appendingPathComponent("sessions")
        for f in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
            if let s = Storage.read(SessionRecord.self, f) { sessions[s.id] = s }
        }
        for s in sessions.values { for c in s.cameras { reconcile(s.id, c.deviceId, c.clips) } }
    }

    public func startTicking() {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.tick(Clock.now)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    public func shutDown() {
        ticker?.cancel()
        dropConnections()
    }

    /// Cameras reconnect by themselves. Used on wake from sleep, when old sockets look alive but are not.
    public func dropConnections() { for c in cameras { c.control?.close() } }

    public var activeSession: SessionRecord? { sessions.values.first { $0.active } }
    public var sessionList: [SessionRecord] { sessions.values.sorted { $0.started > $1.started } }
    public var transferList: [Transfer] { transfers.values.sorted { ($0.sessionId, $0.deviceId, $0.clip.seq) < ($1.sessionId, $1.deviceId, $1.clip.seq) } }
    public func camera(_ deviceId: String) -> Camera? { cameras.first { $0.deviceId == deviceId } }
    public var working: Bool { activeSession != nil || transfers.values.contains { $0.state == .active } }

    static let clockFormat: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm:ss"; return f }()
    public func log(_ line: String) {
        logLines.append("\(Self.clockFormat.string(from: Date())) \(line)")
        if logLines.count > 1000 { logLines.removeFirst(logLines.count - 1000) }
        // Also on disk, so the reason for a crash survives it.
        let file = data.appendingPathComponent("studio.log"), old = data.appendingPathComponent("studio.old.log")
        if Storage.size(file) > 2_000_000 { try? FileManager.default.removeItem(at: old); try? FileManager.default.moveItem(at: file, to: old) }
        if !Storage.exists(file) { try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true); FileManager.default.createFile(atPath: file.path, contents: nil) }
        guard let f = try? FileHandle(forWritingTo: file) else { return }
        _ = try? f.seekToEnd()
        try? f.write(contentsOf: Data("\(Date().ISO8601Format()) \(line)\n".utf8))
        try? f.close()
    }

    private func save<T: Encodable>(_ v: T, _ name: String) {
        do { try Storage.write(v, to: data.appendingPathComponent(name)) } catch { log("Could not save \(name): \(error.localizedDescription)") }
    }

    /// The only way session records change, so memory and disk never disagree.
    public func update(_ id: String, _ change: (inout SessionRecord) -> Void) {
        guard var s = sessions[id] else { return }
        change(&s)
        guard s != sessions[id] else { return }
        sessions[id] = s
        save(s, "sessions/\(id).json")
    }
    private func update(_ id: String, camera: String, _ change: (inout SessionCamera) -> Void) {
        update(id) { s in if let i = s.cameras.firstIndex(where: { $0.deviceId == camera }) { change(&s.cameras[i]) } }
    }

    /// Operator edits such as a manual offset; also refreshes session.json on the drive.
    public func edit(_ id: String, camera: String, _ change: (inout SessionCamera) -> Void) { update(id, camera: camera, change); writeSessionFile(id) }
    public func renamed(_ c: Camera, _ name: String) { c.name = name }

    // MARK: Connections

    static func clip(_ s: String?, _ n: Int) -> String { String((s ?? "Camera").prefix(n)) }

    /// Runs one connection until it ends. The channel is already encrypted; this proves who the phone is.
    public func serve(_ c: FrameChannel) async {
        defer { c.close() }
        do {
            guard let hello = try await handshake(c), let camera = camera(hello["deviceId"].string ?? "") else { return }
            switch hello["channel"].string {
            case "control": try await serveControl(c, camera, hello)
            case "preview": try await servePreview(c, camera)
            case "transfer": try await serveTransfer(c, camera)
            default: break
            }
        } catch {}
    }

    private func handshake(_ c: FrameChannel) async throws -> JSON? {
        var random = SystemRandomNumberGenerator()
        let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &random) }).base64EncodedString()
        try await c.send(Frame(["type": "CHALLENGE", "protocol": ["major": JSON(DenCam.major), "minor": JSON(DenCam.minor)], "studioId": JSON(studioId), "studioName": JSON(settings.name), "nonce": JSON(nonce)]))
        let frame = try await c.receive(timeout: 10), h = frame.header
        func refuse(_ code: String, _ message: String) async throws -> JSON? {
            log("Connection refused: \(code)")
            try await c.send(Frame(["type": "ERROR", "code": JSON(code), "message": JSON(message)]))
            try? await Task.sleep(for: .milliseconds(200))
            return nil
        }
        guard frame.type == "HELLO", let id = h["deviceId"].string, DenCam.isHex(id, 32), let channel = h["channel"].string, ["control", "preview", "transfer"].contains(channel) else { return try await refuse("BAD_REQUEST", "Unexpected message") }
        guard h["protocol"]["major"].int == DenCam.major else { return try await refuse("PROTOCOL_VERSION", "Studio and camera need the same major version. Update both apps.") }
        guard DenCam.verify(hello: h, nonce: nonce, fingerprint: fingerprint) else { return try await refuse("BAD_SIGNATURE", "The camera could not prove its identity") }
        if h["pairing"].isObject, channel == "control" {
            guard pairing.redeem(token: h["pairing"]["token"].string, code: h["pairing"]["code"].string) else { return try await refuse("PAIRING_REJECTED", "The pairing code is wrong or has expired") }
            let p = PairedCamera(deviceId: id, publicKey: h["publicKey"].string ?? "", name: Self.clip(h["name"].string, 40), model: Self.clip(h["model"].string, 60), platform: Self.clip(h["platform"].string, 20), pairedAt: Date())
            try pairing.enrol(p)
            if let known = camera(id) { known.paired = p } else { cameras.append(Camera(p)) }
            log("Paired \(p.name)")
        }
        guard pairing[id] != nil else { return try await refuse("NOT_PAIRED", "This phone is not paired with this Studio") }
        c.authenticated()
        try await c.send(Frame(["type": "WELCOME", "studioId": JSON(studioId), "studioName": JSON(settings.name), "paired": true, "heartbeatMs": 1500]))
        return h
    }

    private func serveControl(_ c: FrameChannel, _ camera: Camera, _ hello: JSON) async throws {
        camera.attach(c)
        camera.name = Self.clip(hello["name"].string, 40)
        camera.simulated = hello["simulated"].bool == true
        camera.lastHeard = Clock.now
        log("\(camera.name) connected")
        let pinger = Task {
            var n: Int64 = 0
            while !Task.isCancelled {
                n += 1
                camera.ping(n, Clock.now)
                try await c.send(Frame(["type": "PING", "id": JSON(n)]))
                try await Task.sleep(for: .milliseconds(n < 8 ? 100 : 1500))
            }
        }
        defer {
            pinger.cancel()
            if camera.detach(c) { log("\(camera.name) disconnected") }
        }
        while true {
            let f = try await c.receive(timeout: 15), h = f.header
            camera.lastHeard = Clock.now
            switch f.type {
            case "PONG": camera.pong(h["id"].int ?? 0, mono: h["monoMs"].int ?? 0, now: Clock.now)
            case "STATE": if camera.accept(h) { onState(camera) }
            case "HEALTH": camera.health = h
            case "CAPABILITIES": camera.capabilities = h
            case "MANIFEST": onManifest(camera, h)
            case "EVENT": log("\(camera.name): \(h["severity"].string ?? "") \(h["code"].string ?? "") \(h["message"].string ?? "")")
            case "ACK": if let w = camera.waiting[h["commandId"].string ?? ""] { w.ack = h; w.poke() }
            case "RESULT": if let w = camera.waiting[h["commandId"].string ?? ""] { w.result = h; w.poke() }
            default: break
            }
        }
    }

    private func servePreview(_ c: FrameChannel, _ camera: Camera) async throws {
        while true {
            let f = try await c.receive(timeout: nil)
            guard f.type == "PREVIEW" else { continue }
            if f.body.starts(with: [0xFF, 0xD8]) { camera.show(preview: f.body, rotation: Int(f.header["rotation"].int ?? 0), now: Clock.now) }
            try await c.send(Frame(["type": "PREVIEW_ACK", "seq": f.header["seq"]]))
        }
    }

    // MARK: Commands

    @discardableResult
    public func command(_ camera: Camera, _ action: String, _ args: JSON = [:], session: String? = nil, timeoutMs: Int = 15_000, expires: Int64? = nil) async -> Outcome {
        guard let control = camera.control else { return .offline }
        let id = UUID().uuidString.lowercased(), w = Waiter()
        let message = Frame(["type": "COMMAND", "id": JSON(id), "action": JSON(action), "sessionId": JSON(session), "args": args, "expiresAtMonoMs": JSON(expires)])
        camera.waiting[id] = w
        defer { camera.waiting[id] = nil }
        let dropped = Outcome(false, "OFFLINE", "The connection dropped before the camera confirmed")
        do {
            try await control.send(message)
            if await !w.wait(ms: 3000, until: { w.ack != nil || w.result != nil }) {
                try await control.send(message) // same id, so a duplicate delivery is harmless
                if await !w.wait(ms: timeoutMs, until: { w.ack != nil || w.result != nil }) { return .noAnswer }
            }
            if let a = w.ack, a["accepted"].bool != true { return Outcome(false, a["code"].string, a["message"].string) }
            if await !w.wait(ms: timeoutMs, until: { w.result != nil }) { return .noAnswer }
            guard let r = w.result else { return dropped }
            return Outcome(r["ok"].bool == true, r["code"].string, r["message"].string, data: r["data"])
        } catch { return dropped }
    }

    private func each<T: Sendable>(_ group: [Camera], _ work: @escaping @MainActor (Camera) async -> T) async -> [(Camera, T)] {
        let tasks = group.map { c in (c, Task { await work(c) }) }
        var out: [(Camera, T)] = []
        for (c, t) in tasks { out.append((c, await t.value)) }
        return out
    }

    public func preflight(_ group: [Camera]) async -> [(Camera, Outcome)] {
        let args: JSON = ["plannedMinutes": JSON(settings.plannedMinutes)]
        return await each(group) { await self.command($0, "PREPARE", args) }
    }

    /// Starts every given camera at one common moment and records each real outcome. Never claims success for the group.
    @discardableResult public func record(_ name: String, _ group: [Camera]) async -> SessionRecord {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines), sid: String
        if let running = activeSession { sid = running.id } else {
            var s = SessionRecord(id: UUID().uuidString.lowercased(), name: trimmed.isEmpty ? "Session" : trimmed, started: Date())
            s.active = true
            s.plannedMinutes = settings.plannedMinutes
            sid = s.id
            sessions[sid] = s
        }
        let title = sessions[sid]!.name
        for c in group { ensure(sid, c) }
        save(sessions[sid]!, "sessions/\(sid).json")
        let slowest = group.compactMap { $0.clock?.uncertainty }.max() ?? 0
        let start = Clock.now + 1500 + Int64(min(1500, slowest * 4))
        _ = await each(group) { c in
            let clock = c.clock
            let at = clock.map { Int64(Double(start) + $0.offset) }
            let o = await self.command(c, "START_AT", ["sessionName": JSON(title), "startAtMonoMs": JSON(at)], session: sid, expires: at.map { $0 + 5000 })
            var offset: Double?
            self.update(sid, camera: c.deviceId) { e in
                e.started = o.ok || e.started
                e.startMessage = o.ok ? "" : o.message ?? o.code ?? "Did not start"
                if o.ok, let first = o.data["firstSampleMonoMs"].int, let clock {
                    offset = (Double(first) - clock.offset - Double(start)).rounded()
                    e.startOffsetMs = offset
                    e.clockUncertaintyMs = (clock.uncertainty * 10).rounded() / 10
                }
            }
            self.log("Start \(c.name): \(o.ok ? "recording, \(offset.map { "\(Int($0)) ms from target" } ?? "start time unknown")" : "\(o.code ?? "") \(o.message ?? "")")")
        }
        // No camera confirmed and none might still be running: there is no session to keep open.
        let s = sessions[sid]!
        if s.cameras.allSatisfy({ !$0.started }), !s.cameras.contains(where: { e in camera(e.deviceId).map { $0.sessionId == sid && $0.busy || $0.link() == .offline } ?? false }) {
            update(sid) { $0.active = false; $0.stopped = Date() }
        }
        return sessions[sid]!
    }

    private func ensure(_ sid: String, _ c: Camera) {
        guard var s = sessions[sid], !s.cameras.contains(where: { $0.deviceId == c.deviceId }) else { return }
        s.cameras.append(SessionCamera(deviceId: c.deviceId, name: c.name, folder: String(format: "%02d-", s.cameras.count + 1) + DenCam.sanitise(c.name), model: c.paired.model))
        sessions[sid] = s
    }

    /// Stops the given cameras of the active session. An unreachable camera stays listed as unconfirmed and is stopped when it returns.
    @discardableResult public func stop(only: [Camera]? = nil) async -> SessionRecord? {
        guard let s = activeSession else { return nil }
        let targets = s.cameras.filter { e in (e.started || camera(e.deviceId)?.sessionId == s.id) && !e.stopConfirmed && (only?.contains { $0.deviceId == e.deviceId } ?? true) }.map(\.deviceId)
        update(s.id) { r in for i in r.cameras.indices where targets.contains(r.cameras[i].deviceId) { r.cameras[i].stopRequested = true } }
        _ = await each(targets.compactMap(camera)) { await self.stopOne(s.id, $0) }
        closeIfDone(s.id)
        return sessions[s.id]
    }

    private func stopOne(_ sid: String, _ c: Camera) async {
        guard stopping.insert(c.deviceId).inserted else { return }
        defer { stopping.remove(c.deviceId) }
        let o = await command(c, "STOP", session: sid, timeoutMs: 45_000)
        update(sid, camera: c.deviceId) { e in
            // INTERRUPTED and similar are definitive: the camera is not recording any more, but it was not a clean take.
            e.stopConfirmed = e.stopConfirmed || o.ok || !["OFFLINE", "NO_ANSWER"].contains(o.code)
            e.stopMessage = o.ok ? "" : o.message ?? o.code ?? ""
        }
        log("Stop \(c.name): \(o.ok ? "complete" : "\(o.code ?? "") \(o.message ?? "")")")
    }

    private func closeIfDone(_ sid: String) {
        guard let s = sessions[sid], s.active, !s.cameras.contains(where: { $0.started && !$0.stopConfirmed }) else { return }
        update(sid) { $0.active = false; $0.stopped = Date() }
        writeSessionFile(sid)
    }

    /// Lets the operator close a session whose missing camera will not return.
    public func forceClose() { if let s = activeSession { update(s.id) { $0.active = false; $0.stopped = Date() } } }

    public func unpair(_ c: Camera) async {
        do { try pairing.remove(c.deviceId) } catch { log("Could not save cameras.json: \(error.localizedDescription)") }
        cameras.removeAll { $0 === c }
        if let control = c.control {
            try? await control.send(Frame(["type": "ERROR", "code": "REVOKED", "message": "Studio removed this camera"]))
            control.close()
        }
    }

    // MARK: Reports from cameras

    private func onState(_ c: Camera) {
        guard c.busy, let sid = c.sessionId, let e = sessions[sid]?.cameras.first(where: { $0.deviceId == c.deviceId }) else { return }
        if !e.started, c.recState == .recording { update(sid, camera: c.deviceId) { $0.started = true; $0.startMessage = "" } }
        // The operator already stopped this take while the phone was out of reach.
        guard e.stopRequested, !e.stopConfirmed, c.recState == .recording, !stopping.contains(c.deviceId) else { return }
        Task { await stopOne(sid, c); closeIfDone(sid) }
    }

    private static func utc(_ m: JSON) -> Date { Date(timeIntervalSince1970: Double(min(max(m["startedUtcMs"].int ?? 0, 0), 4_102_444_800_000)) / 1000) }

    private func onManifest(_ c: Camera, _ m: JSON) {
        guard let sid = m["sessionId"].string, DenCam.isUUID(sid), m["studioId"].string == studioId else { return }
        c.manifests[sid] = m
        // A session this Studio started but lost (new Mac, deleted library) is adopted from the phone's own record.
        if sessions[sid] == nil { sessions[sid] = SessionRecord(id: sid, name: Self.clip(m["sessionName"].string, 120), started: Self.utc(m)) }
        let adopted = !sessions[sid]!.cameras.contains { $0.deviceId == c.deviceId }
        ensure(sid, c)
        update(sid, camera: c.deviceId) { e in
            e.manifest = m
            if adopted { e.started = true }
            if e.stopRequested, ["COMPLETE", "INTERRUPTED"].contains(m["state"].string) { e.stopConfirmed = true }
        }
        reconcile(sid, c.deviceId, Clip.all(in: m))
        if sessions[sid]!.active, sessions[sid]!.cameras.contains(where: \.stopRequested) { closeIfDone(sid) }
    }

    // MARK: Transfers

    private func reconcile(_ sid: String, _ deviceId: String, _ clips: [Clip]) {
        for clip in clips where transfers[clip.clipId] == nil {
            let t = Transfer(sessionId: sid, deviceId: deviceId, clip: clip), memo = memory[clip.clipId]
            t.path = memo?.path
            t.state = memo.flatMap { TransferState(rawValue: $0.state) } ?? (settings.autoTransfer ? .queued : .paused)
            if t.state == .verified { t.received = clip.bytes }
            transfers[clip.clipId] = t
        }
    }

    private func set(_ t: Transfer, _ state: TransferState, _ detail: String = "") {
        t.state = state
        t.detail = detail
        if state != .active { t.bytesPerSecond = 0 }
        memory[t.clip.clipId] = Memo(state: [.verified, .paused].contains(state) ? state.rawValue : "queued", path: t.path)
        save(memory, "transfers.json")
    }

    public func enqueue(_ items: [Transfer]) { for t in items where [.paused, .failed, .waiting].contains(t.state) { t.failures = 0; t.notBefore = 0; set(t, .queued) } }
    public func pause(_ items: [Transfer]) { for t in items where t.state != .verified { let active = t.state == .active; set(t, .paused); if active { cancel(t) } } }
    public func pauseAll(_ paused: Bool) {
        transfersPaused = paused
        if paused { for t in transfers.values where t.state == .active { set(t, .queued, "Paused"); cancel(t) } }
    }
    private func cancel(_ t: Transfer) { if let c = camera(t.deviceId) { Task { await command(c, "CANCEL_TRANSFER", ["clipId": JSON(t.clip.clipId)], session: t.sessionId) } } }

    private func schedule(_ now: Int64) {
        for t in transfers.values where t.state == .active && now > t.deadline { retry(t, "No data arrived", now) }
        let pending = transfers.values.filter { [.queued, .waiting].contains($0.state) }.sorted { ($0.clip.seq, $0.deviceId) < ($1.clip.seq, $1.deviceId) }
        guard !pending.isEmpty else { return }
        let blocked = transfersPaused ? "Paused" : activeSession != nil || cameras.contains { $0.busy && $0.connected } ? "Waits until recording ends" : destinationStatus.blocks
        let running = transfers.values.filter { $0.state == .active }
        var active = running.count, used = Set(running.map(\.deviceId))
        for t in pending {
            let c = camera(t.deviceId)
            let why = blocked ?? (c?.connected != true ? "Waits for the camera" : now < t.notBefore ? t.detail : destinationFree - Destination.reserve < t.clip.bytes ? "The drive is full" : nil)
            if let why {
                if t.state != .waiting || t.detail != why { t.state = .waiting; t.detail = why }
                continue
            }
            if t.state != .queued || !t.detail.isEmpty { t.state = .queued; t.detail = "" }
            guard active < settings.parallelTransfers, used.insert(t.deviceId).inserted, let c else { continue }
            active += 1
            t.state = .active
            (t.deadline, t.sampleAt, t.sampleBytes) = (now + 15_000, now, t.received)
            Task {
                let o = await command(c, "TRANSFER", ["clipId": JSON(t.clip.clipId)], session: t.sessionId)
                guard !o.ok, t.state == .active else { return }
                if o.code == "UNKNOWN_CLIP" { set(t, .failed, "The clip is no longer on the phone") } else { retry(t, o.message ?? "The camera refused", Clock.now) }
            }
        }
    }

    private func retry(_ t: Transfer, _ why: String, _ now: Int64) {
        guard t.state == .active else { return }
        t.failures += 1
        t.notBefore = now + min(60_000, 1000 << Int64(min(6, t.failures)))
        set(t, t.failures >= 12 ? .failed : .waiting, why)
        log("Transfer \(t.clip.file): \(why)")
    }

    private func serveTransfer(_ c: FrameChannel, _ camera: Camera) async throws {
        let begin = try await c.receive(timeout: 10), h = begin.header, id = h["clipId"].string ?? ""
        func fail(_ code: String, _ message: String, retryable: Bool = true, _ t: Transfer?) async {
            if let t { retry(t, message, Clock.now) }
            try? await c.send(Frame(["type": "UPLOAD_ERROR", "clipId": JSON(id), "code": JSON(code), "message": JSON(message), "retryable": JSON(retryable)]))
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard begin.type == "UPLOAD_BEGIN", let t = transfers[id], t.deviceId == camera.deviceId, t.state == .active, t.sessionId == h["sessionId"].string,
              t.clip.bytes == h["bytes"].int, t.clip.sha256 == h["sha256"].string, let s = sessions[t.sessionId], let e = s.cameras.first(where: { $0.deviceId == camera.deviceId })
        else { return await fail("NOT_REQUESTED", "This upload was not requested", retryable: false, nil) }
        let destination = destination, clip = t.clip
        do {
            guard try await background({ destination.check(needed: clip.bytes).status }) == .ready else { return await fail("DESTINATION", "The drive is not ready", t) }
            let final = try destination.resolve(s.folder, "cameras", e.folder, clip.file)
            // Copied earlier, for example before Studio's records were reset. Same content is accepted, different content is never replaced.
            if try await background({ Storage.exists(final) }) {
                guard try await background({ try Storage.size(final) == clip.bytes && Storage.hash(final) == clip.sha256 }) else {
                    t.failures = 99
                    return await fail("FILE_EXISTS", "A different file with this name already exists", retryable: false, t)
                }
                return try await verified(c, t, final, s, e)
            }
            let part = try await PartialFile(final: final, clip: clip)
            defer { Task { await part.close() } }
            t.received = await part.offset
            try await c.send(Frame(["type": "UPLOAD_STATUS", "clipId": JSON(id), "offset": JSON(t.received)]))
            while true {
                let f = try await c.receive(timeout: 20)
                guard t.state == .active else { return }
                if f.type == "UPLOAD_END" { break }
                guard f.type == "CHUNK" else { continue }
                if [.missing, .wrongDrive].contains(try await background({ destination.check().status })) { return await fail("DESTINATION", "The drive was disconnected", t) }
                t.received = try await part.append(at: f.header["offset"].int ?? -1, f.body, sha256: f.header["sha256"].string ?? "")
                let now = Clock.now
                t.deadline = now + 25_000
                if now - t.sampleAt > 1000 {
                    t.bytesPerSecond = Double(t.received - t.sampleBytes) * 1000 / Double(now - t.sampleAt)
                    (t.sampleAt, t.sampleBytes) = (now, t.received)
                }
                try await c.send(Frame(["type": "CHUNK_ACK", "clipId": JSON(id), "offset": JSON(t.received)]))
            }
            t.deadline = Clock.now + 600_000 // hashing several GB on a slow drive takes a while
            try await part.finish()
            try await verified(c, t, final, s, e)
        } catch let error as ProtocolError where error.code != "OFFLINE" {
            await fail(error.code, error.message, t)
        } catch {
            let ready = (try? await background { destination.check().status }) == .ready
            retry(t, ready ? "The connection dropped; it will resume" : "The drive was disconnected", Clock.now)
        }
    }

    private func verified(_ c: FrameChannel, _ t: Transfer, _ url: URL, _ s: SessionRecord, _ e: SessionCamera) async throws {
        t.path = url.path
        t.received = t.clip.bytes
        set(t, .verified)
        _ = await writer.write(sessions[s.id]?.cameras.first { $0.deviceId == e.deviceId }?.manifest ?? .null, destination, [s.folder, "cameras", e.folder, "camera-manifest.json"])
        writeSessionFile(s.id)
        log("Verified \(e.folder)/\(t.clip.file)")
        try await c.send(Frame(["type": "VERIFIED", "clipId": JSON(t.clip.clipId), "sha256": JSON(t.clip.sha256)]))
        _ = try? await c.receive(timeout: 5) // the phone closes once it has stored the receipt
    }

    public func writeSessionFile(_ sid: String) {
        guard let s = sessions[sid] else { return }
        let (writer, destination) = (writer, destination)
        Task { if let problem = await writer.write(s, destination, [s.folder, "session.json"]) { log("session.json not written: \(problem)") } }
    }

    public func deleteVerified(_ c: Camera, _ sid: String) async -> Outcome {
        let ids = transfers.values.filter { $0.sessionId == sid && $0.deviceId == c.deviceId && $0.state == .verified && $0.path.map(FileManager.default.fileExists) ?? false }.map { JSON($0.clip.clipId) }
        guard !ids.isEmpty else { return Outcome(false, "NOT_VERIFIED", "No verified copies are reachable right now") }
        return await command(c, "DELETE_VERIFIED", ["clipIds": .array(ids)], session: sid)
    }

    /// Imports a folder exported on the phone. Every file is checked against the manifest before it is copied.
    public func importFolder(_ folder: URL) async -> String {
        let manifest = try? await background { JSON.parse(try Data(contentsOf: folder.appendingPathComponent("manifest.json"))) }
        guard let m = manifest ?? nil, let sid = m["sessionId"].string, DenCam.isUUID(sid) else { return "This folder has no DenCam manifest.json" }
        let destination = destination, clips = Clip.all(in: m)
        guard (try? await background { destination.check().status }) == .ready else { return "The destination drive is not ready" }
        if sessions[sid] == nil { sessions[sid] = SessionRecord(id: sid, name: Self.clip(m["sessionName"].string, 120), started: Self.utc(m)) }
        let ids = Set(clips.map(\.clipId))
        if !sessions[sid]!.cameras.contains(where: { !ids.isDisjoint(with: $0.clips.map(\.clipId)) }) {
            var e = SessionCamera(deviceId: "import-\(clips.first?.clipId ?? sid)", name: "Imported", folder: String(format: "%02d-Imported", sessions[sid]!.cameras.count + 1), model: "")
            (e.started, e.stopConfirmed, e.manifest) = (true, true, m)
            update(sid) { $0.cameras.append(e) }
        }
        let s = sessions[sid]!, e = s.cameras.first { !ids.isDisjoint(with: $0.clips.map(\.clipId)) }
        guard let e else { return "The manifest lists no clips" }
        reconcile(sid, e.deviceId, clips)
        var copied = 0, skipped = 0, bad = 0
        for clip in clips {
            guard let t = transfers[clip.clipId] else { continue }
            if t.state == .verified, let p = t.path, FileManager.default.fileExists(atPath: p) { skipped += 1; continue }
            do {
                let target = try destination.resolve(s.folder, "cameras", e.folder, clip.file)
                try await background {
                    let source = folder.appendingPathComponent(clip.file), temp = target.appendingPathExtension("import")
                    if !Storage.exists(target) {
                        guard Storage.size(source) == clip.bytes else { throw ProtocolError("FILE_HASH", "Size") }
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? FileManager.default.removeItem(at: temp)
                        try FileManager.default.copyItem(at: source, to: temp)
                        guard try Storage.hash(temp) == clip.sha256 else { try? FileManager.default.removeItem(at: temp); throw ProtocolError("FILE_HASH", "Hash") }
                        try FileManager.default.moveItem(at: temp, to: target)
                    } else if try Storage.hash(target) != clip.sha256 { throw ProtocolError("FILE_EXISTS", "Different file") }
                }
                t.path = target.path
                t.received = clip.bytes
                set(t, .verified)
                copied += 1
            } catch { bad += 1 }
        }
        writeSessionFile(sid)
        return "\(copied) imported, \(skipped) already there, \(bad) missing or damaged"
    }

    // MARK: Supervision

    public func refreshDestination() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let destination = destination
        guard let r = try? await background({ destination.check() }) else { return }
        if destinationStatus != r.status { destinationStatus = r.status }
        if destinationFree != r.free { destinationFree = r.free }
    }

    public func chooseDestination(_ folder: URL) async throws {
        let destination = destination
        try await background { try destination.choose(folder) }
        await refreshDestination()
    }

    func tick(_ now: Int64) {
        Task { await refreshDestination() }
        schedule(now)
        alerts.update(conditions(now), now: now)
    }

    func conditions(_ now: Int64) -> [Condition] {
        var list: [Condition] = []
        let session = activeSession
        let planned = session.map { Double($0.plannedMinutes) - Date().timeIntervalSince($0.started) / 60 } ?? Double(settings.plannedMinutes)
        for c in cameras {
            func add(_ key: String, _ s: Severity, _ m: String) { list.append(Condition("\(c.deviceId)/\(key)", c.name, s, m)) }
            let entry = session?.cameras.first { $0.deviceId == c.deviceId }
            let expected = entry.map { $0.started && !$0.stopRequested } ?? false, link = c.link(now), state = c.state ?? .null, health = c.health ?? .null
            if link == .offline {
                if let entry, entry.stopRequested, !entry.stopConfirmed { add("stop", .critical, "Stop is not confirmed. Stop it on the phone, or bring it back into range.") }
                else if expected || c.busy { add("offline", .critical, "Connection lost while recording. The phone keeps recording locally; its current state is unknown.") }
                continue
            }
            if link == .stale { add("stale", .warning, "No status for \((now - c.lastHeard) / 1000) s") }
            let error = state["error"]["message"].string ?? ""
            if c.recState == .error { add("state", .critical, "Camera problem. \(error)") }
            else if c.recState == .interrupted { add("state", .critical, "Recording was interrupted. \(error)") }
            else if expected, !c.busy, c.state != nil { add("state", .critical, "This camera is not recording.") }
            else if state["error"]["code"].string == "PREVIOUS_INTERRUPTED" { add("previous", .warning, error.isEmpty ? "The previous recording was interrupted" : error) }
            let rec = state["recording"]
            if c.recState == .recording, (rec["lastSampleAgeMs"].int ?? 0) > 3000 { add("stall", .critical, "The recorder is not receiving new video.") }
            if let d = rec["dropped"].int, d > 0 { add("dropped", d > 90 ? .critical : .warning, "\(d) frames dropped in this recording") }
            for flag in state["flags"].array.compactMap(\.string) {
                if flag == "APP_HIDDEN" { add("hidden", c.paired.platform == "ios" ? .critical : .warning, "DenCam is not on screen on this phone.") }
                if flag == "AUDIO_LOST" { add("audio", .warning, "Scratch audio stopped. Video continues.") }
            }
            if let mode = state["preview"]["mode"].string, mode != "off", c.previewAt > 0, now - c.previewAt > 6000, state["armed"].bool == true {
                add("preview", .warning, "Preview frozen for \((now - c.previewAt) / 1000) s. Recording status is separate.")
            }
            if let percent = health["battery"]["percent"].int, health["battery"]["charging"].bool != true {
                // Hysteresis: clear only after the level recovered by five points.
                let latched = battery[c.deviceId] ?? .info
                let level: Severity = percent < 10 || latched == .critical && percent < 15 ? .critical : percent < 20 || latched >= .warning && percent < 25 ? .warning : .info
                battery[c.deviceId] = level
                if level > .info { add("battery", level, "Battery at \(percent) % and not charging") }
            } else { battery[c.deviceId] = nil }
            if let minutes = health["estimatedMinutesRemaining"].int {
                if minutes < 10 { add("storage", .critical, "About \(minutes) minutes of storage left") }
                else if Double(minutes) < max(planned, 0) + 15 { add("storage", .warning, "About \(minutes) minutes of storage left, less than planned") }
            }
            if health["thermal"].string == "critical" { add("thermal", .critical, "The phone is overheating and may stop.") }
            else if health["thermal"].string == "serious" { add("thermal", .warning, "The phone is hot.") }
            if let sid = c.sessionId, let m = c.manifests[sid], !m["corrupt"].array.isEmpty { add("corrupt", .critical, "The last segment was damaged. Earlier segments are safe.") }
        }
        let pending = transfers.values.filter { ![.verified, .paused].contains($0.state) }
        if !pending.isEmpty, session == nil, destinationStatus != .ready {
            let message = switch destinationStatus {
            case .notChosen: "Choose where to save footage."
            case .wrongDrive: "A different drive is connected at the saved location. Nothing is written to it."
            case .lowSpace: "The footage drive is nearly full."
            case .notWritable: "The footage folder is not writable."
            default: "The footage drive is not connected. Recordings are safe on the phones."
            }
            list.append(Condition("destination", "Transfers", destinationStatus == .notChosen ? .warning : .critical, message))
        }
        if pending.contains(where: { $0.state == .failed }) { list.append(Condition("transfer-failed", "Transfers", .warning, "Some clips could not be copied. They are still on the phones.")) }
        if let serverProblem { list.append(Condition("server", "Studio", .critical, serverProblem)) }
        return list
    }

    /// Plain text, without addresses, tokens or keys.
    public func diagnostics(version: String) -> String {
        var out = ["DenCam Studio \(version), protocol \(DenCam.major).\(DenCam.minor), \(ProcessInfo.processInfo.operatingSystemVersionString)",
                   "Destination: \(destinationStatus), \(destination.fileSystem ?? "unknown file system")"]
        for c in cameras { out.append("\(c.name) | \(c.paired.model) | \(c.link()) | \(c.recState?.rawValue ?? "-") | clock ±\(c.clock.map { String(format: "%.1f", $0.uncertainty) } ?? "?") ms | \(c.health.map { String(decoding: $0.data(), as: UTF8.self) } ?? "-")") }
        for (state, items) in Dictionary(grouping: transfers.values, by: \.state) { out.append("Transfers \(state.rawValue): \(items.count)") }
        return (out + logLines).joined(separator: "\n").replacing(#/\b(\d{1,3}\.){3}\d{1,3}\b|\b[0-9a-f]{32,64}\b/#, with: "[redacted]")
    }
}
