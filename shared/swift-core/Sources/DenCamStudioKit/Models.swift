import DenCamCore
import Foundation
import Observation

public enum Link: Sendable { case offline, stale, online }

public struct Outcome: Sendable, Equatable {
    public let ok: Bool, code: String?, message: String?, data: JSON
    public init(_ ok: Bool, _ code: String? = nil, _ message: String? = nil, data: JSON = .null) { self.ok = ok; self.code = code; self.message = message; self.data = data }
    public static let offline = Outcome(false, "OFFLINE", "Camera is not connected")
    public static let noAnswer = Outcome(false, "NO_ANSWER", "The camera did not confirm in time")
}

public enum Clock {
    /// Milliseconds that keep counting while the Mac sleeps, so a stale camera is noticed right after waking.
    public static var now: Int64 {
        #if canImport(Darwin)
        return Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)
        #else
        var t = timespec()
        clock_gettime(CLOCK_BOOTTIME, &t)
        return Int64(t.tv_sec) * 1000 + Int64(t.tv_nsec) / 1_000_000
        #endif
    }
}

/// Lets one task wait for an ACK or RESULT that another task delivers.
@MainActor final class Waiter {
    var ack: JSON?, result: JSON?, dropped = false
    private var waiting: CheckedContinuation<Void, Never>?
    func poke() { waiting?.resume(); waiting = nil }
    /// False when time ran out.
    func wait(ms: Int, until done: () -> Bool) async -> Bool {
        var expired = false
        let timer = Task { try await Task.sleep(for: .milliseconds(ms)); expired = true; self.poke() }
        defer { timer.cancel() }
        while !done() && !dropped && !expired { await withCheckedContinuation { waiting = $0 } }
        return done() || dropped
    }
}

/// Everything Studio knows about one phone. The last report survives a disconnect and is shown with its age.
@MainActor @Observable public final class Camera: Identifiable {
    public internal(set) var paired: PairedCamera
    public internal(set) var name: String
    public internal(set) var simulated = false
    public private(set) var state: JSON?
    public internal(set) var health: JSON?
    public internal(set) var capabilities: JSON?
    public internal(set) var manifests: [String: JSON] = [:]
    public internal(set) var connected = false
    public private(set) var preview: Data?
    public private(set) var previewRotation = 0
    /// Not observed: views that show the age refresh twice a second, not with every picture.
    @ObservationIgnored public private(set) var previewAt: Int64 = 0
    @ObservationIgnored private var arrivals: [Int64] = []
    /// How old the newest picture was when it arrived. Nil until the clocks are compared.
    @ObservationIgnored public private(set) var previewDelayMs: Double?
    /// Pictures per second that really arrived, over the last two seconds.
    public var previewRate: Double { let now = Clock.now; return Double(arrivals.filter { now - $0 <= 2000 }.count) / 2 }
    @ObservationIgnored public private(set) var previewCount = 0
    /// Open framing views of this camera; each asks the phone for the better picture.
    @ObservationIgnored public var viewers = 0
    /// OBS is reading this picture until then.
    @ObservationIgnored var liveUntil: Int64 = 0
    @ObservationIgnored var previewAskedAt: Int64 = 0
    @ObservationIgnored public internal(set) var lastHeard: Int64 = 0
    @ObservationIgnored var control: FrameChannel?
    @ObservationIgnored var waiting: [String: Waiter] = [:]
    @ObservationIgnored private var lastSeq: Int64 = 0
    @ObservationIgnored private var pings: [Int64: Int64] = [:]
    @ObservationIgnored private var samples: [(rtt: Double, offset: Double)] = []

    init(_ p: PairedCamera) { paired = p; name = p.name }
    nonisolated public var id: ObjectIdentifier { ObjectIdentifier(self) }
    public var deviceId: String { paired.deviceId }
    public var recState: RecState? { state?["state"].string.flatMap(RecState.init) }
    public var busy: Bool { recState?.busy ?? false }
    public var sessionId: String? { state?["sessionId"].string }
    /// Functions newer than protocol 1.0 are used only when the phone lists them.
    public func can(_ feature: String) -> Bool { capabilities?["features"].array.contains { $0.string == feature } ?? false }
    /// Sends every file straight here and deletes it from the phone once it is verified. The phone keeps this setting.
    public var direct: Bool { state?["direct"].bool == true }
    /// The latest recording made this way; its files should all leave the phone.
    @ObservationIgnored var directSession: String?
    public var armed: Bool { state?["armed"].bool == true }
    public func link(_ now: Int64 = Clock.now) -> Link { !connected || now - lastHeard > 12_000 ? .offline : now - lastHeard > 5_000 ? .stale : .online }

    func accept(_ s: JSON) -> Bool {
        let seq = s["seq"].int ?? 0
        guard seq > lastSeq else { return false }
        lastSeq = seq
        state = s
        return true
    }

    func attach(_ c: FrameChannel) {
        control?.close()
        dropWaiting()
        control = c
        connected = true
        lastSeq = 0
        pings = [:]
        samples = []
    }

    func detach(_ c: FrameChannel) -> Bool {
        guard control === c else { return false }
        control = nil
        connected = false
        dropWaiting()
        return true
    }

    private func dropWaiting() {
        for w in waiting.values { w.dropped = true; w.poke() }
        waiting = [:]
    }

    func show(preview jpeg: Data, rotation: Int, now: Int64, takenAt: Int64? = nil) {
        preview = jpeg
        if previewRotation != rotation { previewRotation = rotation }
        previewAt = now
        previewCount += 1
        arrivals.append(now)
        if arrivals.count > 80 { arrivals.removeFirst(20) }
        previewDelayMs = takenAt.flatMap { t in clock.map { max(0, Double(now) - (Double(t) - $0.offset)) } }
    }
    func ping(_ id: Int64, _ now: Int64) { pings[id] = now; if pings.count > 32, let old = pings.keys.min() { pings[old] = nil } }
    func pong(_ id: Int64, mono: Int64, now: Int64) {
        guard let sent = pings.removeValue(forKey: id) else { return }
        samples.append((Double(now - sent), Double(mono) - Double(sent + now) / 2))
        if samples.count > 16 { samples.removeFirst() }
    }

    /// phoneMono - studioMono from the fastest recent round trip, and its uncertainty.
    public var clock: (offset: Double, uncertainty: Double)? { samples.min { $0.rtt < $1.rtt }.map { ($0.offset, $0.rtt / 2) } }
}

public enum TransferState: String, Sendable { case queued, active, paused, waiting, failed, verified }

@MainActor @Observable public final class Transfer: Identifiable {
    public let sessionId: String, deviceId: String, clip: Clip
    public internal(set) var state = TransferState.queued
    public internal(set) var detail = ""
    public internal(set) var received: Int64 = 0
    public internal(set) var bytesPerSecond = 0.0
    public internal(set) var path: String?
    @ObservationIgnored var notBefore: Int64 = 0
    @ObservationIgnored var deadline: Int64 = 0
    @ObservationIgnored var sampleAt: Int64 = 0
    @ObservationIgnored var sampleBytes: Int64 = 0
    @ObservationIgnored var failures = 0
    @ObservationIgnored var verifiedAt: Int64 = 0
    @ObservationIgnored var slowSince: Int64 = 0
    nonisolated public var id: String { clip.clipId }
    init(sessionId: String, deviceId: String, clip: Clip) { self.sessionId = sessionId; self.deviceId = deviceId; self.clip = clip }
}

/// Lens, zoom and format of every camera, saved under a name for the next gig in the same room.
public struct SavedSetup: Codable, Sendable, Equatable, Identifiable {
    public struct Entry: Codable, Sendable, Equatable { public var name: String, lensId: String?, zoom: Double, format: VideoFormat, audio: Bool }
    public var name: String, cameras: [String: Entry]
    public var id: String { name }
}

public struct ObsSettings: Codable, Sendable, Equatable {
    public var enabled = false, host = "127.0.0.1", port: UInt16 = 4455, followRecording = false
}

public struct StudioSettings: Codable, Sendable, Equatable {
    public var name = Host.name, port = DenCam.defaultPort, autoTransfer = true, parallelTransfers = 4, plannedMinutes = 120
    public var alertSound = true, lastSessionName = "", checkForUpdates = true
    public var copyWhileRecording = true, copyLimitMBps = 0 // 0 follows the bitrate of each phone
    /// auto, smooth or saver; how good the preview pictures are.
    public var previewQuality = "auto"
    public var finishAutomatically = true, djFolder = "", djBookmark: Data?, revision = 2
    public var batteryWarning = 20, batteryCritical = 10, storageMargin = 15, muteWarnings = false
    public var shortcuts = false, setups: [SavedSetup] = [], obs = ObsSettings(), cueSound = false
    /// Where the clean sound comes from: off, audacity (Studio runs Audacity 3) or folder (any program that saves recordings there).
    public var soundSource = "off", soundThroughBreaks = false
    public var joinFiles = true, keepPieces = true, editFiles = true, namePattern = FileNames.standard, setWord = "Set"
    public var askBeforePause = true, armAutomatically = true, tileColumns = 0
    public var pictureFeed = false, feedPort: UInt16 = 47810, feedToken = ""
    public init() {}

    /// Missing keys keep their defaults, so an older settings file always loads.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ value: inout T) { if let v = try? c.decodeIfPresent(T.self, forKey: k) { value = v } }
        get(.name, &name); get(.port, &port); get(.autoTransfer, &autoTransfer); get(.parallelTransfers, &parallelTransfers); get(.plannedMinutes, &plannedMinutes)
        get(.alertSound, &alertSound); get(.lastSessionName, &lastSessionName); get(.checkForUpdates, &checkForUpdates)
        get(.copyWhileRecording, &copyWhileRecording); get(.copyLimitMBps, &copyLimitMBps); get(.batteryWarning, &batteryWarning); get(.batteryCritical, &batteryCritical)
        get(.storageMargin, &storageMargin); get(.muteWarnings, &muteWarnings); get(.shortcuts, &shortcuts); get(.setups, &setups); get(.obs, &obs); get(.cueSound, &cueSound)
        get(.previewQuality, &previewQuality)
        get(.finishAutomatically, &finishAutomatically); get(.djFolder, &djFolder)
        djBookmark = try? c.decodeIfPresent(Data.self, forKey: .djBookmark)
        // Until 1.1 copying waited for the end of the session unless it was turned on. Now it is the normal way; turning it off again stays off.
        if (try? c.decodeIfPresent(Int.self, forKey: .revision)) == nil { copyWhileRecording = true; copyLimitMBps = 0; if parallelTransfers == 2 { parallelTransfers = 4 } }
        get(.soundSource, &soundSource); get(.soundThroughBreaks, &soundThroughBreaks); get(.joinFiles, &joinFiles); get(.keepPieces, &keepPieces); get(.editFiles, &editFiles)
        get(.namePattern, &namePattern); get(.setWord, &setWord); get(.askBeforePause, &askBeforePause)
        get(.armAutomatically, &armAutomatically); get(.tileColumns, &tileColumns)
        if !djFolder.isEmpty, !c.contains(.soundSource) { soundSource = "folder" } // it was looked for before there was a choice
        get(.pictureFeed, &pictureFeed); get(.feedPort, &feedPort); get(.feedToken, &feedToken)
    }

    enum Host {
        static var name: String {
            #if os(macOS)
            return Foundation.Host.current().localizedName ?? "DenCam Studio"
            #else
            return "DenCam Studio"
            #endif
        }
    }
}
