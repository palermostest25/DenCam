#if canImport(AVFoundation)
import AVFoundation
import DenCamCore
import VideoToolbox

public struct ClosedSegment: Sendable {
    public let seq: Int, partial: URL, startPtsUs: Int64, durationMs: Int64, frames: Int64, gapBeforeUs: Int64, hasAudio: Bool
}

public struct RecorderStats: Sendable, Equatable { public var samples: Int64 = 0, dropped: Int64 = 0, refused: Int64 = 0, bytes: Int64 = 0, lastPts: CMTime = .invalid }

/// Writes one take as independently playable MP4 files. The next writer is opened before it is needed, so a rollover only
/// changes which writer receives the next frame and no frame is lost. Call `video`, `audio` and control methods on `queue`.
public final class SegmentRecorder: @unchecked Sendable {
    public enum Event: Sendable {
        case firstSample(CMTime), opened(Int), closed(ClosedSegment), audioLost, failed(String, String), finished
    }

    private final class Part {
        let seq: Int, url: URL, writer: AVAssetWriter, video: AVAssetWriterInput, audio: AVAssetWriterInput?
        var first = CMTime.invalid, last = CMTime.invalid, frames: Int64 = 0, gapUs: Int64 = 0, hasAudio = false
        init(seq: Int, url: URL, writer: AVAssetWriter, video: AVAssetWriterInput, audio: AVAssetWriterInput?) { self.seq = seq; self.url = url; self.writer = writer; self.video = video; self.audio = audio }
    }

    private let queue: DispatchQueue, format: VideoFormat, audioOn: Bool, segment: CMTime, frame: CMTime, events: @Sendable (Event) -> Void
    private let preparing = DispatchQueue(label: "dencam.prepare", qos: .userInitiated)
    private let closing = DispatchGroup()
    private var directory: URL!, rotation = 0, startAt = CMTime.invalid
    private var running = false, stopping = false, failed = false, splitNow = false
    private var part: Part?, next: Part?
    private var takeStart = CMTime.invalid, cutAt = CMTime.invalid // end of a file closed by `split`
    private var heldAudio: [CMSampleBuffer] = []
    private var audioAt = CMTime.invalid, audioLost = false
    private var closedBytes: Int64 = 0
    private var toldLost: Int64 = 0, seenLost: Int64 = 0
    private let lock = NSLock()
    private var shared = RecorderStats()
    private var current: URL?

    public init(queue: DispatchQueue, format: VideoFormat, audio: Bool, segmentSeconds: Double, events: @escaping @Sendable (Event) -> Void) {
        self.queue = queue
        self.format = format
        audioOn = audio
        segment = CMTime(seconds: segmentSeconds, preferredTimescale: 600)
        frame = CMTime(value: 1, timescale: CMTimeScale(format.fps))
        self.events = events
    }

    /// Read on `queue`.
    public var isRunning: Bool { running }

    /// Safe from any thread.
    public var stats: RecorderStats {
        lock.lock()
        defer { lock.unlock() }
        var s = shared
        s.bytes = closedBytes + (current.map(Storage.size) ?? 0)
        return s
    }
    private func share(_ change: (inout RecorderStats) -> Void) { lock.lock(); change(&shared); lock.unlock() }

    /// Frames before `at` are discarded; the first frame at or after it begins the take.
    public func start(directory: URL, rotation: Int, at: CMTime) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        self.directory = directory
        self.rotation = rotation
        startAt = at
        next = try prepare(1)
        running = true
    }

    /// `finished` follows once every segment is closed.
    public func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard running, !stopping else { return }
        stopping = true
        if let p = part {
            flushAudio(until: p.last + frame, cut: true)
            close(p, end: p.last + frame)
        }
        part = nil
        discardNext()
        lock.lock(); current = nil; lock.unlock()
        closing.notify(queue: queue) { self.running = false; self.events(.finished) }
    }

    /// Closes the current file at once; the next frame begins a new one. If the next file is not open yet, the cut follows
    /// as soon as it is.
    public func split() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let p = part, !stopping, !failed else { return }
        guard next != nil else { splitNow = true; return }
        cutAt = p.last + frame
        flushAudio(until: cutAt, cut: true)
        close(p, end: cutAt)
        part = nil
        lock.lock(); current = nil; lock.unlock()
    }

    public func dropped(_ n: Int64 = 1) { if part != nil { lost(told: n) } }

    /// A frame that the camera or encoder reports as lost also leaves a gap in the timestamps. Both are counted, and the
    /// larger number is reported, so no frame counts twice and none is hidden.
    private func lost(told: Int64 = 0, seen: Int64 = 0) {
        toldLost += told
        seenLost += seen
        share { $0.dropped = max(toldLost, seenLost) }
    }

    // MARK: Samples

    public func video(_ sample: CMSampleBuffer) {
        guard running, !stopping, !failed else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts >= startAt else { return }
        if part == nil || splitNow || pts - part!.first >= segment - CMTimeMultiplyByRatio(frame, multiplier: 1, divisor: 2) { roll(at: pts) }
        guard let p = part else { return }
        guard p.writer.status == .writing else { return fail(p) }
        guard p.video.isReadyForMoreMediaData else { share { $0.refused += 1 }; return lost(told: 1) }
        guard p.video.append(sample) else { return fail(p) }
        if p.last.isValid { // frames the camera itself skipped
            let missed = Int64((CMTimeSubtract(pts, p.last).seconds * Double(format.fps)).rounded()) - 1
            if missed > 0 { lost(seen: missed) }
        }
        p.last = pts
        p.frames += 1
        share { $0.samples += 1; $0.lastPts = pts }
        if !takeStart.isValid { takeStart = pts; events(.firstSample(pts)) }
        flushAudio(until: pts)
        if audioOn, !audioLost, (pts - (audioAt.isValid ? audioAt : takeStart)).seconds > 2 { audioLost = true; events(.audioLost) }
    }

    public func audio(_ sample: CMSampleBuffer) {
        guard running, !stopping, !failed, audioOn else { return }
        heldAudio.append(sample)
        if heldAudio.count > 400 { heldAudio.removeFirst() } // video has not started or has stalled
    }

    private func roll(at pts: CMTime) {
        guard let n = next else { // the previous file is still open and healthy; keep it rather than lose frames
            if part == nil { failed = true; events(.failed("RECORDER_ERROR", "The recorder could not open its first file")) }
            return
        }
        next = nil
        splitNow = false
        if let p = part {
            flushAudio(until: pts, cut: true)
            n.gapUs = Int64(((pts - p.last - frame).seconds * 1_000_000).rounded())
            close(p, end: pts)
        } else if cutAt.isValid {
            n.gapUs = Int64(((pts - cutAt).seconds * 1_000_000).rounded())
        }
        cutAt = .invalid
        n.first = pts
        n.writer.startSession(atSourceTime: pts)
        part = n
        lock.lock(); current = n.url; lock.unlock()
        events(.opened(n.seq))
        preparing.async {
            let made = Result { try self.prepare(n.seq + 1) }
            self.queue.async {
                switch made {
                case .success(let p): if self.stopping || self.failed { p.writer.cancelWriting() } else { self.next = p }
                case .failure(let e): self.events(.failed("RECORDER_ERROR", "The next segment could not be opened: \(e.localizedDescription)"))
                }
            }
        }
    }

    /// Audio waits until video has passed it, then is cut exactly at segment boundaries.
    private func flushAudio(until limit: CMTime, cut: Bool = false) {
        guard let p = part, let input = p.audio else { return }
        while let s = heldAudio.first {
            let start = CMSampleBufferGetPresentationTimeStamp(s), end = start + CMSampleBufferGetDuration(s), count = CMSampleBufferGetNumSamples(s)
            if end <= p.first { heldAudio.removeFirst(); continue }
            guard start < limit else { return }
            func index(_ t: CMTime) -> Int { min(max(Int((Double(count) * (t - start).seconds / max((end - start).seconds, 1e-9)).rounded()), 0), count) }
            let from = start < p.first ? index(p.first) : 0, to = end > limit ? index(limit) : count
            // Only a segment boundary may split a buffer; otherwise wait until video has caught up with all of it.
            if to < count, !cut { return }
            if to > from, let piece = from == 0 && to == count ? s : Self.slice(s, from, to - from) {
                if input.isReadyForMoreMediaData, input.append(piece) { p.hasAudio = true; audioAt = end }
            }
            if to < count {
                if let rest = Self.slice(s, to, count - to) { heldAudio[0] = rest } else { heldAudio.removeFirst() }
                return
            }
            heldAudio.removeFirst()
        }
    }

    private static func slice(_ s: CMSampleBuffer, _ at: Int, _ n: Int) -> CMSampleBuffer? {
        guard n > 0 else { return nil }
        var out: CMSampleBuffer?
        CMSampleBufferCopySampleBufferForRange(allocator: nil, sampleBuffer: s, sampleRange: CFRange(location: at, length: n), sampleBufferOut: &out)
        return out
    }

    // MARK: Writers

    private func prepare(_ seq: Int) throws -> Part {
        let url = directory.appendingPathComponent(Clip.name(seq, "partial"))
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        var compression: [String: Any] = [AVVideoAverageBitRateKey: format.bitrate, AVVideoExpectedSourceFrameRateKey: format.fps, AVVideoMaxKeyFrameIntervalDurationKey: 1, AVVideoAllowFrameReorderingKey: false]
        if format.codec == "h264" { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
        if format.dynamicRange != nil { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel }
        var output: [String: Any] = [AVVideoCodecKey: format.codec == "hevc" ? AVVideoCodecType.hevc : .h264, AVVideoWidthKey: format.width, AVVideoHeightKey: format.height, AVVideoCompressionPropertiesKey: compression]
        switch format.dynamicRange {
        case nil: output[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        case "hlg": output[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        default: break // Log has no standard label; the camera's own description of each frame is kept
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: output)
        video.expectsMediaDataInRealTime = true
        video.transform = CGAffineTransform(rotationAngle: Double(rotation) * .pi / 180)
        guard writer.canAdd(video) else { throw ProtocolError("RECORDER_ERROR", "This device cannot encode \(format.label)") }
        writer.add(video)
        var audio: AVAssetWriterInput?
        if audioOn {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000])
            a.expectsMediaDataInRealTime = true
            if writer.canAdd(a) { writer.add(a); audio = a }
        }
        guard writer.startWriting() else { throw writer.error ?? ProtocolError("RECORDER_ERROR", "The file could not be opened") }
        return Part(seq: seq, url: url, writer: writer, video: video, audio: audio)
    }

    private func close(_ p: Part, end: CMTime) {
        guard p.frames > 0 else { p.writer.cancelWriting(); return }
        closing.enter()
        p.video.markAsFinished()
        p.audio?.markAsFinished()
        p.writer.endSession(atSourceTime: end)
        let origin = takeStart
        p.writer.finishWriting { [self] in
            if p.writer.status == .completed {
                let size = Storage.size(p.url)
                lock.lock(); closedBytes += size; lock.unlock()
                events(.closed(ClosedSegment(seq: p.seq, partial: p.url, startPtsUs: Int64(((p.first - origin).seconds * 1_000_000).rounded()), durationMs: Int64(((end - p.first).seconds * 1000).rounded()),
                                             frames: p.frames, gapBeforeUs: p.gapUs, hasAudio: p.hasAudio)))
            } else {
                events(.failed("FINALISE_ERROR", "Segment \(p.seq) could not be finished: \(p.writer.error?.localizedDescription ?? "unknown error")"))
            }
            closing.leave()
        }
    }

    private func discardNext() { next?.writer.cancelWriting(); next = nil }

    private func fail(_ p: Part) {
        guard !failed else { return }
        failed = true
        events(.failed("RECORDER_ERROR", "Writing failed: \(p.writer.error?.localizedDescription ?? "unknown error")"))
    }
}

/// Reads what the recovery scan needs from a finished file.
public enum MediaFile {
    public static func probe(_ url: URL) -> MediaProbe? {
        // AVFoundation chooses the parser by extension, and unfinished work uses another one.
        var target = url
        if url.pathExtension != "mp4" {
            target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
            guard (try? FileManager.default.linkItem(at: url, to: target)) != nil || (try? FileManager.default.createSymbolicLink(at: target, withDestinationURL: url)) != nil else { return nil }
        }
        defer { if target != url { try? FileManager.default.removeItem(at: target) } }
        let asset = AVURLAsset(url: target), done = DispatchSemaphore(value: 0), box = Box()
        Task.detached {
            defer { done.signal() }
            guard let v = try? await asset.loadTracks(withMediaType: .video).first, let duration = try? await asset.load(.duration),
                  let (size, transform, rate) = try? await v.load(.naturalSize, .preferredTransform, .nominalFrameRate) else { return }
            let audio = (try? await asset.loadTracks(withMediaType: .audio).first) != nil
            let degrees = (Int((atan2(transform.b, transform.a) * 180 / .pi).rounded()) + 360) % 360
            box.value = MediaProbe(durationMs: Int64(duration.seconds * 1000), width: Int(size.width), height: Int(size.height), rotation: degrees, frames: Int64((duration.seconds * Double(rate)).rounded()), audioCodec: audio ? "aac" : nil)
        }
        done.wait()
        return box.value
    }
    private final class Box: @unchecked Sendable { var value: MediaProbe? }
}
#endif
