import DenCamCore
import Foundation

public struct PairedCamera: Codable, Sendable, Equatable {
    public var deviceId: String, publicKey: String, name: String, model: String, platform: String, pairedAt: Date
    public init(deviceId: String, publicKey: String, name: String, model: String, platform: String, pairedAt: Date) {
        self.deviceId = deviceId; self.publicKey = publicKey; self.name = name; self.model = model; self.platform = platform; self.pairedAt = pairedAt
    }
}

public struct PairingOffer: Sendable, Equatable {
    public let uri: String, code: String, token: String, expires: Date
    fileprivate var attempts = 5
}

/// Enrolled phones plus at most one live single-use offer.
@MainActor public final class PairingBook {
    private let url: URL
    private var cameras: [String: PairedCamera]
    private var offer: PairingOffer?
    public var now: () -> Date = Date.init

    public init(url: URL) {
        self.url = url
        cameras = Dictionary((Storage.read([PairedCamera].self, url) ?? []).map { ($0.deviceId, $0) }, uniquingKeysWith: { $1 })
    }

    public var all: [PairedCamera] { cameras.values.sorted { ($0.pairedAt, $0.deviceId) < ($1.pairedAt, $1.deviceId) } }
    public subscript(id: String) -> PairedCamera? { cameras[id] }
    public var current: PairingOffer? { offer.flatMap { now() < $0.expires ? $0 : nil } }

    public func create(hosts: [String], port: UInt16, fingerprint: String, name: String) -> PairingOffer {
        var random = SystemRandomNumberGenerator() // cryptographically secure on every supported platform
        let token = (0..<16).map { _ in UInt8.random(in: 0...255, using: &random) }.hex
        let code = String((0..<8).map { _ in DenCam.codeAlphabet.randomElement(using: &random)! })
        let o = PairingOffer(uri: PairOffer(hosts: Array(hosts.prefix(8)), port: port, fingerprint: fingerprint, token: token, name: name).uri, code: code, token: token, expires: now() + 300)
        offer = o
        return o
    }

    public func withdraw() { offer = nil }

    public func redeem(token: String?, code: String?) -> Bool {
        guard var o = offer, now() < o.expires else { offer = nil; return false }
        let ok = token.map { Self.same($0, o.token) } ?? false || code.map { Self.same(DenCam.normalise(code: $0), o.code) } ?? false
        o.attempts -= 1
        offer = ok || o.attempts <= 0 ? nil : o
        return ok
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        return x.count == y.count && zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    public func enrol(_ c: PairedCamera) throws { cameras[c.deviceId] = c; try save() }
    public func remove(_ id: String) throws { cameras[id] = nil; try save() }
    private func save() throws { try Storage.write(all, to: url) }
}

public struct LocalAddress: Hashable, Sendable {
    public let interface: String, ip: String

    /// Usable IPv4 addresses, built-in adapters first, virtual ones last.
    public static func all() -> [LocalAddress] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var found: [LocalAddress] = []
        var next = list
        while let i = next?.pointee {
            next = i.ifa_next
            guard let a = i.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET), Int32(bitPattern: i.ifa_flags) & Int32(IFF_UP) != 0, Int32(bitPattern: i.ifa_flags) & Int32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if !ip.hasPrefix("169.254.") { found.append(LocalAddress(interface: String(cString: i.ifa_name), ip: ip)) }
        }
        func virtual(_ n: String) -> Bool { ["utun", "bridge", "vmenet", "docker", "br-", "veth", "awdl", "llw", "tun", "tap"].contains { n.hasPrefix($0) } }
        return found.sorted { (virtual($0.interface) ? 1 : 0, $0.interface, $0.ip) < (virtual($1.interface) ? 1 : 0, $1.interface, $1.ip) }
    }
}
