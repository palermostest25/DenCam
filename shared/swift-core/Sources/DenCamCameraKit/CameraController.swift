#if canImport(AVFoundation)
import AVFoundation
import DenCamCore
import Foundation
import Observation

public struct Issue: Equatable, Sendable, Identifiable { public let code: String, critical: Bool, message: String
    public var id: String { code }
    init(_ code: String, critical: Bool = true, _ message: String) { self.code = code; self.critical = critical; self.message = message }
    var json: JSON { ["code": JSON(code), "severity": critical ? "critical" : "warning", "message": JSON(message)] }
}

public struct CameraSettings: Codable, Equatable, Sendable {
    public var name = "iPhone", format = VideoFormat.standard, lensId: String?, audio = true, rotation = 0, autoArm = true, remoteArm = true, onboarded = false, segmentSeconds = 60.0
    private var directOn: Bool? // optional, so settings saved by older versions still load
    /// Every file goes to Studio at once and leaves this phone after Studio verified it. For phones with little storage.
    public var direct: Bool { get { directOn ?? false } set { directOn = newValue } }
    private var stabilisedOn: Bool?
    public var stabilised: Bool { get { stabilisedOn ?? false } set { stabilisedOn = newValue } }
    /// Short files, so that little has to wait on the phone.
    public var fileSeconds: Double { direct ? min(segmentSeconds, 15) : segmentSeconds }
    public init() {}
}

/// What the phone reports about itself. Unknown stays nil and is sent as null.
@MainActor public protocol DeviceFacts: AnyObject {
    var info: DeviceInfo { get }
    var batteryPercent: Int? { get }
    var charging: Bool? { get }
    var lowPower: Bool { get }
    var cameraAllowed: Bool { get }
    var microphoneAllowed: Bool { get }
    /// Time to finish writing after the app left the screen. Returns a function that gives it back.
    func finishInBackground() -> () -> Void
    /// A short tone for the sync cue.
    func beep()
}

/// Countdown to the sync flash, shown over whatever screen is open.
public struct Cue: Equatable, Sendable { public let at: Int64, sound: Bool; public var flash = false }

/// The single owner of camera, recorder and session state. The network layer only delivers commands and carries reports;
/// losing it changes nothing here. Same behaviour as the Android CameraController.
@MainActor @Observable public final class CameraController: StudioClientDelegate {
    public private(set) var state = RecState.notArmed
    public private(set) var armed = false
    public private(set) var visible = false
    public private(set) var error: Issue?
    public private(set) var issues: [Issue] = []
    public private(set) var elapsedMs: Int64 = 0
    public private(set) var stats = RecorderStats()
    public private(set) var freeBytes: Int64 = 0
    public private(set) var minutesLeft: Int64?
    public private(set) var sessions: [CameraSession] = []
    public private(set) var picture: PreviewFrame?
    public private(set) var settings: CameraSettings
    public private(set) var studio: PairedStudio?
    public private(set) var logLines: [String] = []
    public private(set) var lastFrameMs: Int64 = 0
    public private(set) var cue: Cue?
    public let client: StudioClient
    @ObservationIgnored public let source: CaptureSource
    @ObservationIgnored public let facts: DeviceFacts
    @ObservationIgnored public let codes = CodeReader()

    @ObservationIgnored private let store: SessionStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let mediaRoot: URL
    @ObservationIgnored private let io = DispatchQueue(label: "dencam.journal", qos: .userInitiated)
    @ObservationIgnored private let previews = PreviewEncoder()
    @ObservationIgnored private var recorder: SegmentRecorder?
    @ObservationIgnored private var take: Take?
    @ObservationIgnored private var sourceOpen = false
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var session: CameraSession?
    @ObservationIgnored private var interruption: Issue?
    /// Set while iOS has been asked for time to finish a file off screen.
    @ObservationIgnored private var awake: (() -> Void)?
    @ObservationIgnored private var firstFrame: Signal<Int64>?
    @ObservationIgnored private var ended: Signal<Bool>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var controls = Controls()
    @ObservationIgnored private var controlsLens: String?
    @ObservationIgnored private var previewMode = "grid"
    @ObservationIgnored private var previewQuality = "auto"
    @ObservationIgnored private var previewLimits = PreviewLimits(15, 640)
    /// The screen is nearly black on its stand; nobody looks at this phone.
    @ObservationIgnored public var dimmed = false { didSet { applyPreviewMode() } }
    @ObservationIgnored private var seq: Int64 = 0
    @ObservationIgnored private var stateSince = Mono.now
    @ObservationIgnored private var reopenAt: Int64 = 0
    @ObservationIgnored private var rate: Int64 = 0
    @ObservationIgnored private var rateMark: (at: Int64, bytes: Int64) = (0, 0)
    @ObservationIgnored private var warned: Set<String> = []
    /// Last dropped frame or stall of this take. Copying and previews step back for a minute.
    @ObservationIgnored private var troubleAt: Int64?
    /// Busy test computers lose frames all the time, so tests may shorten the minute. A real camera always keeps it.
    @ObservationIgnored public var simulatedCalmMs: Int64 = 60_000
    private var calm: Int64 { source.simulated ? simulatedCalmMs : 60_000 }
    @ObservationIgnored private var seenDropped: Int64 = 0
    @ObservationIgnored private var loggedDropped: (at: Int64, count: Int64) = (0, 0)
    @ObservationIgnored private var answers: [String: [JSON]] = [:]
    @ObservationIgnored private var answerOrder: [String] = []
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var freeAt = -Int64(1000)
    @ObservationIgnored private var freeValue: Int64 = 0
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var latestFrame = Latest()

    public static let reserve: Int64 = 1_000_000_000, hardReserve: Int64 = 300_000_000, warmUpMs: Int64 = 700

    /// A frame time shared with the capture queue.
    private final class Latest: @unchecked Sendable {
        private let lock = NSLock()
        private var ms: Int64 = 0
        var value: Int64 { get { lock.lock(); defer { lock.unlock() }; return ms } set { lock.lock(); ms = newValue; lock.unlock() } }
    }

    public init(root: URL, defaults: UserDefaults = .standard, identity: DeviceIdentity, facts: DeviceFacts, source: CaptureSource) {
        self.defaults = defaults
        self.facts = facts
        self.source = source
        mediaRoot = root
        settings = Self.load(CameraSettings.self, "settings", defaults) ?? { var s = CameraSettings(); s.name = facts.info.model.components(separatedBy: " (")[0]; return s }()
        studio = Self.load(PairedStudio.self, "studio", defaults)
        store = SessionStore(root: root, probe: MediaFile.probe)
        logLines = LogFile.tail(root.deletingLastPathComponent().appendingPathComponent("dencam.log"), 200)
        client = StudioClient(identity: identity, info: facts.info)
        if let s = store.all.first, s.state == .interrupted, s.id != defaults.string(forKey: "seenInterrupted") {
            log("Previous recording \"\(s.name)\" was interrupted; \(s.clips.count) segments are safe")
            error = Issue("PREVIOUS_INTERRUPTED", critical: false, "\"\(s.name)\" was interrupted. \(s.clips.count) finished segments are safe.")
        }
        client.delegate = self
        clearExport()
        source.onEvent = { [weak self] e in self?.sourceEvent(e) }
        previews.onFrame = { [weak self] f in Task { @MainActor in self?.picture = f; self?.client.offer(f) } }
        client.connect(studio)
        publish()
        ticker = Task { [weak self] in while !Task.isCancelled { self?.tick(); try? await Task.sleep(for: .milliseconds(500)) } }
    }

    public func shutDown() { ticker?.cancel(); client.connect(nil); source.close() }

    private static func load<T: Decodable>(_ t: T.Type, _ key: String, _ d: UserDefaults) -> T? { d.data(forKey: key).flatMap { try? JSONDecoder().decode(t, from: $0) } }
    private func save<T: Encodable>(_ v: T?, _ key: String) { if let v, let d = try? JSONEncoder().encode(v) { defaults.set(d, forKey: key) } else { defaults.removeObject(forKey: key) } }

    // MARK: Local actions

    public func setVisible(_ now: Bool) {
        visible = now
        if now {
            awake?()
            awake = nil
            client.wake()
            if !armed, settings.autoArm, settings.onboarded, facts.cameraAllowed { arm() } else if armed, !sourceOpen, !state.busy { Task { await openPipeline() } }
        }
        publish()
    }

    /// Called while the app is still in front but something covers it: a call, Control Center, or the way to another app.
    /// The current file is closed now, while iOS still allows it, and the take goes on in the next file.
    public func mayLeaveScreen() {
        guard visible, state == .recording else { return }
        if awake == nil { awake = facts.finishInBackground() }
        log("DenCam may leave the screen; closing the current file")
        source.queue.async { [recorder] in recorder?.split() }
    }

    /// iOS stops the camera as soon as the app is off screen. End the take ourselves so the last segment is finished properly.
    public func leftScreen() {
        guard visible else { return }
        visible = false
        log("DenCam left the screen while \(state.rawValue)")
        if state == .startPending || state == .recording {
            let release = awake ?? facts.finishInBackground()
            awake = nil
            interrupt(Issue("APP_BACKGROUNDED", "DenCam left the screen, so iOS stopped the camera. Finished segments are safe."))
            Task { _ = await ended?.value; release() }
        }
        publish()
    }

    public func arm() { Task { await doArm() } }
    public func disarm() { if !state.busy { doDisarm() } }
    public func startLocal(_ name: String) { Task { _ = try? await start(UUID().uuidString.lowercased(), name, Mono.now + 1200) } }
    public func stopLocal() { Task { await stop() } }
    public func dismissError() {
        if let s = store.all.first(where: { $0.state == .interrupted }) { defaults.set(s.id, forKey: "seenInterrupted") }
        error = nil
        if state == .error || state == .interrupted { evaluate(force: true) }
        publish()
    }
    public func update(_ change: (inout CameraSettings) -> Void) {
        guard !state.busy else { return }
        var s = settings
        change(&s)
        let reopen = armed && (s.format != settings.format || s.lensId != settings.lensId || s.audio != settings.audio || s.stabilised != settings.stabilised || s.fileSeconds != settings.fileSeconds)
        settings = s
        save(s, "settings")
        if reopen { Task { await openPipeline() } }
        publish()
    }
    public func deleteVerified(_ id: String) {
        guard let s = store[id] else { return }
        clearExport()
        _ = try? store.deleteVerified(id, Set(s.present.map(\.clipId)).intersection(s.verified))
        sendManifests()
        publish()
    }
    public func file(_ s: CameraSession, _ c: Clip) -> URL { store.file(s.id, c) }

    private var exportArea: URL { mediaRoot.deletingLastPathComponent().appendingPathComponent("Export", isDirectory: true) }
    /// Leftover links would keep deleted clips on the disk.
    private func clearExport() { try? FileManager.default.removeItem(at: exportArea) }

    /// A folder with the clips and their manifest, ready for Files or AirDrop. Hard links, so it needs no extra space.
    /// Studio checks every file against the manifest when this folder is imported.
    public func exportFolder(_ s: CameraSession) throws -> URL {
        let fm = FileManager.default
        clearExport()
        let folder = exportArea.appendingPathComponent("\(DenCam.sanitise(s.name))-\(s.id.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for c in s.present { try fm.linkItem(at: file(s, c), to: folder.appendingPathComponent(c.file)) }
        try s.manifest.data().write(to: folder.appendingPathComponent("manifest.json"))
        return folder
    }

    /// Pairing replaces the enrolled Studio, so it is refused during a recording.
    public func pair(hosts: [String], port: UInt16, fingerprint: String, name: String, secret: JSON) async throws {
        guard !state.busy else { throw ProtocolError("RECORDING", "Stop recording before changing Studio") }
        let s = try await client.pair(hosts: hosts, port: port, fingerprint: fingerprint, name: name, secret: secret)
        studio = s
        save(s, "studio")
        client.connect(s)
    }
    public func pair(_ o: PairOffer) async throws { try await pair(hosts: o.hosts, port: o.port, fingerprint: o.fingerprint, name: o.name, secret: ["token": JSON(o.token)]) }
    public func unpair() { guard !state.busy else { return }; studio = nil; save(studio, "studio"); client.connect(nil) }

    // MARK: Pipeline

    @discardableResult private func doArm() async -> Bool {
        guard facts.cameraAllowed else { error = Issue("PERMISSION_CAMERA", "Camera permission is off"); publish(); return false }
        if armed { if !sourceOpen { await opening?.value }; if !sourceOpen { await openPipeline() }; evaluate(force: true); return true }
        guard visible else { return false }
        armed = true
        // On the way first: a fast camera delivers pictures before it says that it is open, and "not armed" cannot become "ready" directly.
        if state == .notArmed { move(.preview) }
        if error?.code != "PREVIOUS_INTERRUPTED" { error = nil }
        await openPipeline()
        return true
    }

    private func doDisarm() {
        armed = false
        closeSource()
        controls.torch = false
        picture = nil
        error = nil
        move(.notArmed)
    }

    private func closeSource() {
        source.setHandlers(video: nil, audio: nil)
        source.close()
        sourceOpen = false
        recorder = nil
        latestFrame.value = 0
        lastFrameMs = 0
    }

    public var lens: Lens? { source.lenses.first { $0.id == settings.lensId } ?? source.lenses.first { !$0.front } ?? source.lenses.first }

    /// One after the other. Two overlapping ones would take the camera away from each other.
    private func openPipeline() async {
        let before = opening
        let mine = Task { await before?.value; await openNow() }
        opening = mine
        await mine.value
    }

    private func openNow() async {
        guard armed, !state.busy else { return }
        // Off screen iOS refuses the camera. It opens again when DenCam returns.
        guard visible else { closeSource(); if state == .ready { move(.preview) }; return publish() }
        reopenAt = 0
        closeSource()
        if state == .ready { move(.preview) }
        let s = settings
        guard let lens else { return pipelineError("No usable camera was found") }
        guard lens.supports(s.format) else { return pipelineError("\(lens.name) does not support \(s.format.label)") }
        if controlsLens != lens.id { controls = Controls(); controls.zoom = lens.startZoom; controlsLens = lens.id }
        controls.stabilised = s.stabilised
        let take = Take()
        let r = SegmentRecorder(queue: source.queue, format: s.format, audio: s.audio && facts.microphoneAllowed, segmentSeconds: s.fileSeconds) { [weak self, store, io] e in
            let owner = self
            // The journal is written in order, off the capture queue, before the event counts as having happened.
            io.async { if let s = take.session { Self.journal(e, s, store) { change in Task { @MainActor [weak owner] in owner?.recorderEvent(change) } } } }
        }
        recorder = r
        self.take = take
        applyPreviewMode()
        let previews = previews, latest = latestFrame, codes = codes
        source.setHandlers(video: { b in r.video(b); previews.offer(b); codes.offer(b); latest.value = Mono.ms(CMSampleBufferGetPresentationTimeStamp(b)) }, audio: { r.audio($0) })
        do {
            try await source.open(lens, s.format, audio: s.audio && facts.microphoneAllowed, controls)
            // Disarmed or left while the camera was starting: it must not stay on.
            guard armed, visible else { closeSource(); return publish() }
            sourceOpen = true
        } catch {
            closeSource()
            guard armed else { return publish() }
            reopenAt = Mono.now + 3000
            return pipelineError(error.localizedDescription)
        }
        if error?.code == "CAMERA_UNAVAILABLE" { error = nil }
        client.send(capabilities()) // what this lens can do is known only now
        evaluate()
    }

    private func pipelineError(_ message: String) {
        log("Camera pipeline: \(message)")
        if state == .interrupted { return publish() }
        error = Issue("CAMERA_UNAVAILABLE", message)
        move(.error)
    }

    private func sourceEvent(_ e: SourceEvent) {
        switch e {
        case .dropped: source.queue.async { [recorder] in recorder?.dropped() }
        case .restored: if armed, !state.busy { reopenAt = Mono.now }
        case .lost(let code, let message):
            log("\(code): \(message)")
            sourceOpen = false
            reopenAt = Mono.now + 2000
            if state == .startPending || state == .recording { interrupt(Issue(code, message)) }
            else if armed, !state.busy { error = Issue("CAMERA_UNAVAILABLE", message); move(.error) }
        }
    }

    /// Ends the take because something outside the operator's control happened. Finished segments are kept.
    private func interrupt(_ why: Issue) {
        guard interruption == nil else { return }
        interruption = why
        error = why
        event(critical: true, why.code, why.message)
        endRecorder()
    }

    /// A recorder that never began does not report that it finished, so that case is completed here.
    private func endRecorder() {
        startTask?.cancel()
        source.queue.async { [recorder] in
            if recorder?.isRunning == true { recorder?.stop() } else { Task { @MainActor in self.finished() } }
        }
    }

    // MARK: Recorder events

    /// Which session a recorder writes. Touched only on the journal queue.
    private final class Take: @unchecked Sendable { var session: CameraSession? }

    private enum Change: Sendable { case first(Int64), segments, audioLost, failed(String, String), finished }

    private nonisolated static func journal(_ e: SegmentRecorder.Event, _ s: CameraSession, _ store: SessionStore, _ tell: @escaping @Sendable (Change) -> Void) {
        do {
            switch e {
            case .firstSample(let t): try store.firstSample(s.id, monoMs: Mono.ms(t)); tell(.first(Mono.ms(t)))
            case .opened(let n): try store.segmentOpened(s.id, seq: n)
            case .closed(let c):
                let first = store[s.id]?.firstSampleMonoMs ?? 0
                try store.publish(s.id, partial: c.partial, Clip(seq: c.seq, startPtsUs: c.startPtsUs, startMonoMs: first + c.startPtsUs / 1000, durationMs: c.durationMs, width: s.format.width, height: s.format.height,
                                                                 fps: s.format.fps, codec: s.format.codec, rotation: s.rotation, frames: c.frames, gapBeforeUs: c.gapBeforeUs, audioCodec: c.hasAudio ? "aac" : nil, dynamicRange: s.format.dynamicRange))
                tell(.segments)
            case .audioLost: tell(.audioLost)
            case .failed(let code, let message): tell(.failed(code, message))
            case .finished:
                // A segment that could not be closed stays on disk, labelled, for manual salvage.
                let dir = store.directory(s.id)
                for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "partial" {
                    let bad = f.deletingPathExtension().appendingPathExtension("corrupt")
                    try FileManager.default.moveItem(at: f, to: bad)
                    try store.corrupt(s.id, CorruptFile(file: bad.lastPathComponent, bytes: Storage.size(bad), reason: "Segment could not be finalised"))
                }
                tell(.finished)
            }
        } catch {
            tell(.failed("STORAGE_ERROR", "Phone storage failed: \(error.localizedDescription)"))
            if case .finished = e { tell(.finished) }
        }
    }

    private func recorderEvent(_ c: Change) {
        if let id = session?.id { session = store[id] }
        switch c {
        case .first(let ms):
            if state == .startPending { move(.recording) }
            firstFrame?.send(ms)
        case .segments:
            if awake != nil || !visible { log("File closed: \(session?.clips.last?.file ?? "")") }
            if let id = session?.id { sendManifest(id) }; publish()
        case .audioLost: warned.insert("AUDIO_LOST"); event(critical: false, "AUDIO_LOST", "Scratch audio stopped. Video continues.")
        case .failed(let code, let message):
            if state == .startPending || state == .recording { interrupt(Issue(code, message)) }
            else { let i = Issue(code, message); error = i; interruption = interruption ?? i; event(critical: true, code, message) }
        case .finished: finished()
        }
    }

    private struct Refusal: Error { let code: String, message: String; init(_ code: String, _ message: String) { self.code = code; self.message = message } }

    private func start(_ id: String, _ name: String, _ at: Int64) async throws -> Int64 {
        if let i = preflight(0).first(where: \.critical) { throw Refusal(i.code, i.message) }
        guard let r = recorder, sourceOpen else { throw Refusal("CAMERA_UNAVAILABLE", "Camera is not running") }
        let s = CameraSession(id: id, name: String(name.prefix(120)), studioId: studio?.studioId ?? String(repeating: "0", count: 32), startedUtcMs: Int64(Date().timeIntervalSince1970 * 1000), requestedStartMonoMs: at, format: settings.format, rotation: rotation)
        do { try store.begin(s) } catch { throw Refusal("STORAGE_ERROR", error.localizedDescription) }
        session = s
        interruption = nil
        error = nil
        warned = []
        (troubleAt, seenDropped, loggedDropped) = (nil, 0, (0, 0))
        let first = Signal<Int64>()
        firstFrame = first
        ended = Signal<Bool>()
        client.cancelUploads()
        move(.startPending)
        let take = take
        io.async { take?.session = s }
        startTask = Task { [store, source] in
            try? await Task.sleep(for: .milliseconds(max(0, at - Mono.now - Self.warmUpMs)))
            guard !Task.isCancelled else { return }
            // Writers open before the deadline; everything before the exact start is dropped by the recorder.
            let problem: String? = await withCheckedContinuation { c in
                source.queue.async { do { try r.start(directory: store.directory(id), rotation: s.rotation, at: Mono.time(max(at, Mono.now))); c.resume(returning: nil) } catch { c.resume(returning: error.localizedDescription) } }
            }
            if let problem { return interrupt(Issue("RECORDER_ERROR", problem)) }
            try? await Task.sleep(for: .milliseconds(max(0, at - Mono.now) + 6000))
            if !Task.isCancelled, state == .startPending { interrupt(Issue("NO_SAMPLES", "The camera produced no video. Nothing is being recorded.")) }
        }
        guard let ms = await first.value else { throw Refusal(interruption?.code ?? "STOPPED", interruption?.message ?? "Stopped before the first frame") }
        return ms
    }

    private func stop() async {
        if state == .startPending || state == .recording {
            move(.stopPending)
            endRecorder()
        }
        if state.busy { _ = await ended?.value }
    }

    private func finished() {
        guard let s = session, state.busy else { return }
        startTask?.cancel()
        let why = interruption
        if why == nil, state == .stopPending { move(.finalising) }
        let result = store[s.id] ?? s, empty = result.clips.isEmpty
        let end: RecState = why == nil && !empty && result.corrupt.isEmpty ? .complete : .interrupted
        if why == nil, empty { error = Issue("EMPTY_RECORDING", critical: false, "Stopped before any video was written") }
        do { try store.state(s.id, end) } catch { log("Session end was not saved: \(error.localizedDescription)") }
        log("Session \"\(s.name)\" \(end.rawValue): \(result.clips.count) segments")
        session = store[s.id]
        move(end)
        sendManifest(s.id)
        firstFrame?.send(nil)
        ended?.send(true)
        Task { await openPipeline() }
    }

    // MARK: State

    private func move(_ next: RecState) {
        if state != next {
            guard state.canBecome(next) else { return log("Ignored transition \(state.rawValue) -> \(next.rawValue)") }
            state = next
            stateSince = Mono.now
        }
        publish()
    }

    /// Idle states are derived from facts. Terminal states stay visible until acknowledged or superseded.
    private func evaluate(force: Bool = false) {
        guard armed, !state.busy else { return }
        if !force, state == .interrupted || state == .error && !sourceOpen { return }
        if !force, state == .complete, Mono.now - stateSince < 5000 { return }
        let blocked = preflight(0).contains { $0.critical && $0.code != "NO_FRAMES" }
        let last = latestFrame.value, live = last > 0 && Mono.now - last < 2000
        let next: RecState = blocked ? .preflightBlocked : live && sourceOpen ? .ready : .preview
        if next != state { move(next) }
    }

    private func tick() {
        let now = Mono.now
        ticks += 1
        if state == .recording, let s = recorder?.stats {
            let idle = now - Mono.ms(s.lastPts)
            if idle > 3000, warned.insert("STALL").inserted { event(critical: true, "CAPTURE_STALLED", "No new video for \(idle / 1000) s") }
            if idle < 1000 { warned.remove("STALL") }
            if idle > 1000 || s.dropped > seenDropped { troubleAt = now }
            seenDropped = s.dropped
            if s.dropped > loggedDropped.count, now - loggedDropped.at >= 5000 {
                log("Lost \(s.dropped - loggedDropped.count) frames before \(String(format: "%.1f", Double(elapsed(s)) / 1000)) s of the take, \(s.dropped) in total, \(s.refused) of them refused by the encoder. Heat: \(Self.thermal)")
                loggedDropped = (now, s.dropped)
            }
            if idle > 10_000 { interrupt(Issue("CAPTURE_STALLED", "The camera stopped delivering video")) }
            if free() < Self.hardReserve { interrupt(Issue("STORAGE_FULL", "Phone storage is full. Everything recorded so far was finalised.")) }
            if now - rateMark.at >= 5000 { rate = rateMark.at == 0 ? 0 : (s.bytes - rateMark.bytes) * 1000 / (now - rateMark.at); rateMark = (now, s.bytes) }
        } else if !state.busy { rateMark = (0, 0); rate = 0 }
        if armed, visible, !state.busy, !sourceOpen, reopenAt > 0, now >= reopenAt { reopenAt = 0; Task { await openPipeline() } }
        evaluate()
        applyPreviewMode()
        publish()
        if ticks % 4 == 0 { client.send(health()) }
    }

    public func preflight(_ minutes: Int) -> [Issue] {
        var list: [Issue] = []
        let s = settings
        if !facts.cameraAllowed { list.append(Issue("PERMISSION_CAMERA", "Camera permission is off. Open DenCam > Setup on the phone.")) }
        if s.audio, !facts.microphoneAllowed { list.append(Issue("PERMISSION_MICROPHONE", critical: false, "Scratch audio is on but the microphone permission is off. Video only.")) }
        if !armed { list.append(Issue("NOT_ARMED", "Tap Arm on the phone.")) }
        if !visible { list.append(Issue("APP_HIDDEN", "Open DenCam on the phone. iOS stops the camera when the app is not on screen.")) }
        if armed, latestFrame.value == 0 || Mono.now - latestFrame.value > 2000 { list.append(Issue("NO_FRAMES", "The camera is not delivering images.")) }
        let needed = Int64(s.format.bitrate) / 8 * 60 * Int64(minutes) * 11 / 10 + Self.reserve, free = free()
        if s.direct {
            let buffer = Self.hardReserve + Int64(s.format.bitrate) / 8 * 120 // two minutes for a link that stops
            if free < buffer { list.append(Issue("STORAGE_LOW", "Needs \(buffer / 1_000_000) MB free to bridge a lost connection, has \(free / 1_000_000) MB.")) }
            if case .connected = client.link {} else { list.append(Issue("NOT_SENDING", critical: false, "Studio is not connected. Footage stays on this phone until it is, about \(roomMinutes) minutes fit.")) }
        } else if free < needed { list.append(Issue("STORAGE_LOW", "Needs \(needed / 1_000_000_000) GB free for this recording, has \(free / 1_000_000_000) GB.")) }
        if let p = facts.batteryPercent, facts.charging == false {
            if p < 10 { list.append(Issue("BATTERY_CRITICAL", "Battery is at \(p) %. Connect power.")) }
            else if p < 30 { list.append(Issue("BATTERY_LOW", critical: false, "Battery is at \(p) % and not charging.")) }
        }
        if Self.thermal == "critical" { list.append(Issue("THERMAL_CRITICAL", "The phone is overheating.")) }
        if Self.thermal == "serious" { list.append(Issue("THERMAL_HIGH", critical: false, "The phone is hot. Add airflow or use a lower format.")) }
        if facts.lowPower { list.append(Issue("POWER_SAVER", critical: false, "Low Power Mode is on and can slow recording.")) }
        if !store.all.contains(where: { $0.state == .complete && $0.format == s.format }) { list.append(Issue("NOT_TESTED", critical: false, "No completed test recording in \(s.format.label) on this phone yet.")) }
        return list
    }

    public static var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    /// iOS answers this slowly, so the value is reused for half a second.
    private func free() -> Int64 {
        guard Mono.now - freeAt > 400 else { return freeValue }
        freeAt = Mono.now
        freeValue = measureFree()
        return freeValue
    }
    private func measureFree() -> Int64 {
        let v = try? URL(fileURLWithPath: mediaRoot.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return max(v?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v?.volumeAvailableCapacity ?? 0))
    }

    public var rotation: Int { if state.busy, let session { return session.rotation }; return (source.rotation + settings.rotation) % 360 }
    public var segments: Int { session?.clips.count ?? 0 }
    public var sessionName: String? { session?.name }

    private func publish() {
        let now = Mono.now, s = recorder?.stats ?? RecorderStats()
        func set<T: Equatable>(_ path: ReferenceWritableKeyPath<CameraController, T>, _ v: T) { if self[keyPath: path] != v { self[keyPath: path] = v } }
        set(\.stats, state.busy ? s : RecorderStats())
        set(\.elapsedMs, state.busy ? elapsed(s) : 0)
        set(\.freeBytes, free())
        set(\.minutesLeft, roomMinutes)
        set(\.issues, armed && !state.busy ? preflight(0) : [])
        set(\.sessions, store.all)
        set(\.lastFrameMs, latestFrame.value)
        client.send(stateMessage(now, s))
    }

    private var roomMinutes: Int64 { max(0, (free() - (settings.direct ? Self.hardReserve : Self.reserve)) / max(rate > 0 ? rate : Int64(settings.format.bitrate / 8), 1) / 60) }
    private func elapsed(_ s: RecorderStats) -> Int64 { session?.firstSampleMonoMs.map { max(0, Mono.ms(s.lastPts) - $0) } ?? 0 }

    private var flags: [JSON] {
        var f: [JSON] = []
        if source.simulated { f.append("SIMULATED") }
        if !visible { f.append("APP_HIDDEN") }
        if warned.contains("AUDIO_LOST") { f.append("AUDIO_LOST") }
        if warned.contains("STALL") { f.append("CAPTURE_STALLED") }
        if state.busy, stats.dropped > 0 { f.append("FRAMES_DROPPED") }
        if error?.code == "PREVIOUS_INTERRUPTED" { f.append("PREVIOUS_INTERRUPTED") }
        return f
    }

    private func stateMessage(_ now: Int64, _ r: RecorderStats) -> JSON {
        seq += 1
        let showing = [.complete, .interrupted].contains(state) || state.busy ? session : nil
        let waiting = sessions.flatMap { s in s.present.filter { !s.verified.contains($0.clipId) } }
        var recording = JSON.null
        if let s = showing, state.busy {
            recording = ["firstSampleMonoMs": JSON(s.firstSampleMonoMs), "requestedStartMonoMs": JSON(s.requestedStartMonoMs), "elapsedMs": JSON(elapsed(r)), "samples": JSON(r.samples), "dropped": JSON(r.dropped),
                         "lastSampleAgeMs": r.lastPts.isValid ? JSON(max(0, now - Mono.ms(r.lastPts))) : .null, "segments": JSON(s.clips.count), "bytes": JSON(r.bytes)]
        }
        let last = latestFrame.value
        return ["type": "STATE", "seq": JSON(seq), "monoMs": JSON(now), "state": JSON(state.rawValue), "armed": JSON(armed), "visible": JSON(visible), "sessionId": JSON(showing?.id), "sessionName": JSON(showing?.name),
                "format": settings.format.json(audio: settings.audio), "recording": recording, "preview": ["mode": JSON(previewMode), "quality": JSON(previewQuality), "fps": JSON(previewLimits.fps), "width": JSON(previewLimits.width), "limited": JSON(previewLimits.limited), "lastFrameAgeMs": last > 0 ? JSON(max(0, now - last)) : .null],
                "transfers": ["active": JSON(client.uploads.count), "unverifiedClips": JSON(waiting.count), "unverifiedBytes": JSON(waiting.reduce(0) { $0 + $1.bytes }), "held": JSON(copyHold)],
                "controls": look, "flags": .array(flags), "error": error.map { ["code": JSON($0.code), "message": JSON($0.message)] } ?? .null, "lensId": JSON(lens?.id), "zoom": JSON(controls.zoom), "rotation": JSON(rotation), "segmentSeconds": JSON(Int(settings.fileSeconds)), "direct": JSON(settings.direct)]
    }

    private var look: JSON {
        let c = controls, m = source.measured
        return ["exposure": JSON(c.exposure.rawValue), "ev": JSON(c.ev), "iso": JSON(m.iso?.rounded()), "shutterUs": JSON(m.shutterUs?.rounded()), "focus": JSON(c.focus.rawValue), "focusDistance": JSON(c.focus == .manual ? c.distance : m.distance),
                "whiteBalance": JSON(c.whiteBalance), "temperature": JSON(c.whiteBalance == "manual" ? c.temperature : nil), "torch": JSON(c.torch), "stabilised": JSON(settings.stabilised)]
    }

    public var isRecording: Bool { state == .recording }

    /// Copying during a recording is a favour to the operator. The recorder decides whether there is room for it.
    public var copyHold: String? {
        guard state.busy else { return nil }
        guard state == .recording, elapsedMs >= 10_000 else { return "The recording is just starting or ending" }
        if settings.direct {
            // Here copying is what keeps the take alive: a full phone ends it. So only real trouble stops it, and nothing does when space runs out.
            if roomMinutes < 3 { return nil }
            if Self.thermal == "critical" { return "The phone is overheating" }
            if let t = troubleAt, Mono.now - t < min(calm, 10_000) { return "Frames were dropped a moment ago" }
            return nil
        }
        if ["serious", "critical"].contains(Self.thermal) { return "The phone is hot" }
        if let p = facts.batteryPercent, p < 20, facts.charging != true { return "The battery is low" }
        if let t = troubleAt, Mono.now - t < calm { return "Frames were dropped a moment ago" }
        return nil
    }

    private func health() -> JSON {
        let total = (try? mediaRoot.resourceValues(forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity
        return ["type": "HEALTH", "monoMs": JSON(Mono.now), "battery": ["percent": JSON(facts.batteryPercent), "charging": JSON(facts.charging)],
                "storage": ["freeBytes": JSON(free()), "totalBytes": JSON(total), "reserveBytes": JSON(Self.reserve)], "thermal": JSON(Self.thermal), "writeBytesPerSec": rate > 0 ? JSON(rate) : .null,
                "estimatedMinutesRemaining": JSON(minutesLeft), "visible": JSON(visible),
                "permissions": ["camera": JSON(facts.cameraAllowed), "microphone": JSON(facts.microphoneAllowed), "notifications": .null, "localNetwork": JSON(client.localNetworkAllowed)],
                "network": ["kind": "wifi", "rssi": .null]] // iOS does not offer signal strength to apps
    }

    private func capabilities() -> JSON {
        let c = source.support
        var limits: [JSON] = ["iOS stops the camera when DenCam leaves the screen or the phone locks"]
        if source.simulated { limits.insert("Simulated camera: no real footage", at: 0) }
        return ["type": "CAPABILITIES", "lenses": .array(source.lenses.map(\.json)), "microphone": true, "limitations": .array(limits),
                "features": ["cue", "copy-while-recording", "segment-length", "live-preview", "diagnostics", "direct", "manual-camera", "preview-quality"],
                "controls": ["focusPoint": JSON(c.focusPoint), "focusLock": JSON(c.focusLock), "exposureLock": JSON(c.exposureLock), "evMin": JSON(c.evMin), "evMax": JSON(c.evMax), "whiteBalance": .array(c.whiteBalance.map { JSON($0) }),
                             "isoMin": JSON(c.isoMin), "isoMax": JSON(c.isoMax), "shutterMinUs": JSON(c.shutterMinUs), "shutterMaxUs": JSON(c.shutterMaxUs), "temperatureMin": JSON(c.temperatureMin), "temperatureMax": JSON(c.temperatureMax),
                             "manualFocus": JSON(c.manualFocus), "torch": JSON(c.torch), "stabilisation": JSON(c.stabilisation)]]
    }

    // MARK: Network events

    public var cameraName: String { settings.name }
    public var pictureRotation: Int { rotation }
    public func log(_ line: String) {
        logLines.append("\(Date().formatted(date: .omitted, time: .standard)) \(line)")
        if logLines.count > 300 { logLines.removeFirst() }
        LogFile.append(line, to: logFile)
    }
    private var logFile: URL { mediaRoot.deletingLastPathComponent().appendingPathComponent("dencam.log") }
    public func learned(hosts: [String], port: UInt16) {
        guard var s = studio else { return }
        (s.hosts, s.port) = (Array(hosts.prefix(8)), port)
        if s != studio { studio = s; save(s, "studio"); client.remember(s) }
    }
    public func verified(session id: String, clip: String) {
        do {
            try store.verified(id, clip)
            if settings.direct, try store.deleteVerified(id, [clip]) {
                if session?.id == id { session = store[id] }
                sendManifest(id)
            }
        } catch { log("Receipt was not saved: \(error.localizedDescription)") }
        publish()
    }
    public func connected() { client.send(capabilities()); publish(); client.send(health()); sendManifests() }
    public func received(_ f: Frame) {
        switch f.type {
        case "PING": client.send(["type": "PONG", "id": f.header["id"], "monoMs": JSON(Mono.now)])
        case "COMMAND": Task { await command(f.header) }
        default: break
        }
    }
    private func sendManifest(_ id: String) { if let s = store[id] { client.send(s.manifest) } }
    private func sendManifests() { for s in store.all.prefix(50).reversed() { client.send(s.manifest) } }
    private func event(critical: Bool, _ code: String, _ message: String) {
        log("\(code): \(message)")
        client.send(["type": "EVENT", "severity": critical ? "critical" : "warning", "code": JSON(code), "message": JSON(message), "monoMs": JSON(Mono.now)])
    }

    // MARK: Commands

    private func command(_ m: JSON) async {
        guard let id = m["id"].string else { return }
        if let known = answers[id] { return known.forEach(client.send) } // a retry gets the original answer and has no other effect
        answers[id] = []
        answerOrder.append(id)
        if answerOrder.count > 256 { answers[answerOrder.removeFirst()] = nil }
        func reply(_ o: JSON) { answers[id]?.append(o); client.send(o) }
        do {
            if let expires = m["expiresAtMonoMs"].int, Mono.now > expires { throw Refusal("EXPIRED", "The command arrived too late") }
            let work = try accept(m["action"].string ?? "", m["sessionId"].string, m["args"])
            reply(["type": "ACK", "commandId": JSON(id), "accepted": true])
            do { reply(["type": "RESULT", "commandId": JSON(id), "ok": true, "data": try await work()]) }
            catch let r as Refusal { reply(["type": "RESULT", "commandId": JSON(id), "ok": false, "code": JSON(r.code), "message": JSON(r.message)]) }
            catch { reply(["type": "RESULT", "commandId": JSON(id), "ok": false, "code": "ERROR", "message": JSON(error.localizedDescription)]) }
        } catch {
            let r = error as? Refusal
            reply(["type": "ACK", "commandId": JSON(id), "accepted": false, "code": JSON(r?.code ?? "ERROR"), "message": JSON(r?.message ?? error.localizedDescription)])
        }
    }

    private typealias Work = @MainActor () async throws -> JSON

    /// Validates at once (ACK or refusal) and returns the work whose outcome becomes the RESULT.
    private func accept(_ action: String, _ sid: String?, _ args: JSON) throws -> Work {
        func idle() throws { if state.busy { throw Refusal("RECORDING", "Not possible while recording") } }
        func bad(_ what: String) -> Refusal { Refusal("UNSUPPORTED", what) }
        func later(_ w: @escaping Work) -> Work { w }
        switch action {
        case "ARM":
            guard armed || visible && settings.remoteArm else { throw Refusal("LOCAL_CONSENT_REQUIRED", "Open DenCam on the phone and tap Arm") }
            return later { [self] in guard await doArm() else { throw Refusal("NOT_ARMED", error?.message ?? "Could not arm") }; return .null }
        case "DISARM": try idle(); return later { [self] in doDisarm(); return .null }
        case "PREPARE":
            let minutes = Int(min(max(args["plannedMinutes"].int ?? 0, 0), 1440))
            return later { [self] in
                if !state.busy, armed { evaluate(force: true) }
                let list = preflight(minutes)
                return ["ready": JSON(!list.contains(where: \.critical)), "issues": .array(list.map(\.json))]
            }
        case "SET_FORMAT":
            try idle()
            guard var f = VideoFormat(args) else { throw bad("Incomplete format") }
            f.bitrate = min(max(f.bitrate, 2_000_000), 120_000_000)
            guard lens?.supports(f) == true else { throw bad("This lens does not support \(f.label)") }
            let audio = args["audio"].bool ?? settings.audio
            return later { [self] in try await change { $0.format = f; $0.audio = audio }; return .null }
        case "SET_CAMERA":
            let id = args["lensId"].string, zoom = args["zoom"].double, switching = id != nil && id != lens?.id
            if switching {
                try idle()
                guard let l = source.lenses.first(where: { $0.id == id }) else { throw bad("No such lens") }
                guard l.supports(settings.format) else { throw bad("\(l.name) does not support \(settings.format.label)") }
            }
            return later { [self] in
                if switching, let l = source.lenses.first(where: { $0.id == id }) {
                    controls = Controls()
                    controls.zoom = min(max(zoom ?? l.startZoom, l.minZoom), l.maxZoom)
                    controlsLens = l.id
                    try await change { $0.lensId = id }
                    if !armed { client.send(capabilities()) }
                }
                else { if let zoom { controls.zoom = min(max(zoom, lens?.minZoom ?? 1), lens?.maxZoom ?? 1) }; source.apply(controls); publish() }
                return .null
            }
        case "SET_EXPOSURE":
            guard let mode = args["mode"].string.flatMap(Controls.Exposure.init) else { throw bad("Exposure mode") }
            let able = source.support, m = source.measured, was = controls
            if mode == .manual {
                guard able.isoMax > 0 else { throw bad("This lens has no manual exposure") }
                // What is not given stays as the camera measured it, so changing to manual does not make the picture jump.
                controls.iso = min(max(args["iso"].double ?? (was.exposure == .manual ? was.iso : m.iso ?? was.iso), able.isoMin), able.isoMax)
                controls.shutterUs = min(max(args["shutterUs"].double ?? (was.exposure == .manual ? was.shutterUs : m.shutterUs ?? was.shutterUs), able.shutterMinUs), able.shutterMaxUs)
            }
            controls.exposure = mode
            controls.ev = min(max(args["ev"].double ?? controls.ev, source.support.evMin), source.support.evMax)
            return later { [self] in source.apply(controls); publish(); return .null }
        case "SET_TORCH":
            guard let on = args["on"].bool else { throw bad("on is missing") }
            guard armed else { throw Refusal("NOT_ARMED", "Camera is not armed") }
            guard source.support.torch else { throw bad("This lens has no light") }
            controls.torch = on
            return later { [self] in source.apply(controls); publish(); return .null }
        case "SET_STABILISATION":
            try idle()
            guard let on = args["on"].bool else { throw bad("on is missing") }
            guard !on || source.support.stabilisation else { throw bad("This lens has no video stabilisation") }
            return later { [self] in try await change { $0.stabilised = on }; return .null }
        case "SET_FOCUS":
            guard let mode = args["mode"].string.flatMap(Controls.Focus.init) else { throw bad("Focus mode") }
            let p = Self.sensor(min(max(args["x"].double ?? 0.5, 0), 1), min(max(args["y"].double ?? 0.5, 0), 1), rotation)
            if mode == .manual {
                guard source.support.manualFocus else { throw bad("This lens cannot be focused by hand") }
                controls.distance = min(max(args["distance"].double ?? source.measured.distance ?? controls.distance, 0), 1)
            }
            (controls.focus, controls.focusX, controls.focusY) = (mode, p.x, p.y)
            return later { [self] in source.apply(controls); publish(); return .null }
        case "SET_WHITE_BALANCE":
            guard let mode = args["mode"].string, source.support.whiteBalance.contains(mode) || mode == "manual" && source.support.temperatureMax > 0 else { throw bad("White balance") }
            controls.whiteBalance = mode
            if mode == "manual" { controls.temperature = min(max(args["temperature"].double ?? controls.temperature ?? 5000, source.support.temperatureMin), source.support.temperatureMax) }
            return later { [self] in source.apply(controls); publish(); return .null }
        case "SET_ORIENTATION":
            try idle()
            guard let d = args["degrees"].int, [0, 90, 180, 270].contains(d) else { throw bad("Orientation") }
            return later { [self] in try await change { $0.rotation = Int(d) }; return .null }
        case "SET_NAME":
            let n = String((args["name"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
            guard !n.isEmpty else { throw bad("Name") }
            return later { [self] in settings.name = n; save(settings, "settings"); return .null }
        case "START_AT":
            guard let sid, DenCam.isUUID(sid) else { throw bad("Session id") }
            if state.busy {
                if sid == session?.id { return later { .null } }
                throw Refusal("SESSION_ACTIVE", "Another session is recording")
            }
            guard store[sid] == nil else { throw Refusal("SESSION_CLOSED", "This session already ended") }
            guard armed else { throw Refusal("NOT_ARMED", "Camera is not armed") }
            let at = args["startAtMonoMs"].int ?? Mono.now, name = args["sessionName"].string ?? ""
            guard at - Mono.now <= 60_000 else { throw bad("Start is too far in the future") }
            return later { [self] in ["firstSampleMonoMs": JSON(try await start(sid, name.isEmpty ? "Session" : name, at))] }
        case "STOP":
            if state.busy, sid != session?.id { throw Refusal("WRONG_SESSION", "That session is not the active one") }
            guard let sid, store[sid] != nil else { throw Refusal("WRONG_SESSION", "Unknown session") }
            return later { [self] in
                if state.busy { await stop() }
                guard let s = store[sid], s.state == .complete else { throw Refusal(error?.code ?? "INTERRUPTED", error?.message ?? "The recording did not complete cleanly") }
                return ["clips": JSON(s.clips.count)]
            }
        case "PREVIEW_MODE":
            guard let mode = args["mode"].string, ["off", "grid", "focus", "live"].contains(mode) else { throw bad("Preview mode") }
            let quality = args["quality"].string ?? previewQuality
            guard ["auto", "smooth", "saver"].contains(quality) else { throw bad("Preview quality") }
            return later { [self] in (previewMode, previewQuality) = (mode, quality); applyPreviewMode(); publish(); return .null }
        case "LIST_CLIPS": return later { [self] in sendManifests(); return .null }
        case "TRANSFER":
            guard let sid, let clip = store[sid]?.present.first(where: { $0.clipId == args["clipId"].string }) else { throw Refusal("UNKNOWN_CLIP", "The clip is not on this phone") }
            if state.busy, args["whileRecording"].bool != true { throw Refusal("RECORDING", "Recording has priority") }
            if let copyHold { throw Refusal("RECORDER_PRIORITY", copyHold) }
            let limit = min(max(args["maxBytesPerSec"].int ?? 3_000_000, 250_000), 50_000_000)
            return later { [self] in client.upload(session: sid, clip: clip, file: store.file(sid, clip), limit: limit); return .null }
        case "SYNC_CUE":
            guard armed, visible else { throw Refusal("NOT_ARMED", "DenCam is not armed and on screen") }
            guard cue == nil else { throw Refusal("BUSY", "A sync cue is already running") }
            guard let at = args["atMonoMs"].int, (0...15_000).contains(at - Mono.now) else { throw bad("Cue time") }
            let sound = args["sound"].bool ?? false
            cue = Cue(at: at, sound: sound)
            return later { [self] in ["flashMonoMs": JSON(await flash(at, sound))] }
        case "SET_SEGMENT":
            try idle()
            guard let n = args["seconds"].int, (15...300).contains(n) else { throw bad("Files can be 15 to 300 seconds long") }
            return later { [self] in try await change { $0.segmentSeconds = Double(n) }; return .null }
        case "SET_DIRECT":
            guard let on = args["on"].bool else { throw bad("on is missing") }
            return later { [self] in try await change { $0.direct = on }; return .null }
        case "DIAGNOSTICS": return later { [self] in ["lines": .array(logLines.suffix(200).map { JSON($0) })] }
        case "CANCEL_TRANSFER": return later { [self] in if let id = args["clipId"].string { client.cancelUpload(id) }; return .null }
        case "DELETE_VERIFIED":
            let ids = Set(args["clipIds"].array.compactMap(\.string))
            return later { [self] in clearExport(); guard let sid, try store.deleteVerified(sid, ids) else { throw Refusal("NOT_VERIFIED", "A clip has no verified copy") }; sendManifests(); publish(); return .null }
        default: throw bad("Unknown action \(action)")
        }
    }

    /// Settings change whose RESULT waits until the camera runs with them.
    private func change(_ edit: (inout CameraSettings) -> Void) async throws {
        var s = settings
        edit(&s)
        let reopen = armed && (s.format != settings.format || s.lensId != settings.lensId || s.audio != settings.audio || s.stabilised != settings.stabilised || s.fileSeconds != settings.fileSeconds)
        settings = s
        save(s, "settings")
        if reopen {
            await openPipeline()
            if state == .error { throw Refusal(error?.code ?? "CAMERA_UNAVAILABLE", error?.message ?? "The camera did not restart") }
        }
        publish()
    }

    /// Returns when the screen really turned white.
    private func flash(_ at: Int64, _ sound: Bool) async -> Int64 {
        try? await Task.sleep(for: .milliseconds(max(0, at - Mono.now)), tolerance: .zero)
        cue?.flash = true
        let shown = Mono.now
        if sound { facts.beep() }
        Task { try? await Task.sleep(for: .milliseconds(200)); cue = nil }
        return shown
    }

    private func applyPreviewMode() {
        let struggling = state == .recording && troubleAt.map { Mono.now - $0 < min(calm, 20_000) } == true
        previewLimits = .of(mode: previewMode, quality: previewQuality, dimmed: dimmed, heat: Self.thermal, struggling: struggling, slow: client.previewSlow)
        previews.configure(fps: previewLimits.fps, width: previewLimits.width)
    }

    /// Upright preview coordinates back to sensor coordinates.
    static func sensor(_ x: Double, _ y: Double, _ rotation: Int) -> (x: Double, y: Double) {
        switch rotation {
        case 90: (y, 1 - x)
        case 180: (1 - x, 1 - y)
        case 270: (1 - y, x)
        default: (x, y)
        }
    }
}

/// One value, delivered once, to any number of waiters.
@MainActor final class Signal<T: Sendable> {
    private var result: T??
    private var waiters: [CheckedContinuation<T?, Never>] = []
    func send(_ v: T?) { guard result == nil else { return }; result = .some(v); waiters.forEach { $0.resume(returning: v) }; waiters = [] }
    var value: T? { get async { if let result { return result }; return await withCheckedContinuation { waiters.append($0) } } }
}
#endif
