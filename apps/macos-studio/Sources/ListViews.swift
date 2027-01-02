import AVFoundation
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
            let events = studio.eventList.filter { !studio.sets($0).isEmpty }, old = studio.sessionList.filter { $0.event == nil }
            if events.isEmpty, old.isEmpty { Panel { Text("No sessions yet. Press Record all on the Cameras page.").foregroundStyle(Ink.muted) } }
            ForEach(events) { EventCard(event: $0) }
            ForEach(old) { s in
                Panel {
                    Text(s.name).font(.headline)
                    Text(s.started.formatted(date: .complete, time: .shortened)).foregroundStyle(Ink.muted)
                    ForEach(s.cameras) { CameraRow(session: s, c: $0) }
                    HStack {
                        Button("Make one file per camera") { studio.adopt(s.id) }.disabled(studio.recordingNow)
                        Button("Show in Finder") { Task { await studio.reveal(s.folder, prompter) } }
                    }
                }
            }
        }.navigationTitle("Sessions")
    }
}

extension Studio {
    func reveal(_ folder: String, _ prompter: Prompter) async {
        if let u = try? destination.resolve(folder), FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.open(u) }
        else { await prompter.tell("Nothing copied yet", "The folder appears once the first clip is copied, and only while its drive is connected.") }
    }
}

private struct EventCard: View {
    let event: EventRecord
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    @State private var working = false

    var body: some View {
        let sets = studio.sets(event), live = sets.contains(where: \.active)
        Panel {
            Text(event.name).font(.headline)
            Text(event.started.formatted(date: .complete, time: .shortened) + (live ? ", recording now" : event.closed == nil ? ", on a break" : "")).foregroundStyle(Ink.muted)
            ForEach(sets) { g in
                Divider()
                HStack { Text(studio.title(g)).fontWeight(.semibold); Text(g.first.started.formatted(date: .omitted, time: .shortened)).foregroundStyle(Ink.muted) }
                ForEach(g.sessions) { s in ForEach(s.cameras.filter { $0.started || !$0.clips.isEmpty || g.sessions.count == 1 }) { CameraRow(session: s, c: $0) } }
                let files = g.sessions.flatMap { ($0.made ?? []) + ($0.sounds ?? []).compactMap(\.made) }.map(\.file)
                if !files.isEmpty { Text(files.joined(separator: "\n")).font(.callout.monospaced()).foregroundStyle(Ink.ok).textSelection(.enabled) }
            }
            Divider()
            if !live { Text(studio.status(event)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("EventStatus") }
            if let m = studio.making { Text(m + "…").foregroundStyle(Ink.warn) }
            HStack {
                Button("Show in Finder") { Task { await studio.reveal(event.folder, prompter) } }.accessibilityIdentifier("ShowEvent")
                Button("Add sound recording") { Task {
                    let p = NSOpenPanel()
                    p.allowedContentTypes = [.wav, .aiff, .mp3, .mpeg4Audio] + (UTType("org.xiph.flac").map { [$0] } ?? [])
                    guard await p.begin() == .OK, let u = p.url else { return }
                    working = true
                    let r = await studio.addSound(u, to: event)
                    working = false
                    await prompter.tell("Sound recording", r)
                } }.help("For a recording from any program. Studio finds the sets it belongs to by ear and cuts it for each.")
                Button("Edit files") { Task {
                    working = true
                    let r = await studio.writeEditFiles(event.id)
                    working = false
                    if let folder = r.folder {
                        if await prompter.ask("Files for your editor", r.message + "\n\nDaVinci Resolve: File > Import > Timeline.\nFinal Cut Pro: File > Import > XML.\nPremiere Pro: File > Import.", action: "Show in Finder", cancel: "Close") { NSWorkspace.shared.open(folder) }
                    } else { await prompter.tell("Files for your editor", r.message) }
                } }.accessibilityIdentifier("ExportForEditing")
                Menu("More") {
                    Button("Free up the phones") { Task {
                        guard await prompter.ask("Delete this footage from the phones?", "Only what is verified on your drive is deleted. Make sure the drive is safe first: after this its copy is the only one.", action: "Delete from phones", destructive: true) else { return }
                        await prompter.tell("Free up the phones", await studio.freePhones(event))
                    } }
                    Button("Make the finished files again") { Task {
                        guard await prompter.ask("Make the finished files again?", "Uses the names and options from Settings and the offsets entered here. The old files stay; delete them yourself when you do not need them.", action: "Make them again") else { return }
                        studio.makeAgain(event)
                    } }.disabled(!studio.canMakeAgain(event))
                    if event.closed != nil, studio.openEvent == nil { Button("Go on with this event") { studio.reopen(event) } }
                }.fixedSize()
                if working { ProgressView().controlSize(.small) }
            }.disabled(working || live)
        }
    }
}

private struct CameraRow: View {
    let session: SessionRecord, c: SessionCamera
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter

    var body: some View {
        let mine = studio.transferList.filter { $0.sessionId == session.id && $0.deviceId == c.deviceId }, safe = mine.filter { $0.state == .verified }.count, state = c.manifest?["state"].string
        VStack(alignment: .leading, spacing: 4) {
            Text("\(c.name): \(Readable.clock(mine.reduce(0) { $0 + Double($1.clip.durationMs) })), \(safe) of \(mine.count) segments verified"
                 + (c.startOffsetMs.map { String(format: ", first picture %+.0f ms ±%.0f", $0, c.clockUncertaintyMs ?? 0) } ?? "") + (c.heardOffsetMs != nil ? ", lined up by ear" : ""))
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
            Text("Footage stays on the phones after copying. Delete it there from the Sessions page when you are sure. Phones that send straight to this Mac clear themselves.").foregroundStyle(Ink.muted)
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
    @Environment(AppModel.self) private var model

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
                Text("Used to check that every phone has enough storage before you start. Counted for each set.").foregroundStyle(Ink.muted)
                Toggle("Turn the cameras on by themselves when I press Record all", isOn: $studio.settings.armAutomatically).accessibilityIdentifier("ArmAutomatically")
                Toggle("Ask before a pause", isOn: $studio.settings.askBeforePause).accessibilityIdentifier("AskBeforePause")
                Picker("Cameras next to each other", selection: $studio.settings.tileColumns) { Text("Automatic").tag(0); ForEach(1...4, id: \.self) { Text("\($0)").tag($0) } }.frame(maxWidth: 320)
                Toggle("Short tone with the sync cue, played by the phones", isOn: $studio.settings.cueSound)
                Toggle("Global shortcuts", isOn: Binding(get: { studio.settings.shortcuts }, set: { on in
                    if model.hotkeys.set(on) { studio.settings.shortcuts = on } else { studio.settings.shortcuts = false; Task { await prompter.tell("Shortcuts are taken", "Another app already uses one of these combinations.") } }
                }))
                Text(Hotkeys.help).foregroundStyle(Ink.muted)
            }
            Panel {
                Text("Alerts").font(.headline)
                Toggle("Sound for critical alerts", isOn: $studio.settings.alertSound)
                Toggle("No macOS notifications for warnings", isOn: $studio.settings.muteWarnings)
                Stepper("Battery warning below \(studio.settings.batteryWarning) %", value: $studio.settings.batteryWarning, in: 10...80, step: 5)
                Stepper("Battery critical below \(studio.settings.batteryCritical) %", value: $studio.settings.batteryCritical, in: 5...min(50, studio.settings.batteryWarning), step: 5)
                Stepper("Storage warning when less than \(studio.settings.storageMargin) minutes are left beyond the planned length", value: $studio.settings.storageMargin, in: 5...120, step: 5)
                Text("Critical problems always show in the window and as a notification.").foregroundStyle(Ink.muted)
            }
            Panel {
                Text("Copying").font(.headline)
                Toggle("Copy footage automatically after a session", isOn: $studio.settings.autoTransfer)
                Stepper("Phones copying at the same time: \(studio.settings.parallelTransfers)", value: $studio.settings.parallelTransfers, in: 1...4)
                Toggle("Copy finished files during a recording", isOn: $studio.settings.copyWhileRecording).accessibilityIdentifier("CopyWhileRecording")
                if studio.settings.copyWhileRecording {
                    Picker("At most, per phone", selection: $studio.settings.copyLimitMBps) { ForEach([0, 1, 3, 6, 12], id: \.self) { Text($0 == 0 ? "Automatic" : "\($0 * 8) Mb/s").tag($0) } }.frame(maxWidth: 320)
                    Text("The recording comes first: a phone stops copying when it is hot, low on battery or has dropped a frame, and catches up later. Try it for a full set length before you rely on it.").foregroundStyle(Ink.muted)
                }
                Button("Choose footage folder") { Task { await studio.pickDestination(prompter) } }
            }
            SoundPanel()
            FilesPanel()
            ObsPanel()
            UpdatePanel()
        }
        .navigationTitle("Settings")
    }
}

private struct SoundPanel: View {
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    @State private var testing = false

    var body: some View {
        @Bindable var studio = studio
        Panel {
            Text("Clean sound").font(.headline)
            Picker("Comes from", selection: $studio.settings.soundSource) { Text("The phones only").tag("off"); Text("Audacity 3, run by Studio").tag("audacity"); Text("A folder with recordings").tag("folder") }.frame(maxWidth: 380).accessibilityIdentifier("SoundSource")
            switch studio.settings.soundSource {
            case "audacity":
                Text("Studio starts and stops Audacity with the cameras, fetches each set, lines it up by ear and cuts it to the same length as the videos. Once: in Audacity 3, open Preferences > Modules, set mod-script-pipe to Enabled and restart Audacity. Audacity 4 cannot be run by other programs; use a folder with it, or install Audacity 3.7 next to it.").foregroundStyle(Ink.muted)
                Picker("During a break", selection: $studio.settings.soundThroughBreaks) { Text("Pause Audacity too").tag(false); Text("Keep Audacity recording").tag(true) }.frame(maxWidth: 380)
                HStack {
                    Button("Test Audacity") { Task { testing = true; let r = await studio.testSound(); testing = false; await prompter.tell(r.ok ? "Audacity is ready" : "Audacity is not ready", r.text) } }.disabled(testing || studio.recordingNow).accessibilityIdentifier("TestAudacity")
                    Link("Audacity 3.7", destination: URL(string: "https://github.com/audacity/audacity/releases/tag/Audacity-3.7.9")!)
                    if testing { ProgressView().controlSize(.small) }
                }
            case "folder":
                Text("Record with any program, for example Audacity 4 or Rekordbox: one recording for the whole evening, or one for each set. Save or export it into this folder, also days later. Studio finds the right one by ear, lines it up and cuts it for each set.").foregroundStyle(Ink.muted)
                Text(studio.settings.djFolder.isEmpty ? "No folder chosen yet." : studio.settings.djFolder).foregroundStyle(studio.settings.djFolder.isEmpty ? Ink.warn : Ink.muted).textSelection(.enabled)
                Button("Choose folder") { Task {
                    let p = NSOpenPanel()
                    (p.canChooseDirectories, p.canChooseFiles, p.prompt) = (true, false, "Look here")
                    if await p.begin() == .OK, let u = p.url { studio.chooseDjFolder(u) }
                } }.accessibilityIdentifier("ChooseDjFolder")
            default: Text("Only the sound of the phones is used.").foregroundStyle(Ink.muted)
            }
            Text("The phones always record their own sound too, so there is a second copy, and everything you say between songs.").foregroundStyle(Ink.muted)
        }
    }
}

private struct FilesPanel: View {
    @Environment(Studio.self) private var studio
    var body: some View {
        @Bindable var studio = studio
        let s = studio.settings, set = "\(s.setWord.isEmpty ? "Set" : s.setWord) 1", names = ["Decks", "Front"].map { FileNames.file(s.namePattern, event: s.lastSessionName.isEmpty ? "Session" : s.lastSessionName, set: set, camera: $0, at: Date()) + ".mp4" }
        Panel {
            Text("Finished files").font(.headline)
            Toggle("Prepare everything for editing by itself", isOn: $studio.settings.finishAutomatically).accessibilityIdentifier("FinishAutomatically")
            Toggle("One file per camera and set", isOn: $studio.settings.joinFiles).accessibilityIdentifier("JoinFiles")
            Text("The parts a phone records are joined without changing a single picture. All files of a set begin at the same moment and lie in one folder, ready to import.").foregroundStyle(Ink.muted)
            if s.joinFiles {
                Toggle("Keep the original parts too", isOn: $studio.settings.keepPieces)
                Text(s.keepPieces ? "They take the same space on the drive once more." : "Each part is deleted from the drive after the finished file was read back and checked.").foregroundStyle(Ink.muted)
            }
            LabeledContent("File names") { TextField("File names", text: $studio.settings.namePattern).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 260).accessibilityIdentifier("NamePattern") }
            LabeledContent("Word for a set") { TextField("Word for a set", text: $studio.settings.setWord).labelsHidden().textFieldStyle(.roundedBorder).frame(width: 120) }
            Text("Possible: \(FileNames.tokens)\nNow: \(names.joined(separator: ", "))").foregroundStyle(Ink.muted).textSelection(.enabled)
            Toggle("Timelines for DaVinci Resolve, Final Cut Pro and Premiere Pro", isOn: $studio.settings.editFiles)
        }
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
                Button("Save report with phone logs") { Task {
                    let p = NSSavePanel()
                    p.nameFieldStringValue = "DenCam-report.txt"
                    guard await p.begin() == .OK, let u = p.url else { return }
                    do { try Data((await studio.report(version: appVersion)).utf8).write(to: u) } catch { await prompter.tell("The report was not saved", error.localizedDescription) }
                } }
            }
            Panel { Text(studio.logLines.suffix(200).reversed().joined(separator: "\n")).font(.callout.monospaced()).foregroundStyle(Ink.muted).textSelection(.enabled) }
        }.navigationTitle("Diagnostics")
    }
}

private extension String { func ifEmpty(_ other: String) -> String { isEmpty ? other : self } }
