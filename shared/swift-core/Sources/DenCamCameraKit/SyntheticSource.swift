#if canImport(AVFoundation) && (os(macOS) || targetEnvironment(simulator))
import AVFoundation
import CoreText
import DenCamCore

/// A drawn picture and a click track for tests and the iOS Simulator, which has no camera. Not compiled into device builds.
@MainActor public final class SyntheticSource: CaptureSource {
    public nonisolated let queue = DispatchQueue(label: "dencam.capture", qos: .userInteractive)
    public let simulated = true
    public let lenses = [
        Lens(id: "sim-wide", name: "Simulated wide", front: false, minZoom: 1, maxZoom: 5, factor: 1, formats: [.init(width: 1920, height: 1080, fps: [30, 60], codecs: ["h264", "hevc"]), .init(width: 1920, height: 1080, fps: [30], codecs: ["hevc"], range: "hlg"), .init(width: 1280, height: 720, fps: [30, 60], codecs: ["h264", "hevc"]), .init(width: 1280, height: 720, fps: [30], codecs: ["hevc"], range: "hlg")]),
        Lens(id: "sim-ultra", name: "Simulated ultra wide", front: false, minZoom: 1, maxZoom: 2, factor: 0.5, formats: [.init(width: 1920, height: 1080, fps: [30, 60], codecs: ["h264", "hevc"]), .init(width: 1280, height: 720, fps: [30, 60], codecs: ["h264", "hevc"])]),
        Lens(id: "sim-all", name: "Simulated, all lenses", front: false, minZoom: 1, maxZoom: 10, factor: 0.5, combined: true, formats: [.init(width: 1920, height: 1080, fps: [30, 60], codecs: ["h264", "hevc"]), .init(width: 1280, height: 720, fps: [30, 60], codecs: ["h264", "hevc"])]),
        Lens(id: "sim-front", name: "Simulated front", front: true, minZoom: 1, maxZoom: 1, formats: [.init(width: 1280, height: 720, fps: [30], codecs: ["h264"])]),
    ]
    public var support: ControlSupport { var s = ControlSupport(); (s.focusPoint, s.focusLock, s.exposureLock, s.evMin, s.evMax, s.whiteBalance) = (true, true, true, -2, 2, ["auto", "daylight", "locked"])
        (s.isoMin, s.isoMax, s.shutterMinUs, s.shutterMaxUs, s.temperatureMin, s.temperatureMax) = (50, 3200, 50, 33_333, 2500, 8000)
        (s.manualFocus, s.torch, s.stabilisation) = (true, true, true)
        return s }
    public var rotation = 0
    public var onEvent: ((SourceEvent) -> Void)?

    private final class Shared: @unchecked Sendable {
        var video: (@Sendable (CMSampleBuffer) -> Void)?, audio: (@Sendable (CMSampleBuffer) -> Void)?
        var timer: DispatchSourceTimer?, pool: CVPixelBufferPool?, frame: Int64 = 0, begun = CMTime.zero, audioSamples: Int64 = 0, skipped: Int64 = 0
    }
    private nonisolated let shared = Shared()
    public init() {}

    public nonisolated func setHandlers(video: (@Sendable (CMSampleBuffer) -> Void)?, audio: (@Sendable (CMSampleBuffer) -> Void)?) { queue.async { [shared] in shared.video = video; shared.audio = audio } }
    public private(set) var applied = Controls()
    public func apply(_ controls: Controls) { applied = controls }
    public var measured: Measured {
        var m = Measured()
        (m.iso, m.shutterUs, m.distance) = applied.exposure == .manual ? (applied.iso, applied.shutterUs, applied.distance) : (400, 10_000, 0.5)
        return m
    }

    public func open(_ lens: Lens, _ format: VideoFormat, audio: Bool, _ controls: Controls) async throws {
        close()
        applied = controls
        let shared = shared
        queue.sync {
            CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: format.width, kCVPixelBufferHeightKey: format.height, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &shared.pool)
            shared.frame = 0
            shared.audioSamples = 0
            shared.begun = CMClockGetTime(CMClockGetHostTimeClock())
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: 1 / Double(format.fps), leeway: .milliseconds(1))
            t.setEventHandler { Self.tick(shared, format, audio) }
            shared.timer = t
            t.resume()
        }
        if openingTakes > 0 { try? await Task.sleep(for: .seconds(openingTakes)) }
    }

    public func close() { queue.sync { shared.timer?.cancel(); shared.timer = nil } }

    /// Test hooks for what iOS does to a real camera.
    /// A real camera delivers its first pictures before it says that it is open.
    public var openingTakes = 0.0
    public var isRunning: Bool { queue.sync { shared.timer != nil } }
    public func simulateLoss(_ code: String, _ message: String) { close(); onEvent?(.lost(code, message)) }

    /// Frames that were never drawn because this computer was busy.
    public var skipped: Int64 { queue.sync { shared.skipped } }
    public func simulateStall(_ seconds: Double) { queue.async { Thread.sleep(forTimeInterval: seconds) } }

    private nonisolated static func tick(_ s: Shared, _ f: VideoFormat, _ audio: Bool) {
        // After a stall a real camera goes on with the current time and leaves a gap. It never lags behind for good.
        let due = Int64((CMClockGetTime(CMClockGetHostTimeClock()) - s.begun).seconds * Double(f.fps))
        if due > s.frame + 3 { s.skipped += due - s.frame; s.frame = due }
        let pts = s.begun + CMTime(value: s.frame, timescale: CMTimeScale(f.fps))
        guard let pool = s.pool else { return }
        var pixels: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixels)
        guard let pixels else { return }
        draw(pixels, s.frame, f)
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &description)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(f.fps)), presentationTimeStamp: pts, decodeTimeStamp: .invalid), sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: description!, sampleTiming: &timing, sampleBufferOut: &sample)
        s.frame += 1
        if audio {
            let due = Int64((pts - s.begun).seconds * 48_000)
            while s.audioSamples + 1024 <= due { if let a = click(s.audioSamples, s.begun) { s.audio?(a) }; s.audioSamples += 1024 }
        }
        if let sample { s.video?(sample) }
    }

    private nonisolated static func draw(_ p: CVPixelBuffer, _ frame: Int64, _ f: VideoFormat) {
        CVPixelBufferLockBaseAddress(p, [])
        defer { CVPixelBufferUnlockBaseAddress(p, []) }
        let w = CGFloat(f.width), h = CGFloat(f.height)
        guard let c = CGContext(data: CVPixelBufferGetBaseAddress(p), width: f.width, height: f.height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(p), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        c.setFillColor(CGColor(red: 0.07, green: 0.09, blue: 0.13, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let t = Double(frame) / Double(f.fps), x = (0.5 + 0.4 * sin(t)) * w
        c.setFillColor(CGColor(red: 0.2, green: 0.55, blue: 0.95, alpha: 1))
        c.fillEllipse(in: CGRect(x: x - h / 14, y: h * 0.18, width: h / 7, height: h / 7))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(format: "SIMULATED  %02d:%05.2f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo-Bold" as CFString, h / 10, nil), NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1)]))
        c.textPosition = CGPoint(x: w * 0.06, y: h * 0.55)
        CTLineDraw(line, c)
    }

    /// 1024 mono samples: a 1 kHz tick every half second.
    private nonisolated static func click(_ at: Int64, _ begun: CMTime) -> CMSampleBuffer? {
        let data = (0..<1024).map { i -> Int16 in let n = (at + Int64(i)) % 24_000; return n < 1200 ? Int16(12_000 * sin(Double(n) * 2 * .pi / 48)) : 0 }
        var d = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var description: CMAudioFormatDescription?, block: CMBlockBuffer?, sample: CMSampleBuffer?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: 2048, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 2048, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block, let description else { return nil }
        _ = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: 2048) }
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 1024, presentationTimeStamp: begun + CMTime(value: at, timescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        return sample
    }
}
#endif
