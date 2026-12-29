#if canImport(Network)
import CryptoKit
import DenCamCore
import Foundation
import Network
import Observation

/// Talks to OBS Studio through its built-in WebSocket server (protocol 5). Optional: nothing in a session waits for it.
@MainActor @Observable public final class ObsLink {
    public enum State: Equatable, Sendable { case off, connecting, connected, failed(String) }
    public private(set) var state = State.off
    public private(set) var recording = false
    public private(set) var streaming = false
    @ObservationIgnored public var log: (String) -> Void = { _ in }
    @ObservationIgnored private var socket: NWConnection?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var waiting: [String: Waiter] = [:]
    public init() {}

    public func connect(host: String, port: UInt16, password: String) {
        disconnect()
        state = .connecting
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do { try await self.run(host, port, password) } catch {
                    guard !Task.isCancelled else { return }
                    let text = (error as? ProtocolError)?.message ?? "OBS cannot be reached. Is it open, with Tools > WebSocket Server Settings turned on?"
                    if self.state != .failed(text) { self.log("OBS: \(text)") }
                    self.drop(.failed(text))
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    public func disconnect() { loop?.cancel(); loop = nil; drop(.off) }

    private func drop(_ next: State) {
        socket?.cancel()
        socket = nil
        for w in waiting.values { w.dropped = true; w.poke() }
        waiting = [:]
        (recording, streaming, state) = (false, false, next)
    }

    static func answer(password: String, salt: String, challenge: String) -> String {
        func hash(_ s: String) -> String { Data(SHA256.hash(data: Data(s.utf8))).base64EncodedString() }
        return hash(hash(password + salt) + challenge)
    }

    private func run(_ host: String, _ port: UInt16, _ password: String) async throws {
        guard let url = URL(string: "ws://\(host):\(port)") else { throw ProtocolError("OBS", "The OBS address is not valid") }
        let p = NWParameters.tcp, ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 8 << 20
        p.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let c = NWConnection(to: .url(url), using: p)
        socket = c
        // Only the first hello is time-limited; an idle OBS is silent for hours.
        let guardian = Task { try await Task.sleep(for: .seconds(6)); c.cancel() }
        defer { guardian.cancel(); c.cancel() }
        c.start(queue: .main)
        let hello = try await Self.receive(c)
        guard hello["op"].int == 0 else { throw ProtocolError("OBS", "This is not an OBS WebSocket server") }
        var identify: [String: JSON] = ["rpcVersion": 1, "eventSubscriptions": 64] // outputs only
        if let salt = hello["d"]["authentication"]["salt"].string, let challenge = hello["d"]["authentication"]["challenge"].string { identify["authentication"] = JSON(Self.answer(password: password, salt: salt, challenge: challenge)) }
        try await Self.send(c, ["op": 1, "d": .object(identify)])
        guard try await Self.receive(c)["op"].int == 2 else { throw ProtocolError("OBS", "OBS refused the password") }
        guardian.cancel()
        state = .connected
        log("OBS connected")
        Task {
            recording = await request("GetRecordStatus").data["outputActive"].bool ?? false
            streaming = await request("GetStreamStatus").data["outputActive"].bool ?? false
        }
        while true {
            let m = try await Self.receive(c), d = m["d"]
            switch m["op"].int {
            case 5:
                if d["eventType"].string == "RecordStateChanged" { recording = d["eventData"]["outputActive"].bool ?? recording }
                if d["eventType"].string == "StreamStateChanged" { streaming = d["eventData"]["outputActive"].bool ?? streaming }
            case 7: if let w = waiting[d["requestId"].string ?? ""] { w.result = d; w.poke() }
            default: break
            }
        }
    }

    private static func receive(_ c: NWConnection) async throws -> JSON {
        try await withCheckedThrowingContinuation { k in
            c.receiveMessage { data, context, _, error in
                if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata, meta.opcode == .close {
                    let wrong = if case .privateCode(let n) = meta.closeCode { n == 4009 } else { false }
                    return k.resume(throwing: ProtocolError("OBS", wrong ? "OBS refused the password" : "OBS closed the connection"))
                }
                if let j = data.flatMap(JSON.parse) { k.resume(returning: j) } else { k.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
            }
        }
    }

    private static func send(_ c: NWConnection, _ j: JSON) async throws {
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: j.data(), contentContext: context, completion: .contentProcessed { if let e = $0 { k.resume(throwing: e) } else { k.resume() } })
        }
    }

    @discardableResult public func request(_ type: String, _ data: JSON = [:]) async -> Outcome {
        guard let c = socket, state == .connected else { return Outcome(false, "OFFLINE", "OBS is not connected") }
        let id = UUID().uuidString, w = Waiter()
        waiting[id] = w
        defer { waiting[id] = nil }
        do { try await Self.send(c, ["op": 6, "d": ["requestType": JSON(type), "requestId": JSON(id), "requestData": data]]) } catch { return Outcome(false, "OFFLINE", "The connection to OBS dropped") }
        guard await w.wait(ms: 8000, until: { w.result != nil }), let r = w.result else { return Outcome(false, "NO_ANSWER", "OBS did not answer") }
        let s = r["requestStatus"]
        return Outcome(s["result"].bool == true, s["code"].int.map { "\($0)" }, s["comment"].string, data: r["responseData"])
    }

    /// Starts or stops the OBS recording. Being in that state already counts as success.
    public func record(_ on: Bool) async -> Outcome { recording == on && state == .connected ? Outcome(true) : await request(on ? "StartRecord" : "StopRecord") }
    public func stream(_ on: Bool) async -> Outcome { streaming == on && state == .connected ? Outcome(true) : await request(on ? "StartStream" : "StopStream") }

    /// One OBS scene per camera, each with that camera's picture. Scenes that exist already are left as they are.
    public func addScenes(_ cameras: [(name: String, url: String)]) async -> String {
        var lines: [String] = []
        let canvas = await request("GetVideoSettings").data, width = JSON(canvas["baseWidth"].int ?? 1920), height = JSON(canvas["baseHeight"].int ?? 1080)
        for c in cameras {
            let scene = "DenCam \(c.name)", made = await request("CreateScene", ["sceneName": JSON(scene)])
            if !made.ok { lines.append("\(c.name): " + (made.code == "601" ? "scene is already there" : made.message ?? "OBS refused")); continue }
            let input = await request("CreateInput", ["sceneName": JSON(scene), "inputName": JSON("DenCam picture \(c.name)"), "inputKind": "browser_source",
                                                      "inputSettings": ["url": JSON(c.url), "width": width, "height": height, "shutdown": true]])
            if !input.ok { await request("RemoveScene", ["sceneName": JSON(scene)]) } // so that a second try is not taken for done
            lines.append("\(c.name): " + (input.ok ? "scene added" : input.message ?? "OBS refused the source"))
        }
        return lines.isEmpty ? "No cameras are paired." : lines.joined(separator: "\n")
    }
}

/// Serves the live pictures to OBS on this computer only. The address holds a random key; nothing is reachable from the network.
@MainActor public final class PictureFeed {
    private let studio: Studio
    private var listener: NWListener?
    public private(set) var port: UInt16 = 0
    public init(studio: Studio) { self.studio = studio }

    public func url(_ c: Camera) -> String { "http://127.0.0.1:\(port)/\(studio.settings.feedToken)/\(c.deviceId)/" }

    public func start() {
        guard listener == nil else { return }
        if studio.settings.feedToken.count != 32 { studio.settings.feedToken = (0..<16).map { _ in UInt8.random(in: 0...255) }.hex }
        listen(studio.settings.feedPort)
    }
    public func stop() { listener?.cancel(); listener = nil; port = 0 }

    private func listen(_ wanted: UInt16) {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: wanted) ?? .any)
        p.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: p) else { return studio.log("The picture feed could not start") }
        listener = l
        l.stateUpdateHandler = { s in Task { @MainActor [weak self] in
            guard let self, self.listener === l else { return }
            switch s {
            case .ready: self.port = l.port?.rawValue ?? 0; self.studio.log("Picture feed for OBS is on")
            case .failed, .waiting:
                l.cancel()
                self.listener = nil
                if wanted != 0 { self.studio.log("The picture feed port is in use; choosing another"); self.listen(0) } else { self.studio.log("The picture feed could not start") }
            default: break
            }
        } }
        l.newConnectionHandler = { c in Task { @MainActor [weak self] in c.start(queue: .main); await self?.serve(c); c.cancel() } }
        l.start(queue: .main)
    }

    private func serve(_ c: NWConnection) async {
        var buffer = Data()
        while true {
            while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
                guard buffer.count < 16_384 else { return }
                let more: Data? = await withCheckedContinuation { k in c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { d, _, _, _ in k.resume(returning: d) } }
                guard let more, !more.isEmpty else { return }
                buffer.append(more)
            }
            let end = buffer.range(of: Data("\r\n\r\n".utf8))!
            let line = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).split(separator: "\r\n").first?.split(separator: " ") ?? []
            buffer = Data(buffer[end.upperBound...])
            guard line.count == 3, line[0] == "GET" else { return }
            let answer = await respond(String(line[1]))
            let sent: Bool = await withCheckedContinuation { k in c.send(content: answer, completion: .contentProcessed { k.resume(returning: $0 == nil) }) }
            guard sent else { return }
        }
    }

    private static func http(_ status: String, _ type: String = "text/plain", _ extra: String = "", _ body: Data = Data()) -> Data {
        Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n\(extra)\r\n".utf8) + body
    }

    private func respond(_ target: String) async -> Data {
        let parts = target.split(separator: "?", maxSplits: 1), path = parts[0].split(separator: "/")
        guard path.count >= 2, String(path[0]) == studio.settings.feedToken, let camera = studio.camera(String(path[1])) else { return Self.http("404 Not Found") }
        guard path.count == 3 else { return Self.http("200 OK", "text/html; charset=utf-8", "", Data(Self.page.utf8)) }
        guard path[2] == "frame" else { return Self.http("404 Not Found") }
        let after = parts.count == 2 ? parts[1].split(separator: "=").last.flatMap { Int($0) } ?? 0 : 0
        studio.streamed(camera)
        // Waits for the next picture, up to a second. An old picture is never presented as live.
        for _ in 0..<100 {
            if camera.previewCount != after, let jpeg = camera.preview, Clock.now - camera.previewAt < 3000 { return Self.http("200 OK", "image/jpeg", "X-Seq: \(camera.previewCount)\r\nX-Rotation: \(camera.previewRotation)\r\n", jpeg) }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return Self.http(Clock.now - camera.previewAt < 3000 ? "204 No Content" : "503 Service Unavailable")
    }

    /// Draws each picture upright. Without a fresh one the source turns transparent instead of freezing.
    static let page = """
    <!doctype html><meta charset="utf-8"><title>DenCam</title>
    <style>html,body{margin:0;height:100%;background:transparent;overflow:hidden}canvas{width:100%;height:100%;object-fit:contain;display:block}</style>
    <canvas></canvas><script>
    const c=document.querySelector('canvas'),g=c.getContext('2d'),base=location.pathname.replace(/\\/?$/,'/');let seq=0;
    const wait=ms=>new Promise(r=>setTimeout(r,ms));
    (async()=>{for(;;){try{
      const r=await fetch(base+'frame?after='+seq);
      if(r.status===200){seq=+r.headers.get('X-Seq');const a=+r.headers.get('X-Rotation'),i=await createImageBitmap(await r.blob()),t=a%180!==0;
        const w=t?i.height:i.width,h=t?i.width:i.height;if(c.width!==w||c.height!==h){c.width=w;c.height=h}
        g.setTransform(1,0,0,1,w/2,h/2);g.rotate(a*Math.PI/180);g.drawImage(i,-i.width/2,-i.height/2);i.close()}
      else if(r.status!==204){g.setTransform(1,0,0,1,0,0);g.clearRect(0,0,c.width,c.height);await wait(500)}
    }catch(e){g.setTransform(1,0,0,1,0,0);g.clearRect(0,0,c.width,c.height);await wait(1000)}}})();
    </script>
    """
}
#endif
