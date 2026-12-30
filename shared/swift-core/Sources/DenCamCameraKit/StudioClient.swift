#if canImport(Network)
import CryptoKit
import DenCamCore
import Foundation
import Network
import Observation

/// The phone's own key. The private half stays on this device: in the Keychain, or in a protected file when the app was signed without the right to use one.
public struct DeviceIdentity: Sendable {
    private let key: P256.Signing.PrivateKey
    public var spki: Data { key.publicKey.derRepresentation }
    public var deviceId: String { String(DenCam.sha256(spki).prefix(32)) }
    public init(key: P256.Signing.PrivateKey = .init()) { self.key = key }

    public static func load(service: String = "app.dencam.camera.identity") throws -> DeviceIdentity {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "device-key"]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &out)
        if status == errSecSuccess, let d = out as? Data { return DeviceIdentity(key: try .init(rawRepresentation: d)) }
        if status == errSecMissingEntitlement { return try load(file: URL.applicationSupportDirectory.appending(path: "\(service).key")) }
        guard status == errSecItemNotFound else { throw ProtocolError("IDENTITY", "The Keychain is not available (\(status)). Unlock the phone and open DenCam again.") }
        let made = DeviceIdentity()
        let added = SecItemAdd(query.merging([kSecValueData: made.key.rawRepresentation, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 } as CFDictionary, nil)
        if added == errSecMissingEntitlement { return try load(file: URL.applicationSupportDirectory.appending(path: "\(service).key")) }
        guard added == errSecSuccess else { throw ProtocolError("IDENTITY", "The Keychain refused the camera key (\(added))") }
        return made
    }

    static func load(file: URL) throws -> DeviceIdentity {
        if FileManager.default.fileExists(atPath: file.path) { return DeviceIdentity(key: try .init(rawRepresentation: Data(contentsOf: file))) }
        let made = DeviceIdentity()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try made.key.rawRepresentation.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var item = file, keep = URLResourceValues()
        keep.isExcludedFromBackup = true
        try item.setResourceValues(keep)
        return made
    }

    func hello(_ channel: String, nonce: String, fingerprint: String, _ about: DeviceInfo, name: String, pairing: JSON) throws -> JSON {
        let signature = try key.signature(for: DenCam.signaturePayload(channel: channel, deviceId: deviceId, nonce: nonce, fingerprint: fingerprint))
        let h: JSON = ["type": "HELLO", "protocol": ["major": JSON(DenCam.major), "minor": JSON(DenCam.minor)], "channel": JSON(channel), "deviceId": JSON(deviceId), "publicKey": JSON(spki.base64EncodedString()),
                       "signature": JSON(signature.derRepresentation.base64EncodedString()), "name": JSON(name), "platform": "ios", "model": JSON(about.model), "osVersion": JSON(about.osVersion),
                       "appVersion": JSON(about.appVersion), "simulated": JSON(about.simulated)]
        return pairing.isObject ? h.with("pairing", pairing) : h
    }
}

public struct DeviceInfo: Sendable { public let model: String, osVersion: String, appVersion: String, simulated: Bool
    public init(model: String, osVersion: String, appVersion: String, simulated: Bool) { self.model = model; self.osVersion = osVersion; self.appVersion = appVersion; self.simulated = simulated }
}

public struct PairedStudio: Codable, Equatable, Sendable {
    public var name: String, fingerprint: String, port: UInt16, hosts: [String]
    public var studioId: String { String(fingerprint.prefix(32)) }
}

public enum StudioLink: Equatable, Sendable { case notPaired, searching(String?), connected(String), refused(String) }

@MainActor public protocol StudioClientDelegate: AnyObject {
    var cameraName: String { get }
    var pictureRotation: Int { get }
    var isRecording: Bool { get }
    /// Why a copy has to wait for the recorder, or nil.
    var copyHold: String? { get }
    func connected()
    func received(_ frame: Frame)
    func learned(hosts: [String], port: UInt16)
    func verified(session: String, clip: String)
    func log(_ line: String)
}

/// Keeps the control channel alive forever and owns preview and transfer connections. Never touches the recorder.
@MainActor @Observable public final class StudioClient {
    public private(set) var link = StudioLink.notPaired
    public private(set) var uploads: Set<String> = []
    /// nil until iOS has shown its answer to the local network question.
    public private(set) var localNetworkAllowed: Bool?
    @ObservationIgnored weak var delegate: StudioClientDelegate?
    @ObservationIgnored private let identity: DeviceIdentity
    @ObservationIgnored private let info: DeviceInfo
    @ObservationIgnored private var studio: PairedStudio?
    @ObservationIgnored private var control: TLSChannel?
    @ObservationIgnored private var loops: [Task<Void, Never>] = []
    @ObservationIgnored private var jobs: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var sockets: [String: TLSChannel] = [:]
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var found: NWEndpoint?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var picture: PreviewFrame?
    @ObservationIgnored private var unanswered: [(seq: Int64, at: Int64)] = []
    @ObservationIgnored private var roundTrip: Int64 = 0
    @ObservationIgnored private var slowUntil: Int64 = 0
    /// Pictures take long to arrive, for example because the Wi-Fi is weak or full.
    var previewSlow: Bool { Mono.now < slowUntil }
    @ObservationIgnored private var pictureWaiter: CheckedContinuation<Void, Never>?

    init(identity: DeviceIdentity, info: DeviceInfo) { self.identity = identity; self.info = info }

    public func connect(_ target: PairedStudio?) {
        loops.forEach { $0.cancel() }
        loops = []
        control?.close()
        control = nil
        sockets.values.forEach { $0.close() }
        browser?.cancel()
        browser = nil
        found = nil
        studio = target
        link = target == nil ? .notPaired : .searching(nil)
        guard let target else { return }
        browse(target)
        loops = [Task { await controlLoop(target) }, Task { await previewLoop(target) }]
    }

    /// New addresses for the same Studio, without reconnecting.
    func remember(_ s: PairedStudio) { if s.fingerprint == studio?.fingerprint { studio = s } }

    /// Try again now, for example because the app came back or Bonjour found something.
    public func wake() { sleeper?.cancel() }

    /// Never blocks: a dead Wi-Fi link must not hold up the code that starts and stops recordings.
    func send(_ message: JSON) { control?.post(Frame(message)) }

    func offer(_ frame: PreviewFrame) { picture = frame; pictureWaiter?.resume(); pictureWaiter = nil }

    // MARK: Connections

    private func endpoints(_ s: PairedStudio) -> [NWEndpoint] {
        (found.map { [$0] } ?? []) + s.hosts.map { NWEndpoint.hostPort(host: NWEndpoint.Host($0), port: NWEndpoint.Port(rawValue: s.port)!) }
    }

    /// Opens and authenticates one channel. The certificate pin is checked before anything is sent.
    private func open(_ channel: String, _ endpoints: [NWEndpoint], _ fingerprint: String, pairing: JSON = .null) async throws -> TLSChannel {
        var problem: Error = ProtocolError("OFFLINE", "No address is known for Studio")
        for e in endpoints {
            let c = TLSChannel(NWConnection(to: e, using: TLSChannel.pinned(urgent: channel == "preview") { $0 == fingerprint }))
            do {
                try await c.open(timeout: 5)
                let challenge = try await c.receive(timeout: 8)
                guard challenge.type == "CHALLENGE", let nonce = challenge.header["nonce"].string else { throw ProtocolError("BAD_REQUEST", "This is not a DenCam Studio") }
                guard challenge.header["protocol"]["major"].int == DenCam.major else { throw ProtocolError("PROTOCOL_VERSION", "Studio and camera need the same major version. Update both apps.") }
                try await c.send(Frame(try identity.hello(channel, nonce: nonce, fingerprint: fingerprint, info, name: delegate?.cameraName ?? "Camera", pairing: pairing)))
                let answer = try await c.receive(timeout: 8)
                guard answer.type == "WELCOME" else { throw ProtocolError(answer.header["code"].string ?? "BAD_REQUEST", answer.header["message"].string ?? "Studio refused the connection") }
                c.authenticated()
                return c
            } catch {
                c.close()
                problem = error
                if let p = error as? ProtocolError, p.code != "OFFLINE" { break } // Studio answered; other addresses lead to the same place
                if Task.isCancelled { break }
            }
        }
        throw problem
    }

    private func controlLoop(_ target: PairedStudio) async {
        var wait = 0.5
        while !Task.isCancelled, studio?.fingerprint == target.fingerprint {
            do {
                let current = studio ?? target
                let c = try await open("control", endpoints(current), target.fingerprint)
                guard !Task.isCancelled else { return c.close() }
                control = c
                wait = 0.5
                let host = c.remoteHost
                link = .connected(host ?? "Studio")
                localNetworkAllowed = true
                delegate?.log("Connected to \(target.name)")
                if let host { delegate?.learned(hosts: [host] + current.hosts.filter { $0 != host }, port: c.remotePort ?? current.port) }
                delegate?.connected()
                while true {
                    let f = try await c.receive(timeout: 15) // silence ends this
                    if f.type == "ERROR" { throw ProtocolError(f.header["code"].string ?? "OFFLINE", f.header["message"].string ?? "Studio closed the connection") }
                    delegate?.received(f)
                }
            } catch {
                control?.close()
                control = nil
                guard !Task.isCancelled, studio?.fingerprint == target.fingerprint else { return }
                let refused = (error as? ProtocolError).map { ["NOT_PAIRED", "REVOKED", "PROTOCOL_VERSION"].contains($0.code) } ?? false
                if case .searching = link {} else { delegate?.log("Studio link lost: \(error.localizedDescription)") }
                link = refused ? .refused(error.localizedDescription) : .searching(error.localizedDescription)
                if refused { wait = 15 }
            }
            let seconds = wait * .random(in: 0.8...1.2)
            let s = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
            sleeper = s
            await withTaskCancellationHandler { await s.value } onCancel: { s.cancel() }
            wait = min(wait * 2, 15)
        }
    }

    private func answered(_ seq: Int64) {
        guard let i = unanswered.firstIndex(where: { $0.seq == seq }) else { return }
        let took = Mono.now - unanswered[i].at
        unanswered.removeFirst(i + 1)
        roundTrip = (roundTrip * 7 + took) / 8
        if roundTrip > 300 { slowUntil = Mono.now + 15_000 }
        pictureWaiter?.resume()
        pictureWaiter = nil
    }

    private func previewLoop(_ target: PairedStudio) async {
        while !Task.isCancelled {
            guard control != nil else { try? await Task.sleep(for: .milliseconds(300)); continue }
            do {
                let c = try await open("preview", endpoints(studio ?? target), target.fingerprint)
                defer { c.close() }
                var seq: Int64 = 0
                (unanswered, roundTrip) = ([], 50) // so that one slow answer right after connecting does not count as a slow network
                let answers = Task { while let a = try? await c.receive(timeout: nil) { if a.type == "PREVIEW_ACK" { answered(a.header["seq"].int ?? 0) } }; c.close() }
                defer { answers.cancel() }
                while control != nil, !Task.isCancelled {
                    if let oldest = unanswered.first, Mono.now - oldest.at > 15_000 { throw ProtocolError("OFFLINE", "Studio stopped answering") }
                    // Two pictures travel at once, so a slow answer does not halve the rate. A third waits here and is replaced by newer ones.
                    if picture == nil || unanswered.count >= 2 {
                        let poke = Task { try await Task.sleep(for: .seconds(1)); self.pictureWaiter?.resume(); self.pictureWaiter = nil }
                        await withCheckedContinuation { pictureWaiter?.resume(); pictureWaiter = $0 }
                        poke.cancel()
                    }
                    guard unanswered.count < 2, let p = picture else { continue }
                    picture = nil
                    seq += 1
                    unanswered.append((seq, Mono.now))
                    try await c.send(Frame(["type": "PREVIEW", "seq": JSON(seq), "monoMs": JSON(p.monoMs), "width": JSON(p.width), "height": JSON(p.height), "rotation": JSON(delegate?.pictureRotation ?? 0)], p.jpeg))
                }
            } catch { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    // MARK: Pairing

    /// Reads the certificate Studio presents without sending it anything.
    public func fingerprint(host: String, port: UInt16) async throws -> String {
        let seen = Seen()
        let c = TLSChannel(NWConnection(to: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!), using: TLSChannel.pinned { seen.value = $0; return false }))
        do { try await c.open(timeout: 6) } catch { if seen.value == nil { c.close(); throw error } }
        c.close()
        return seen.value!
    }
    private final class Seen: @unchecked Sendable { var value: String? }

    public func pair(hosts: [String], port: UInt16, fingerprint: String, name: String, secret: JSON) async throws -> PairedStudio {
        let targets = hosts.map { NWEndpoint.hostPort(host: NWEndpoint.Host($0), port: NWEndpoint.Port(rawValue: port)!) }
        let c = try await open("control", targets, fingerprint, pairing: secret)
        defer { c.close() }
        let first = c.remoteHost.map { [$0] } ?? []
        return PairedStudio(name: name.isEmpty ? "Studio" : name, fingerprint: fingerprint, port: port, hosts: Array((first + hosts.filter { !first.contains($0) }).prefix(8)))
    }

    // MARK: Transfers

    /// `limit` in bytes per second applies while a recording runs.
    func upload(session: String, clip: Clip, file: URL, limit: Int64) {
        guard uploads.insert(clip.clipId).inserted else { return }
        jobs[clip.clipId] = Task {
            do { try await copy(session, clip, file, limit) } catch { delegate?.log("Transfer of \(clip.file) paused: \(error.localizedDescription)") }
            sockets.removeValue(forKey: clip.clipId)?.close()
            uploads.remove(clip.clipId)
            jobs[clip.clipId] = nil
        }
    }

    func cancelUpload(_ id: String) { sockets[id]?.close(); jobs[id]?.cancel() }
    func cancelUploads() { uploads.forEach(cancelUpload) }

    private func copy(_ session: String, _ clip: Clip, _ url: URL, _ limit: Int64) async throws {
        guard let studio else { throw ProtocolError("OFFLINE", "Not paired") }
        let c = try await open("transfer", endpoints(studio), studio.fingerprint)
        sockets[clip.clipId] = c
        let reader = try ChunkReader(url)
        try await c.send(Frame(["type": "UPLOAD_BEGIN", "sessionId": JSON(session), "clipId": JSON(clip.clipId), "bytes": JSON(clip.bytes), "sha256": JSON(clip.sha256)]))
        while true {
            let m = try await c.receive(timeout: 660) // Studio may hash several GB before it answers
            switch m.type {
            case "UPLOAD_STATUS", "CHUNK_ACK":
                guard let at = m.header["offset"].int, (0...clip.bytes).contains(at) else { throw ProtocolError("BAD_OFFSET", "Bad offset") }
                if at == clip.bytes { try await c.send(Frame(["type": "UPLOAD_END", "clipId": JSON(clip.clipId)])); continue }
                guard let delegate, !Task.isCancelled else { throw ProtocolError("RECORDING", "Recording has priority") }
                // The recorder comes first: small pieces, a steady pace, and a stop as soon as the phone is under pressure.
                let gentle = delegate.isRecording
                if gentle { try await Task.sleep(for: .seconds(Double(DenCam.gentleChunk) / Double(limit))) }
                if let why = delegate.copyHold { throw ProtocolError("RECORDER_PRIORITY", why) }
                let (body, hash) = try await reader.read(at, Int(min(Int64(gentle ? DenCam.gentleChunk : DenCam.maxChunk), clip.bytes - at)))
                try await c.send(Frame(["type": "CHUNK", "clipId": JSON(clip.clipId), "offset": JSON(at), "sha256": JSON(hash)], body))
            case "VERIFIED":
                if m.header["sha256"].string == clip.sha256 { delegate?.verified(session: session, clip: clip.clipId) }
                return
            case "UPLOAD_ERROR": throw ProtocolError(m.header["code"].string ?? "BAD_REQUEST", m.header["message"].string ?? "Studio rejected the upload")
            default: break
            }
        }
    }

    private actor ChunkReader {
        private let file: FileHandle
        init(_ url: URL) throws { file = try FileHandle(forReadingFrom: url) }
        func read(_ at: Int64, _ n: Int) throws -> (Data, String) {
            try file.seek(toOffset: UInt64(at))
            guard let d = try file.read(upToCount: n), d.count == n else { throw ProtocolError("STORAGE_ERROR", "The clip could not be read") }
            return (d, DenCam.sha256(d))
        }
        deinit { try? file.close() }
    }

    // MARK: Discovery

    /// A hint only: identity always comes from the pinned certificate. Also what makes iOS ask for local network access.
    private func browse(_ target: PairedStudio?) {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: DenCam.serviceType, domain: nil), using: .tcp)
        b.stateUpdateHandler = { state in
            Task { @MainActor [weak self] in
                guard let self, self.browser === b else { return }
                switch state {
                case .waiting(let e), .failed(let e): if case .dns(let code) = e, code == -65570 { self.localNetworkAllowed = false } // kDNSServiceErr_PolicyDenied
                default: break
                }
            }
        }
        b.browseResultsChangedHandler = { results, _ in
            Task { @MainActor [weak self] in
                guard let self, self.browser === b else { return }
                if !results.isEmpty { self.localNetworkAllowed = true }
                guard let target else { return }
                let match = results.first { if case .bonjour(let t) = $0.metadata { return t["id"] == String(target.studioId.prefix(16)) } else { return false } }
                self.found = match?.endpoint
                if match != nil, self.control == nil { self.wake() }
            }
        }
        browser = b
        b.start(queue: .main)
    }

    /// Shows the iOS local network question during setup instead of at the gig.
    public func askForLocalNetwork() { if studio == nil { browser?.cancel(); browse(nil) } }
}

extension TLSChannel {
    var remote: (NWEndpoint.Host, NWEndpoint.Port)? { if case .hostPort(let h, let p) = connection.currentPath?.remoteEndpoint { return (h, p) } else { return nil } }
    var remotePort: UInt16? { remote?.1.rawValue }
    /// Without the interface suffix, unless the address only works with it.
    var remoteHost: String? {
        guard let h = remote?.0 else { return nil }
        let s = "\(h)"
        return s.hasPrefix("fe80") ? s : String(s.split(separator: "%").first ?? "")
    }
}
#endif
