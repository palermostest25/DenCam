import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// DenCam protocol v1. Normative text: docs/protocol-v1.md
public enum DenCam {
    public static let major: Int64 = 1, minor: Int64 = 3
    public static let defaultPort: UInt16 = 47800
    public static let maxChunk = 4 * 1024 * 1024, gentleChunk = 512 * 1024
    public static let serviceType = "_dencam._tcp"
    public static let codeAlphabet = Array("23456789ABCDEFGHJKMNPQRSTVWXYZ")

    public static func sha256(_ data: Data) -> String { SHA256.hash(data: data).hex }
    public static func shortFingerprint(_ f: String) -> String {
        let s = Array(f.prefix(16).uppercased())
        return stride(from: 0, to: s.count, by: 4).map { String(s[$0..<min($0 + 4, s.count)]) }.joined(separator: "-")
    }
    public static func normalise(code: String) -> String { String(code.filter { !$0.isWhitespace && $0 != "-" }).uppercased() }
    public static func isHex(_ s: String?, _ count: Int) -> Bool { s.map { $0.utf8.count == count && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } } ?? false }
    public static func isUUID(_ s: String?) -> Bool {
        guard let parts = s?.split(separator: "-", omittingEmptySubsequences: false), parts.count == 5 else { return false }
        return zip(parts, [8, 4, 4, 4, 12]).allSatisfy { isHex(String($0), $1) }
    }
    public static func isClipFile(_ s: String?) -> Bool { s.map { $0.utf8.count == 10 && $0.hasSuffix(".mp4") && $0.utf8.prefix(6).allSatisfy { (48...57).contains($0) } } ?? false }

    /// Turns any label into a safe single path component.
    public static func sanitise(_ name: String) -> String {
        var out = ""
        for u in name.unicodeScalars {
            let ok = u.isASCII && (("a"..."z").contains(u) || ("A"..."Z").contains(u) || ("0"..."9").contains(u) || u == "_")
            if ok { out.unicodeScalars.append(u) } else if !out.isEmpty && !out.hasSuffix("-") { out += "-" }
        }
        out = String(out.prefix(48))
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "untitled" : out
    }

    public static func signaturePayload(channel: String, deviceId: String, nonce: String, fingerprint: String) -> Data {
        Data("dencam-v1\n\(channel)\n\(deviceId)\n\(nonce)\n\(fingerprint)".utf8)
    }

    public static func verify(hello h: JSON, nonce: String, fingerprint: String) -> Bool {
        guard let channel = h["channel"].string, let id = h["deviceId"].string,
              let spki = h["publicKey"].string.flatMap({ Data(base64Encoded: $0) }), sha256(spki).prefix(32) == id,
              let key = try? P256.Signing.PublicKey(derRepresentation: spki),
              let signature = h["signature"].string.flatMap({ Data(base64Encoded: $0) }).flatMap({ try? P256.Signing.ECDSASignature(derRepresentation: $0) })
        else { return false }
        return key.isValidSignature(signature, for: signaturePayload(channel: channel, deviceId: id, nonce: nonce, fingerprint: fingerprint))
    }
}

extension Sequence where Element == UInt8 {
    public var hex: String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }
}

public struct ProtocolError: LocalizedError, Sendable {
    public let code: String, message: String
    public init(_ code: String, _ message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }
}

public struct Frame: Sendable {
    public let header: JSON, body: Data
    public init(_ header: JSON, _ body: Data = Data()) { self.header = header; self.body = body }
    public var type: String { header["type"].string ?? "" }

    public func encoded() -> Data {
        let raw = header.data()
        var out = Data(capacity: 8 + raw.count + body.count)
        for n in [UInt32(raw.count), UInt32(body.count)] { withUnsafeBytes(of: n.bigEndian) { out.append(contentsOf: $0) } }
        out.append(raw)
        out.append(body)
        return out
    }

    /// Validates the 8-byte prefix and returns header and body length.
    public static func lengths(_ prefix: Data, _ limits: FrameLimits) throws -> (Int, Int) {
        let b = [UInt8](prefix)
        guard b.count == 8 else { throw ProtocolError("BAD_REQUEST", "Short frame") }
        let h = b[0..<4].reduce(0) { $0 << 8 | Int($1) }, d = b[4..<8].reduce(0) { $0 << 8 | Int($1) }
        guard h > 0, h <= limits.header, d <= limits.body else { throw ProtocolError("BAD_REQUEST", "Frame limit exceeded") }
        return (h, d)
    }

    public static func decode(header raw: Data, body: Data) throws -> Frame {
        guard let h = JSON.parse(raw), h["type"].string != nil else { throw ProtocolError("BAD_REQUEST", "Invalid frame header") }
        return Frame(h, body)
    }
}

public struct FrameLimits: Sendable {
    public let header: Int, body: Int
    public static let preAuth = FrameLimits(header: 16 * 1024, body: 0), postAuth = FrameLimits(header: 1024 * 1024, body: 8 * 1024 * 1024)
}

/// One authenticated byte stream. Apple platforms use Network.framework; tests may supply something else.
public protocol FrameChannel: AnyObject, Sendable {
    func send(_ frame: Frame) async throws
    func receive(timeout: TimeInterval?) async throws -> Frame
    func authenticated()
    func close()
}

public struct PairOffer: Equatable, Sendable {
    public let hosts: [String], port: UInt16, fingerprint: String, token: String, name: String
    public init(hosts: [String], port: UInt16, fingerprint: String, token: String, name: String) {
        self.hosts = hosts; self.port = port; self.fingerprint = fingerprint; self.token = token; self.name = name
    }

    public var uri: String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func q(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: safe) ?? "" }
        return "dencam://pair?v=1&h=\(q(hosts.joined(separator: ",")))&p=\(port)&fp=\(fingerprint)&t=\(token)&n=\(q(name))"
    }

    public init?(_ text: String) {
        guard let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), c.scheme == "dencam", c.host == "pair" else { return nil }
        let q = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let hosts = (q["h"] ?? "").split(separator: ",").map(String.init)
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.:%_-")
        guard q["v"] == "1", (1...8).contains(hosts.count), hosts.allSatisfy({ $0.count <= 253 && $0.allSatisfy(allowed.contains) }),
              let port = UInt16(q["p"] ?? ""), port > 0, DenCam.isHex(q["fp"], 64), DenCam.isHex(q["t"], 32) else { return nil }
        self.init(hosts: hosts, port: port, fingerprint: q["fp"]!, token: q["t"]!, name: String((q["n"] ?? "").prefix(64)))
    }
}

public enum RecState: String, CaseIterable, Codable, Sendable {
    case notArmed = "NOT_ARMED", preview = "PREVIEW", preflightBlocked = "PREFLIGHT_BLOCKED", ready = "READY", startPending = "START_PENDING"
    case recording = "RECORDING", stopPending = "STOP_PENDING", finalising = "FINALISING", complete = "COMPLETE", interrupted = "INTERRUPTED", error = "ERROR"

    public var busy: Bool { [.startPending, .recording, .stopPending, .finalising].contains(self) }
    public func canBecome(_ next: RecState) -> Bool { next == self || Self.transitions[self]!.contains(next) }

    private static let idle: Set<RecState> = [.notArmed, .preview, .preflightBlocked, .ready]
    public static let transitions: [RecState: Set<RecState>] = [
        .notArmed: [.preview, .preflightBlocked, .error],
        .preview: [.notArmed, .preflightBlocked, .ready, .startPending, .error],
        .preflightBlocked: [.notArmed, .preview, .ready, .error],
        .ready: [.notArmed, .preview, .preflightBlocked, .startPending, .error],
        .startPending: [.recording, .stopPending, .interrupted, .error],
        .recording: [.stopPending, .interrupted, .error],
        .stopPending: [.finalising, .interrupted, .error],
        .finalising: [.complete, .interrupted, .error],
        .complete: idle.union([.startPending, .error]),
        .interrupted: idle.union([.startPending, .error]),
        .error: idle,
    ]
}

public struct VideoFormat: Codable, Equatable, Hashable, Sendable {
    public var width: Int, height: Int, fps: Int, codec: String, bitrate: Int
    /// `hlg` or `log`; nil is ordinary SDR.
    public var dynamicRange: String?
    public init(width: Int, height: Int, fps: Int, codec: String, bitrate: Int, dynamicRange: String? = nil) {
        self.width = width; self.height = height; self.fps = fps; self.codec = codec; self.bitrate = bitrate
        self.dynamicRange = dynamicRange == "sdr" ? nil : dynamicRange
    }
    public static let standard = VideoFormat(width: 1920, height: 1080, fps: 30, codec: "h264", bitrate: 16_000_000)
    public init?(_ j: JSON) {
        guard let w = j["width"].int, let h = j["height"].int, let f = j["fps"].int, let c = j["codec"].string, let b = j["bitrate"].int else { return nil }
        self.init(width: Int(w), height: Int(h), fps: Int(f), codec: c, bitrate: Int(b), dynamicRange: j["dynamicRange"].string)
    }
    public func json(audio: Bool) -> JSON {
        ["width": JSON(width), "height": JSON(height), "fps": JSON(fps), "codec": JSON(codec), "bitrate": JSON(bitrate), "dynamicRange": JSON(dynamicRange ?? "sdr"), "audio": JSON(audio)]
    }
    public var label: String { "\(height == 2160 ? "4K" : "\(height)p")\(fps) \(codec == "hevc" ? "HEVC" : "H.264")\(dynamicRange.map { $0 == "hlg" ? " HDR" : " Log" } ?? "")" }
    public func same(as o: VideoFormat) -> Bool { (width, height, fps, codec, dynamicRange) == (o.width, o.height, o.fps, o.codec, o.dynamicRange) }
    public static func bitrate(width: Int, height: Int, fps: Int, codec: String) -> Int { Int(Double(width * height * fps) * (codec == "hevc" ? 0.18 : 0.257)) }
}
