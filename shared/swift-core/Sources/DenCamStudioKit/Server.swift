#if os(macOS)
import CryptoKit
import DenCamCore
import Foundation
import Network
import Security
import SwiftASN1
import X509

/// Studio's certificate and private key, kept in the user's keychain.
public struct StudioIdentity {
    public let identity: SecIdentity, fingerprint: String

    /// `label` separates data profiles. The key is created inside the keychain and never leaves it.
    public static func load(label: String = "DenCam Studio") throws -> StudioIdentity {
        if let found = try existing(label) { return found }
        var error: Unmanaged<CFError>?
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256, kSecAttrLabel: label, kSecAttrIsPermanent: true,
                                           kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrIsExtractable: false, kSecAttrLabel: label] as CFDictionary]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else { throw error!.takeRetainedValue() }
        let signer = try Certificate.PrivateKey(key)
        let name = try DistinguishedName { CommonName(label) }
        let now = Date()
        let made = try Certificate(version: .v3, serialNumber: .init(), publicKey: signer.publicKey, notValidBefore: now - 86_400, notValidAfter: now + 20 * 365 * 86_400,
                                   issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256, extensions: .init(), issuerPrivateKey: signer)
        var der = DER.Serializer()
        try der.serialize(made)
        guard let cert = SecCertificateCreateWithData(nil, Data(der.serializedBytes) as CFData) else { throw ProtocolError("IDENTITY", "Certificate could not be created") }
        let status = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: cert, kSecAttrLabel: label] as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem, let found = try existing(label) else { throw ProtocolError("IDENTITY", "The keychain refused the certificate (\(status))") }
        return found
    }

    private static func existing(_ label: String) throws -> StudioIdentity? {
        var out: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassCertificate, kSecAttrLabel: label, kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitAll] as CFDictionary, &out)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess, let certs = out as? [SecCertificate] else { throw ProtocolError("IDENTITY", "The keychain is locked or unavailable (\(status))") }
        for cert in certs {
            var identity: SecIdentity?
            if SecIdentityCreateWithCertificate(nil, cert, &identity) == errSecSuccess, let identity { return StudioIdentity(identity: identity, fingerprint: DenCam.sha256(SecCertificateCopyData(cert) as Data)) }
        }
        return nil
    }

    public static func remove(label: String) {
        for c in [kSecClassCertificate, kSecClassKey] { SecItemDelete([kSecClass: c, kSecAttrLabel: label, kSecMatchLimit: kSecMatchLimitAll] as CFDictionary) }
    }
}

/// TLS listener plus Bonjour advertisement. Restarts itself when the network stack drops it, for example after sleep.
@MainActor public final class StudioServer {
    private let studio: Studio, identity: StudioIdentity
    private var listener: NWListener?
    private var pending = 0
    private var stopped = false

    public init(studio: Studio, identity: StudioIdentity) { self.studio = studio; self.identity = identity }

    public func start() { stopped = false; listen(on: studio.port != 0 ? studio.port : studio.settings.port) }
    public func stop() { stopped = true; listener?.cancel(); listener = nil }

    private func listen(on port: UInt16) {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity.identity)!)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: parameters, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
            l.service = NWListener.Service(name: studio.settings.name, type: DenCam.serviceType, txtRecord: NWTXTRecord(["v": "1", "id": String(studio.studioId.prefix(16))]))
            l.stateUpdateHandler = { state in Task { @MainActor [weak self] in self?.changed(l, state, port) } }
            l.newConnectionHandler = { c in Task { @MainActor [weak self] in self?.accept(c) } }
            listener = l
            l.start(queue: .main)
        } catch { studio.serverProblem = "The network listener could not start: \(error.localizedDescription)" }
    }

    private func changed(_ l: NWListener, _ state: NWListener.State, _ port: UInt16) {
        guard l === listener, !stopped else { return }
        switch state {
        case .ready:
            studio.port = l.port?.rawValue ?? 0
            studio.serverProblem = nil
            studio.log("Listening on port \(studio.port)")
        case .failed(let e), .waiting(let e):
            l.cancel()
            listener = nil
            if case .posix(.EADDRINUSE) = e, port != 0 {
                studio.log("Port \(port) is in use; choosing another")
                return listen(on: 0)
            }
            studio.serverProblem = "Studio cannot accept cameras: \(e.localizedDescription). Retrying."
            Task { try? await Task.sleep(for: .seconds(3)); if self.listener == nil, !self.stopped { self.start() } }
        default: break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard pending < 64 else { connection.cancel(); return }
        pending += 1
        let channel = NetworkChannel(connection), studio = studio
        Task {
            let ok = (try? await channel.open(timeout: 10)) != nil
            pending -= 1
            if ok { await studio.serve(channel) } else { channel.close() }
        }
    }
}
#endif
