import AVFoundation
import DenCamCameraKit
import DenCamCore
import SwiftUI

let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

/// When the owner's signature on this build runs out. Nil in the Simulator and for App Store builds.
let signedUntil: Date? = {
    guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"), let d = try? Data(contentsOf: url),
          let from = d.range(of: Data("<?xml".utf8)), let to = d.range(of: Data("</plist>".utf8)), from.lowerBound < to.upperBound,
          let p = try? PropertyListSerialization.propertyList(from: d[from.lowerBound..<to.upperBound], format: nil) as? [String: Any] else { return nil }
    return p["ExpirationDate"] as? Date
}()

/// What this iPhone reports about itself.
@MainActor final class PhoneFacts: DeviceFacts {
    let info: DeviceInfo
    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        #if targetEnvironment(simulator)
        let simulated = true, code = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "Simulator"
        #else
        var u = utsname()
        uname(&u)
        let simulated = false, code = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        #endif
        info = DeviceInfo(model: "\(UIDevice.current.model) (\(code))", osVersion: UIDevice.current.systemVersion, appVersion: appVersion, simulated: simulated)
    }
    var batteryPercent: Int? { let l = UIDevice.current.batteryLevel; return l < 0 ? nil : Int((l * 100).rounded()) }
    var charging: Bool? { switch UIDevice.current.batteryState { case .charging, .full: true; case .unplugged: false; default: nil } }
    var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    var cameraAllowed: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }
    var microphoneAllowed: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }

    func finishInBackground() -> () -> Void {
        var id = UIBackgroundTaskIdentifier.invalid
        let end = { @MainActor in if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid } }
        id = UIApplication.shared.beginBackgroundTask(withName: "Finish the last segment") { MainActor.assumeIsolated { end() } }
        return { MainActor.assumeIsolated { end() } }
    }

    /// 1 kHz for 150 ms, prepared once. It uses the audio session the camera already runs, so nothing is reconfigured during a take.
    private lazy var tone: AVAudioPlayer? = {
        let rate = 44_100, count = rate * 15 / 100
        var wav = Data("RIFF".utf8)
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { wav.append(contentsOf: $0) } }
        u32(36 + count * 2); wav.append(Data("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16); wav.append(Data("data".utf8)); u32(count * 2)
        for i in 0..<count { withUnsafeBytes(of: Int16(28_000 * sin(Double(i) * 2 * .pi * 1000 / Double(rate))).littleEndian) { wav.append(contentsOf: $0) } }
        let p = try? AVAudioPlayer(data: wav)
        p?.prepareToPlay()
        return p
    }()
    func beep() { tone?.currentTime = 0; tone?.play() }
}

@MainActor @Observable final class AppModel {
    private(set) var camera: CameraController?
    private(set) var problem: String?
    var offer: PairOffer?

    init() {
        open()
        // UIKit reports these at once and in order. A call banner or Control Center only makes the app inactive and leaves
        // the camera running; just the background takes it away.
        on(UIApplication.didBecomeActiveNotification) { $0.setVisible(true) }
        on(UIApplication.willResignActiveNotification) { $0.mayLeaveScreen() }
        on(UIApplication.didEnterBackgroundNotification) { $0.leftScreen() }
    }

    private func on(_ name: Notification.Name, _ act: @escaping @MainActor (CameraController) -> Void) {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { if let c = self?.camera { act(c) } }
        }
    }

    func open() {
        do {
            var root = URL.applicationSupportDirectory.appending(path: "Recordings", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var v = URLResourceValues()
            v.isExcludedFromBackup = true // hours of video would fill an iCloud backup
            try root.setResourceValues(v)
            #if targetEnvironment(simulator)
            let source = SyntheticSource()
            #else
            let source = VideoCapture()
            #endif
            let c = CameraController(root: root, identity: try DeviceIdentity.load(), facts: PhoneFacts(), source: source)
            #if targetEnvironment(simulator)
            if case let s = UserDefaults.standard.double(forKey: "segment"), s > 0 { c.update { $0.segmentSeconds = s } }
            if case let ms = UserDefaults.standard.integer(forKey: "calm"), ms > 0 { c.simulatedCalmMs = Int64(ms) }
            #endif
            camera = c
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}

@main struct CameraApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            Group {
                if let c = model.camera { RootView(offer: $model.offer).environment(c) }
                else {
                    VStack(spacing: 14) {
                        Text("DenCam could not open its identity").font(.title2.weight(.semibold))
                        Text(model.problem ?? "").foregroundStyle(Ink.muted)
                        Button("Try again") { model.open(); model.camera?.setVisible(true) }.buttonStyle(.borderedProminent)
                    }.multilineTextAlignment(.center).padding(24)
                }
            }
            .preferredColorScheme(.dark)
            .tint(Ink.text)
            .onOpenURL { model.offer = PairOffer($0.absoluteString) }
        }
    }
}
