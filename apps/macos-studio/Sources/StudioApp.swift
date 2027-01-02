import DenCamCore
import DenCamStudioKit
import SwiftUI
import UserNotifications

let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

/// Owns the coordinator and everything that belongs to this Mac: identity, sleep, notifications.
@MainActor @Observable final class AppModel {
    private(set) var studio: Studio?
    private(set) var problem: String?
    @ObservationIgnored private var server: StudioServer?
    @ObservationIgnored private let sleep = SleepGuard()
    @ObservationIgnored private let notifier = Notifier()
    let obs = ObsLink()
    @ObservationIgnored private(set) var feed: PictureFeed?
    @ObservationIgnored let hotkeys = Hotkeys()
    /// Last global shortcut, with a counter so that pressing the same one twice is noticed.
    private(set) var shortcut: (which: Shortcut, count: Int)?
    /// Whether this Studio already told OBS to record for the running session.
    @ObservationIgnored private var obsRolling = false

    var obsText: String {
        switch obs.state {
        case .off: "OBS off"
        case .connecting: "OBS: connecting"
        case .connected: obs.streaming ? (obs.recording ? "OBS: live and recording" : "OBS: live") : obs.recording ? "OBS: recording" : "OBS: connected"
        case .failed(let why): why
        }
    }

    func applyObs() {
        guard let s = studio else { return }
        let o = s.settings.obs
        if o.enabled { obs.connect(host: o.host.trimmingCharacters(in: .whitespaces), port: o.port, password: ObsPassword.load()) } else { obs.disconnect() }
        s.settings.pictureFeed ? feed?.start() : feed?.stop()
    }

    /// OBS follows the cameras, never the other way round, and a failing OBS only raises an alert.
    private func followSession(_ s: Studio) {
        let rolling = s.activeSession?.cameras.contains { $0.started } ?? false
        guard rolling != obsRolling else { return }
        obsRolling = rolling
        guard s.settings.obs.enabled, s.settings.obs.followRecording else { return }
        Task { let r = await obs.record(rolling); s.log("OBS recording \(rolling ? "start" : "stop"): \(r.ok ? "done" : r.message ?? r.code ?? "failed")") }
    }

    init() { start() }

    func start() {
        // DENCAM_PROFILE keeps test runs apart from real cameras and footage.
        let profile = ProcessInfo.processInfo.environment["DENCAM_PROFILE"], name = "DenCam Studio" + (profile.map { "-" + DenCam.sanitise($0) } ?? "")
        do {
            let identity = try StudioIdentity.load(label: name)
            let s = Studio(data: URL.applicationSupportDirectory.appending(path: name), fingerprint: identity.fingerprint)
            if profile != nil, s.destination.folder == nil {
                let folder = URL.temporaryDirectory.appending(path: name + "-footage")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try s.destination.choose(folder)
            }
            studio = s
            problem = nil
            s.alerts.notify = { [notifier, weak s] a in
                if a.severity < .critical, s?.settings.muteWarnings == true { return }
                notifier.show(a, sound: s?.settings.alertSound ?? true)
            }
            s.finishedNotice = { [notifier] title, text in notifier.tell(title, text) }
            s.hostConditions = { [weak s, obs] in
                guard let s else { return [] }
                var list = s.recordingNow || s.cameras.contains(where: \.armed) ? Power.conditions() : []
                if s.settings.obs.enabled, s.settings.obs.followRecording, s.recordingNow, obs.state != .connected || !obs.recording { list.append(.init("obs", "OBS", .warning, "OBS is not recording. The cameras are not affected.")) }
                return list
            }
            obs.log = { [weak s] in s?.log($0) }
            feed = PictureFeed(studio: s)
            obsRolling = s.activeSession != nil
            applyObs()
            hotkeys.pressed = { [weak self] w in guard let self else { return }; self.shortcut = (w, (self.shortcut?.count ?? 0) + 1) }
            hotkeys.set(s.settings.shortcuts)
            s.startTicking()
            server = StudioServer(studio: s, identity: identity)
            server?.start()
            notifier.ask(quiet: profile != nil)
            Task { while !Task.isCancelled { sleep.set(s.awake); followSession(s); try? await Task.sleep(for: .seconds(1)) } }
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { s.log("Mac woke up; refreshing camera connections"); s.dropConnections() }
            }
        } catch { problem = error.localizedDescription }
    }

    func stop() { hotkeys.set(false); obs.disconnect(); feed?.stop(); server?.stop(); studio?.shutDown(); sleep.set(false) }
}

/// Keeps the Mac and its network awake only while a show or a copy needs it.
@MainActor final class SleepGuard {
    private var token: NSObjectProtocol?
    func set(_ need: Bool) {
        if need, token == nil { token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled], reason: "Cameras are recording or footage is being copied") }
        if !need, let t = token { ProcessInfo.processInfo.endActivity(t); token = nil }
    }
}

/// Banners never take focus from Rekordbox. The same problems always show inside the window too.
@MainActor final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    func ask(quiet: Bool) {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        if !quiet { c.requestAuthorization(options: [.alert, .sound]) { _, _ in } }
    }

    func show(_ a: StudioAlert, sound: Bool) {
        let n = UNMutableNotificationContent()
        n.title = a.severity == .critical ? "\(a.source): act now" : a.source
        n.body = a.message
        n.threadIdentifier = "dencam"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: a.key, content: n, trigger: nil))
        if sound, a.severity == .critical { NSSound(named: "Sosumi")?.play() }
    }

    func tell(_ title: String, _ text: String) {
        let n = UNMutableNotificationContent()
        (n.title, n.body, n.threadIdentifier) = (title, text, "dencam")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "finished", content: n, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list] }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var model: AppModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let s = Self.model?.studio, s.working else { Self.model?.stop(); return .terminateNow }
        let a = NSAlert()
        a.messageText = s.activeSession != nil ? "Cameras are still recording" : s.finishing ? "Files are still being made" : "Footage is still copying"
        a.informativeText = "Closing Studio does not stop the cameras. They keep recording on the phones, and the rest goes on when you open Studio again."
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Close Studio")
        guard a.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        Self.model?.stop()
        return .terminateNow
    }
}

@main struct StudioApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("DenCam Studio", id: "main") {
            Group {
                if let s = model.studio { MainView().environment(s).environment(model) }
                else {
                    VStack(spacing: 14) {
                        Text("Studio could not open its identity").font(.title2.weight(.semibold))
                        Text(model.problem ?? "").foregroundStyle(Ink.muted)
                        Text("Unlock your login keychain, then try again. Paired cameras depend on this identity, so Studio does not replace it by itself.").foregroundStyle(Ink.muted).frame(maxWidth: 420)
                        Button("Try again") { model.start() }.buttonStyle(.borderedProminent)
                    }.multilineTextAlignment(.center).frame(maxWidth: .infinity, maxHeight: .infinity).background(Ink.base)
                }
            }
            .frame(minWidth: 860, minHeight: 560)
            .preferredColorScheme(.dark)
            .onAppear { AppDelegate.model = model }
        }
        .defaultSize(width: 1320, height: 860)
        .commands { CommandGroup(replacing: .newItem) {} }
        WindowGroup("Framing", id: "framing", for: String.self) { $id in
            if let s = model.studio, let id { FramingWindow(deviceId: id).environment(s).preferredColorScheme(.dark) }
        }
        .defaultSize(width: 960, height: 540)
        .restorationBehavior(.disabled)
    }
}
