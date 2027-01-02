import DenCamCore
import Foundation

/// One evening: several sets with breaks between them, and one folder with the finished files of all of them.
public struct EventRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String, name: String, folder: String, started: Date
    /// Nil while it goes on, also during a break.
    public var closed: Date?
    /// One recording in Audacity for all sets, when it runs through the breaks.
    public var take: AudacityLink.Take?
    /// What the last edit files contained, where they are, and what was said about them.
    public var edited: String?, editFolder: String?, note: String?
    public var told = false
}

/// A file in the folder of the event, ready to be imported. All files of a set begin at the same instant.
public struct MadeFile: Codable, Sendable, Equatable {
    public var deviceId: String?, name: String, file: String, lengthMs: Double
    public var width = 0, height = 0, fps = 0, range: String?, audio = true, clips: [String] = []
    init(deviceId: String? = nil, name: String, file: String, lengthMs: Double, width: Int = 0, height: Int = 0, fps: Int = 0, range: String? = nil, audio: Bool = true, clips: [String] = []) {
        (self.deviceId, self.name, self.file, self.lengthMs, self.width, self.height, self.fps, self.range, self.audio, self.clips) = (deviceId, name, file, lengthMs, width, height, fps, range, audio, clips)
    }
}

/// A recording of the clean sound that belongs to a set, and where the set begins in it.
public struct SetSound: Codable, Sendable, Equatable {
    /// In Audacity, until it was fetched from there: first the running recording, then its clip.
    public var take: AudacityLink.Take?, clip: AudacityLink.Clip?
    /// The untouched recording, seen from the DenCam folder.
    public var path: String?
    public var startMs: Double?, drift: Double?
    /// True when the phones heard the same sound, false when only the clocks say where it belongs.
    public var heard: Bool?
    public var made: MadeFile?
    public var note: String?
    func same(_ o: SetSound) -> Bool { take == o.take && clip == o.clip && path == o.path }
}

public enum FileNames {
    /// Keeps letters of every language and removes only what a file system, or another computer's, does not take.
    public static func clean(_ s: String, _ fallback: String = "Untitled") -> String {
        let bad: Set<Unicode.Scalar> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        var kept = String.UnicodeScalarView()
        for u in s.unicodeScalars { kept.append(bad.contains(u) || u.value < 32 || u.value == 127 ? " " : u) }
        var out = String(kept).split(separator: " ").joined(separator: " ")
        while out.utf8.count > 100 { out.removeLast() }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        let reserved = out.split(separator: ".").first.map { ["CON", "PRN", "AUX", "NUL"].contains($0.uppercased()) || $0.uppercased().wholeMatch(of: #/(COM|LPT)[0-9]/#) != nil } ?? false
        return out.isEmpty ? fallback : reserved ? "_" + out : out
    }

    static func date(_ d: Date, _ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f.string(from: d)
    }

    public static let standard = "{set} - {camera}"
    public static let tokens = "{event} {set} {camera} {date} {time}"

    /// The name of a finished file without its ending. A pattern that could not tell two cameras or two sets apart is completed.
    public static func file(_ pattern: String, event: String, set: String, camera: String, at: Date) -> String {
        var p = pattern.trimmingCharacters(in: .whitespaces)
        if !p.contains("{set}") { p = p.isEmpty ? "{set}" : p + " - {set}" }
        if !p.contains("{camera}") { p += " - {camera}" }
        for (k, v) in [("{event}", event), ("{set}", set), ("{camera}", camera), ("{date}", date(at, "yyyy-MM-dd")), ("{time}", date(at, "HH.mm"))] { p = p.replacingOccurrences(of: k, with: v) }
        return clean(p)
    }

    /// "Decks.mp4", "Decks (2).mp4" and so on; the first that is not there yet.
    public static func free(_ name: String, _ ext: String, taken: (String) -> Bool) -> String {
        for n in 1... { let f = n == 1 ? name + ext : "\(name) (\(n))\(ext)"; if !taken(f) { return f } }
        return name + ext
    }
}

/// One set as it was recorded. More than one recording belongs to it when a camera had to start again.
public struct SetGroup: Sendable, Identifiable {
    public var event: EventRecord, number: Int, sessions: [SessionRecord]
    public var id: String { "\(event.id)/\(number)" }
    public var first: SessionRecord { sessions[0] }
    public var active: Bool { sessions.contains(where: \.active) }
    /// Everyone who took part, once.
    public var cameras: [SessionCamera] {
        var seen: Set<String> = []
        return sessions.flatMap(\.cameras).filter { ($0.started || !$0.clips.isEmpty) && seen.insert($0.deviceId).inserted }
    }
    public func entries(_ deviceId: String) -> [(SessionRecord, SessionCamera)] { sessions.flatMap { s in s.cameras.filter { $0.deviceId == deviceId && ($0.started || !$0.clips.isEmpty) }.map { (s, $0) } } }
}

extension Studio {
    public var eventList: [EventRecord] { events.values.sorted { $0.started > $1.started } }
    /// The evening that goes on: recording, or in a break.
    public var openEvent: EventRecord? { events.values.filter { $0.closed == nil && !sets($0).isEmpty }.max { $0.started < $1.started } }
    public var paused: EventRecord? { activeSession == nil ? openEvent : nil }

    /// The sets of an event in order. Attempts in which no camera recorded are left out.
    public func sets(_ e: EventRecord) -> [SetGroup] {
        let mine = sessions.values.filter { $0.event == e.id && ($0.active || $0.cameras.contains { $0.started || !$0.clips.isEmpty }) }
        return Dictionary(grouping: mine) { $0.set ?? 1 }.map { SetGroup(event: e, number: $0.key, sessions: $0.value.sorted { ($0.started, $0.id) < ($1.started, $1.id) }) }.sorted { $0.number < $1.number }
    }
    public func group(_ s: SessionRecord) -> SetGroup? { s.event.flatMap { events[$0] }.flatMap { e in sets(e).first { $0.number == s.set ?? 1 } } }

    /// "Set 2", or "Set 2 Anna" when it was given a name.
    public func title(_ g: SetGroup) -> String { title(g.number, g.sessions.lazy.compactMap(\.title).first) }
    func title(_ n: Int, _ extra: String?) -> String {
        "\(setWord) \(n)" + (extra.map { " " + $0 } ?? "")
    }
    public var setWord: String { let w = settings.setWord.trimmingCharacters(in: .whitespaces); return w.isEmpty ? "Set" : w }
    public func nextSet(_ e: EventRecord) -> Int { (sets(e).last?.number ?? 0) + 1 }

    func beginEvent(_ name: String) -> EventRecord {
        let now = Date(), clean = name.isEmpty ? "Session" : name
        let e = EventRecord(id: UUID().uuidString.lowercased(), name: clean, folder: folderName(clean, now), started: now)
        events[e.id] = e
        save(e, "events/\(e.id).json")
        return e
    }
    private func folderName(_ name: String, _ at: Date) -> String {
        let taken = Set(events.values.map { $0.folder.lowercased() })
        return FileNames.free(FileNames.date(at, "yyyy-MM-dd HH.mm ") + FileNames.clean(name, "Session"), "") { taken.contains($0.lowercased()) }
    }

    public func update(event id: String, _ change: (inout EventRecord) -> Void) {
        guard var e = events[id] else { return }
        change(&e)
        guard e != events[id] else { return }
        events[id] = e
        save(e, "events/\(id).json")
    }

    /// Ends the evening. Nothing that is recorded changes; the files for editing are made once all footage is here.
    public func finishEvent() {
        guard let e = openEvent else { return }
        update(event: e.id) { $0.closed = Date() }
        log("\"\(e.name)\" finished with \(sets(e).count) sets")
        if activeSession == nil { soundEnd(nil) }
    }

    /// Goes on with an evening that was finished too early. The next recording becomes its next set.
    public func reopen(_ e: EventRecord) {
        guard openEvent == nil else { return }
        update(event: e.id) { ($0.closed, $0.told) = (nil, false) }
    }

    /// An evening nobody finished ends by itself, six hours after its last set.
    func closeForgotten() {
        guard let e = paused, let last = sets(e).flatMap(\.sessions).compactMap(\.stopped).max(), Date().timeIntervalSince(last) > 21_600 else { return }
        finishEvent()
    }

    /// An older recording, or one found on a phone, becomes an evening of its own, so that its files can be made like all others.
    public func adopt(_ sid: String) {
        guard let s = sessions[sid], s.event == nil, !s.active else { return }
        let e = EventRecord(id: s.id, name: s.name, folder: s.folder, started: s.started, closed: s.stopped ?? s.started, told: true)
        events[e.id] = e
        save(e, "events/\(e.id).json")
        update(sid) { r in
            (r.event, r.set) = (e.id, 1)
            if r.sounds == nil, let m = r.masterAudio { r.sounds = [SetSound(path: "\(r.folder)/audio/\(m)")] }
        }
    }

    // MARK: Waking the phones

    /// Turns the camera on, on every connected phone that shows DenCam and has it off. Returns when they are ready, or after ten seconds.
    public func wake(_ group: [Camera]) async {
        let off = group.filter { $0.link() == .online && !$0.armed && !$0.busy && $0.state != nil }
        guard !off.isEmpty else { return }
        let answers = await each(off) { await self.command($0, "ARM") }
        for (c, o) in answers { log("Turn on \(c.name): \(o.ok ? "done" : o.message ?? o.code ?? "no answer")") }
        let on = answers.filter { $0.1.ok }.map(\.0), end = Clock.now + 10_000
        while Clock.now < end, on.contains(where: { $0.connected && ![.ready, .preflightBlocked, .error].contains($0.recState) }) { try? await Task.sleep(for: .milliseconds(100)) }
    }
}
