import DenCamCore
import DenCamStudioKit
import SwiftUI

struct MainView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case cameras = "Cameras", sessions = "Sessions", transfers = "Transfers", settings = "Settings", diagnostics = "Diagnostics"
        var id: Self { self }
        var icon: String { switch self { case .cameras: "video"; case .sessions: "folder"; case .transfers: "arrow.down.to.line"; case .settings: "gearshape"; case .diagnostics: "waveform.path.ecg" } }
    }
    @Environment(Studio.self) private var studio
    @State private var tab: Tab? = .cameras
    @State private var prompter = Prompter()
    @State private var viaShortcut = false
    @Environment(AppModel.self) private var model

    var body: some View {
        let open = studio.transfers.values.filter { ![.verified, .paused].contains($0.state) }.count
        NavigationSplitView {
            List(Tab.allCases, selection: $tab) { t in
                Label(t.rawValue, systemImage: t.icon).badge(t == .transfers ? open : 0).accessibilityIdentifier("Nav" + t.rawValue)
            }.navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 240)
        } detail: {
            switch tab ?? .cameras {
            case .cameras: CamerasView()
            case .sessions: SessionsView()
            case .transfers: TransfersView()
            case .settings: SettingsView()
            case .diagnostics: DiagnosticsView()
            }
        }
        .toolbarBackground(Ink.base, for: .windowToolbar)
        .environment(prompter)
        .sheet(item: $prompter.current) { PromptSheet(prompt: $0).environment(prompter) }
        .overlay { if let at = studio.cueAt { CueOverlay(at: at) } }
        .onChange(of: model.shortcut?.count) { viaShortcut = true; tab = .cameras }
        // Studio stays behind Rekordbox unless it needs an answer.
        .onChange(of: prompter.current?.id) { _, id in if viaShortcut, id != nil { NSApp.activate(); viaShortcut = false } }
    }
}

struct CamerasView: View {
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    @State private var selected: String?
    @State private var pairing = false
    @State private var busy = false
    @State private var name = ""
    @State private var handled = 0
    @State private var naming = false
    @State private var setupName = ""
    @State private var setName = ""
    @Environment(AppModel.self) private var model

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in content(Clock.now) }
            .background(Ink.base)
            .navigationTitle("Cameras")
            .sheet(isPresented: $pairing) { PairSheet() }
            .onAppear { name = studio.settings.lastSessionName }
            .onChange(of: model.shortcut?.count, initial: true) { _, n in
                guard let s = model.shortcut, let n, n > handled else { return }
                handled = n
                switch s.which {
                case .record: if studio.activeSession == nil { run { await record() } }
                case .pause: if studio.activeSession != nil { run { await self.pause() } }
                case .stop: if studio.activeSession != nil || studio.paused != nil { run { await stop() } }
                }
            }
            .alert("Save this setup", isPresented: $naming) {
                TextField("Name", text: $setupName)
                Button("Save") { let n = setupName.trimmingCharacters(in: .whitespaces); if !n.isEmpty { studio.saveSetup(n) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Keeps lens, zoom, format and audio of every connected camera, for example under the name of the venue.") }
    }

    private var setups: some View {
        Menu("Setups") {
            ForEach(studio.settings.setups) { s in Button("Apply \(s.name)") { run { await prompter.tell("Setup \(s.name)", await studio.apply(s)) } } }
            if !studio.settings.setups.isEmpty { Divider() }
            Button("Save current setup") { setupName = name; naming = true }.disabled(!studio.cameras.contains { $0.state != nil })
            if !studio.settings.setups.isEmpty { Menu("Delete") { ForEach(studio.settings.setups) { s in Button(s.name) { studio.settings.setups.removeAll { $0.name == s.name } } } } }
        }.fixedSize().disabled(busy || studio.recordingNow).help("Lens, zoom and format of every camera, saved for next time")
    }

    private func cue() async {
        guard await prompter.ask("Show the sync cue?", "All armed phones and this screen count down for four seconds, then flash white together\(studio.settings.cueSound ? " with a short tone" : ""). Do it once after Record all and before the set, with the phones or this screen in view of the cameras.", action: "Start countdown") else { return }
        let r = await studio.syncCue(sound: studio.settings.cueSound)
        await prompter.tell("Sync cue", r + (studio.activeSession == nil ? "\n\nNothing was recording, so this was only a rehearsal." : "\n\nThe moment is marked in the files for your editor."))
    }

    @ViewBuilder private func content(_ now: Int64) -> some View {
        VStack(spacing: 14) {
            header(now)
            ForEach(studio.alerts.active.filter { !$0.acknowledged && $0.severity == .critical }.prefix(3)) { a in
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Ink.rec)
                    Text(a.source).fontWeight(.semibold)
                    Text(a.message)
                    Spacer()
                    Button("Acknowledge") { studio.alerts.acknowledge(a.key) }
                }.padding(12).background(Ink.rec.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
            }
            if let p = studio.packUp {
                let pause = studio.paused != nil
                HStack(spacing: 10) {
                    Image(systemName: p.done ? "checkmark.circle.fill" : "arrow.down.circle").foregroundStyle(p.done ? Ink.ok : Ink.warn)
                    Text(pause ? (p.done ? "Everything so far is safe" : "Break") : studio.footageHere ? "You can pack up" : "Do not pack up yet").fontWeight(.semibold).fixedSize()
                    Text(p.text)
                    Spacer()
                    if let e = studio.eventList.first(where: { !studio.sets($0).isEmpty }) { Button("Show files") { Task { await studio.reveal(e.folder, prompter) } }.accessibilityIdentifier("ShowFiles") }
                }.padding(12).background((p.done ? Ink.ok : Ink.warn).opacity(0.14), in: RoundedRectangle(cornerRadius: 10)).accessibilityElement(children: .contain).accessibilityIdentifier("PackUp")
            }
            if studio.cameras.isEmpty {
                VStack(spacing: 12) {
                    Text("Add your first camera").font(.title.weight(.semibold))
                    Text("Put the phone and this Mac on the same Wi-Fi. Open DenCam on the phone, then scan the code Studio shows you. You only do this once per phone.").foregroundStyle(Ink.muted).multilineTextAlignment(.center).frame(maxWidth: 420)
                    Button("Add camera") { pairing = true }.buttonStyle(.borderedProminent).controlSize(.large)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 14) {
                    grid(now)
                    if let c = studio.camera(selected ?? "") { Inspector(camera: c) { selected = nil }.id(c.deviceId).frame(width: 330) }
                }
            }
        }.padding(16)
    }

    private func header(_ now: Int64) -> some View {
        let session = studio.activeSession, cameras = studio.cameras, pause = studio.paused, group = session.flatMap(studio.group)
        let ready = cameras.filter { [.ready, .complete].contains($0.recState) && $0.link(now) == .online }.count, open = cameras.filter { $0.link(now) == .online }.count
        let recording = cameras.filter { $0.recState == .recording && $0.link(now) != .offline }.count, expected = studio.expected.count
        // The longest duration a phone reports; Studio does not run a clock of its own.
        let running = Set(studio.activeSessions.map(\.id)), elapsed = cameras.filter { running.contains($0.sessionId ?? "") }.compactMap { $0.state?["recording"]["elapsedMs"].double }.max() ?? 0
        return Panel {
            HStack(spacing: 12) {
                if let session {
                    Text(session.name).font(.title3.weight(.semibold)).lineLimit(1)
                    if let group { Text(studio.title(group)).font(.title3).foregroundStyle(Ink.muted).lineLimit(1).accessibilityIdentifier("SetTitle") }
                    Text(Readable.clock(elapsed)).font(.system(size: 26, weight: .bold, design: .monospaced)).foregroundStyle(Ink.rec).fixedSize()
                    Text("\(recording) of \(expected) cameras recording").lineLimit(1).fixedSize().foregroundStyle(recording == expected ? Ink.text : Ink.rec)
                } else if let pause {
                    Text(pause.name).font(.title3.weight(.semibold)).lineLimit(1)
                    Text("Break after \(studio.sets(pause).last.map(studio.title) ?? "")").foregroundStyle(Ink.warn).lineLimit(1).fixedSize().accessibilityIdentifier("OnBreak")
                    TextField("Name of the next set", text: $setName, prompt: Text("Name of \(studio.setWord.lowercased()) \(studio.nextSet(pause)), if you like")).labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large).frame(maxWidth: 220).accessibilityIdentifier("SetName")
                } else {
                    TextField("Session name", text: $name).textFieldStyle(.roundedBorder).controlSize(.large).frame(maxWidth: 260).onSubmit { studio.settings.lastSessionName = name }
                    if !cameras.isEmpty { Text("\(ready) of \(cameras.count) cameras ready").foregroundStyle(ready == cameras.count ? Ink.ok : Ink.warn).help(ready < open ? "Record all turns on the cameras that are off, on every phone that shows DenCam." : "") }
                }
                Spacer(minLength: 8)
                if session == nil {
                    Button("Add camera") { pairing = true }.accessibilityIdentifier("AddCamera")
                    Button("Check cameras") { run { await check() } }.disabled(busy || !cameras.contains(where: \.connected)).accessibilityIdentifier("CheckCameras")
                    if pause != nil { Button("Finish") { run { await stop() } }.disabled(busy).accessibilityIdentifier("FinishEvent") }
                    Button { run { await record() } } label: { Text(pause.map { "Record \(studio.setWord.lowercased()) \(studio.nextSet($0))" } ?? "Record all").fontWeight(.semibold).frame(minWidth: 84) }
                        .buttonStyle(.borderedProminent).tint(Ink.rec).disabled(busy || (studio.settings.armAutomatically ? open : ready) == 0).accessibilityIdentifier("RecordAll")
                } else {
                    Button("Add camera") { pairing = true }.accessibilityIdentifier("AddCamera")
                    Button { run { await self.pause() } } label: { Text("Pause").fontWeight(.semibold).frame(minWidth: 70) }.disabled(busy).help("Ends this set on every phone. The next one goes into the same folder.").accessibilityIdentifier("PauseAll")
                    Button { run { await stop() } } label: { Text("Stop all").fontWeight(.semibold).frame(minWidth: 84) }.buttonStyle(.borderedProminent).tint(Ink.rec).disabled(busy).accessibilityIdentifier("RecordAll")
                }
            }.controlSize(.large)
            HStack(spacing: 20) {
                Button { Task { await studio.pickDestination(prompter) } } label: { Text(studio.destinationText).lineLimit(1).truncationMode(.middle) }.buttonStyle(.link)
                Text(verbatim: LocalAddress.all().first.map { "\($0.interface): \($0.ip):\(String(studio.port))" } ?? "No network. Join the camera Wi-Fi.").foregroundStyle(Ink.muted).fixedSize()
                if let t = studio.soundText { Label(t.text, systemImage: "waveform").foregroundStyle(t.good ? Ink.ok : Ink.warn).lineLimit(1).accessibilityIdentifier("SoundStatus") }
                Spacer(minLength: 0)
                if studio.settings.obs.enabled { ObsMenu() }
                setups
                Button("Sync cue") { run { await cue() } }.disabled(busy || studio.cueCameras.isEmpty).accessibilityIdentifier("SyncCue")
            }.font(.callout)
            if let p = studio.serverProblem { Text(p).font(.callout).foregroundStyle(Ink.rec) }
        }
    }

    private func grid(_ now: Int64) -> some View {
        GeometryReader { g in
            let most = studio.cameras.count <= 1 ? 1 : studio.cameras.count <= 4 ? 2 : 4, wanted = studio.settings.tileColumns
            let columns = wanted > 0 ? min(wanted, max(1, studio.cameras.count)) : min(max(Int(g.size.width / 280), 1), most)
            let rows = (studio.cameras.count + columns - 1) / columns, width = (g.size.width - CGFloat(columns - 1) * 12) / CGFloat(columns)
            let height = min(width * 9 / 16 + 74, max(230, (g.size.height - CGFloat(rows - 1) * 12) / CGFloat(rows)))
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns), spacing: 12) {
                    ForEach(studio.cameras) { c in
                        Button { selected = selected == c.deviceId ? nil : c.deviceId } label: { Tile(camera: c, alert: studio.alerts.active.first { $0.key.hasPrefix(c.deviceId) }, selected: selected == c.deviceId, now: now) }
                            .buttonStyle(.plain).frame(height: height)
                    }
                }
            }
        }
    }

    private func run(_ work: @escaping () async -> Void) { guard !busy else { return }; busy = true; Task { await work(); busy = false } }

    private func describe(_ report: [(Camera, Outcome)]) -> String {
        report.map { c, o in
            let issues = o.data["issues"].array.map { "   \($0["severity"].string == "critical" ? "Must fix" : "Check"): \($0["message"].string ?? "")" }
            return (["\(c.name): \(!o.ok ? o.message ?? "no answer" : o.data["ready"].bool == true ? "ready" : "not ready")"] + issues).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func check() async {
        if studio.settings.armAutomatically { await studio.wake(studio.cameras) }
        let r = await studio.preflight(studio.cameras), sound = studio.settings.soundSource == "audacity" ? await studio.testSound() : nil
        await prompter.tell(r.allSatisfy { $0.1.data["ready"].bool == true } && sound?.ok != false ? "Everything is ready" : "Something needs attention", describe(r) + (sound.map { "\n\nAudacity: \($0.text)" } ?? ""))
    }

    private func pause() async {
        if studio.settings.askBeforePause {
            guard await prompter.ask("Pause all cameras?", "Every camera finishes this set. The phones stay connected, and the next set goes into the same folder.", action: "Pause", cancel: "Keep recording") else { return }
        }
        await report(await studio.stop())
    }

    private func stop() async {
        guard studio.activeSession != nil else {
            guard let e = studio.paused else { return }
            guard await prompter.ask("Finish \(e.name)?", "No more sets are added. Studio then completes the folder and tells you when you can pack up.", action: "Finish", cancel: "Not yet") else { return }
            return studio.finishEvent()
        }
        guard await prompter.ask("Stop all cameras?", "Every connected camera finishes its last segment, and the evening is over. What is not copied yet then goes to your drive.", action: "Stop all", cancel: "Keep recording", destructive: true) else { return }
        await report(await studio.stopAll())
    }

    private func report(_ s: SessionRecord?) async {
        guard let s else { return }
        if s.active {
            let missing = s.cameras.filter { $0.started && !$0.stopConfirmed }.map(\.name).joined(separator: ", ")
            if await prompter.ask("Stop is not confirmed", "No confirmation from \(missing). Stop it on the phone, or bring it back into range and Studio stops it by itself.", action: "Close session anyway", cancel: "Keep waiting") { studio.forceClose() }
        } else if case let bad = s.cameras.filter({ !$0.stopMessage.isEmpty }), !bad.isEmpty { await prompter.tell("Stopped, with problems", bad.map { "\($0.name): \($0.stopMessage)" }.joined(separator: "\n")) }
    }

    private func record() async {
        if studio.paused == nil { studio.settings.lastSessionName = name }
        if studio.settings.armAutomatically { await studio.wake(studio.cameras) }
        let report = await studio.preflight(studio.cameras), good = report.filter { $0.1.data["ready"].bool == true }.map(\.0)
        guard !good.isEmpty else { return await prompter.tell("No camera can record", describe(report)) }
        if good.count < report.count {
            guard await prompter.ask("Record with \(good.count) of \(report.count) cameras?", describe(report.filter { r in !good.contains { $0 === r.0 } }), action: "Record anyway") else { return }
        }
        let s = await studio.record(name, good, title: studio.paused == nil ? "" : setName), failed = s.cameras.filter { !$0.started }
        if s.active { setName = "" }
        guard !failed.isEmpty else { return }
        let text = failed.map { "\($0.name): \($0.startMessage)" }.joined(separator: "\n")
        if !s.active { await prompter.tell("Nothing is recording", text) }
        else if await !prompter.ask("\(failed.count) camera\(failed.count == 1 ? "" : "s") did not start", text + "\n\nThe other cameras are recording.", action: "Continue without", cancel: "Stop all") { await studio.stop() }
    }
}

struct Tile: View {
    @Environment(Studio.self) private var studio
    let camera: Camera, alert: StudioAlert?, selected: Bool, now: Int64

    /// The phone's condition, and for a phone that sends straight here how far behind it is.
    private var line: String {
        guard camera.direct else { return camera.healthLine }
        let s = studio.waitingSeconds(camera)
        return (s > 0 ? "Straight here, \(s) s waiting   " : "Sends straight here   ") + camera.healthLine
    }

    var body: some View {
        let label = camera.label(now), link = camera.link(now), age = camera.previewAt == 0 ? 0 : now - camera.previewAt
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                Color.black
                LivePicture(camera: camera)
                if link != .online {
                    Color.black.opacity(0.65)
                    VStack(spacing: 4) {
                        Text(camera.lastHeard == 0 ? "Open DenCam on this phone" : "Last heard \((now - camera.lastHeard) / 1000) s ago")
                        if link == .offline, camera.busy { Text("It was recording and keeps recording on its own").foregroundStyle(Ink.muted) }
                    }.multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack {
                    HStack(spacing: 7) { Circle().fill(label.color).frame(width: 9, height: 9); Text(label.text).fontWeight(.semibold).monospacedDigit().foregroundStyle(label.color == Ink.muted ? Ink.text : label.color) }
                        .padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
                    Spacer()
                    if camera.simulated { Text("Simulated").fontWeight(.semibold).foregroundStyle(.black).padding(.horizontal, 8).padding(.vertical, 4).background(Ink.warn, in: RoundedRectangle(cornerRadius: 6)) }
                }.padding(8)
                if age > 2000, link != .offline { Text("Picture is \(age / 1000) s old").padding(6).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6)).foregroundStyle(Ink.warn).padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading) }
            }.clipped()
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text(camera.name).font(.headline).lineLimit(1); Spacer(); Text(camera.format?.label ?? "").foregroundStyle(Ink.muted) }
                Text(alert?.message ?? line).font(.callout).lineLimit(1).foregroundStyle(alert.map { $0.severity == .critical ? Ink.rec : Ink.warn } ?? Ink.muted).help(alert.map { "\($0.message)\n\(line)" } ?? line)
            }.padding(12)
        }
        .background(Ink.panel).clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Ink.text : camera.recState == .recording && link == .online ? Ink.rec : Ink.line, lineWidth: 2))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(camera.name), \(label.text)\(alert.map { ", " + $0.message } ?? "")")
    }
}

struct PairSheet: View {
    @Environment(Studio.self) private var studio
    @Environment(\.dismiss) private var dismiss
    @State private var addresses = LocalAddress.all()
    @State private var choice = 0
    @State private var offer: PairingOffer?
    @State private var before: [String: Date] = [:]
    @State private var copied = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let added = studio.cameras.first { before[$0.deviceId] != $0.paired.pairedAt }
            VStack(alignment: .leading, spacing: 14) {
                Text("Add a camera").font(.title2.weight(.semibold))
                if addresses.isEmpty { Text("This Mac is not on a network. Join the same Wi-Fi as your phones, then try again.").foregroundStyle(Ink.warn) }
                else if let added, offer != nil { Label("\(added.name) is paired. It reconnects by itself from now on.", systemImage: "checkmark.circle.fill").foregroundStyle(Ink.ok) }
                else if let o = offer {
                    Text("On the phone, open DenCam, go to Setup and choose Scan code.")
                    if let qr = Self.code(o.uri) { Image(nsImage: qr).interpolation(.none).resizable().frame(width: 240, height: 240).padding(12).background(.white, in: RoundedRectangle(cornerRadius: 10)).frame(maxWidth: .infinity).accessibilityLabel("Pairing code") }
                    if addresses.count > 1 { Picker("Network shared with the phones", selection: $choice) { ForEach(addresses.indices, id: \.self) { Text("\(addresses[$0].interface), \(addresses[$0].ip)").tag($0) } } }
                    Text("Or choose Enter by hand on the phone and compare the ID:").foregroundStyle(Ink.muted)
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                        GridRow { Text("Address"); Text("\(addresses[choice].ip):\(String(studio.port))") }
                        GridRow { Text("Code"); Text("\(o.code.prefix(4))-\(o.code.dropFirst(4))") }
                        GridRow { Text("ID"); Text(DenCam.shortFingerprint(studio.fingerprint)) }
                    }.font(.body.monospaced()).textSelection(.enabled)
                    Text("Waiting for the phone. This code works once and expires in \(Readable.clock(o.expires.timeIntervalSinceNow * 1000)).").foregroundStyle(Ink.muted)
                }
                HStack {
                    if let o = offer, added == nil { Button(copied ? "Copied" : "Copy link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(o.uri, forType: .string); copied = true }.accessibilityIdentifier("CopyPairLink") }
                    Spacer()
                    Button(added != nil && offer != nil ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("ClosePairing")
                }
            }
            .onChange(of: offer == nil || (offer!.expires < Date() && added == nil), initial: true) { _, stale in if stale { renew() } }
        }
        .padding(22).frame(width: 460)
        .onAppear { before = Dictionary(uniqueKeysWithValues: studio.cameras.map { ($0.deviceId, $0.paired.pairedAt) }) }
        .onChange(of: choice) { renew() }
        .onDisappear { studio.pairing.withdraw() }
    }

    private func renew() {
        guard !addresses.isEmpty else { return }
        // The chosen network goes first, the others follow as fallbacks.
        let hosts = [addresses[choice].ip] + addresses.indices.filter { $0 != choice }.map { addresses[$0].ip }
        offer = studio.pairing.create(hosts: hosts, port: studio.port, fingerprint: studio.fingerprint, name: studio.settings.name)
        copied = false
    }

    private static func code(_ text: String) -> NSImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(text.utf8), "inputCorrectionLevel": "M"]), let out = f.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: out), image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
