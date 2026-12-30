#if canImport(Network)
import Foundation
import Network
import Security

/// FrameChannel over TLS with Network.framework.
public final class TLSChannel: FrameChannel, @unchecked Sendable {
    public let connection: NWConnection
    private let queue: DispatchQueue
    private var limits = FrameLimits.preAuth

    public init(_ connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "dencam.channel")) { self.connection = connection; self.queue = queue }

    public func authenticated() { limits = .postAuth }
    public func close() { connection.cancel() }

    public func open(timeout: TimeInterval = 8) async throws {
        let late = Once()
        try await Self.limit(timeout, onTimeout: { _ = late.first(); self.close() }) {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    let once = Once()
                    self.connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready: if once.first() { c.resume() }
                        case .failed(let e): if once.first() { c.resume(throwing: e) }; self.connection.cancel()
                        case .waiting(let e): if once.first() { c.resume(throwing: e) }; self.connection.cancel()
                        case .cancelled: if once.first() { c.resume(throwing: ProtocolError("OFFLINE", late.first() ? "Connection closed" : "No answer within \(Int(timeout)) s")) }
                        default: break
                        }
                    }
                    self.connection.start(queue: self.queue)
                }
            } onCancel: { self.close() }
        }
    }

    public func send(_ frame: Frame) async throws {
        try await Self.limit(15, onTimeout: { self.close() }) {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                self.connection.send(content: frame.encoded(), completion: .contentProcessed { e in if let e { c.resume(throwing: e) } else { c.resume() } })
            }
        }
    }

    /// Queues a small message in order and returns at once. A peer that stops reading is disconnected.
    public func post(_ frame: Frame) {
        guard backlog.add(1) < 512 else { return close() }
        connection.send(content: frame.encoded(), completion: .contentProcessed { [self] e in _ = backlog.add(-1); if e != nil { close() } })
    }
    private let backlog = Counter()
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add(_ d: Int) -> Int { lock.lock(); defer { lock.unlock() }; n += d; return n }
    }

    public func receive(timeout: TimeInterval?) async throws -> Frame {
        try await Self.limit(timeout, onTimeout: { self.close() }) {
            let (h, b) = try Frame.lengths(try await self.exactly(8), self.limits)
            let raw = try await self.exactly(h)
            return try Frame.decode(header: raw, body: b == 0 ? Data() : try await self.exactly(b))
        }
    }

    private func exactly(_ n: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, error in
                if let data, data.count == n { c.resume(returning: data) }
                else { c.resume(throwing: error ?? ProtocolError("OFFLINE", "Connection closed")) }
            }
        }
    }

    /// Closing the connection on timeout makes the pending operation fail, which ends the group.
    private static func limit<T: Sendable>(_ seconds: TimeInterval?, onTimeout: @escaping @Sendable () -> Void, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        guard let seconds else { return try await work() }
        let timer = Task { try await Task.sleep(for: .seconds(seconds)); onTimeout() }
        defer { timer.cancel() }
        return try await work()
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func first() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    /// Client parameters that accept exactly one certificate. `check` receives the presented fingerprint.
    public static func pinned(urgent: Bool = false, _ check: @escaping @Sendable (String) -> Bool) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, done in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            done(chain?.first.map { check(DenCam.sha256(SecCertificateCopyData($0) as Data)) } ?? false)
        }, DispatchQueue(label: "dencam.pin"))
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let p = NWParameters(tls: tls, tcp: tcp)
        if urgent { p.serviceClass = .interactiveVideo } // Wi-Fi sends these ahead of the copies
        p.prohibitedInterfaceTypes = [.cellular]
        return p
    }
}
#endif
