import DenCamCore
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Remote control of Audacity 3 through its own module "mod-script-pipe". Audacity 4 has no such module.
/// Every call has a time limit: an open window in Audacity keeps it from answering, and no camera ever waits for it.
public final class AudacityLink: @unchecked Sendable {
    public struct Clip: Codable, Sendable, Equatable {
        public var track: Int, start: Double, end: Double
        func same(_ o: Clip) -> Bool { track == o.track && abs(start - o.start) < 0.01 }
    }
    /// A recording in Audacity: what was in the project before it, and the Studio time of its first sample.
    public struct Take: Codable, Sendable, Equatable { public var before: [Clip], clock: Double }

    public static let closed = ProtocolError("AUDACITY_CLOSED", "Audacity is not open, or its remote control is off")
    public static let silent = ProtocolError("AUDACITY_BUSY", "Audacity does not answer. Look for an open window in Audacity and close it")

    private let base: String
    private let queue = DispatchQueue(label: "dencam.audacity")
    private var write: Int32 = -1, read: Int32 = -1, buffer = Data(), marked = false

    public init(base: String? = nil) { self.base = base ?? "/tmp/audacity_script_pipe" }
    deinit { drop() }

    private func drop() {
        if write >= 0 { close(write) }
        if read >= 0 { close(read) }
        (write, read, marked) = (-1, -1, false)
        buffer = Data()
    }

    /// True while Audacity listens. Sends nothing. The connection stays open: Audacity handles one that only looks in and leaves badly.
    public func present() async -> Bool {
        await withCheckedContinuation { c in
            queue.async { [self] in
                if write >= 0 {
                    var p = pollfd(fd: write, events: 0, revents: 0)
                    if poll(&p, 1, 0) > 0, p.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { drop() }
                }
                if write < 0 { do { try connect() } catch { drop() } }
                c.resume(returning: write >= 0)
            }
        }
    }

    public func send(_ line: String, timeout: Double = 3) async throws -> String {
        try await withCheckedThrowingContinuation { c in queue.async { [self] in c.resume(with: Swift.Result { try exchange(line, timeout) }) } }
    }

    private func exchange(_ line: String, _ timeout: Double) throws -> String {
        guard line.utf8.count < 1000, !line.contains("\n") else { throw ProtocolError("AUDACITY", "The command is too long") }
        let end = Date() + timeout
        do {
            if write < 0 { try connect() }
            if !marked {
                // An answer to an earlier question may still be on its way; everything before this mark is old. Audacity repeats
                // the name of a command it does not know, and does nothing else: a recording goes on.
                let mark = "dencam-\(UUID().uuidString.prefix(8))"
                try put(mark + ":\n")
                while !(try reply(end)).contains(mark) {}
                marked = true
            }
            try put(line + "\n")
            let r = try reply(end)
            guard r.contains("BatchCommand finished: OK") else { throw ProtocolError("AUDACITY", "Audacity refused: \(line.prefix(40))") }
            return r
        } catch let e as ProtocolError where e.code == "AUDACITY" { throw e } catch let e as ProtocolError where e.code == "AUDACITY_BUSY" { marked = false; throw e } catch { drop(); throw error }
    }

    private func connect() throws {
        read = open("\(base).from.\(getuid())", O_RDONLY | O_NONBLOCK)
        write = open("\(base).to.\(getuid())", O_WRONLY | O_NONBLOCK)
        guard read >= 0, write >= 0 else { throw Self.closed }
        #if canImport(Darwin)
        _ = fcntl(write, F_SETNOSIGPIPE, 1)
        #else
        signal(SIGPIPE, SIG_IGN)
        #endif
    }

    private func put(_ s: String) throws {
        let bytes = Array(s.utf8)
        #if canImport(Darwin)
        let n = Darwin.write(write, bytes, bytes.count)
        #else
        let n = Glibc.write(write, bytes, bytes.count)
        #endif
        guard n == bytes.count else { throw errno == EAGAIN ? Self.silent : Self.closed }
    }

    /// One answer: everything up to the line "BatchCommand finished" and the empty line behind it.
    private func reply(_ end: Date) throws -> String {
        while true {
            if let r = buffer.range(of: Data("BatchCommand finished: ".utf8)), let stop = buffer.range(of: Data("\n\n".utf8), in: r.upperBound..<buffer.endIndex) {
                defer { buffer = Data(buffer[stop.upperBound...]) }
                return String(decoding: buffer[..<stop.lowerBound], as: UTF8.self)
            }
            let left = end.timeIntervalSinceNow
            guard left > 0 else { throw Self.silent }
            var p = pollfd(fd: read, events: Int16(POLLIN), revents: 0), chunk = [UInt8](repeating: 0, count: 65_536)
            let ready = poll(&p, 1, Int32(min(200, left * 1000 + 1)))
            guard ready > 0 else { continue }
            #if canImport(Darwin)
            let n = Darwin.read(read, &chunk, chunk.count)
            #else
            let n = Glibc.read(read, &chunk, chunk.count)
            #endif
            if n > 0 { buffer.append(contentsOf: chunk[..<n]) } else if n == 0 { throw Self.closed } else if errno != EAGAIN { throw Self.closed }
        }
    }

    // MARK: What Studio needs

    static func list(_ reply: String) -> [JSON] {
        guard let a = reply.firstIndex(of: "["), let b = reply.lastIndex(of: "]"), a < b else { return [] }
        return JSON.parse(Data(reply[a...b].utf8))?.array ?? []
    }

    public func clips() async throws -> [Clip] {
        Self.list(try await send("GetInfo: Type=Clips")).compactMap { j in j["track"].int.flatMap { t in j["start"].double.flatMap { s in j["end"].double.map { Clip(track: Int(t), start: s, end: $0) } } } }
    }

    // Measured on Audacity 3.7.9: nearly every question, also a harmless one such as GetInfo, ends a running recording.
    // Only these do not: a name it does not know, SelectNone, and Record1stChoice, which starts a recording when there is none and is ignored otherwise.

    /// Starts a new clip behind what is already in the project.
    public func begin() async throws -> Take {
        let before = try await clips()
        _ = try await send("SelectNone:")
        let asked = Double(Clock.now)
        _ = try await send("Record1stChoice:", timeout: 6)
        let clock = (asked + Double(Clock.now)) / 2
        // A missing recording device makes Audacity open a window, and then it does not answer this.
        _ = try await send("SelectNone:")
        return Take(before: before, clock: clock)
    }

    /// Makes sure that it records. Does nothing when it does.
    public func keepGoing() async throws {
        _ = try await send("Record1stChoice:", timeout: 6)
        _ = try await send("SelectNone:")
    }

    public func stop() async throws { _ = try await send("Stop:", timeout: 6) }

    /// What was recorded since the take began. More than one clip when Audacity had to be started again. Ends a running recording.
    public func recorded(_ t: Take) async throws -> [Clip] { try await clips().filter { c in !t.before.contains { $0.same(c) } && c.end - c.start > 0.5 }.sorted { ($0.track, $0.start) < ($1.track, $1.start) } }

    /// The clip as it is in the open project, or nil when that is another project or the clip was changed there.
    public func find(_ c: Clip) async throws -> Clip? { try await clips().first { $0.same(c) && abs($0.end - c.end) < 0.05 } }

    /// Writes a clip as a 24-bit WAV file.
    /// Audacity 3.7 on a Mac writes AIFF with 16 bits whatever ending was asked for, because its first format is always taken. Asked for AIFF, it gets everything right.
    #if os(macOS)
    static let fileType = "aiff"
    #else
    static let fileType = "wav"
    #endif

    public func export(_ c: Clip, to url: URL) async throws {
        let track = Self.list(try await send("GetInfo: Type=Tracks")).filter { $0["kind"].string == "wave" }
        let channels = min(2, max(1, track.indices.contains(c.track) ? track[c.track]["channels"].int ?? 2 : 2)), key = "/FileFormats/ExportFormat_SF1_Type/" + (url.pathExtension == "aiff" ? "AIFF_20000" : "WAV_10000")
        func number(_ v: Double) -> String { String(format: "%.6f", v) }
        // Audacity exports with the depth used last, 16 bits at first. 3 means 24 bits. The setting is put back afterwards.
        let old = (try? await send("GetPreference: Name=\"\(key)\""))?.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.first ?? 2
        _ = try? await send("SetPreference: Name=\"\(key)\" Value=\"3\" Reload=0")
        _ = try await send("Select: Start=\(number(c.start)) End=\(number(c.end)) Track=\(c.track) TrackCount=1 RelativeTo=ProjectStart")
        do {
            _ = try await send("Export2: Filename=\"\(url.path)\" NumChannels=\(channels)", timeout: 60 + (c.end - c.start) / 5)
        } catch {
            _ = try? await send("SetPreference: Name=\"\(key)\" Value=\"\(old)\" Reload=0")
            // A notice that is open in Audacity, such as the one at its first start, makes this fail while everything else works.
            if (error as? ProtocolError)?.code == "AUDACITY" { throw ProtocolError("AUDACITY", "Audacity could not save the sound. Close any window that is open in Audacity") }
            throw error
        }
        _ = try? await send("SetPreference: Name=\"\(key)\" Value=\"\(old)\" Reload=0")
        _ = try? await send("SelectNone:")
        guard Storage.size(url) > Int64((c.end - c.start) * 8000) else { throw ProtocolError("AUDACITY", "Audacity exported an empty file") }
    }
}
