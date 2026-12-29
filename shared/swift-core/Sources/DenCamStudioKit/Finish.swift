#if os(macOS)
import DenCamCore
import Foundation

/// What is left to do after a session, so that nobody has to wait or click before leaving: once the last clip is verified on the
/// drive, the DJ recording is fetched, lined up and cut to the footage, and the edit files are written. Never during a recording.
extension Studio {
    /// Everything the phones recorded is on the drive. A phone that never reported its end keeps this false.
    public func complete(_ s: SessionRecord) -> Bool {
        let used = s.cameras.filter { $0.started || !$0.clips.isEmpty }
        return !s.active && !used.isEmpty && used.allSatisfy { c in ["COMPLETE", "INTERRUPTED"].contains(c.manifest?["state"].string) && c.clips.allSatisfy { transfers[$0.clipId]?.state == .verified } }
    }

    /// The folder the DJ software records into. The bookmark keeps the sandbox's permission across launches.
    public func chooseDjFolder(_ url: URL?) {
        settings.djFolder = url?.path ?? ""
        settings.djBookmark = url.flatMap(Destination.bookmark)
    }

    private func djFolder() -> URL? {
        guard !settings.djFolder.isEmpty else { return nil }
        var stale = false
        return settings.djBookmark.flatMap { try? URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale) } ?? URL(fileURLWithPath: settings.djFolder)
    }

    private func finishKey(_ s: SessionRecord) -> String { "\(s.cameras.reduce(0) { $0 + $1.clips.count })|\(s.masterAudio ?? "")" }
    private var recent: [SessionRecord] { sessionList.filter { !$0.active && ($0.stopped.map { Date().timeIntervalSince($0) < 86_400 } ?? false) } }

    func startFinishing() {
        finisher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                if self.settings.finishAutomatically { await self.finishOnce() }
            }
        }
    }

    /// Prepares the next complete session. True when one was prepared.
    @discardableResult public func finishOnce() async -> Bool {
        guard !finishing, !recordingNow, destinationStatus == .ready else { return false }
        for s in recent where complete(s) {
            if s.masterAudio == nil, let folder = djFolder(), let stopped = s.stopped {
                let from = s.started, scoped = folder.startAccessingSecurityScopedResource()
                defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                if let found = await Task.detached(operation: { MasterAudio.find(in: folder, from: from, to: stopped) }).value {
                    finishing = true
                    let r = await MasterAudio.importFile(self, s.id, found)
                    finishing = false
                    if finishLog != r { finishLog = r; log("DJ recording \(found.lastPathComponent): \(r)") }
                }
            }
            guard !recordingNow, let now = sessions[s.id], now.finished != finishKey(now) else { continue }
            finishing = true
            defer { finishing = false }
            if now.masterAudio != nil { log("Audio alignment: \(await MasterAudio.align(self, s.id))") }
            let e = await MasterAudio.export(self, s.id)
            await refreshDestination()
            guard e.folder != nil || destinationStatus == .ready else { return false } // the drive went away; again when it is back
            let hint = now.masterAudio == nil ? " Import it on the Sessions page, or choose the folder of your DJ recordings in Settings." : ""
            update(s.id) { $0.finished = finishKey($0); $0.finishNote = "All footage is on the drive and checked. \(e.message)\(hint)" }
            writeSessionFile(s.id)
            log("\"\(s.name)\" is ready for editing: \(e.message)")
            finishedNotice?("You can pack up", "\"\(s.name)\": all footage is on the drive and checked.")
            return true
        }
        return false
    }

    /// Whether the phones can be packed away, in words, after the latest session. Nil during a recording and a day later.
    public var packUp: (text: String, done: Bool)? {
        guard !recordingNow, let s = recent.first, s.id == sessionList.first?.id, s.cameras.contains(where: { $0.started }) else { return nil }
        if complete(s) { return (finishing ? "All footage is on the drive and checked. The edit files are being written." : s.finishNote ?? "All footage is on the drive and checked.", !finishing) }
        let open = transfers.values.filter { $0.sessionId == s.id && $0.state != .verified }
        let away = s.cameras.filter { c in c.started && camera(c.deviceId)?.connected != true && (!["COMPLETE", "INTERRUPTED"].contains(c.manifest?["state"].string) || open.contains { $0.deviceId == c.deviceId }) }.map(\.name)
        if !away.isEmpty { return ("Not everything is here yet. Bring back \(away.joined(separator: ", ")) with DenCam open.", false) }
        let left = open.reduce(0.0) { $0 + Double($1.clip.bytes - $1.received) }, rate = open.reduce(0.0) { $0 + $1.bytesPerSecond }
        return ("Leave the phones on: \(max(1, open.count)) files still to copy." + (rate > 0 ? " About \(max(1, Int((left / rate / 60).rounded(.up)))) min." : ""), false)
    }
}
#endif
