#if os(iOS)
import AVFoundation
import DenCamCore

/// The phone's camera through AVCaptureSession. One session feeds recorder and preview; no second camera client exists.
@MainActor public final class VideoCapture: CaptureSource {
    public nonisolated let queue = DispatchQueue(label: "dencam.capture", qos: .userInteractive)
    public let simulated = false
    public private(set) var lenses: [Lens] = []
    public private(set) var support = ControlSupport()
    public var onEvent: ((SourceEvent) -> Void)?
    public var rotation: Int { coordinator.map { Int($0.videoRotationAngleForHorizonLevelCapture.rounded()) % 360 } ?? 90 }

    private nonisolated let configuring = DispatchQueue(label: "dencam.capture.configure", qos: .userInitiated)
    private nonisolated let output = Output()
    private nonisolated(unsafe) let session = AVCaptureSession()
    private var device: AVCaptureDevice?
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var observers: [NSObjectProtocol] = []

    private static let temperatures: [(String, Float)] = [("incandescent", 3000), ("fluorescent", 4200), ("daylight", 5500), ("cloudy-daylight", 6500)]

    private final class Output: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
        var video: (@Sendable (CMSampleBuffer) -> Void)?, audio: (@Sendable (CMSampleBuffer) -> Void)?, dropped: (@Sendable () -> Void)?
        weak var session: AVCaptureSession?

        func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let s = hostTimed(sample) else { return }
            if output is AVCaptureVideoDataOutput { video?(s) } else { audio?(s) }
        }
        func captureOutput(_ output: AVCaptureOutput, didDrop sample: CMSampleBuffer, from connection: AVCaptureConnection) { if output is AVCaptureVideoDataOutput { dropped?() } }

        /// With a microphone the session may run on the audio clock. The protocol and the recorder use the host clock.
        private func hostTimed(_ s: CMSampleBuffer) -> CMSampleBuffer? {
            let host = CMClockGetHostTimeClock()
            guard let clock = session?.synchronizationClock, clock !== host else { return s }
            let pts = CMSampleBufferGetPresentationTimeStamp(s)
            var timing = CMSampleTimingInfo(duration: CMSampleBufferGetNumSamples(s) > 1 ? CMTime(value: 1, timescale: 48_000) : CMSampleBufferGetDuration(s), presentationTimeStamp: CMSyncConvertTime(pts, from: clock, to: host), decodeTimeStamp: .invalid), out: CMSampleBuffer?
            if let f = CMSampleBufferGetFormatDescription(s), let a = CMAudioFormatDescriptionGetStreamBasicDescription(f) { timing.duration = CMTime(value: 1, timescale: CMTimeScale(a.pointee.mSampleRate)) }
            CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: s, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &out)
            return out
        }
    }

    public init() {
        output.session = session
        discover()
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ work: @escaping @MainActor (Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { n in nonisolated(unsafe) let n = n; MainActor.assumeIsolated { work(n) } })
        }
        on(AVCaptureSession.wasInterruptedNotification) { [weak self] n in
            let reason = (n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int).flatMap(AVCaptureSession.InterruptionReason.init)
            switch reason {
            case .audioDeviceInUseByAnotherClient: break // video continues; the recorder reports the missing audio
            case .videoDeviceNotAvailableInBackground: self?.onEvent?(.lost("APP_BACKGROUNDED", "DenCam left the screen, so iOS stopped the camera."))
            case .videoDeviceInUseByAnotherClient: self?.onEvent?(.lost("CAMERA_IN_USE", "Another app or a call took the camera."))
            case .videoDeviceNotAvailableDueToSystemPressure: self?.onEvent?(.lost("SYSTEM_PRESSURE", "The phone is too hot or overloaded, so iOS stopped the camera."))
            default: self?.onEvent?(.lost("CAMERA_INTERRUPTED", "iOS interrupted the camera."))
            }
        }
        on(AVCaptureSession.interruptionEndedNotification) { [weak self] _ in self?.onEvent?(.restored) }
        on(AVCaptureSession.runtimeErrorNotification) { [weak self] n in
            let e = n.userInfo?[AVCaptureSessionErrorKey] as? AVError
            self?.onEvent?(.lost(e?.code == .mediaServicesWereReset ? "MEDIA_SERVICES_RESET" : "CAMERA_ERROR", e?.localizedDescription ?? "The camera stopped."))
        }
    }

    private func discover() {
        // The camera that joins all back lenses also knows where one lens takes over from the next.
        let joined = [AVCaptureDevice.DeviceType.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera].lazy.compactMap { AVCaptureDevice.default($0, for: .video, position: .back) }.first
        let steps = [1] + (joined?.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue) ?? []), parts = joined?.constituentDevices ?? []
        let main = parts.firstIndex { $0.deviceType == .builtInWideAngleCamera }.flatMap { $0 < steps.count ? steps[$0] : nil } ?? 1
        func factor(_ d: AVCaptureDevice) -> Double {
            guard d.position == .back else { return 1 }
            if d.isVirtualDevice { return 1 / main }
            if let i = parts.firstIndex(where: { $0.uniqueID == d.uniqueID }), i < steps.count { return steps[i] / main }
            return d.deviceType == .builtInUltraWideCamera ? 0.5 : 1
        }
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera]
        let found = [AVCaptureDevice.Position.back, .front].flatMap { p in AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: p).devices } + (joined.map { [$0] } ?? [])
        lenses = found.compactMap { d in
            let formats = [nil, "hlg", "log"].flatMap { range in
                var rates: [[Int]: Set<Int>] = [:]
                for f in d.formats where Self.usable(f, range) {
                    let s = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                    for r in [30, 60] where f.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= Double(r) && $0.maxFrameRate >= Double(r) }) { rates[[Int(s.width), Int(s.height)], default: []].insert(r) }
                }
                return [[1280, 720], [1920, 1080], [3840, 2160]].compactMap { s in rates[s].map { Lens.Format(width: s[0], height: s[1], fps: $0.sorted(), codecs: range == nil ? ["h264", "hevc"] : ["hevc"], range: range) } }
            }
            return formats.isEmpty ? nil : Lens(id: d.uniqueID, name: d.isVirtualDevice ? "Back, all lenses (zoom while recording)" : d.localizedName, front: d.position == .front, minZoom: 1, maxZoom: min(Double(d.maxAvailableVideoZoomFactor), 8 / min(factor(d), 1)), factor: (factor(d) * 10).rounded() / 10, combined: d.isVirtualDevice, formats: formats)
        }
    }

    private nonisolated static func color(_ range: String?) -> AVCaptureColorSpace { switch range { case "hlg": .HLG_BT2020; case "log": .appleLog; default: .sRGB } }
    private nonisolated static func pixels(_ range: String?) -> OSType { range == nil ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange }
    private nonisolated static func usable(_ f: AVCaptureDevice.Format, _ range: String?) -> Bool {
        CMFormatDescriptionGetMediaSubType(f.formatDescription) == pixels(range) && f.supportedColorSpaces.contains(color(range))
    }

    public nonisolated func setHandlers(video: (@Sendable (CMSampleBuffer) -> Void)?, audio: (@Sendable (CMSampleBuffer) -> Void)?) { queue.async { [output] in output.video = video; output.audio = audio } }

    public func open(_ lens: Lens, _ format: VideoFormat, audio: Bool, _ controls: Controls) async throws {
        guard let d = AVCaptureDevice(uniqueID: lens.id) else { throw ProtocolError("CAMERA_UNAVAILABLE", "\(lens.name) is not available") }
        queue.async { [output, weak self] in output.dropped = { Task { @MainActor [weak self] in self?.onEvent?(.dropped) } } }
        let (session, output, queue, stabilised) = (session, output, queue, controls.stabilised)
        nonisolated(unsafe) let dev = d
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            configuring.async { do { try Self.configure(session, output, queue, dev, format, audio, stabilised); c.resume() } catch { c.resume(throwing: error) } }
        }
        device = d
        coordinator = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        var s = ControlSupport()
        s.focusPoint = d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.autoFocus)
        s.focusLock = d.isFocusModeSupported(.locked)
        s.exposureLock = d.isExposureModeSupported(.locked)
        (s.evMin, s.evMax) = (max(-4, Double(d.minExposureTargetBias)), min(4, Double(d.maxExposureTargetBias)))
        s.whiteBalance = (d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) ? ["auto"] : []) + (d.isLockingWhiteBalanceWithCustomDeviceGainsSupported ? Self.temperatures.map(\.0) : [])
        if d.isWhiteBalanceModeSupported(.locked) { s.whiteBalance.append("locked") }
        if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported { (s.temperatureMin, s.temperatureMax) = (2500, 8000) }
        if d.isExposureModeSupported(.custom) {
            (s.isoMin, s.isoMax) = (Double(d.activeFormat.minISO), Double(d.activeFormat.maxISO))
            (s.shutterMinUs, s.shutterMaxUs) = (max(1, d.activeFormat.minExposureDuration.seconds * 1e6), min(d.activeFormat.maxExposureDuration.seconds, 1 / Double(format.fps)) * 1e6)
        }
        s.manualFocus = d.isLockingFocusWithCustomLensPositionSupported
        s.torch = d.hasTorch && d.isTorchModeSupported(.on)
        s.stabilisation = d.activeFormat.isVideoStabilizationModeSupported(.standard)
        support = s
        apply(controls)
    }

    private nonisolated static func configure(_ session: AVCaptureSession, _ output: Output, _ queue: DispatchQueue, _ d: AVCaptureDevice, _ format: VideoFormat, _ audio: Bool, _ stabilised: Bool) throws {
        session.stopRunning()
        session.beginConfiguration()
        var committed = false
        defer { if !committed { session.commitConfiguration() } }
        session.inputs.forEach(session.removeInput)
        session.outputs.forEach(session.removeOutput)
        session.automaticallyConfiguresApplicationAudioSession = false
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        session.sessionPreset = .inputPriority
        let input = try AVCaptureDeviceInput(device: d)
        guard session.canAddInput(input) else { throw ProtocolError("CAMERA_UNAVAILABLE", "The camera could not be added") }
        session.addInput(input)
        let video = AVCaptureVideoDataOutput()
        video.alwaysDiscardsLateVideoFrames = false
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixels(format.dynamicRange)]
        video.setSampleBufferDelegate(output, queue: queue)
        guard session.canAddOutput(video) else { throw ProtocolError("CAMERA_UNAVAILABLE", "Video output is not available") }
        session.addOutput(video)
        if let c = video.connection(with: .video) {
            if c.isVideoRotationAngleSupported(0) { c.videoRotationAngle = 0 } // sensor orientation; the file carries the rotation
            if c.isVideoMirroringSupported { c.automaticallyAdjustsVideoMirroring = false; c.isVideoMirrored = false }
        }
        if audio, let mic = AVCaptureDevice.default(for: .audio) {
            let a = AVAudioSession.sharedInstance()
            try a.setCategory(.playAndRecord, mode: .videoRecording, options: [.mixWithOthers, .defaultToSpeaker]) // the speaker is only used for the sync tone
            try? a.setPrefersNoInterruptionsFromSystemAlerts(true)
            try a.setActive(true)
            let i = try AVCaptureDeviceInput(device: mic), o = AVCaptureAudioDataOutput()
            o.setSampleBufferDelegate(output, queue: queue)
            if session.canAddInput(i), session.canAddOutput(o) { session.addInput(i); session.addOutput(o) }
        }
        let best = d.formats.filter { f in
            let s = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return usable(f, format.dynamicRange) && Int(s.width) == format.width && Int(s.height) == format.height && f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(format.fps) && $0.maxFrameRate >= Double(format.fps) }
        }.min { a, b in // full-sensor readout first, then the lowest top speed, which gives the cleanest picture
            (a.isVideoBinned ? 1 : 0, a.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0) < (b.isVideoBinned ? 1 : 0, b.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0)
        }
        guard let best else { throw ProtocolError("UNSUPPORTED", "This lens does not support \(format.label)") }
        try d.lockForConfiguration()
        d.activeFormat = best
        d.activeColorSpace = color(format.dynamicRange)
        let frame = CMTime(value: 1, timescale: CMTimeScale(format.fps))
        d.activeVideoMinFrameDuration = frame
        d.activeVideoMaxFrameDuration = frame
        if best.isVideoHDRSupported { d.automaticallyAdjustsVideoHDREnabled = false; d.isVideoHDREnabled = false }
        if d.isLowLightBoostSupported { d.automaticallyEnablesLowLightBoostWhenAvailable = false } // it would lower the frame rate
        // Several cameras behind one zoom: change only when the zoom changes, never by surprise because it got dark or someone came close.
        if d.isVirtualDevice, d.activePrimaryConstituentDeviceSwitchingBehavior != .unsupported { d.setPrimaryConstituentDeviceSwitchingBehavior(.restricted, restrictedSwitchingBehaviorConditions: .videoZoomChanged) }
        d.unlockForConfiguration()
        // Off by default: on a stand it only costs heat and a little of the picture.
        if let c = video.connection(with: .video), c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = stabilised && best.isVideoStabilizationModeSupported(.standard) ? .standard : .off }
        session.commitConfiguration()
        committed = true
        session.startRunning()
        guard session.isRunning else { throw ProtocolError("CAMERA_UNAVAILABLE", "The camera did not start. Another app may be using it.") }
    }

    public func apply(_ c: Controls) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        let zoom = min(max(c.zoom, 1), Double(d.activeFormat.videoMaxZoomFactor))
        if abs(Double(d.videoZoomFactor) - zoom) > 0.001 { d.ramp(toVideoZoomFactor: zoom, withRate: 8) }
        if d.hasTorch, d.isTorchModeSupported(.on) { let want: AVCaptureDevice.TorchMode = c.torch && d.isTorchAvailable ? .on : .off; if d.torchMode != want { d.torchMode = want } }
        let point = CGPoint(x: c.focusX, y: c.focusY)
        switch c.focus {
        case .auto:
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        case .locked: if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
        case .manual: if d.isLockingFocusWithCustomLensPositionSupported { d.setFocusModeLocked(lensPosition: Float(min(max(c.distance, 0), 1))) }
        case .point:
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = point }
            if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            if d.isExposurePointOfInterestSupported, c.exposure == .auto { d.exposurePointOfInterest = point }
        }
        let exposure: AVCaptureDevice.ExposureMode = c.exposure == .locked ? .locked : .continuousAutoExposure
        if c.exposure == .manual, d.isExposureModeSupported(.custom) {
            let f = d.activeFormat, longest = min(f.maxExposureDuration.seconds, d.activeVideoMinFrameDuration.seconds)
            d.setExposureModeCustom(duration: CMTime(seconds: min(max(c.shutterUs / 1e6, f.minExposureDuration.seconds), longest), preferredTimescale: 1_000_000_000), iso: min(max(Float(c.iso), f.minISO), f.maxISO))
        } else if d.isExposureModeSupported(exposure), d.exposureMode != exposure { d.exposureMode = exposure }
        d.setExposureTargetBias(min(max(Float(c.ev), d.minExposureTargetBias), d.maxExposureTargetBias))
        let kelvin = c.whiteBalance == "manual" ? c.temperature.map { Float($0) } : Self.temperatures.first { $0.0 == c.whiteBalance }?.1
        if c.whiteBalance == "locked" { if d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked } }
        else if let t = kelvin, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
            var g = d.deviceWhiteBalanceGains(for: .init(temperature: t, tint: 0))
            g.redGain = min(max(g.redGain, 1), d.maxWhiteBalanceGain)
            g.greenGain = min(max(g.greenGain, 1), d.maxWhiteBalanceGain)
            g.blueGain = min(max(g.blueGain, 1), d.maxWhiteBalanceGain)
            d.setWhiteBalanceModeLocked(with: g)
        } else if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
    }

    public var measured: Measured {
        var m = Measured()
        guard let d = device else { return m }
        (m.iso, m.shutterUs) = (Double(d.iso), d.exposureDuration.isValid ? d.exposureDuration.seconds * 1e6 : nil)
        if d.isLockingFocusWithCustomLensPositionSupported { m.distance = Double(d.lensPosition) }
        return m
    }

    public func close() {
        coordinator = nil
        device = nil
        configuring.async { [session] in if session.isRunning { session.stopRunning() }; try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}
#endif
