import Carbon.HIToolbox
import DenCamCore
import DenCamStudioKit
import IOKit.ps
import SwiftUI

// MARK: OBS password

/// The OBS password stays in the login keychain, never in a settings file.
enum ObsPassword {
    private static var query: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: "DenCam Studio OBS", kSecAttrAccount: ProcessInfo.processInfo.environment["DENCAM_PROFILE"] ?? "obs"] }
    static func load() -> String {
        var out: CFTypeRef?
        guard SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return "" }
        return String(decoding: d, as: UTF8.self)
    }
    static func save(_ s: String) {
        SecItemDelete(query as CFDictionary)
        if !s.isEmpty { SecItemAdd(query.merging([kSecValueData: Data(s.utf8)]) { $1 } as CFDictionary, nil) }
    }
}

// MARK: Global shortcuts

enum Shortcut: UInt32 { case record = 1, stop = 2, pause = 3 }

/// Registered with macOS only while the operator wants them. macOS refuses a combination another app already owns.
@MainActor final class Hotkeys {
    static let help = "Control-Option-Shift-R starts all cameras, P pauses them, S asks to stop them, each with Control-Option-Shift, also while another app is in front."
    var pressed: (Shortcut) -> Void = { _ in }
    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?

    /// False when a combination is taken.
    @discardableResult func set(_ on: Bool) -> Bool {
        for r in refs { UnregisterEventHotKey(r) }
        refs = []
        guard on else { return true }
        if handler == nil {
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, me in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                let which = Shortcut(rawValue: id.id), owner = Unmanaged<Hotkeys>.fromOpaque(me!).takeUnretainedValue()
                MainActor.assumeIsolated { if let which { owner.pressed(which) } }
                return noErr
            }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        for (key, which) in [(kVK_ANSI_R, Shortcut.record), (kVK_ANSI_S, .stop), (kVK_ANSI_P, .pause)] {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey | shiftKey), EventHotKeyID(signature: 0x4443_414D, id: which.rawValue), GetApplicationEventTarget(), 0, &ref)
            guard status == noErr, let ref else { set(false); return false }
            refs.append(ref)
        }
        return true
    }
}

// MARK: Laptop power

enum Power {
    /// Nil on a Mac without a battery or when macOS does not say.
    static func battery() -> (percent: Int, plugged: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for s in list {
            guard let d = IOPSGetPowerSourceDescription(info, s)?.takeUnretainedValue() as? [String: Any], d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let now = d[kIOPSCurrentCapacityKey] as? Int, let full = d[kIOPSMaxCapacityKey] as? Int, full > 0 else { continue }
            return (now * 100 / full, d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
        }
        return nil
    }
    static func conditions() -> [DenCamStudioKit.Condition] {
        guard let b = battery(), !b.plugged else { return [] }
        return [.init("power", "This Mac", b.percent < 15 ? .critical : .warning, "Running on battery, \(b.percent) %. Connect the charger and keep the lid open; a closed lid puts the Mac to sleep.")]
    }
}

// MARK: Updates

/// Runs only when the operator asks. Studio downloads and checks the disk image; the operator installs it.
@MainActor enum Updater {
    static func fetch(_ r: Release) async throws -> URL {
        let name = "DenCamStudio-\(r.version)-macos-universal.dmg"
        guard let image = r.assets.first(where: { $0.name == name }), let sums = r.assets.first(where: { $0.name == "SHA256SUMS" }) else { throw ProtocolError("UPDATE", "This release has no file for macOS yet.") }
        let list = String(decoding: try await URLSession.shared.data(from: sums.url).0, as: UTF8.self)
        guard let expected = Release.checksum(of: name, in: list) else { throw ProtocolError("UPDATE", "The release lists no checksum for this file.") }
        let (temp, response) = try await URLSession.shared.download(from: image.url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ProtocolError("UPDATE", "The download failed.") }
        let found = try await Task.detached { try Storage.hash(temp) }.value
        guard found == expected else { try? FileManager.default.removeItem(at: temp); throw ProtocolError("UPDATE", "The download does not match its checksum and was deleted.") }
        let target = URL.cachesDirectory.appending(path: name)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temp, to: target)
        return target
    }
}

struct UpdatePanel: View {
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    @State private var newer: Release?
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        @Bindable var studio = studio
        Panel {
            Text("Updates").font(.headline)
            Text("Version \(appVersion)." + (newer.map { " Version \($0.version) is available. Install it before your next gig, not at it." } ?? "")).foregroundStyle(newer == nil ? Ink.muted : Ink.warn)
            if !status.isEmpty { Text(status).foregroundStyle(Ink.muted) }
            HStack {
                Button("Check now") { Task { await check(true) } }
                if let r = newer { Button("Download \(r.version)") { Task { await download(r) } }.disabled(studio.recordingNow || studio.working) }
                Link("Open the releases page", destination: Release.page)
                if busy { ProgressView().controlSize(.small) }
            }.disabled(busy)
            if newer != nil, studio.recordingNow || studio.working { Text("Waits until recording and copying have ended.").foregroundStyle(Ink.muted) }
            Toggle("Check when this page opens", isOn: $studio.settings.checkForUpdates)
            Text("DenCam never installs or restarts anything by itself.").foregroundStyle(Ink.muted)
        }
        .task { if studio.settings.checkForUpdates, !studio.working { await check(false) } }
    }

    private func check(_ loud: Bool) async {
        busy = true
        let r = await Release.latest()
        newer = r.flatMap { $0.isNewer(than: appVersion) ? $0 : nil }
        if loud { status = r == nil ? "The release page cannot be reached." : newer == nil ? "This is the newest version." : "" }
        busy = false
    }

    private func download(_ r: Release) async {
        (busy, status) = (true, "Downloading…")
        do {
            let file = try await Updater.fetch(r)
            status = "Downloaded and checked."
            busy = false
            if await prompter.ask("Version \(r.version) is ready", "The disk image opens in Finder. Quit Studio, then drag the new DenCam Studio onto Applications and choose Replace. Cameras, sessions and settings stay.", action: "Open disk image") { NSWorkspace.shared.open(file) }
        } catch { status = error.localizedDescription }
        busy = false
    }
}

// MARK: OBS

struct ObsPanel: View {
    @Environment(Studio.self) private var studio
    @Environment(AppModel.self) private var model
    @Environment(Prompter.self) private var prompter
    @State private var password = ""

    var body: some View {
        @Bindable var studio = studio
        Panel {
            Text("OBS Studio").font(.headline)
            Text("Optional. Controls OBS on this Mac or in your network, and gives it your camera pictures for a live stream. In OBS, turn on Tools > WebSocket Server Settings and copy the password from there.").foregroundStyle(Ink.muted)
            Toggle("Connect to OBS", isOn: $studio.settings.obs.enabled).accessibilityIdentifier("ObsEnabled")
            HStack {
                LabeledContent("Address") { TextField("OBS address", text: $studio.settings.obs.host).labelsHidden().frame(width: 150) }
                LabeledContent("Port") { TextField("OBS port", value: $studio.settings.obs.port, format: .number.grouping(.never)).labelsHidden().frame(width: 70) }
                LabeledContent("Password") { SecureField("OBS password", text: $password).labelsHidden().frame(width: 170).onSubmit(connect) }
                Button("Apply", action: connect)
            }.textFieldStyle(.roundedBorder)
            if studio.settings.obs.enabled { Text(model.obsText).foregroundStyle(model.obs.state == .connected ? Ink.ok : Ink.warn).accessibilityIdentifier("ObsStatus") }
            Toggle("Start and stop the OBS recording together with the cameras", isOn: $studio.settings.obs.followRecording)
            Divider()
            Toggle("Offer camera pictures to OBS on this Mac", isOn: $studio.settings.pictureFeed)
            Text("These are preview pictures, up to 1280 × 720. The full-quality recording stays on the phones and does not depend on them. Only programs on this Mac can read them.").foregroundStyle(Ink.muted)
            if studio.settings.pictureFeed {
                HStack {
                    Button("Add scenes to OBS") { Task { await prompter.tell("OBS scenes", await model.obs.addScenes(studio.cameras.map { ($0.name, model.feed!.url($0)) })) } }.disabled(model.obs.state != .connected)
                    Menu("Copy address") { ForEach(studio.cameras) { c in Button(c.name) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(model.feed!.url(c), forType: .string) } } }.fixedSize()
                }
                Text("Or add a Browser source in OBS yourself and paste the address, 1920 × 1080.").foregroundStyle(Ink.muted)
            }
        }
        .onAppear { password = ObsPassword.load() }
        .onChange(of: studio.settings.obs.enabled) { model.applyObs() }
        .onChange(of: studio.settings.pictureFeed) { model.applyObs() }
    }

    private func connect() { ObsPassword.save(password); model.applyObs() }
}

struct ObsMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(Prompter.self) private var prompter
    var body: some View {
        let o = model.obs
        Menu {
            Button(o.recording ? "Stop OBS recording" : "Start OBS recording") { act(o.recording ? "Stop the OBS recording?" : nil, "The phones keep recording.", "Stop OBS recording") { await o.record(!o.recording) } }
            Button(o.streaming ? "End live stream" : "Go live") { act(o.streaming ? "End the live stream?" : "Go live now?", o.streaming ? "The cameras keep recording." : "OBS starts streaming to the service set up in OBS.", o.streaming ? "End stream" : "Go live") { await o.stream(!o.streaming) } }
        } label: { Text(model.obsText) }.fixedSize().disabled(o.state != .connected)
    }
    private func act(_ question: String?, _ text: String, _ yes: String, _ work: @escaping () async -> Outcome) {
        Task {
            if let question { guard await prompter.ask(question, text, action: yes) else { return } }
            let r = await work()
            if !r.ok { await prompter.tell("OBS did not do that", r.message ?? "Code \(r.code ?? "unknown")") }
        }
    }
}

// MARK: Sync cue and framing

struct CueOverlay: View {
    let at: Int64
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1 / 60)) { _ in
            let left = at - Clock.now
            ZStack {
                left <= 0 ? Color.white : Color.black.opacity(0.85)
                if left > 0 { VStack { Text("\((left + 999) / 1000)").font(.system(size: 200, weight: .bold, design: .rounded)).monospacedDigit(); Text("Sync flash").font(.title) }.foregroundStyle(.white) }
            }
        }.ignoresSafeArea()
    }
}

/// Keeps text readable on top of any picture.
private struct Plate: ViewModifier {
    func body(content: Content) -> some View { content.padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.8), in: .rect(cornerRadius: 8)) }
}

/// One camera, as large as you like, for framing. Put it on a second screen if you have one.
struct FramingWindow: View {
    let deviceId: String
    @Environment(Studio.self) private var studio
    @State private var thirds = true
    var body: some View {
        if let c = studio.camera(deviceId) {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let now = Clock.now, label = c.label(now), age = c.previewAt == 0 ? 0 : now - c.previewAt
                ZStack {
                    Color.black
                    LivePicture(camera: c)
                    if thirds { GeometryReader { g in Path { p in for i in 1...2 { let x = g.size.width * CGFloat(i) / 3, y = g.size.height * CGFloat(i) / 3; p.move(to: .init(x: x, y: 0)); p.addLine(to: .init(x: x, y: g.size.height)); p.move(to: .init(x: 0, y: y)); p.addLine(to: .init(x: g.size.width, y: y)) } }.stroke(.white.opacity(0.25)) } }
                    VStack {
                        HStack { HStack { Text(label.text).fontWeight(.semibold).monospacedDigit().foregroundStyle(label.color); if c.simulated { Text("Simulated").foregroundStyle(Ink.warn) } }.modifier(Plate()); Spacer(); Toggle("Grid", isOn: $thirds).toggleStyle(.checkbox).modifier(Plate()) }
                        Spacer()
                        if age > 2000 || c.link(now) == .offline { Text(c.link(now) == .offline ? "Offline. This is the last picture." : "Picture is \(age / 1000) s old").foregroundStyle(Ink.warn).modifier(Plate()) }
                    }.padding(10)
                }
            }
            .navigationTitle(c.name).frame(minWidth: 480, minHeight: 270)
            .onAppear { studio.watch(c, true) }.onDisappear { studio.watch(c, false) }
        } else { Text("This camera was removed.").frame(minWidth: 480, minHeight: 270) }
    }
}
