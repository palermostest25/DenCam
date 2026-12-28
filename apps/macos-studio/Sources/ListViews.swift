import DenCamCore
import DenCamStudioKit
import SwiftUI
import UniformTypeIdentifiers

struct SessionsView: View {
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    var body: some View {
        Page(title: "Sessions") {
            Button("Import from a phone folder") { Task {
                let p = NSOpenPanel()
                (p.canChooseDirectories, p.canChooseFiles, p.prompt) = (true, false, "Import")
                guard await p.begin() == .OK, let u = p.url else { return }
                await prompter.tell("Import", await studio.importFolder(u))
            } }
            if studio.sessionList.isEmpty { Panel { Text("No sessions yet. Press Record all on the Cameras page.").foregroundStyle(Ink.muted) } }
            ForEach(studio.sessionList) { SessionCard(session: $0) }
        }.navigationTitle("Sessions")
    }
}

private struct SessionCard: View {
    let session: SessionRecord
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    @State private var working = false

    var body: some View {
        Panel {
            Text(session.name).font(.headline)
            Text(session.started.formatted(date: .complete, time: .shortened) + (session.active ? ", recording now" : "")).foregroundStyle(Ink.muted)
            ForEach(session.cameras) { c in row(c) }
            Text(session.masterAudio.map { "Master audio: \($0)" } ?? "Master audio: not imported. Record your set in Rekordbox, then import the file here.").foregroundStyle(Ink.muted)
            HStack {
                Button("Import DJ recording") { Task {
                    let p = NSOpenPanel()
                    p.allowedContentTypes = [.wav, .aiff, .mp3, .mpeg4Audio] + (UTType("org.xiph.flac").map { [$0] } ?? [])
                    guard await p.begin() == .OK, let u = p.url else { return }
                    await work("DJ recording") { await MasterAudio.importFile(studio, session.id, u) }
                } }
                Button("Line up angles") { Task { await work("Audio alignment") { await MasterAudio.align(studio, session.id) } } }
                Button("Show in Finder") { Task {
                    if let u = try? studio.destination.resolve(session.folder), FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                    else { await prompter.tell("Nothing copied yet", "The folder appears once the first clip is copied, and only while its drive is connected.") }
                } }
                if working { ProgressView().controlSize(.small) }
            }.disabled(working)
        }
    }

    private func work(_ title: String, _ job: () async -> String) async { working = true; let r = await job(); working = false; await prompter.tell(title, r) }

    @ViewBuilder private func row(_ c: SessionCamera) -> some View {
        let mine = studio.transferList.filter { $0.sessionId == session.id && $0.deviceId == c.deviceId }, safe = mine.filter { $0.state == .verified }.count, state = c.manifest?["state"].string
        VStack(alignment: .leading, spacing: 4) {
            Text("\(c.name): \(Readable.clock(mine.reduce(0) { $0 + Double($1.clip.durationMs) })), \(safe) of \(mine.count) segments verified"
                 + (c.startOffsetMs.map { String(format: ", first frame %+.0f ms ±%.0f", $0, c.clockUncertaintyMs ?? 0) } ?? "") + (c.audioOffsetMs.map { String(format: ", %.3f s into the master", $0 / 1000) } ?? ""))
            if !c.started { Text("Did not record. \(c.startMessage)").foregroundStyle(Ink.warn) }
            if state == "INTERRUPTED" { Text("Interrupted. \(c.stopMessage) The listed segments are complete.").foregroundStyle(Ink.warn) }
            if c.started, !c.stopConfirmed, !session.active, state != "COMPLETE" { Text("Stop was never confirmed by this phone.").foregroundStyle(Ink.warn) }
            HStack {
                Text("Manual offset (ms)").foregroundStyle(Ink.muted)
                TextField("Manual offset for \(c.name) in milliseconds", value: Binding(get: { c.manualOffsetMs }, set: { v in studio.edit(session.id, camera: c.deviceId) { $0.manualOffsetMs = v } }), format: .number).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 90)
                if let camera = studio.camera(c.deviceId), camera.connected, safe > 0, !session.active {
                    Button("Delete verified from phone") { Task {
                        guard await prompter.ask("Delete \(safe) verified segments from \(c.name)?", "Make sure your drive is safe first. After this the copy on the drive is the only one.", action: "Delete from phone", destructive: true) else { return }
                        let r = await studio.deleteVerified(camera, session.id)
                        if !r.ok { await prompter.tell("Nothing was deleted", r.message ?? "The phone refused") }
                    } }
                }
            }.font(.callout)
        }.padding(.vertical, 4)
    }
}

struct TransfersView: View {
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter

    var body: some View {
        let all = studio.transferList.sorted { rank($0) < rank($1) }, open = all.filter { ![.verified, .paused].contains($0.state) }
        let left = open.reduce(0.0) { $0 + Double($1.clip.bytes - $1.received) }, rate = open.reduce(0) { $0 + $1.bytesPerSecond }, bytes = all.reduce(0.0) { $0 + Double($1.clip.bytes) }
        Page(title: "Transfers") {
            Panel {
                Text(all.isEmpty ? "No footage to copy yet." : open.isEmpty ? "\(all.filter { $0.state == .verified }.count) clips copied and verified"
                     : "\(open.count) clips left, \(Readable.size(left))" + (rate > 0 ? String(format: " at %.0f Mb/s, about ", rate * 8 / 1e6) + Readable.clock(left / rate * 1000) : "")).font(.headline).accessibilityIdentifier("TransferSummary")
                ProgressView(value: bytes == 0 ? 0 : min(1, all.reduce(0.0) { $0 + Double($1.received) } / bytes))
                Text(studio.destinationText).foregroundStyle(Ink.muted)
                HStack {
                    Button(studio.transfersPaused ? "Resume" : "Pause all") { studio.pauseAll(!studio.transfersPaused) }
                    Button("Copy everything") { studio.pauseAll(false); studio.enqueue(all) }
                    Button("Change folder") { Task { await studio.pickDestination(prompter) } }
                }
            }
            Text("Footage stays on the phones after copying. Delete it there from the Sessions page when you are sure.").foregroundStyle(Ink.muted)
            LazyVStack(spacing: 6) { ForEach(all) { row($0) } }
        }.navigationTitle("Transfers")
    }

    private func rank(_ t: Transfer) -> (Int, Int) { (t.state == .active ? 0 : t.state == .verified ? 2 : 1, t.clip.seq) }

    private func row(_ t: Transfer) -> some View {
        let camera = studio.sessions[t.sessionId]?.cameras.first { $0.deviceId == t.deviceId }?.name ?? "Camera"
        let (what, color): (String, Color) = switch t.state {
        case .active: (String(format: "copying at %.0f Mb/s", t.bytesPerSecond * 8 / 1e6), Ink.text)
        case .verified: ("verified", Ink.ok)
        case .paused: ("paused", Ink.muted)
        case .failed: ("failed. \(t.detail)", Ink.rec)
        case .waiting: (t.detail, Ink.muted)
        case .queued: ("queued", Ink.muted)
        }
        return VStack(spacing: 6) {
            HStack {
                Text("\(camera), segment \(t.clip.seq), \(Readable.size(Double(t.clip.bytes))): \(what)").foregroundStyle(color)
                Spacer()
                switch t.state {
                case .verified: Button("Show in Finder") { if let p = t.path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) } }
                case .paused, .failed: Button("Resume") { studio.enqueue([t]) }
                default: Button("Pause") { studio.pause([t]) }
                }
            }
            if t.state == .active { ProgressView(value: min(1, Double(t.received) / Double(max(t.clip.bytes, 1)))) }
        }.padding(.horizontal, 12).padding(.vertical, 8).background(Ink.panel, in: RoundedRectangle(cornerRadius: 8))
    }
}

struct SettingsView: View {
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    @State private var newer: String?

    var body: some View {
        @Bindable var studio = studio
        Page(title: "Settings") {
            Panel {
                Text("Studio").font(.headline)
                LabeledContent("Studio name") { TextField("Studio name", text: $studio.settings.name).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 240) }
                Text("Studio ID \(DenCam.shortFingerprint(studio.fingerprint))").foregroundStyle(Ink.muted)
                LabeledContent("Network port") { TextField("Network port", value: $studio.settings.port, format: .number.grouping(.never)).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 90) }
                Text("Name and port apply after a restart. In use now: \(String(studio.port)). Phones that lose the port find it again through discovery or by pairing.").foregroundStyle(Ink.muted)
            }
            Panel {
                Text("Recording").font(.headline)
                Stepper("Planned length: \(studio.settings.plannedMinutes) minutes", value: $studio.settings.plannedMinutes, in: 5...720, step: 5)
                Text("Used to check that every phone has enough storage before you start.").foregroundStyle(Ink.muted)
                Toggle("Sound for critical alerts", isOn: $studio.settings.alertSound)
            }
            Panel {
                Text("Copying").font(.headline)
                Toggle("Copy footage automatically after a session", isOn: $studio.settings.autoTransfer)
                Stepper("Phones copying at the same time: \(studio.settings.parallelTransfers)", value: $studio.settings.parallelTransfers, in: 1...4)
                Button("Choose footage folder") { Task { await studio.pickDestination(prompter) } }
            }
            Panel {
                Text("Updates").font(.headline)
                Text("Version \(appVersion)." + (newer.map { " Version \($0) is available. Install it before your next gig, not at it." } ?? "")).foregroundStyle(newer == nil ? Ink.muted : Ink.warn)
                Toggle("Check when this page opens", isOn: $studio.settings.checkForUpdates)
                Link("Open the releases page", destination: Updates.page)
                Text("DenCam never updates or restarts itself.").foregroundStyle(Ink.muted)
            }
        }
        .navigationTitle("Settings")
        .task { if studio.settings.checkForUpdates, !studio.working { newer = await Updates.newer() } }
    }
}

/// Only tells the operator that a newer release exists. It never downloads, installs or restarts anything.
enum Updates {
    static let page = URL(string: "https://github.com/palermostest25/DenCam/releases/latest")!
    static func newer() async -> String? {
        var r = URLRequest(url: URL(string: "https://api.github.com/repos/palermostest25/DenCam/releases/latest")!, timeoutInterval: 8)
        r.setValue("DenCamStudio", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = try? await URLSession.shared.data(for: r), let tag = JSON.parse(d)?["tag_name"].string else { return nil } // offline is normal at a gig
        let v = tag.trimmingCharacters(in: CharacterSet(charactersIn: "v"))
        return v.compare(appVersion, options: .numeric) == .orderedDescending ? v : nil
    }
}

struct DiagnosticsView: View {
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    var body: some View {
        Page(title: "Diagnostics") {
            Panel {
                Text("A camera does not connect?").font(.headline)
                Text(LocalAddress.all().map { "\($0.interface): \($0.ip):\(String(studio.port))" }.joined(separator: "\n").ifEmpty("No network connection")).textSelection(.enabled)
                Text("""
                1. Phone and Mac must be on the same Wi-Fi network.
                2. Some routers isolate wireless clients (AP or client isolation, guest networks). Then nothing can connect, even by address. Turn isolation off or use another router.
                3. In System Settings > Privacy & Security > Local Network, DenCam Studio must be on. If the macOS firewall is on, allow incoming connections for DenCam Studio.
                4. If only discovery is blocked, pair by hand with the address above.
                """).foregroundStyle(Ink.muted)
                Button("Save report") { Task {
                    let p = NSSavePanel()
                    p.nameFieldStringValue = "DenCam-report.txt"
                    guard await p.begin() == .OK, let u = p.url else { return }
                    do { try Data(studio.diagnostics(version: appVersion).utf8).write(to: u) } catch { await prompter.tell("The report was not saved", error.localizedDescription) }
                } }
            }
            Panel { Text(studio.logLines.suffix(200).reversed().joined(separator: "\n")).font(.callout.monospaced()).foregroundStyle(Ink.muted).textSelection(.enabled) }
        }.navigationTitle("Diagnostics")
    }
}

private extension String { func ifEmpty(_ other: String) -> String { isEmpty ? other : self } }
