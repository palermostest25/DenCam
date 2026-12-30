import AVFoundation
import DenCamCameraKit
import DenCamCore
import SwiftUI

enum Ink {
    static let base = Color(red: 0.047, green: 0.055, blue: 0.067), panel = Color(red: 0.086, green: 0.098, blue: 0.118)
    static let text = Color(red: 0.95, green: 0.957, blue: 0.969), muted = Color(red: 0.604, green: 0.639, blue: 0.686)
    static let rec = Color(red: 1, green: 0.263, blue: 0.22), ok = Color(red: 0.298, green: 0.816, blue: 0.541), warn = Color(red: 0.961, green: 0.722, blue: 0.239)
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { VStack(alignment: .leading, spacing: 10) { content }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(Ink.panel, in: RoundedRectangle(cornerRadius: 16)) }
}

struct Page<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 12) { content }.padding(16).frame(maxWidth: 640).frame(maxWidth: .infinity) }.background(Ink.base).scrollDismissesKeyboard(.interactively)
    }
}

struct Note: View {
    let text: String, color: Color
    init(_ t: String, _ c: Color = Ink.muted) { text = t; color = c }
    var body: some View { Text(text).font(.subheadline).foregroundStyle(color).fixedSize(horizontal: false, vertical: true) }
}

struct Fact: View {
    let name: String, value: String, color: Color
    init(_ n: String, _ v: String, _ c: Color = Ink.text) { name = n; value = v; color = c }
    var body: some View { HStack(alignment: .firstTextBaseline) { Text(name).foregroundStyle(Ink.muted); Spacer(); Text(value).foregroundStyle(color).multilineTextAlignment(.trailing) }.accessibilityElement(children: .combine) }
}

struct Big: View {
    let title: String, color: Color, action: () -> Void
    init(_ t: String, _ c: Color = Ink.text, _ a: @escaping () -> Void) { title = t; color = c; action = a }
    var body: some View {
        Button(action: action) { Text(title).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 10).foregroundStyle(color == Ink.text ? Ink.base : .white) }.buttonStyle(.borderedProminent).tint(color)
    }
}

extension RecState {
    var label: String {
        switch self {
        case .notArmed: "Not armed"
        case .preview: "Starting camera"
        case .preflightBlocked: "Needs attention"
        case .ready: "Ready"
        case .startPending: "Starting"
        case .recording: "Recording"
        case .stopPending, .finalising: "Saving"
        case .complete: "Saved"
        case .interrupted: "Interrupted"
        case .error: "Camera problem"
        }
    }
    var tint: Color {
        switch self {
        case .ready, .complete: Ink.ok
        case .notArmed, .preview: Ink.muted
        case .startPending, .stopPending, .finalising, .preflightBlocked: Ink.warn
        case .recording, .interrupted, .error: Ink.rec
        }
    }
}

struct RootView: View {
    @Environment(CameraController.self) private var c
    @Binding var offer: PairOffer?
    @State private var tab = 0
    @State private var stand = false

    var body: some View {
        Group {
            if !c.settings.onboarded { Welcome() }
            else {
                TabView(selection: $tab) {
                    Home(stand: $stand) { tab = 2 }.tabItem { Label("Camera", systemImage: "video") }.tag(0)
                    Recordings().tabItem { Label("Recordings", systemImage: "film.stack") }.tag(1)
                    Setup().tabItem { Label("Setup", systemImage: "gearshape") }.tag(2)
                }
            }
        }
        .foregroundStyle(Ink.text)
        .overlay { if !stand, let cue = c.cue { CueScreen(cue: cue) } }
        .fullScreenCover(isPresented: $stand) { StandMode { stand = false }.overlay { if let cue = c.cue { CueScreen(cue: cue) } } }
        .sheet(item: Binding(get: { stand || !c.settings.onboarded ? nil : offer.map(Offered.init) }, set: { if $0 == nil { offer = nil } })) { Approve(offer: $0.offer) }
        .onChange(of: c.armed, initial: true) { _, on in UIApplication.shared.isIdleTimerDisabled = on; if !on { stand = false } }
    }
}

/// Countdown, then a white screen for every camera and eye to see. Brightness goes back to what it was.
struct CueScreen: View {
    let cue: Cue
    @State private var before: CGFloat?
    private var screen: UIScreen? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.05)) { _ in
            VStack(spacing: 8) {
                Text("\(max(1, Int((Double(cue.at - Mono.now) / 1000).rounded(.up))))").font(.system(size: 160, weight: .bold, design: .rounded)).monospacedDigit()
                Text("Sync flash").font(.title2)
            }.opacity(cue.flash ? 0 : 1)
        }
        .foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity).background(cue.flash ? .white : .black).ignoresSafeArea()
        .accessibilityIdentifier("SyncCue")
        .onAppear { before = screen?.brightness; screen?.brightness = 1 }
        .onDisappear { if let before { screen?.brightness = before } }
    }
}

struct Offered: Identifiable { let offer: PairOffer; var id: String { offer.token } }

// MARK: First run

struct Welcome: View {
    @Environment(CameraController.self) private var c
    @State private var name = ""
    @State private var camera = false

    var body: some View {
        Page {
            Text("Set up this camera").font(.largeTitle.weight(.semibold)).padding(.top, 20)
            Note("You do this once. After that, open DenCam and it joins your Studio by itself.")
            Panel {
                Text("Name").font(.headline)
                TextField("Name", text: $name).textFieldStyle(.roundedBorder).submitLabel(.done).accessibilityIdentifier("CameraName")
                Note("Shown in Studio, for example Decks or Front wide")
            }
            Panel { Text("Permissions").font(.headline); Permissions { camera = c.facts.cameraAllowed } }
            Panel {
                Text("What Studio may do").font(.headline)
                Note("Your paired Studio can start and stop recordings, change camera settings and copy recordings while DenCam is open. It cannot see your screen or other files. You can always stop from this phone.")
            }
            Panel {
                Text("Keep DenCam on screen").font(.headline)
                Note("iOS stops the camera when you leave the app, lock the phone or answer a call. Turn on a Focus such as Do Not Disturb before a show. Finished segments are safe if it happens.")
            }
            Big("Finish setup") { c.update { $0.name = String(name.trimmingCharacters(in: .whitespaces).prefix(40)); $0.onboarded = true }; c.arm() }
                .disabled(!camera || name.trimmingCharacters(in: .whitespaces).isEmpty)
            if !camera { Note("Allow the camera to continue.") }
        }.onAppear { name = c.settings.name; camera = c.facts.cameraAllowed }
    }
}

struct Permissions: View {
    var changed: () -> Void = {}
    @Environment(CameraController.self) private var c
    @Environment(\.scenePhase) private var phase
    @State private var version = 0
    @AppStorage("askedLocalNetwork") private var asked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            row("Camera", "Required to record", .video)
            row("Microphone", "Optional. Scratch audio helps line up the angles", .audio)
            line("Local network", "Finds and talks to your Studio. iOS asks once") {
                switch c.client.localNetworkAllowed {
                case true?: Text("Allowed").foregroundStyle(Ink.ok)
                case false?: settings
                // iOS does not tell apps the answer; it is known once a Studio is found or access is refused.
                case nil where asked: Text("Asked").foregroundStyle(Ink.muted)
                default: Button("Allow") { c.client.askForLocalNetwork(); asked = true }.buttonStyle(.bordered).accessibilityIdentifier("AllowNetwork")
                }
            }
        }
        .id(version)
        .onChange(of: phase) { version += 1; changed() }
    }

    private var settings: some View { Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }.buttonStyle(.bordered) }

    private func line<V: View>(_ title: String, _ why: String, @ViewBuilder _ trailing: () -> V) -> some View {
        HStack { VStack(alignment: .leading, spacing: 2) { Text(title); Note(why) }; Spacer(minLength: 12); trailing() }
    }

    private func row(_ title: String, _ why: String, _ type: AVMediaType) -> some View {
        line(title, why) {
            switch AVCaptureDevice.authorizationStatus(for: type) {
            case .authorized: Text("Allowed").foregroundStyle(Ink.ok)
            case .notDetermined: Button("Allow") { Task { _ = await AVCaptureDevice.requestAccess(for: type); version += 1; changed(); c.setVisible(true) } }.buttonStyle(.bordered).accessibilityIdentifier("Allow" + title)
            default: settings
            }
        }
    }
}

// MARK: Camera

struct Home: View {
    @Environment(CameraController.self) private var c
    @Binding var stand: Bool
    let setup: () -> Void
    @State private var ask = false

    var body: some View {
        Page {
            HStack(alignment: .firstTextBaseline) { Text(c.settings.name).font(.title2.weight(.semibold)); Spacer(); Text(c.settings.format.label).foregroundStyle(Ink.muted) }
            Panel {
                HStack(spacing: 12) {
                    Circle().fill(c.state.tint).frame(width: 16, height: 16)
                    Text(c.state.label).font(.title.weight(.semibold)).foregroundStyle(c.state.tint).accessibilityIdentifier("State")
                    if c.state.busy { Text(Readable.clock(Double(c.elapsedMs))).font(.title.monospacedDigit()) }
                }
                if let e = c.error { Note(e.message, Ink.warn); if !c.state.busy { Button("Dismiss") { c.dismissError() }.buttonStyle(.bordered) } }
                if let d = signedUntil, d.timeIntervalSinceNow < 30 * 86_400 { Note("DenCam stops opening after \(d.formatted(date: .long, time: .omitted)). Install a freshly signed build.", Ink.warn) }
                ForEach(c.issues.filter { $0.code != "NOT_ARMED" }) { Note($0.message, $0.critical ? Ink.rec : Ink.warn) }
            }
            if c.armed { LivePicture() }
            actions
            Panel {
                switch c.client.link {
                case .connected: Fact("Studio", "\(c.studio?.name ?? "Studio") connected", Ink.ok)
                case .searching: Fact("Studio", "Looking for \(c.studio?.name ?? "Studio")", Ink.warn); Note("Both devices must be on the same Wi-Fi. Recording works without Studio.")
                case .refused(let why): Fact("Studio", "Refused", Ink.rec); Note(why); Button("Pair again", action: setup).buttonStyle(.bordered)
                case .notPaired: Fact("Studio", "Not paired", Ink.warn); Button("Pair with Studio", action: setup).buttonStyle(.bordered)
                }
                let battery = c.facts.batteryPercent, charging = c.facts.charging == true
                Fact("Battery", (battery.map { "\($0) %" } ?? "Unknown") + (charging ? ", charging" : ""), (battery ?? 100) < 20 && !charging ? Ink.warn : Ink.text)
                Fact("Free space", Readable.size(Double(c.freeBytes)) + (c.minutesLeft.map { ", about " + Readable.minutes($0) } ?? ""))
                Fact("Temperature", CameraController.thermal.capitalized, ["serious", "critical"].contains(CameraController.thermal) ? Ink.rec : Ink.text)
                if c.stats.dropped > 0 { Fact("Dropped frames", "\(c.stats.dropped)", Ink.warn) }
                if c.settings.direct {
                    let waiting = c.sessions.reduce(0) { n, s in n + s.present.filter { !s.verified.contains($0.clipId) }.count }
                    Fact("Straight to Studio", waiting == 0 ? "nothing waiting" : "\(waiting) files waiting", waiting > 4 ? Ink.warn : Ink.text)
                } else if !c.client.uploads.isEmpty { Fact("Copying to Studio", "\(c.client.uploads.count) active") }
            }
        }
        .alert("Stop this camera?", isPresented: $ask) {
            Button("Stop", role: .destructive) { c.stopLocal() }
            Button("Keep recording", role: .cancel) {}
        } message: { Text("Other cameras keep recording. What was recorded so far is saved.") }
    }

    @ViewBuilder private var actions: some View {
        if c.state == .recording || c.state == .startPending {
            Big("Stop recording", Ink.rec) { ask = true }
            Button { stand = true } label: { Text("Dim for the stand").frame(maxWidth: .infinity) }.buttonStyle(.bordered).controlSize(.large)
        } else if c.state.busy { Note("Finishing the last segment. Keep the app open.") }
        else if c.armed {
            Big("Dim for the stand") { stand = true }
            HStack {
                Button { c.startLocal("Local recording") } label: { Text("Record here").frame(maxWidth: .infinity) }.disabled(c.state != .ready && c.state != .complete)
                Button { c.disarm() } label: { Text("Turn camera off").frame(maxWidth: .infinity) }
            }.buttonStyle(.bordered).controlSize(.large)
        } else { Big("Arm camera") { c.arm() } }
    }
}

/// The same reduced picture Studio gets. Attaching a second preview output would reconfigure the running camera.
struct LivePicture: View {
    @Environment(CameraController.self) private var c
    var body: some View {
        let turned = c.rotation % 180 != 0
        GeometryReader { g in
            if let p = c.picture, let image = UIImage(data: p.jpeg) {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: turned ? g.size.height : g.size.width, height: turned ? g.size.width : g.size.height)
                    .rotationEffect(.degrees(Double(c.rotation))).position(x: g.size.width / 2, y: g.size.height / 2).accessibilityLabel("Live preview")
            } else { Note("Waiting for the camera").frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.aspectRatio(turned ? 5 / 4 : 16 / 9, contentMode: .fit).background(.black).clipShape(RoundedRectangle(cornerRadius: 16))
    }
}

/// Nearly black, never locks, and needs a deliberate hold to stop. Brightness returns when it closes.
struct StandMode: View {
    let leave: () -> Void
    @Environment(CameraController.self) private var c
    @Environment(\.scenePhase) private var phase
    @State private var before: CGFloat?
    @State private var progress = 0.0
    @State private var holding: Task<Void, Never>?

    private var screen: UIScreen? { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first }
    private var recording: Bool { c.state == .recording }
    private func dim() { guard before == nil, let s = screen else { return }; before = s.brightness; s.brightness = 0.02 }
    private func restore() { if let b = before { screen?.brightness = b; before = nil } }
    private func act() { recording ? c.stopLocal() : leave() }

    var body: some View {
        let action = recording ? "Hold for 2 seconds to stop recording" : "Hold for 2 seconds to leave"
        VStack(spacing: 12) {
            Text(c.settings.name).foregroundStyle(Ink.muted)
            HStack(spacing: 12) {
                Circle().fill(c.state.tint).frame(width: 18, height: 18)
                Text(recording ? "REC " + Readable.clock(Double(c.elapsedMs)) : c.state.label).font(.system(size: 38, weight: .bold, design: .monospaced)).minimumScaleFactor(0.5).lineLimit(1).foregroundStyle(c.state.tint)
            }
            if let m = c.error?.message ?? c.issues.first?.message { Text(m).foregroundStyle(Ink.warn).multilineTextAlignment(.center) }
            Note("\(c.facts.batteryPercent.map { "\($0) %" } ?? "Battery unknown")   \(Readable.size(Double(c.freeBytes))) free")
            if progress > 0 { ProgressView(value: min(1, progress)).tint(Ink.rec).frame(maxWidth: 240).padding(.top, 32) } else { Note(action).padding(.top, 32) }
        }
        .padding(24)
        // Small drift protects OLED panels during long sets.
        .offset(y: CGFloat((c.elapsedMs / 60_000) % 7 - 3) * 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black).contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
            guard holding == nil else { return }
            holding = Task {
                while !Task.isCancelled, progress < 1 { try? await Task.sleep(for: .milliseconds(50)); progress += 0.05 / 2 }
                if !Task.isCancelled { act(); progress = 0 }
            }
        }.onEnded { _ in holding?.cancel(); holding = nil; progress = 0 })
        .statusBarHidden().persistentSystemOverlays(.hidden)
        .accessibilityElement(children: .ignore).accessibilityIdentifier("StandMode")
        .accessibilityLabel("Stand mode. \(c.state.label). \(action)").accessibilityAction(named: action) { act() }
        .onAppear { dim(); c.dimmed = true }.onDisappear { restore(); c.dimmed = false }
        .onChange(of: phase) { _, p in if p == .active { dim() } else { restore() } }
    }
}

// MARK: Recordings

struct Recordings: View {
    @Environment(CameraController.self) private var c
    @State private var delete: CameraSession?
    @State private var export: Exported?
    @State private var message: String?

    struct Exported: Identifiable { let folder: URL, files: Bool; var id: String { folder.path + "\(files)" } }

    var body: some View {
        Page {
            Text("Recordings").font(.title2.weight(.semibold))
            if let message { Note(message) }
            if c.sessions.isEmpty { Panel { Note("Nothing recorded yet. Recordings stay on this phone until you delete them.") } }
            ForEach(c.sessions) { s in
                let safe = s.present.filter { s.verified.contains($0.clipId) }.count
                Panel {
                    Text(s.name).font(.headline)
                    Note(Date(timeIntervalSince1970: Double(s.startedUtcMs) / 1000).formatted(date: .abbreviated, time: .shortened))
                    Fact("Length", Readable.clock(s.clips.reduce(0) { $0 + Double($1.durationMs) }))
                    Fact("Segments", "\(s.present.count), \(Readable.size(s.present.reduce(0) { $0 + Double($1.bytes) }))")
                    if !s.deleted.isEmpty { Fact("Moved to Studio", "\(s.deleted.count) of \(s.clips.count)", Ink.ok) }
                    if !s.present.isEmpty || s.deleted.isEmpty { Fact("Copied and verified", "\(safe) of \(s.present.count)", safe == s.present.count && safe > 0 ? Ink.ok : Ink.text) }
                    if s.state == .interrupted { Note("This recording was interrupted. The segments listed are complete.", Ink.warn) }
                    ForEach(s.corrupt, id: \.file) { Note("\($0.file): \($0.reason)", Ink.warn) }
                    if !s.state.busy, !s.present.isEmpty {
                        HStack {
                            Button("Save to Files") { open(s, files: true) }
                            Button("Share") { open(s, files: false) }
                            if safe > 0 { Button("Delete verified", role: .destructive) { delete = s } }
                        }.buttonStyle(.bordered).disabled(c.state.busy)
                    }
                }
            }
        }
        .sheet(item: $export) { e in
            Group { if e.files { SaveToFiles(folder: e.folder) { message = $0 ? "Saved. Import the folder in Studio under Sessions." : nil } } else { ShareSheet(folder: e.folder) } }.ignoresSafeArea()
        }
        .alert("Delete verified segments from this phone?", isPresented: Binding(get: { delete != nil }, set: { if !$0 { delete = nil } }), presenting: delete) { s in
            Button("Delete", role: .destructive) { c.deleteVerified(s.id) }
            Button("Keep", role: .cancel) {}
        } message: { _ in Text("Only segments that Studio copied and checked are removed. Make sure that drive is safe first.") }
    }

    private func open(_ s: CameraSession, files: Bool) { do { export = Exported(folder: try c.exportFolder(s), files: files) } catch { message = "Export failed: \(error.localizedDescription)" } }
}

/// Saves the whole folder, also to a connected USB drive.
struct SaveToFiles: UIViewControllerRepresentable {
    let folder: URL, done: (Bool) -> Void
    final class Owner: NSObject, UIDocumentPickerDelegate {
        let done: (Bool) -> Void
        init(_ d: @escaping (Bool) -> Void) { done = d }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(true) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(false) }
    }
    func makeCoordinator() -> Owner { Owner(done) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let p = UIDocumentPickerViewController(forExporting: [folder], asCopy: true)
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ p: UIDocumentPickerViewController, context: Context) {}
}

struct ShareSheet: UIViewControllerRepresentable {
    let folder: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }, applicationActivities: nil)
    }
    func updateUIViewController(_ p: UIActivityViewController, context: Context) {}
}
