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
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera]
        let found = [AVCaptureDevice.Position.back, .front].flatMap { p in AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: p).devices }
        lenses = found.compactMap { d in
            let formats = [nil, "hlg", "log"].flatMap { range in
                var rates: [[Int]: Set<Int>] = [:]
                for f in d.formats where Self.usable(f, range) {
                    let s = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                    for r in [30, 60] where f.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= Double(r) && $0.maxFrameRate >= Double(r) }) { rates[[Int(s.width), Int(s.height)], default: []].insert(r) }
                }
                return [[1280, 720], [1920, 1080], [3840, 2160]].compactMap { s in rates[s].map { Lens.Format(width: s[0], height: s[1], fps: $0.sorted(), codecs: range == nil ? ["h264", "hevc"] : ["hevc"], range: range) } }
            }
            return formats.isEmpty ? nil : Lens(id: d.uniqueID, name: d.localizedName, front: d.position == .front, minZoom: 1, maxZoom: min(Double(d.maxAvailableVideoZoomFactor), 8), formats: formats)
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
        let (session, output, queue) = (session, output, queue)
        nonisolated(unsafe) let dev = d
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            configuring.async { do { try Self.configure(session, output, queue, dev, format, audio); c.resume() } catch { c.resume(throwing: error) } }
        }
        device = d
        coordinator = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        var s = ControlSupport()
        s.focusPoint = d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.autoFocus)
        s.focusLock = d.isFocusModeSupported(.locked)
        s.exposureLock = d.isExposureModeSupported(.locked)
        (s.evMin, s.evMax) = (max(-4, Double(d.minExposureTargetBias)), min(4, Double(d.maxExposureTargetBias)))
        s.whiteBalance = (d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) ? ["auto"] : []) + (d.isLockingWhiteBalanceWithCustomDeviceGainsSupported ? Self.temperatures.map(\.0) : [])
        support = s
        apply(controls)
    }

    private nonisolated static func configure(_ session: AVCaptureSession, _ output: Output, _ queue: DispatchQueue, _ d: AVCaptureDevice, _ format: VideoFormat, _ audio: Bool) throws {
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
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off } // on a stand it only costs heat and latency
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
        d.unlockForConfiguration()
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
        let point = CGPoint(x: c.focusX, y: c.focusY)
        switch c.focus {
        case .auto:
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        case .locked: if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
        case .point:
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = point }
            if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            if d.isExposurePointOfInterestSupported, !c.exposureLocked { d.exposurePointOfInterest = point }
        }
        let exposure: AVCaptureDevice.ExposureMode = c.exposureLocked ? .locked : .continuousAutoExposure
        if d.isExposureModeSupported(exposure), d.exposureMode != exposure { d.exposureMode = exposure }
        d.setExposureTargetBias(min(max(Float(c.ev), d.minExposureTargetBias), d.maxExposureTargetBias))
        if let t = Self.temperatures.first(where: { $0.0 == c.whiteBalance })?.1, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
            var g = d.deviceWhiteBalanceGains(for: .init(temperature: t, tint: 0))
            g.redGain = min(max(g.redGain, 1), d.maxWhiteBalanceGain)
            g.greenGain = min(max(g.greenGain, 1), d.maxWhiteBalanceGain)
            g.blueGain = min(max(g.blueGain, 1), d.maxWhiteBalanceGain)
            d.setWhiteBalanceModeLocked(with: g)
        } else if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
    }

    public func close() {
        coordinator = nil
        device = nil
        configuring.async { [session] in if session.isRunning { session.stopRunning() }; try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }
}
#endif
