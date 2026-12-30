#if canImport(AVFoundation)
import AVFoundation
import CoreImage
import DenCamCore
import Vision

public struct Lens: Sendable, Equatable, Identifiable {
    public struct Format: Sendable, Equatable { public let width: Int, height: Int, fps: [Int], codecs: [String], range: String?
        public init(width: Int, height: Int, fps: [Int], codecs: [String], range: String? = nil) { self.width = width; self.height = height; self.fps = fps; self.codecs = codecs; self.range = range }
    }
    public let id: String, name: String, front: Bool, minZoom: Double, maxZoom: Double, formats: [Format]
    /// Zoom 1 of this lens compared with the main camera. `combined`: several cameras behind one zoom, also during a recording.
    public let factor: Double, combined: Bool
    /// Combined lenses begin at their widest camera; the operator expects 1×.
    public var startZoom: Double { combined ? min(max(1 / factor, minZoom), maxZoom) : 1 }
    public init(id: String, name: String, front: Bool, minZoom: Double, maxZoom: Double, factor: Double = 1, combined: Bool = false, formats: [Format]) { self.factor = factor; self.combined = combined; self.id = id; self.name = name; self.front = front; self.minZoom = minZoom; self.maxZoom = maxZoom; self.formats = formats }

    public func supports(_ f: VideoFormat) -> Bool { options.contains { $0.same(as: f) } }
    /// Every usable combination. H.264 above 4K30 exceeds what phones encode reliably, so it is never offered.
    public var options: [VideoFormat] {
        formats.flatMap { f in f.fps.flatMap { r in f.codecs.filter { !($0 == "h264" && f.height >= 2160 && r > 30) }.map { VideoFormat(width: f.width, height: f.height, fps: r, codec: $0, bitrate: VideoFormat.bitrate(width: f.width, height: f.height, fps: r, codec: $0), dynamicRange: f.range) } } }
    }
    var json: JSON {
        ["id": JSON(id), "name": JSON(name), "facing": front ? "front" : "back", "minZoom": JSON(minZoom), "maxZoom": JSON(maxZoom), "factor": JSON(factor), "combined": JSON(combined),
         "formats": .array(formats.map { ["width": JSON($0.width), "height": JSON($0.height), "fps": .array($0.fps.map { JSON($0) }), "codecs": .array($0.codecs.map { JSON($0) }), "dynamicRanges": [JSON($0.range ?? "sdr")]] })]
    }
}

public struct Controls: Sendable, Equatable {
    public enum Focus: String, Sendable { case auto, locked, point, manual }
    public enum Exposure: String, Sendable { case auto, locked, manual }
    public var zoom = 1.0, exposure = Exposure.auto, ev = 0.0, iso = 100.0, shutterUs = 10_000.0, torch = false, stabilised = false
    /// From 0, nearest, to 1, farthest.
    public var distance = 1.0, temperature: Double?
    public var focus = Focus.auto, focusX = 0.5, focusY = 0.5, whiteBalance = "auto"
}

public struct ControlSupport: Sendable, Equatable {
    public var focusPoint = false, focusLock = false, exposureLock = false, evMin = 0.0, evMax = 0.0, whiteBalance: [String] = []
    public var isoMin = 0.0, isoMax = 0.0, shutterMinUs = 0.0, shutterMaxUs = 0.0, temperatureMin = 0.0, temperatureMax = 0.0, manualFocus = false, torch = false, stabilisation = false
    public init() {}
}

public struct Measured: Sendable { public var iso: Double?, shutterUs: Double?, distance: Double?; public init() {} }

public enum SourceEvent: Sendable {
    /// Capture cannot continue: camera taken, app in the background, media services reset.
    case lost(String, String)
    case restored
    case dropped
}

/// Where frames come from. `VideoCapture` is the phone's camera; `SyntheticSource` exists only for tests and simulators.
@MainActor public protocol CaptureSource: AnyObject {
    nonisolated var queue: DispatchQueue { get }
    var simulated: Bool { get }
    var lenses: [Lens] { get }
    var support: ControlSupport { get }
    /// Degrees clockwise that turn the delivered picture upright for how the phone is held now.
    var rotation: Int { get }
    /// Called on `queue` with host-clock timestamps.
    nonisolated func setHandlers(video: (@Sendable (CMSampleBuffer) -> Void)?, audio: (@Sendable (CMSampleBuffer) -> Void)?)
    var onEvent: ((SourceEvent) -> Void)? { get set }
    func open(_ lens: Lens, _ format: VideoFormat, audio: Bool, _ controls: Controls) async throws
    func apply(_ controls: Controls)
    /// What the camera uses now, also in automatic exposure.
    var measured: Measured { get }
    func close()
}

public struct PreviewFrame: Sendable { public let jpeg: Data, width: Int, height: Int, monoMs: Int64 }

/// Makes small JPEGs from recorded frames on its own queue. A frame that arrives while one is being made is skipped.
public final class PreviewEncoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dencam.preview", qos: .utility), context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock(), color = CGColorSpace(name: CGColorSpace.sRGB)!
    private var busy = false, last = CMTime.invalid
    private var interval = 1 / 15.0, width = 640.0
    public var onFrame: (@Sendable (PreviewFrame) -> Void)?

    public func configure(fps: Int, width: Int) { lock.lock(); interval = fps > 0 ? 1 / Double(fps) : 0; self.width = Double(width); lock.unlock() }

    public func offer(_ sample: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        lock.lock()
        let take = interval > 0 && !busy && (!last.isValid || pts < last || (pts - last).seconds >= interval - 0.01), width = width
        if take { busy = true; last = pts }
        lock.unlock()
        guard take, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        // Draws from the camera's own buffer; holding one briefly does not starve capture.
        nonisolated(unsafe) let image = CIImage(cvPixelBuffer: pixels)
        queue.async { [self] in
            let scale = min(1, width / image.extent.width), small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let jpeg = context.jpegRepresentation(of: small, colorSpace: color, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.55])
            lock.lock(); busy = false; lock.unlock()
            if let jpeg { onFrame?(PreviewFrame(jpeg: jpeg, width: Int(small.extent.width), height: Int(small.extent.height), monoMs: Mono.ms(pts))) }
        }
    }
}

/// Finds pairing codes in the running camera picture. Idle unless the scanner is open.
public final class CodeReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dencam.scan", qos: .userInitiated), lock = NSLock()
    private var handler: (@Sendable (String) -> Void)?, busy = false, last = CMTime.invalid

    public init() {}
    public func onCode(_ h: (@Sendable (String) -> Void)?) { lock.lock(); handler = h; lock.unlock() }

    public func offer(_ sample: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        lock.lock()
        let found = handler, take = found != nil && !busy && (!last.isValid || pts < last || (pts - last).seconds >= 0.2)
        if take { busy = true; last = pts }
        lock.unlock()
        guard take else { return }
        nonisolated(unsafe) let image = CMSampleBufferGetImageBuffer(sample).map { CIImage(cvPixelBuffer: $0) } // also reads 10-bit pictures
        queue.async { [self] in
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            if let image { try? VNImageRequestHandler(ciImage: image).perform([request]) }
            lock.lock(); busy = false; lock.unlock()
            for text in (request.results ?? []).compactMap(\.payloadStringValue) { found?(text) }
        }
    }
}

/// The phone clock used in the protocol: host time, the same clock that stamps camera frames.
public enum Mono {
    public static var now: Int64 { ms(CMClockGetTime(CMClockGetHostTimeClock())) }
    public static func ms(_ t: CMTime) -> Int64 { t.isValid ? Int64((t.seconds * 1000).rounded()) : 0 }
    public static func time(_ ms: Int64) -> CMTime { CMTime(value: ms, timescale: 1000) }
}
#endif
