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
    public internal(set) var events: [String: EventRecord] = [:]
    /// What is being made right now, in words. Nil when nothing is.
    public internal(set) var making: String?
    /// What Audacity does for the running set.
    public internal(set) var sound = SoundState.off
    public private(set) var transfersPaused = false
    public private(set) var destinationStatus = DestinationStatus.notChosen
    public private(set) var destinationFree: Int64 = 0
    public private(set) var logLines: [String] = []
    public internal(set) var port: UInt16 = 0
    public internal(set) var serverProblem: String?
    /// Studio time of the running sync cue; the screen counts down to it and flashes too.
    public private(set) var cueAt: Int64?
    /// What only the app can see: laptop power and similar.
    @ObservationIgnored public var hostConditions: (() -> [Condition])?
    @ObservationIgnored private var yielding: String?
    /// From this much waiting footage on, a phone with little storage gets the network for itself.
    @ObservationIgnored var lagSeconds = 30
    /// The DJ recording or the edit files of a finished session are being prepared.
    public internal(set) var finishing = false
    @ObservationIgnored var finisher: Task<Void, Never>?
    @ObservationIgnored var finishLog = ""
    @ObservationIgnored public var reader: SoundReader?
    @ObservationIgnored public var audacity = AudacityLink()
    @ObservationIgnored var soundWork: Task<Void, Never>?
    @ObservationIgnored var soundCheckedAt: Int64 = 0
    /// Studio started the recording that runs in Audacity now.
    @ObservationIgnored var soundOurs = false
    /// Files that could not be made or read, so that they are not tried again every few seconds.
    @ObservationIgnored var givenUp: Set<String> = []
    @ObservationIgnored var soundTriedAt: Int64 = 0
    /// Told once when a session is complete on the drive: title and text.
    @ObservationIgnored public var finishedNotice: ((String, String) -> Void)?
    public var settings: StudioSettings { didSet { if settings != oldValue { save(settings, "settings.json") } } }

    @ObservationIgnored public let fingerprint: String
    @ObservationIgnored public let pairing: PairingBook
    @ObservationIgnored public let destination: Destination
    public let alerts = AlertBoard()
    @ObservationIgnored let data: URL
    @ObservationIgnored private var memory: [String: Memo]
    @ObservationIgnored private var battery: [String: Severity] = [:]
    @ObservationIgnored private var stopping: Set<String> = []
    @ObservationIgnored private var weak: Set<String> = []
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
        for f in (try? FileManager.default.contentsOfDirectory(at: data.appendingPathComponent("events"), includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" {
            if let e = Storage.read(EventRecord.self, f) { events[e.id] = e }
        }
        for s in sessions.values { for c in s.cameras { reconcile(s.id, c.deviceId, c.clips) } }
    }

    public func startTicking() {
        #if os(macOS)
        if reader == nil { reader = MacSound() }
        #endif
        resumeSound()
        startFinishing()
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
        finisher?.cancel()
        dropConnections()
    }

    /// Cameras reconnect by themselves. Used on wake from sleep, when old sockets look alive but are not.
    public func dropConnections() { for c in cameras { c.control?.close() } }

    /// Usually one. A camera that had to start again during a set has a second one.
    public var activeSessions: [SessionRecord] { sessions.values.filter(\.active).sorted { ($0.started, $0.id) < ($1.started, $1.id) } }
    public var activeSession: SessionRecord? { activeSessions.first }
    /// Cameras that should be recording, each in its latest recording.
    public var expected: [SessionCamera] { var seen: Set<String> = []; return activeSessions.reversed().flatMap(\.cameras).filter { $0.started && seen.insert($0.deviceId).inserted } }
    public var sessionList: [SessionRecord] { sessions.values.sorted { $0.started > $1.started } }
    public var transferList: [Transfer] { transfers.values.sorted { ($0.sessionId, $0.deviceId, $0.clip.seq) < ($1.sessionId, $1.deviceId, $1.clip.seq) } }
    public func camera(_ deviceId: String) -> Camera? { cameras.first { $0.deviceId == deviceId } }
    public var working: Bool { activeSession != nil || finishing || transfers.values.contains { $0.state == .active } }

    /// The laptop must not fall asleep now. That includes a break, when the phones stay connected.
    public var awake: Bool { working || paused != nil }

    static let clockFormat: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm:ss"; return f }()
    public func log(_ line: String) {
        logLines.append("\(Self.clockFormat.string(from: Date())) \(line)")
        if logLines.count > 1000 { logLines.removeFirst(logLines.count - 1000) }
        LogFile.append(line, to: data.appendingPathComponent("studio.log"))
    }

    func save<T: Encodable>(_ v: T, _ name: String) {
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
            if f.body.starts(with: [0xFF, 0xD8]) { camera.show(preview: f.body, rotation: Int(f.header["rotation"].int ?? 0), now: Clock.now, takenAt: f.header["monoMs"].int) }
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

    func each<T: Sendable>(_ group: [Camera], _ work: @escaping @MainActor (Camera) async -> T) async -> [(Camera, T)] {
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
    /// Without a running set this begins the next one, in the open evening or in a new one. During a set the camera joins it.
    @discardableResult public func record(_ name: String, _ group: [Camera], title: String = "") async -> SessionRecord {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines), extra = FileNames.clean(title, "")
        guard let main = activeSession else {
            let s = open(openEvent ?? beginEvent(trimmed), title: extra.isEmpty ? nil : extra, of: nil)
            soundStart(s.id)
            return await start(s.id, group)
        }
        // The phone closed the recording it stopped. Going on in the same set needs a new one, which shares everything else.
        let again = group.filter { c in !c.busy && activeSessions.contains { $0.cameras.contains { $0.deviceId == c.deviceId && $0.started } } }
        let fresh = group.filter { c in !again.contains { $0 === c } }
        var result = main
        if !fresh.isEmpty { result = await start(main.id, fresh) }
        if !again.isEmpty {
            for c in again { for s in activeSessions { update(s.id, camera: c.deviceId) { $0.stopRequested = true; $0.stopConfirmed = true } } }
            let s = open(main.event.flatMap { events[$0] } ?? beginEvent(main.name), title: main.title, of: main)
            let r = await start(s.id, again)
            closeIfDone(main.id)
            if fresh.isEmpty { result = r }
        }
        return result
    }

    private func open(_ e: EventRecord, title: String?, of main: SessionRecord?) -> SessionRecord {
        var s = SessionRecord(id: UUID().uuidString.lowercased(), name: e.name, started: Date())
        let n = main?.set ?? nextSet(e)
        (s.active, s.plannedMinutes, s.event, s.set, s.title, s.startClock) = (true, settings.plannedMinutes, e.id, n, title, main.flatMap(setClock))
        let base = "\(e.folder)/Original files/\(FileNames.clean(self.title(n, title)))", taken = Set(sessions.values.map { $0.folder.lowercased() })
        s.folder = FileNames.free(base, "") { taken.contains($0.lowercased()) }
        sessions[s.id] = s
        return s
    }

    /// The common start of a set on Studio's clock. Unknown after the laptop restarted, unless a phone that still records knows it.
    func setClock(_ s: SessionRecord) -> Double? {
        if let c = s.startClock, let first = group(s)?.first ?? Optional(s), abs((Double(Clock.now) - c) / 1000 - Date().timeIntervalSince(first.started)) < 60 { return c }
        return commonStart(s)
    }

    private func start(_ sid: String, _ group: [Camera]) async -> SessionRecord {
        let s0 = sessions[sid]!, title = (s0.set ?? 1) > 1 || s0.title != nil ? "\(s0.name), \(self.title(s0.set ?? 1, s0.title))" : s0.name
        for c in group { ensure(sid, c) }
        let slowest = group.compactMap { $0.clock?.uncertainty }.max() ?? 0
        let start = Clock.now + 1500 + Int64(min(1500, slowest * 4)), known = s0.startClock != nil || s0.cameras.contains(where: \.started) || (self.group(s0)?.sessions.count ?? 1) > 1
        let common = known ? setClock(s0) : Double(start)
        if s0.startClock == nil, let common { update(sid) { $0.startClock = common } }
        save(sessions[sid]!, "sessions/\(sid).json")
        _ = await each(group) { c in
            let clock = c.clock
            let at = clock.map { Int64(Double(start) + $0.offset) }
            let o = await self.command(c, "START_AT", ["sessionName": JSON(title), "startAtMonoMs": JSON(at)], session: sid, expires: at.map { $0 + 5000 })
            var offset: Double?
            self.update(sid, camera: c.deviceId) { e in
                e.started = o.ok || e.started
                e.startMessage = o.ok ? "" : o.message ?? o.code ?? "Did not start"
                if o.ok { (e.stopRequested, e.stopConfirmed) = (false, false) }
                if o.ok, let first = o.data["firstSampleMonoMs"].int, let clock {
                    offset = (Double(first) - clock.offset - Double(start)).rounded()
                    e.startOffsetMs = common.map { (Double(first) - clock.offset - $0).rounded() }
                    e.clockUncertaintyMs = (clock.uncertainty * 10).rounded() / 10
                }
            }
            self.log("Start \(c.name): \(o.ok ? "recording, \(offset.map { "\(Int($0)) ms from target" } ?? "start time unknown")" : "\(o.code ?? "") \(o.message ?? "")")")
        }
        // No camera confirmed and none might still be running: there is no session to keep open.
        let s = sessions[sid]!
        if s.active, s.cameras.allSatisfy({ !$0.started }), !s.cameras.contains(where: { e in camera(e.deviceId).map { $0.sessionId == sid && $0.busy || $0.link() == .offline } ?? false }) { end(sid) }
        return sessions[sid]!
    }

    /// The only way a recording ends in the records. When it was the last of its set, the clean sound ends too.
    private func end(_ sid: String) {
        update(sid) { $0.active = false; $0.stopped = Date() }
        if activeSession == nil { soundEnd(sid) }
    }

    private func ensure(_ sid: String, _ c: Camera) {
        guard var s = sessions[sid], !s.cameras.contains(where: { $0.deviceId == c.deviceId }) else { return }
        s.cameras.append(SessionCamera(deviceId: c.deviceId, name: c.name, folder: String(format: "%02d-", s.cameras.count + 1) + DenCam.sanitise(c.name), model: c.paired.model))
        sessions[sid] = s
    }

    /// Stops the given cameras, or all. An unreachable camera stays listed as unconfirmed and is stopped when it returns.
    /// The evening stays open, so this is also how a break begins. Returns what the phones said.
    @discardableResult public func stop(only: [Camera]? = nil) async -> SessionRecord? {
        let running = activeSessions
        guard let main = running.first else { return nil }
        var work: [(String, Camera)] = []
        for s in running {
            let targets = s.cameras.filter { e in (e.started || camera(e.deviceId)?.sessionId == s.id) && !e.stopConfirmed && (only?.contains { $0.deviceId == e.deviceId } ?? true) }.map(\.deviceId)
            update(s.id) { r in for i in r.cameras.indices where targets.contains(r.cameras[i].deviceId) { r.cameras[i].stopRequested = true } }
            work += targets.compactMap(camera).map { (s.id, $0) }
        }
        let tasks = work.map { sid, c in Task { await self.stopOne(sid, c) } }
        for t in tasks { await t.value }
        for s in running { closeIfDone(s.id) }
        // What the operator has to know about: every camera that is unconfirmed or had a problem, wherever it was recorded.
        var r = sessions[main.id]!
        for s in running.dropFirst() { let now = sessions[s.id]!; r.active = r.active || now.active; r.cameras += now.cameras }
        return r
    }

    /// Stops everything and ends the evening.
    @discardableResult public func stopAll() async -> SessionRecord? {
        if let e = activeSession?.event { update(event: e) { $0.closed = Date() } }
        return await stop()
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

    // MARK: Sync cue

    public var cueCameras: [Camera] { cameras.filter { $0.can("cue") && $0.armed && $0.link() == .online && $0.clock != nil } }

    /// All screens count down and flash at one moment, so every angle and microphone catches the same event.
    public func syncCue(sound: Bool) async -> String {
        let group = cueCameras
        guard !group.isEmpty, cueAt == nil else { return "No armed camera can show the cue." }
        let at = Clock.now + 4000
        cueAt = at
        defer { cueAt = nil }
        let results = await each(group) { c -> (Outcome, Double) in
            let offset = c.clock?.offset ?? 0
            return (await self.command(c, "SYNC_CUE", ["atMonoMs": JSON(Int64(Double(at) + offset)), "sound": JSON(sound)]), offset)
        }
        if let s = activeSession, results.contains(where: { $0.1.0.ok }), let start = setClock(s) { update(s.id) { $0.cues = ($0.cues ?? []) + [(Double(at) - start).rounded()] }; writeSessionFile(s.id) }
        let lines = results.map { c, r in
            r.0.ok ? "\(c.name): flashed" + (r.0.data["flashMonoMs"].double.map { String(format: " %+.0f ms from target", $0 - r.1 - Double(at)) } ?? "") : "\(c.name): \(r.0.message ?? r.0.code ?? "no answer")"
        }
        lines.forEach { log("Sync cue, \($0)") }
        return lines.joined(separator: "\n")
    }

    /// Studio time of the requested start, worked out from any phone that is still recording this session.
    private func commonStart(_ s: SessionRecord) -> Double? {
        for e in s.cameras { if let offset = e.startOffsetMs, let c = camera(e.deviceId), c.sessionId == s.id, let clock = c.clock, let first = c.state?["recording"]["firstSampleMonoMs"].double { return first - clock.offset - offset } }
        return nil
    }

    // MARK: Saved setups

    public func saveSetup(_ name: String) {
        var entries: [String: SavedSetup.Entry] = [:]
        for c in cameras { if let s = c.state, let f = VideoFormat(s["format"]) { entries[c.deviceId] = .init(name: c.name, lensId: s["lensId"].string, zoom: s["zoom"].double ?? 1, format: f, audio: s["format"]["audio"].bool ?? false) } }
        settings.setups = settings.setups.filter { $0.name != name } + [SavedSetup(name: name, cameras: entries)]
    }

    /// Applies each camera's own saved values and says what every one of them did.
    public func apply(_ setup: SavedSetup) async -> String {
        let results = await each(cameras) { c -> String in
            guard let e = setup.cameras[c.deviceId] else { return "not in this setup, unchanged" }
            let lens: JSON = ["lensId": JSON(e.lensId)], other = e.lensId != nil && e.lensId != c.state?["lensId"].string
            // A lens may not offer the current format, so the format can have to come first.
            var switched = other ? await self.command(c, "SET_CAMERA", lens) : Outcome(true)
            let format = await self.command(c, "SET_FORMAT", e.format.json(audio: e.audio))
            if !switched.ok { switched = await self.command(c, "SET_CAMERA", lens) }
            guard format.ok, switched.ok else { return "not fully applied. \((format.ok ? switched : format).message ?? "No answer")" }
            let zoom = await self.command(c, "SET_CAMERA", ["zoom": JSON(e.zoom)])
            return zoom.ok ? "\(e.format.label), zoom \(String(format: "%.1f", e.zoom))×" : "zoom not applied. \(zoom.message ?? "")"
        }
        return results.map { "\($0.0.name): \($0.1)" }.joined(separator: "\n")
    }

    /// The best picture someone is looking at decides; repeated when a phone reconnects.
    private func adjustPreviews(_ now: Int64) {
        for c in cameras where c.connected && now - c.previewAskedAt > 3000 {
            let want = c.liveUntil > now ? (c.can("live-preview") ? "live" : "focus") : c.viewers > 0 ? "focus" : "grid"
            let quality = c.can("preview-quality") ? settings.previewQuality : nil
            guard let p = c.state?["preview"], let mode = p["mode"].string, mode != want || quality != nil && p["quality"].string != quality else { continue }
            c.previewAskedAt = now
            Task { await command(c, "PREVIEW_MODE", quality == nil ? ["mode": JSON(want)] : ["mode": JSON(want), "quality": JSON(quality)]) }
        }
    }
    public func watch(_ c: Camera, _ on: Bool) { c.viewers = max(0, c.viewers + (on ? 1 : -1)); c.previewAskedAt = 0; adjustPreviews(Clock.now) }
    func streamed(_ c: Camera) { let new = c.liveUntil < Clock.now; c.liveUntil = Clock.now + 5000; if new { c.previewAskedAt = 0; adjustPreviews(Clock.now) } }

    private func closeIfDone(_ sid: String) {
        guard let s = sessions[sid], s.active, !s.cameras.contains(where: { $0.started && !$0.stopConfirmed }) else { return }
        end(sid)
        for t in transfers.values where t.state == .waiting { t.notBefore = 0 } // what gave way to the recorder can go now
        writeSessionFile(sid)
    }

    /// Lets the operator close a session whose missing camera will not return.
    public func forceClose() { for s in activeSessions { end(s.id) } }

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
        if c.busy, c.direct { c.directSession = c.sessionId }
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
            e.manifest = SessionCamera.merged(e.manifest, m)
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
            t.state = memo.flatMap { TransferState(rawValue: $0.state) } ?? (settings.autoTransfer || camera(deviceId)?.direct == true ? .queued : .paused)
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

    /// For a phone with little storage: its footage goes first and leaves the phone once it is verified here.
    @discardableResult public func setDirect(_ c: Camera, _ on: Bool) async -> Outcome {
        let o = await command(c, "SET_DIRECT", ["on": JSON(on)])
        if o.ok, on, c.busy { enqueue(transfers.values.filter { $0.deviceId == c.deviceId && $0.sessionId == c.sessionId }) }
        return o
    }

    /// A direct phone still lists a file that is verified here: its receipt got lost. Asking again makes Studio check its own copy and repeat the receipt.
    private func repeatLostReceipts(_ now: Int64) {
        for c in cameras where c.direct && c.connected {
            guard let sid = c.directSession, let clips = c.manifests[sid]?["clips"].array else { continue }
            for id in clips.compactMap({ $0["clipId"].string }) { if let t = transfers[id], t.state == .verified, now - t.verifiedAt > 20_000 { set(t, .queued) } }
        }
    }

    private func schedule(_ now: Int64) {
        repeatLostReceipts(now)
        for t in transfers.values where t.state == .active && now > t.deadline { retry(t, "No data arrived", now) }
        let direct = Set(cameras.filter { $0.direct && $0.connected }.map(\.deviceId))
        let pending = transfers.values.filter { [.queued, .waiting].contains($0.state) }.sorted { (direct.contains($0.deviceId) ? 0 : 1, $0.clip.seq, $0.deviceId) < (direct.contains($1.deviceId) ? 0 : 1, $1.clip.seq, $1.deviceId) }
        // Every phone copies at once, but one with little storage must not fall behind: the others step aside until it has caught up.
        let behind = cameras.first { c in direct.contains(c.deviceId) && !transfersPaused && destinationStatus == .ready && c.state?["transfers"]["held"].string == nil && waitingSeconds(c) > (yielding == c.deviceId ? lagSeconds / 2 : lagSeconds) }
        yielding = behind?.deviceId
        let yield = behind.map { "Waits for \($0.name), which has little storage" }
        if let yield { for t in transfers.values where t.state == .active && !direct.contains(t.deviceId) { set(t, .waiting, yield); cancel(t) } }
        guard !pending.isEmpty else { return }
        let recording = recordingNow
        let running = transfers.values.filter { $0.state == .active }
        var active = running.count { !direct.contains($0.deviceId) }, used = Set(running.map(\.deviceId))
        for t in pending {
            let c = camera(t.deviceId), straight = direct.contains(t.deviceId), gentle = recording && (settings.copyWhileRecording || straight)
            var why = transfersPaused ? "Paused" : recording && !gentle ? "Waits until recording ends" : destinationStatus.blocks ?? (straight ? nil : yield)
            if why == nil, c?.connected != true { why = "Waits for the camera" }
            if why == nil, gentle, let c { why = holdBack(c) }
            if why == nil, now < t.notBefore { why = t.detail }
            if why == nil, destinationFree - Destination.reserve < t.clip.bytes { why = "The drive is full" }
            if let why {
                if t.state != .waiting || t.detail != why { t.state = .waiting; t.detail = why }
                continue
            }
            if t.state != .queued || !t.detail.isEmpty { t.state = .queued; t.detail = "" }
            guard straight || active < settings.parallelTransfers, used.insert(t.deviceId).inserted, let c else { continue }
            if !straight { active += 1 }
            t.state = .active
            (t.deadline, t.sampleAt, t.sampleBytes, t.slowSince) = (now + 15_000, now, t.received, 0)
            // By itself: three times the speed at which the phone fills up, so that it can catch up after a lost connection.
            let limit = JSON(max(Int64(settings.copyLimitMBps) * 1_000_000, straight || settings.copyLimitMBps == 0 ? max(6_000_000, (c.state?["format"]["bitrate"].int ?? 0) / 8 * 3) : 0))
            Task {
                let o = await command(c, "TRANSFER", ["clipId": JSON(t.clip.clipId), "whileRecording": JSON(gentle), "maxBytesPerSec": limit], session: t.sessionId)
                guard !o.ok, t.state == .active else { return }
                if o.code == "UNKNOWN_CLIP" { set(t, .failed, "The clip is no longer on the phone") } else { retry(t, o.message ?? "The camera refused", Clock.now) }
            }
        }
    }

    public var recordingNow: Bool { activeSession != nil || cameras.contains { $0.busy && $0.connected } }

    /// Reasons to leave a recording phone alone. The phone checks again by itself.
    private func holdBack(_ c: Camera) -> String? {
        guard c.busy else { return nil }
        if !c.can("copy-while-recording") { return "Waits until recording ends" }
        if let held = c.state?["transfers"]["held"].string { return "Recording first: \(held)" }
        if !c.direct, (c.clock?.uncertainty ?? 999) > 100 { return "Recording first: the connection is weak" }
        return nil
    }

    private func retry(_ t: Transfer, _ why: String, _ now: Int64) {
        guard t.state == .active else { return }
        if recordingNow { // giving way to the recorder is not a failure
            t.notBefore = now + (camera(t.deviceId)?.direct == true ? 3_000 : 30_000)
            set(t, .waiting, why)
            return log("Transfer \(t.clip.file) waits: \(why)")
        }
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
            // The separate file was removed after it went into a finished one, and only the phone's receipt was lost.
            if let p = t.path, p != final.path, joined(t), try await background({ Storage.exists(URL(fileURLWithPath: p)) }) { return try await verified(c, t, URL(fileURLWithPath: p), s, e) }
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
                    if t.bytesPerSecond > 1_000_000 || recordingNow { t.slowSince = 0 } else if t.slowSince == 0 { t.slowSince = now }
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
        t.verifiedAt = Clock.now
        set(t, .verified)
        _ = await writer.write(sessions[s.id]?.cameras.first { $0.deviceId == e.deviceId }?.manifest ?? .null, destination, [s.folder, "cameras", e.folder, "camera-manifest.json"])
        writeSessionFile(s.id)
        log("Verified \(e.folder)/\(t.clip.file)")
        try await c.send(Frame(["type": "VERIFIED", "clipId": JSON(t.clip.clipId), "sha256": JSON(t.clip.sha256)]))
        _ = try? await c.receive(timeout: 5) // the phone closes once it has stored the receipt
    }

    /// Whether this clip is part of a finished file that was read back and checked.
    func joined(_ t: Transfer) -> Bool { sessions.values.contains { $0.made?.contains { $0.clips.contains(t.clip.clipId) } ?? false } }
    func moved(_ t: Transfer, to path: String) { t.path = path; set(t, t.state, t.detail) }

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

    /// Footage of the latest recording that a direct phone still holds.
    public func waitingSeconds(_ c: Camera) -> Int {
        guard let sid = c.directSession else { return 0 }
        return Int(transfers.values.filter { $0.deviceId == c.deviceId && $0.sessionId == sid && $0.state != .verified }.reduce(0) { $0 + $1.clip.durationMs } / 1000)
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
        adjustPreviews(now)
        watchSound(now)
        alerts.update(conditions(now), now: now)
    }

    func conditions(_ now: Int64) -> [Condition] {
        var list: [Condition] = []
        let session = activeSession
        let planned = session.map { Double($0.plannedMinutes) - Date().timeIntervalSince($0.started) / 60 } ?? Double(settings.plannedMinutes)
        let entries = activeSessions.flatMap(\.cameras)
        for c in cameras {
            func add(_ key: String, _ s: Severity, _ m: String) { list.append(Condition("\(c.deviceId)/\(key)", c.name, s, m)) }
            let entry = entries.last { $0.deviceId == c.deviceId }
            let expected = entry.map { $0.started && !$0.stopRequested } ?? false, link = c.link(now), state = c.state ?? .null, health = c.health ?? .null
            if link == .offline {
                if let entry, entry.stopRequested, !entry.stopConfirmed { add("stop", .critical, "Stop is not confirmed. Stop it on the phone, or bring it back into range.") }
                else if expected || c.busy { add("offline", .critical, c.direct ? "Connection lost while recording. The phone keeps recording and stores the footage itself\(health["estimatedMinutesRemaining"].int.map { ", with room for about \($0) minutes" } ?? ""). Bring it back into range." : "Connection lost while recording. The phone keeps recording locally; its current state is unknown.") }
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
                let low = Int64(settings.batteryWarning), empty = Int64(settings.batteryCritical)
                let level: Severity = percent < empty || latched == .critical && percent < empty + 5 ? .critical : percent < low || latched >= .warning && percent < low + 5 ? .warning : .info
                battery[c.deviceId] = level
                if level > .info { add("battery", level, "Battery at \(percent) % and not charging") }
            } else { battery[c.deviceId] = nil }
            if c.direct {
                // Free space hardly matters here; what counts is whether the footage leaves the phone as fast as it is made.
                let behind = waitingSeconds(c), room = health["estimatedMinutesRemaining"].int
                if let room, room < 3, c.busy { add("storage", .critical, "Footage does not leave the phone fast enough, and it has room for only about \(room) minutes. Move it closer to the router.") }
                else if behind > 60 { add("behind", .warning, "\(behind) seconds of footage still wait on the phone. They are safe there, but sending does not keep up.") }
            } else if let minutes = health["estimatedMinutesRemaining"].int {
                if minutes < 10 { add("storage", .critical, "About \(minutes) minutes of storage left") }
                else if Double(minutes) < max(planned, 0) + Double(settings.storageMargin) { add("storage", .warning, "About \(minutes) minutes of storage left, less than planned") }
            }
            if health["thermal"].string == "critical" { add("thermal", .critical, "The phone is overheating and may stop.") }
            else if health["thermal"].string == "serious" { add("thermal", .warning, "The phone is hot.") }
            let rssi = health["network"]["rssi"].int, lag = c.clock?.uncertainty ?? 0
            // Hysteresis again: a signal at the edge must not make the alert blink.
            if lag > 150 || weak.contains(c.deviceId) && lag > 80 || (rssi ?? 0) < -78 || weak.contains(c.deviceId) && (rssi ?? 0) < -73 {
                weak.insert(c.deviceId)
                add("link", .warning, "Weak connection\(rssi.map { " (\($0) dBm)" } ?? ""). Recording is not affected; pictures and copying may be slow.")
            } else { weak.remove(c.deviceId) }
            if let sid = c.sessionId, let m = c.manifests[sid], !m["corrupt"].array.isEmpty { add("corrupt", .critical, "The last segment was damaged. Earlier segments are safe.") }
        }
        let pending = transfers.values.filter { ![.verified, .paused].contains($0.state) }
        let straight = cameras.contains { $0.direct && $0.connected }
        if straight || !pending.isEmpty && (session == nil || settings.copyWhileRecording), destinationStatus != .ready {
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
        if transfers.values.contains(where: { $0.state == .active && $0.slowSince > 0 && now - $0.slowSince > 30_000 }) {
            list.append(Condition("transfer-slow", "Transfers", .warning, "Copying is slow, under 8 Mb/s. Move the phones closer to the router, or copy at home."))
        }
        list += hostConditions?() ?? []
        list += soundConditions()
        if let serverProblem { list.append(Condition("server", "Studio", .critical, serverProblem)) }
        return list
    }

    /// Studio's own report plus the recent log of every phone that is connected.
    public func report(version: String) async -> String {
        let logs = await each(cameras.filter { $0.connected && $0.can("diagnostics") }) { await self.command($0, "DIAGNOSTICS") }
        return ([diagnostics(version: version)] + logs.map { c, o in Self.redact("\n--- \(c.name), phone log\n" + (o.ok ? o.data["lines"].array.compactMap(\.string).joined(separator: "\n") : o.message ?? "no answer")) }).joined(separator: "\n")
    }

    /// Plain text, without addresses, tokens or keys.
    public func diagnostics(version: String) -> String {
        var out = ["DenCam Studio \(version), protocol \(DenCam.major).\(DenCam.minor), \(ProcessInfo.processInfo.operatingSystemVersionString)",
                   "Destination: \(destinationStatus), \(destination.fileSystem ?? "unknown file system")"]
        for c in cameras { out.append("\(c.name) | \(c.paired.model) | \(c.link()) | \(c.recState?.rawValue ?? "-") | clock ±\(c.clock.map { String(format: "%.1f", $0.uncertainty) } ?? "?") ms | \(c.health.map { String(decoding: $0.data(), as: UTF8.self) } ?? "-")") }
        for (state, items) in Dictionary(grouping: transfers.values, by: \.state) { out.append("Transfers \(state.rawValue): \(items.count)") }
        return Self.redact((out + logLines).joined(separator: "\n"))
    }

    static func redact(_ s: String) -> String {
        s.replacing(#/\b(\d{1,3}\.){3}\d{1,3}\b|\b[0-9a-f]{32,64}\b/#, with: "[redacted]")
    }
}
