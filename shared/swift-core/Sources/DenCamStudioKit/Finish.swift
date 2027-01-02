import DenCamCore
import Foundation

/// What is left to do after a set, so that nobody has to wait or click: once its footage is verified on the drive, every camera's files
/// become one, the clean sound is fetched and cut to the same length, and after the evening the edit files are written.
/// Never while anything records.
extension Studio {
    /// Everything this phone recorded in the set is on the drive. One that never reported its end keeps this false.
    func arrived(_ g: SetGroup, _ deviceId: String) -> Bool {
        let e = g.entries(deviceId)
        return !e.isEmpty && e.allSatisfy { _, c in ["COMPLETE", "INTERRUPTED"].contains(c.manifest?["state"].string) && c.clips.allSatisfy { transfers[$0.clipId]?.state == .verified } }
    }
    public func complete(_ g: SetGroup) -> Bool { !g.active && g.cameras.allSatisfy { arrived(g, $0.deviceId) } }
    public func complete(_ e: EventRecord) -> Bool { let s = sets(e); return !s.isEmpty && s.allSatisfy { complete($0) } }

    func startFinishing() {
        finisher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { return }
                self.closeForgotten()
                if self.settings.finishAutomatically { while await self.finishOnce() {} }
            }
        }
    }

    /// Does the next thing there is to do. True when something was done.
    @discardableResult public func finishOnce() async -> Bool {
        guard !finishing, !recordingNow, destinationStatus == .ready else { return false }
        finishing = true
        defer { finishing = false; making = nil }
        for e in eventList.prefix(20) where !sets(e).isEmpty && (e.closed.map { Date().timeIntervalSince($0) < 7 * 86_400 } ?? true) {
            for g in sets(e) where !g.active {
                if recordingNow { return false }
                if await work(on: g) { return true }
            }
            if e.closed != nil, await conclude(events[e.id] ?? e) { return true }
        }
        return false
    }

    private func work(on g: SetGroup) async -> Bool {
        // Footage first: a phone that is still sending has the drive for itself.
        let missing = g.cameras.filter { !arrived(g, $0.deviceId) }
        if await fetchSound(g) { return true }
        if missing.contains(where: { camera($0.deviceId)?.connected == true }) { return false }
        let here = g.cameras.filter { arrived(g, $0.deviceId) && !(g.entries($0.deviceId).allSatisfy { $0.1.clips.isEmpty }) }
        guard !here.isEmpty else { return false }
        if g.first.listened != here.count {
            await listen(g, here)
            update(g.first.id) { $0.listened = here.count }
        }
        guard !recordingNow, let now = fresh(g) else { return false }
        if now.first.zeroMs == nil { freezeStart(now); return true }
        if settings.joinFiles { for c in here { if await join(now, c) { return true } } }
        guard !recordingNow, let now = fresh(g) else { return false }
        if await searchSound(now) { return true }
        return await cutSound(now)
    }

    private func fresh(_ g: SetGroup) -> SetGroup? { events[g.event.id].flatMap { sets($0).first { $0.number == g.number } } }

    // MARK: Where everything begins

    struct Part: Sendable { var url: URL, clip: Clip, offsetMs: Double }

    /// When a camera's first picture was taken, from the common start of the set. What the phones heard goes before the clocks.
    func offset(_ c: SessionCamera) -> Double { (c.heardOffsetMs ?? c.startOffsetMs ?? 0) + c.manualOffsetMs }

    func parts(_ g: SetGroup, _ deviceId: String) -> [Part] {
        var out: [(at: Double, part: Part)] = []
        for (_, c) in g.entries(deviceId) {
            let start = offset(c)
            for k in c.clips {
                guard let t = transfers[k.clipId], t.state == .verified, let p = t.path else { continue }
                out.append((start + Double(k.startPtsUs) / 1000, Part(url: URL(fileURLWithPath: p), clip: k, offsetMs: start)))
            }
        }
        return out.sorted { $0.at < $1.at }.map(\.part)
    }

    /// The finished files begin a little before the first camera, so that none has to lose a picture. Fixed once, for files that are made later too.
    private func freezeStart(_ g: SetGroup) {
        let starts = g.cameras.compactMap { c in g.entries(c.deviceId).first.map { _, e in e.heardOffsetMs != nil || e.startOffsetMs == nil ? offset(e) : offset(e) - (arrived(g, c.deviceId) ? 0 : max(50, 2 * (e.clockUncertaintyMs ?? 0))) } }
        update(g.first.id) { $0.zeroMs = (starts.min() ?? 0).rounded() }
    }

    /// Compares what the phones heard. Their clocks are only as exact as the Wi-Fi was quick; the music in the room is the same for all.
    private func listen(_ g: SetGroup, _ here: [SessionCamera]) async {
        guard let reader else { return }
        struct Ear: Sendable { var sid: String, device: String, name: String, files: [URL], starts: [Double], lead: Double, clock: Double?, doubt: Double, done: Double? }
        let ears = g.sessions.flatMap { s in s.cameras.compactMap { c -> Ear? in
            guard here.contains(where: { $0.deviceId == c.deviceId }) else { return nil }
            let heard = c.clips.filter { $0.audioCodec != nil }.sorted { $0.seq < $1.seq }, files = heard.compactMap { k in transfers[k.clipId]?.path.map { URL(fileURLWithPath: $0) } }
            return files.isEmpty || files.count != heard.count ? nil : Ear(sid: s.id, device: c.deviceId, name: c.name, files: files, starts: heard.map { Double($0.startPtsUs) / 1e6 }, lead: Double(heard[0].startPtsUs) / 1e6, clock: c.startOffsetMs, doubt: c.clockUncertaintyMs ?? 500, done: c.heardOffsetMs)
        } }
        guard ears.count > 1, let first = ears.first(where: { $0.done != nil }) ?? ears.filter({ $0.clock != nil }).min(by: { $0.doubt < $1.doubt }) else { return }
        making = "Comparing what the phones heard in \(title(g))"
        let base = first.done ?? first.clock!
        let found = await Task.detached(priority: .utility) { () -> [(Ear, Double?)] in
            guard let master = try? await Sound.head(reader, first.files, starts: first.starts) else { return [] }
            var out: [(Ear, Double?)] = []
            for e in ears where e.done == nil && !(e.sid == first.sid && e.device == first.device) {
                let near = e.clock.map { ($0 - base) / 1000 + e.lead - first.lead }
                guard near.map({ $0 < Sound.head - 20 }) ?? true, let clip = try? await Sound.head(reader, e.files, starts: e.starts),
                      let m = AudioAlign.find(master: master.sound, clip: clip.sound, near: near.map { $0 + clip.after - master.after }, within: 0.15 + 4 * (e.doubt + first.doubt) / 1000), m.confidence >= AudioAlign.minimumConfidence else { out.append((e, nil)); continue }
                out.append((e, base + (m.offsetSeconds + first.lead + master.after - e.lead - clip.after) * 1000))
            }
            return out
        }.value
        func store(_ e: Ear, _ v: Double) { edit(e.sid, camera: e.device) { $0.heardOffsetMs = (v * 10).rounded() / 10 } }
        if found.contains(where: { $0.1 != nil }), first.done == nil { store(first, base) }
        for (e, v) in found {
            if let v { store(e, v); log("\(e.name) heard the same sound\(e.clock.map { String(format: ", %+.0f ms from what the clocks said", v - $0) } ?? "")") } else { log("\(e.name) is placed by its clock; the sound did not match clearly") }
        }
    }

    // MARK: One file per camera

    private func join(_ g: SetGroup, _ c: SessionCamera) async -> Bool {
        let all = parts(g, c.deviceId), zero = g.first.zeroMs ?? 0, done = Set((g.first.made ?? []).flatMap(\.clips))
        // A camera that changed its picture size or codec in the middle gets one file for each.
        var lots: [[Part]] = []
        for p in all where !done.contains(p.clip.clipId) {
            if let i = lots.firstIndex(where: { let k = $0[0].clip; return (k.width, k.height, k.rotation, k.codec) == (p.clip.width, p.clip.height, p.clip.rotation, p.clip.codec) }) { lots[i].append(p) } else { lots.append([p]) }
        }
        for lot in lots {
            let key = "join|\(g.id)|\(lot.map(\.clip.clipId).joined())"
            guard !givenUp.contains(key) else { continue }
            let pieces = lot.map { Joiner.Piece(url: $0.url, startUs: Int64(((($0.offsetMs - zero) * 1000)).rounded()) + $0.clip.startPtsUs, durationUs: $0.clip.durationMs * 1000) }
            let e = g.event, name = FileNames.file(settings.namePattern, event: e.name, set: title(g), camera: c.name, at: g.first.started), destination = destination, created = g.first.started, bytes = lot.reduce(0) { $0 + $1.clip.bytes }
            making = "Making \(name).mp4"
            do {
                let (file, r) = try await Task.detached(priority: .utility) { () -> (String, Joiner.Result) in
                    guard destination.check(needed: bytes + 50_000_000).status == .ready else { throw ProtocolError("SPACE", "There is not enough room on the drive, or it is not connected") }
                    let dir = try destination.resolve(e.folder)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let file = FileNames.free(name, ".mp4") { Storage.exists(dir.appendingPathComponent($0)) }
                    return (file, try Joiner.join(pieces, created: created, to: dir.appendingPathComponent(file)))
                }.value
                let k = lot[0].clip, turned = k.rotation % 180 != 0
                let m = MadeFile(deviceId: c.deviceId, name: c.name, file: file, lengthMs: Double(r.durationUs) / 1000, width: turned ? k.height : k.width, height: turned ? k.width : k.height, fps: k.fps, range: k.dynamicRange, audio: lot.contains { $0.clip.audioCodec != nil }, clips: lot.map(\.clip.clipId))
                update(g.first.id) { $0.made = ($0.made ?? []) + [m] }
                writeSessionFile(g.first.id)
                fits(e.id)
                log("Made \(file) from \(lot.count) files, \(r.frames) pictures")
                if !settings.keepPieces, let whole = try? destination.resolve(e.folder, file) { await clear(lot, into: whole) }
                return true
            } catch {
                if await interrupted(error, e.id, "\(name).mp4", bytes) { return false }
                givenUp.insert(key)
                log("\(name).mp4 was not made: \((error as? ProtocolError)?.message ?? error.localizedDescription). The separate files are complete.")
                update(event: e.id) { $0.note = "\(name).mp4 could not be made: \((error as? ProtocolError)?.message ?? error.localizedDescription). The separate files in \"Original files\" are complete." }
            }
        }
        return false
    }

    /// The drive was pulled out or is full. That is not the file's fault, so it is made later, and the screen says what is missing.
    private func interrupted(_ e: Error, _ event: String, _ file: String, _ bytes: Int64) async -> Bool {
        await refreshDestination()
        guard destinationStatus == .ready else { return true }
        guard (e as? ProtocolError)?.code == "SPACE" else { return false }
        update(event: event) { $0.note = "\(file) \(Self.noRoom) Free \(bytes / 1_000_000_000 + 2) GB there, and it is made by itself. The separate files are complete." }
        return true
    }
    static let noRoom = "does not fit on the drive."
    private func fits(_ event: String) { update(event: event) { if $0.note?.contains(Self.noRoom) == true { $0.note = nil } } }

    /// Removes the separate files of a finished one, only when asked for in Settings. The finished file was read back and holds every picture.
    private func clear(_ lot: [Part], into whole: URL) async {
        for p in lot {
            guard let t = transfers[p.clip.clipId], t.path == p.url.path, await Task.detached(operation: { Storage.exists(whole) && (try? FileManager.default.removeItem(at: p.url)) != nil }).value else { continue }
            moved(t, to: whole.path)
        }
    }

    // MARK: Clean sound

    struct Hit: Sendable { var startMs: Double, drift: Double? }

    /// Finds the set in a recording by what the phones heard. `near` is the expected place of the common start, in milliseconds.
    func place(_ url: URL, _ g: SetGroup, near: Double?) async -> Hit? {
        guard let reader else { return nil }
        struct Ear: Sendable { var head: [URL], starts: [Double]?, lead: Double, offset: Double, tail: URL?, skip: Double, tailAt: Double }
        let ears = g.sessions.flatMap(\.cameras).compactMap { c -> Ear? in
            let k = c.clips.filter { $0.audioCodec != nil && transfers[$0.clipId]?.state == .verified }.sorted { $0.seq < $1.seq }, files = k.compactMap { transfers[$0.clipId]?.path }.map { URL(fileURLWithPath: $0) }
            guard let a = k.first, let z = k.last(where: { $0.durationMs > 30_000 }) ?? k.last, files.count == k.count else { return nil }
            // The separate files may have been removed after joining. Then the finished file says the same, counted from its own beginning.
            if let m = g.first.made?.first(where: { $0.clips.contains(a.clipId) }), files[0].lastPathComponent == m.file {
                let skip = m.lengthMs / 1000 - Sound.head
                return Ear(head: [files[0]], starts: nil, lead: 0, offset: g.first.zeroMs ?? 0, tail: skip > 600 ? files[0] : nil, skip: skip, tailAt: skip * 1000)
            }
            return Ear(head: files, starts: k.map { Double($0.startPtsUs) / 1e6 }, lead: Double(a.startPtsUs) / 1000, offset: offset(c), tail: z.startPtsUs - a.startPtsUs > 600_000_000 ? transfers[z.clipId]?.path.map { URL(fileURLWithPath: $0) } : nil, skip: 0, tailAt: Double(z.startPtsUs) / 1000)
        }
        return await Task.detached(priority: .utility) { () -> Hit? in
            guard !ears.isEmpty, let master = try? await Sound.envelope(reader, url) else { return nil }
            var starts: [Double] = [], drifts: [Double] = []
            for e in ears.prefix(4) {
                guard let clip = try? await Sound.head(reader, e.head, starts: e.starts), let m = AudioAlign.find(master: master, clip: clip.sound, near: near.map { ($0 + e.offset + e.lead) / 1000 + clip.after }, within: 4), m.confidence >= AudioAlign.minimumConfidence else { continue }
                let start = (m.offsetSeconds - clip.after) * 1000 - e.offset - e.lead
                starts.append(start)
                if let t = e.tail, let (clip, after) = e.skip > 0 ? (try? await Sound.envelope(reader, t, skip: e.skip, limit: Sound.head)).map({ ($0, 0.0) }) : try? await Sound.head(reader, [t]) {
                    let guess = (start + e.offset + e.tailAt) / 1000 + after
                    if let z = AudioAlign.find(master: master, clip: clip, near: guess, within: 1), z.confidence >= AudioAlign.minimumConfidence { drifts.append((z.offsetSeconds - guess) * 1000 / (e.tailAt - e.lead)) }
                }
            }
            func middle(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.sorted()[v.count / 2] }
            return middle(starts).map { Hit(startMs: ($0 * 10).rounded() / 10, drift: middle(drifts)) }
        }.value
    }

    func locate(_ path: String, _ g: SetGroup, near: Double?) async -> SetSound? {
        guard let u = try? destination.resolve(path) else { return nil }
        return await place(u, g, near: near).map { SetSound(path: path, startMs: $0.startMs, drift: $0.drift, heard: true) }
    }

    /// How long the finished files of a set are: as long as the camera that recorded longest.
    func length(_ g: SetGroup) -> Double {
        let zero = g.first.zeroMs ?? 0
        return g.cameras.flatMap { g.entries($0.deviceId) }.flatMap { _, c in c.clips.map { offset(c) - zero + Double($0.startPtsUs) / 1000 + Double($0.durationMs) } }.max() ?? 0
    }

    private func cutSound(_ g: SetGroup) async -> Bool {
        guard let reader else { return false }
        for s in g.sessions {
            for (i, part) in (s.sounds ?? []).enumerated() where part.made == nil {
                guard let path = part.path, let source = try? destination.resolve(path), !givenUp.contains("cut|\(s.id)|\(i)") else { continue }
                var p = part
                making = "Lining up the sound of \(title(g))"
                if p.startMs == nil {
                    let guess = p.take.flatMap { t in (g.first.startClock ?? s.startClock).map { $0 - t.clock } }
                    if let hit = await place(source, g, near: guess) { (p.startMs, p.drift, p.heard) = (hit.startMs, hit.drift, true) }
                    else if p.take == nil, p.clip != nil { p.note = "Audacity was stopped for a while during this set. A later part of its recording is in Original files, but the phones did not hear it clearly." ; givenUp.insert("cut|\(s.id)|\(i)"); changeSound(s.id, part) { $0 = p }; continue }
                    else if let guess { (p.startMs, p.heard, p.note) = (guess.rounded(), false, "The phones did not hear the clean sound clearly. It is placed by the clock; check it in your editor.") }
                    else { (p.startMs, p.heard, p.note) = (0, false, "The phones did not hear the clean sound, so it lies at the start. Move it by hand.") }
                    changeSound(s.id, part) { $0 = p }
                }
                // A part of the evening's recording that lies outside this set.
                if p.clip != nil, let c = p.clip, (p.startMs! + (g.first.zeroMs ?? 0)) / 1000 > c.end - c.start || (p.startMs! + length(g)) < 0 { update(s.id) { $0.sounds!.removeAll { $0.same(part) } }; return true }
                let e = g.event, pattern = settings.namePattern, name = FileNames.file(pattern, event: e.name, set: title(g), camera: "Audio", at: g.first.started), total = length(g) / 1000, from = (p.startMs! + (g.first.zeroMs ?? 0)) / 1000, drift = p.drift ?? 0, destination = destination
                guard total > 0 else { continue }
                making = "Making \(name).wav"
                do {
                    let (file, r) = try await Task.detached(priority: .utility) { () -> (String, Sound.Cut) in
                        guard destination.check(needed: Int64(total * 600_000)).status == .ready else { throw ProtocolError("SPACE", "There is not enough room on the drive, or it is not connected") }
                        let dir = try destination.resolve(e.folder)
                        let file = FileNames.free(name, ".wav") { Storage.exists(dir.appendingPathComponent($0)) }, temp = dir.appendingPathComponent(".\(file).part")
                        try? FileManager.default.removeItem(at: temp)
                        do {
                            let r = try await Sound.cut(reader, source, from: from, length: total, drift: drift, to: temp)
                            try FileManager.default.moveItem(at: temp, to: dir.appendingPathComponent(file))
                            return (file, r)
                        } catch { try? FileManager.default.removeItem(at: temp); throw error }
                    }.value
                    p.made = MadeFile(name: "Audio", file: file, lengthMs: total * 1000)
                    if r.peak < 0.001 { p.note = "The clean sound is silent. Check the recording device in Audacity. The phones' own sound is complete." }
                    else if r.covered < total - 5 { p.note = (p.note.map { $0 + " " } ?? "") + "The clean sound covers \(Int(r.covered / 60)) min \(Int(r.covered) % 60) s of this set; the rest is silent." }
                    changeSound(s.id, part) { $0 = p }
                    writeSessionFile(s.id)
                    fits(e.id)
                    log("Made \(file)\(p.heard == true ? ", lined up by ear" : "")")
                    return true
                } catch {
                    if await interrupted(error, e.id, "\(name).wav", Int64(total * 600_000)) { return false }
                    givenUp.insert("cut|\(s.id)|\(i)")
                    let why = "\(name).wav could not be made: \((error as? ProtocolError)?.message ?? error.localizedDescription)."
                    log(why)
                    changeSound(s.id, part) { $0.note = why }
                }
            }
        }
        return false
    }

    // MARK: The evening as a whole

    private func conclude(_ e: EventRecord) async -> Bool {
        let all = sets(e), made = all.flatMap(\.sessions).flatMap { ($0.made ?? []).map(\.file) + ($0.sounds ?? []).compactMap { $0.made?.file } }
        let key = "\(transfers.values.count { t in t.state == .verified && all.contains { $0.sessions.contains { $0.id == t.sessionId } } })|\(made.joined(separator: "|"))"
        if settings.editFiles, e.edited != key, all.contains(where: { g in g.cameras.contains { arrived(g, $0.deviceId) && !$0.clips.isEmpty } }), givenUp.insert("edit|\(e.id)|\(key)").inserted {
            making = "Writing the files for your editor"
            let r = await writeEditFiles(e.id)
            if r.folder != nil { update(event: e.id) { ($0.edited, $0.note) = (key, nil) } }
            return true
        }
        guard !e.told, complete(e) else { return false }
        update(event: e.id) { $0.told = true }
        log("\"\(e.name)\" is complete")
        finishedNotice?("You can pack up", "\"\(e.name)\": \(status(e))")
        return true
    }

    /// Deletes from every connected phone what is verified here. The drive has to be connected, so that the copy can be seen.
    public func freePhones(_ e: EventRecord) async -> String {
        var lines: [String] = []
        for c in cameras where c.connected {
            for s in sets(e).flatMap(\.sessions) where s.cameras.contains(where: { $0.deviceId == c.deviceId }) {
                guard c.manifests[s.id].map({ !$0["clips"].array.isEmpty }) ?? true else { continue }
                let r = await deleteVerified(c, s.id)
                if !r.ok { lines.append("\(c.name): \(r.message ?? "no answer")") }
            }
            if !lines.contains(where: { $0.hasPrefix("\(c.name): ") }), sets(e).contains(where: { !$0.entries(c.deviceId).isEmpty }) { lines.append("\(c.name): done") }
        }
        return lines.isEmpty ? "No phone of this event is connected." : lines.joined(separator: "\n")
    }

    /// Makes the finished files of an evening once more, for example with other names. The old ones stay until you delete them.
    public func makeAgain(_ e: EventRecord) {
        for s in sets(e).flatMap(\.sessions) {
            update(s.id) { r in (r.made, r.zeroMs) = (nil, nil); for i in (r.sounds ?? []).indices { r.sounds![i].made = nil } }
        }
        givenUp = []
        update(event: e.id) { ($0.edited, $0.note) = (nil, nil) }
    }
    /// Possible as long as the separate files are still there.
    public func canMakeAgain(_ e: EventRecord) -> Bool { let s = sets(e).flatMap(\.sessions); return !s.isEmpty && !s.contains(where: \.active) && !s.flatMap { $0.made ?? [] }.flatMap(\.clips).contains { transfers[$0]?.path.map { !$0.contains("/Original files/") && !$0.contains("/cameras/") } ?? true } }

    /// One or two sentences about the sound and the finished files.
    public func status(_ e: EventRecord) -> String {
        let all = sets(e), parts = all.flatMap(\.sessions).flatMap { $0.sounds ?? [] }, files = all.flatMap(\.sessions).reduce(0) { $0 + ($1.made?.count ?? 0) } + parts.filter { $0.made != nil }.count
        var out = [complete(e) ? "All footage is on the drive and checked." : "Not all footage is here yet."]
        if files > 0 { out.append("\(files) finished files are in the folder.") }
        if settings.soundSource != "off" {
            let silent = all.filter { g in !g.sessions.contains { $0.sounds?.contains { $0.made != nil } ?? false } }
            if silent.isEmpty { out.append("The clean sound is cut to every set.") } else if settings.soundSource == "audacity" {
                let without = silent.filter { g in g.sessions.allSatisfy { $0.sounds?.isEmpty ?? true } }.map { title($0) }
                if !without.isEmpty { out.append("Audacity did not record \(without.joined(separator: ", ")). The phones' own sound is complete.") }
            } else { out.append("No clean sound yet for \(silent.map { title($0) }.joined(separator: ", ")). Save or export it into the folder you chose, and it is added.") }
        }
        out += Set(parts.compactMap(\.note)).sorted()
        if let n = e.note { out.append(n) }
        return out.joined(separator: " ")
    }

    /// Everything of the latest evening is verified on the drive. The phones are no longer needed, even while files are still being made.
    public var footageHere: Bool { eventList.first { !sets($0).isEmpty }.map(complete) ?? false }

    /// Whether the phones can be packed away, in words, during a break and after the evening. Nil during a recording and a day later.
    public var packUp: (text: String, done: Bool)? {
        guard !recordingNow, let e = eventList.first(where: { !sets($0).isEmpty }), e.closed.map({ Date().timeIntervalSince($0) < 86_400 }) ?? true else { return nil }
        let all = sets(e), mine = Set(all.flatMap(\.sessions).map(\.id)), pause = e.closed == nil
        if complete(e) { return (making.map { "All footage is on the drive and checked. Keep this computer on and the drive connected: \($0.prefix(1).lowercased() + $0.dropFirst())." } ?? status(e), making == nil) }
        let open = transfers.values.filter { mine.contains($0.sessionId) && $0.state != .verified }
        let away = all.flatMap { g in g.cameras.filter { !arrived(g, $0.deviceId) && camera($0.deviceId)?.connected != true } }.map(\.name), names = away.enumerated().filter { away.firstIndex(of: $0.element) == $0.offset }.map(\.element)
        if !names.isEmpty { return ("Not everything is here yet. \(pause ? "Not connected right now:" : "Bring back") \(names.joined(separator: ", "))\(pause ? "." : " with DenCam open.")", false) }
        let left = open.reduce(0.0) { $0 + Double($1.clip.bytes - $1.received) }, rate = open.reduce(0.0) { $0 + $1.bytesPerSecond }
        return ("\(pause ? "Copying" : "Leave the phones on"): \(max(1, open.count)) files still to copy." + (rate > 0 ? " About \(max(1, Int((left / rate / 60).rounded(.up)))) min." : "") + (pause ? " You can go on at any time." : ""), false)
    }
}
