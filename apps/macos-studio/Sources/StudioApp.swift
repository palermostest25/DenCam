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
            s.alerts.notify = { [notifier, weak s] a in notifier.show(a, sound: s?.settings.alertSound ?? true) }
            s.startTicking()
            server = StudioServer(studio: s, identity: identity)
            server?.start()
            notifier.ask(quiet: profile != nil)
            Task { while !Task.isCancelled { sleep.set(s.working); try? await Task.sleep(for: .seconds(1)) } }
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { s.log("Mac woke up; refreshing camera connections"); s.dropConnections() }
            }
        } catch { problem = error.localizedDescription }
    }

    func stop() { server?.stop(); studio?.shutDown(); sleep.set(false) }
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

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list] }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var model: AppModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let s = Self.model?.studio, s.working else { Self.model?.stop(); return .terminateNow }
        let a = NSAlert()
        a.messageText = s.activeSession != nil ? "Cameras are still recording" : "Footage is still copying"
        a.informativeText = "Closing Studio does not stop the cameras. They keep recording on the phones, and copying resumes when you open Studio again."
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
                if let s = model.studio { MainView().environment(s) }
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
    }
}
