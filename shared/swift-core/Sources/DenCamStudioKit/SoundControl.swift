import DenCamCore
import Foundation

/// What Audacity does for the running set.
public enum SoundState: Sendable, Equatable {
    case off, starting, recording
    case problem(String)
}

/// Starts and stops Audacity together with the cameras. The cameras never wait for it, and whatever goes wrong here is an alert, not a stop.
extension Studio {
    /// What Studio started it also ends, even if another source was chosen in between.
    private var mine: Bool { settings.soundSource == "audacity" || soundOurs }

    /// Changes one recording of a set. Found by what it is, not by its place: the list can change while Audacity or the drive is busy.
    func changeSound(_ sid: String, _ p: SetSound, _ change: (inout SetSound) -> Void) {
        update(sid) { r in if let i = r.sounds?.firstIndex(where: { $0.same(p) }) { change(&r.sounds![i]) } }
    }

    private func inTurn(_ work: @escaping @MainActor () async -> Void) {
        let before = soundWork
        soundWork = Task { await before?.value; await work() }
    }

    func soundStart(_ sid: String) {
        guard mine else { sound = .off; return }
        // One recording for the whole evening simply goes on.
        if settings.soundThroughBreaks, let e = sessions[sid]?.event.flatMap({ events[$0] }), let t = e.take, sound == .recording {
            update(sid) { $0.sounds = ($0.sounds ?? []) + [SetSound(take: t)] }
            return
        }
        sound = .starting
        inTurn { await self.soundBegin(sid) }
    }

    private func soundBegin(_ sid: String) async {
        guard mine, activeSession != nil || settings.soundThroughBreaks && openEvent != nil else { return }
        let was = sound
        do {
            if let t = sessions[sid].flatMap(lastTake) ?? (settings.soundThroughBreaks ? sessions[sid]?.event.flatMap { events[$0]?.take } : nil) {
                // It had been started before, and then did not answer.
                try await audacity.keepGoing()
                sound = .recording
                soundOurs = true
                soundCheckedAt = Clock.now
                if was != .recording { log("Audacity answers again") }
                if sessions[sid].flatMap(lastTake) == nil { update(sid) { $0.sounds = ($0.sounds ?? []) + [SetSound(take: t)] } }
                return
            }
            let t = try await audacity.begin()
            sound = .recording
            soundOurs = true
            soundCheckedAt = Clock.now
            log("Audacity records")
            update(sid) { $0.sounds = ($0.sounds ?? []) + [SetSound(take: t)] }
            if settings.soundThroughBreaks, let e = sessions[sid]?.event { update(event: e) { $0.take = t } }
        } catch {
            let why = (error as? ProtocolError)?.message ?? error.localizedDescription
            if sound != .problem(why) { log("Audacity did not start: \(why)") }
            sound = .problem(why)
            soundCheckedAt = Clock.now
        }
    }

    /// Called when a set has ended (`sid`) or the evening has.
    func soundEnd(_ sid: String?) {
        guard sound != .off else { return }
        let event = sid.flatMap { sessions[$0]?.event }.flatMap { events[$0] }
        if settings.soundThroughBreaks, let event, event.closed == nil { return }
        inTurn { await self.soundHalt() }
    }

    /// Runs in turn, so a set that begins right after a break starts Audacity again only when this is done.
    private func soundHalt() async {
        defer { if sound != .starting { sound = .off } }
        guard soundOurs else { return }
        soundOurs = false
        do {
            try await audacity.stop()
            log("Audacity stopped")
            for s in sessions.values { await resolve(s.id) }
        } catch { log("Audacity did not stop: \((error as? ProtocolError)?.message ?? error.localizedDescription). It is asked again before its recording is fetched.") }
    }

    /// Turns the finished recording of a set into the clips it consists of.
    private func resolve(_ sid: String) async {
        for p in sessions[sid]?.sounds ?? [] {
            guard let t = p.take, p.clip == nil, p.path == nil, let clips = try? await audacity.recorded(t) else { continue }
            guard !clips.isEmpty else { changeSound(sid, p) { $0.note = "Audacity recorded nothing during this set, or another project is open there." }; continue }
            update(sid) { r in
                guard let i = r.sounds?.firstIndex(where: { $0.same(p) }) else { return }
                r.sounds![i].clip = clips[0]
                r.sounds![i].note = nil
                // Later clips exist only when Audacity was stopped in between. Nobody knows when exactly they began, so they are found by ear.
                r.sounds! += clips.dropFirst().map { SetSound(clip: $0) }
            }
            return await resolve(sid)
        }
    }

    /// Studio was closed or crashed while Audacity recorded. Takes it over again; the next look decides whether it still runs.
    func resumeSound() {
        guard mine, let t = activeSession.flatMap(lastTake) ?? (settings.soundThroughBreaks ? openEvent?.take : nil) else { return }
        (sound, soundOurs) = (.recording, true)
        log("Audacity goes on since \(Int((Double(Clock.now) - t.clock) / 60000)) min")
    }
    private func lastTake(_ s: SessionRecord) -> AudacityLink.Take? { (group(s)?.sessions ?? [s]).flatMap { $0.sounds ?? [] }.compactMap(\.take).last }

    /// Every ten seconds Audacity is told to record. It ignores that while it does, and starts again if somebody or something stopped it.
    func watchSound(_ now: Int64) {
        guard mine, sound != .off, sound != .starting, now - soundCheckedAt > 10_000 else { return }
        guard let s = activeSession ?? (settings.soundThroughBreaks ? openEvent.flatMap { sets($0).last?.sessions.last } : nil) else { sound = .off; return }
        soundCheckedAt = now
        inTurn {
            guard self.sound != .off, self.sound != .starting, self.activeSession != nil || self.settings.soundThroughBreaks && self.openEvent != nil else { return }
            await self.soundBegin(s.id)
        }
    }

    /// For the line under the buttons. Nil when no clean sound is wanted from Audacity.
    public var soundText: (text: String, good: Bool)? {
        guard mine else { return nil }
        switch sound {
        case .recording: return ("Audacity records", true)
        case .starting: return ("Starting Audacity", true)
        case .problem(let why): return (why, false)
        case .off: return nil
        }
    }

    func soundConditions() -> [Condition] {
        guard mine, case .problem(let why) = sound, activeSession != nil else { return [] }
        return [Condition("audacity", "Clean sound", .critical, "\(why). The cameras go on and record their own sound. Studio keeps trying.")]
    }

    /// For the button in Settings and the check before a show: can Audacity be used right now?
    public func testSound() async -> (ok: Bool, text: String) {
        guard await audacity.present() else { return (false, "Audacity is not open, or its remote control is off. Open Audacity 3, go to Preferences > Modules, set mod-script-pipe to Enabled, and restart Audacity. Audacity 4 cannot be controlled; use a folder instead.") }
        guard !recordingNow, sound == .off else { return (true, "Audacity is in use for this recording.") }
        let file = URL(fileURLWithPath: Self.exchange).appendingPathComponent("dencam-test-\(UUID().uuidString.prefix(8)).\(AudacityLink.fileType)")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            let t = try await audacity.begin()
            try await Task.sleep(for: .milliseconds(1600))
            try await audacity.stop()
            guard let c = try await audacity.recorded(t).first else { return (false, "Audacity answers but records nothing. Choose the right recording device in Audacity.") }
            try await audacity.export(c, to: file)
            _ = try? await audacity.send("Undo:") // the test leaves nothing behind in the project
            var peak: Float = 0
            try await reader?.read(file, monoRate: nil) { s, _, _, _ in for v in s { peak = max(peak, abs(v)) }; return true }
            guard peak > 0.001 else { return (false, "Audacity records, but hears nothing. Play some music and check its recording device and level.") }
            return (true, "Audacity records and hears sound, \(Int((20 * log10(peak)).rounded())) dB at the loudest." + (peak > 0.99 ? " That is too loud; turn the level down." : ""))
        } catch { return (false, ((error as? ProtocolError)?.message ?? error.localizedDescription) + ".") }
    }

    // MARK: Fetching

    /// Brings what Audacity recorded for these sets onto the drive. False when there is nothing to do or it has to wait.
    func fetchSound(_ g: SetGroup) async -> Bool {
        for s in g.sessions {
            for part in s.sounds ?? [] where part.path == nil {
                guard part.take != nil || part.clip != nil, sound == .off, Clock.now - soundTriedAt > 15_000 || soundTriedAt == 0 else { continue }
                if settings.soundThroughBreaks, g.event.closed == nil, g.event.take == part.take { continue } // it still runs, on purpose
                if let clip = part.clip, let known = sets(g.event).flatMap(\.sessions).flatMap({ $0.sounds ?? [] }).first(where: { $0.path != nil && $0.clip == clip }) { // another set of the evening brought it already
                    changeSound(s.id, part) { $0.path = known.path }
                    return true
                }
                func note(_ t: String) { if sessions[s.id]?.sounds?.first(where: { $0.same(part) })?.note != t { changeSound(s.id, part) { $0.note = t }; log(t) } }
                do {
                    guard await audacity.present() else { soundTriedAt = Clock.now; note("The clean sound is still in Audacity. Open Audacity with the same project, and Studio fetches it."); continue }
                    guard let c = part.clip else {
                        soundTriedAt = Clock.now
                        try await audacity.stop() // it had not answered when the set ended
                        await resolve(s.id)
                        return sessions[s.id]?.sounds?.contains { $0.take == part.take && $0.clip != nil } ?? false
                    }
                    guard let a = try await audacity.find(c) else { soundTriedAt = Clock.now; note("The project that is open in Audacity does not contain the recording of this set. Open that project, or add the recording as a file."); continue }
                    making = "Fetching the sound from Audacity"
                    defer { making = nil }
                    let temp = URL(fileURLWithPath: Self.exchange, isDirectory: true).appendingPathComponent("dencam-" + UUID().uuidString.prefix(12).lowercased(), isDirectory: true)
                    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    defer { try? FileManager.default.removeItem(at: temp) }
                    let file = temp.appendingPathComponent("audacity.\(AudacityLink.fileType)")
                    try await audacity.export(a, to: file)
                    let shared = sets(g.event).flatMap(\.sessions).count { $0.sounds?.contains { $0.clip == c } ?? false } > 1, path = try await bring(file, g.event, shared ? g.event.name : title(g))
                    changeSound(s.id, part) { ($0.path, $0.note) = (path, nil) }
                    log("Fetched the sound of \(title(g)) from Audacity")
                    return true
                } catch {
                    soundTriedAt = Clock.now
                    note("The sound could not be fetched from Audacity yet. \((error as? ProtocolError)?.message ?? error.localizedDescription).")
                }
            }
        }
        return false
    }

    /// A place Audacity and the sandboxed Studio can both use without macOS asking about it.
    static var exchange: String {
        #if os(macOS)
        "/private/tmp"
        #else
        NSTemporaryDirectory()
        #endif
    }

    /// Copies a recording into the evening's folder, next to the other originals. Returns its place, seen from the DenCam folder.
    func bring(_ source: URL, _ e: EventRecord, _ name: String) async throws -> String {
        let destination = destination, folder = "\(e.folder)/Original files/Sound", ext = "." + source.pathExtension.lowercased(), base = FileNames.clean(name, "Sound")
        return try await background {
            let size = Storage.size(source)
            guard destination.check(needed: size).status == .ready else { throw ProtocolError("DESTINATION", "There is not enough room on the drive, or it is not connected") }
            let dir = try destination.resolve(folder)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let hash = try Storage.hash(source)
            let file = FileNames.free(base, ext) { f in
                let u = dir.appendingPathComponent(f)
                return Storage.exists(u) && !(Storage.size(u) == size && (try? Storage.hash(u)) == hash) // the same recording is not stored twice
            }
            let target = dir.appendingPathComponent(file)
            if !Storage.exists(target) {
                let temp = target.appendingPathExtension("part")
                try? FileManager.default.removeItem(at: temp)
                try FileManager.default.copyItem(at: source, to: temp)
                guard try Storage.hash(temp) == hash else { try? FileManager.default.removeItem(at: temp); throw ProtocolError("FILE_HASH", "The copy of the sound was damaged") }
                try FileManager.default.moveItem(at: temp, to: target)
            }
            return "\(folder)/\(file)"
        }
    }

    /// Adds a recording by hand. It is offered to every set of the evening; the sound decides where it belongs.
    public func addSound(_ source: URL, to e: EventRecord) async -> String {
        guard await reader?.seconds(source) != nil else { return "This file cannot be read as sound." }
        do {
            let path = try await bring(source, e, source.deletingPathExtension().lastPathComponent)
            var found: [String] = [], not: [String] = []
            for g in sets(e) where !g.active {
                if g.sessions.contains(where: { $0.sounds?.contains { $0.path == path } ?? false }) { found.append(title(g)); continue }
                if let p = await locate(path, g, near: nil) {
                    update(g.first.id) { $0.sounds = ($0.sounds ?? []).filter { $0.path != nil } + [p] }
                    found.append(title(g))
                } else { not.append(title(g)) }
            }
            if found.isEmpty, let only = sets(e).first, sets(e).count == 1 {
                update(only.first.id) { $0.sounds = ($0.sounds ?? []) + [SetSound(path: path, startMs: 0, heard: false, note: "The phones did not hear this recording, so it lies at the start. Move it by hand.")] }
                return "Added, but the phones did not hear the same sound. It lies at the start of the set; move it by hand in your editor."
            }
            return (found.isEmpty ? "The phones did not hear this recording in any set." : "It belongs to \(found.joined(separator: ", ")).") + (not.isEmpty || found.isEmpty ? "" : " Not heard in \(not.joined(separator: ", ")).")
        } catch { return "The recording was not added: \((error as? ProtocolError)?.message ?? error.localizedDescription)" }
    }

    /// The folder any recording program saves into. The bookmark keeps the sandbox's permission across launches.
    public func chooseDjFolder(_ url: URL?) {
        settings.djFolder = url?.path ?? ""
        settings.djBookmark = url.flatMap(Destination.bookmark)
    }

    private func soundFolder() -> URL? {
        guard settings.soundSource == "folder", !settings.djFolder.isEmpty else { return nil }
        #if os(macOS)
        var stale = false
        if let u = settings.djBookmark.flatMap({ try? URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) }) { return u }
        #endif
        return URL(fileURLWithPath: settings.djFolder)
    }

    /// Looks in the chosen folder for a recording of this set. The sound decides, not the time: an export can be written long after the show.
    func searchSound(_ g: SetGroup) async -> Bool {
        guard let folder = soundFolder(), let reader, g.sessions.allSatisfy({ $0.sounds?.isEmpty ?? true }), let end = g.sessions.compactMap(\.stopped).max() else { return false }
        let from = g.first.started, length = end.timeIntervalSince(from)
        #if os(macOS)
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        #endif
        struct Found: Sendable { var url: URL, key: String, changed: Date }
        let files = await Task.detached { () -> [Found] in
            guard let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return [] }
            return all.compactMap { $0 as? URL }.filter { Sound.extensions.contains($0.pathExtension.lowercased()) }.compactMap { u in
                // Something that changed in the last seconds is still being written.
                guard let changed = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, changed > from, Date().timeIntervalSince(changed) > 10 else { return nil }
                return Found(url: u, key: "\(u.path)|\(Storage.size(u))|\(Int(changed.timeIntervalSince1970))", changed: changed)
            }.sorted { $0.changed < $1.changed }
        }.value
        for f in files where givenUp.insert("\(g.id)|\(f.key)").inserted {
            guard !recordingNow else { givenUp.remove("\(g.id)|\(f.key)"); return false }
            guard let seconds = await reader.seconds(f.url), seconds > min(length / 2, 60) else { continue }
            making = "Listening to \(f.url.lastPathComponent)"
            defer { making = nil }
            guard let hit = await place(f.url, g, near: nil) else { continue }
            do {
                let path = try await bring(f.url, g.event, f.url.deletingPathExtension().lastPathComponent)
                update(g.first.id) { $0.sounds = [SetSound(path: path, startMs: hit.startMs, drift: hit.drift, heard: true)] }
                log("\(f.url.lastPathComponent) is the clean sound of \(title(g))")
                return true
            } catch { log("The recording was not copied: \((error as? ProtocolError)?.message ?? error.localizedDescription)") }
        }
        return false
    }
}
