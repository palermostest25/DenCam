#if os(macOS)
import AVFoundation
import DenCamCore

/// Reads everything AVFoundation can: the sound of the phones' videos, WAV, AIFF, FLAC, MP3 and M4A.
public struct MacSound: SoundReader {
    public init() {}

    public func seconds(_ url: URL) async -> Double? {
        let a = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let t = try? await a.loadTracks(withMediaType: .audio), !t.isEmpty, let d = try? await a.load(.duration), d.isNumeric, d.seconds > 0 else { return nil }
        return d.seconds
    }

    public func read(_ url: URL, monoRate: Double?, _ take: (UnsafeBufferPointer<Float>, Double, Double, Int) throws -> Bool) async throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first, let f = try await track.load(.formatDescriptions).first, let basic = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee
        else { throw ProtocolError("NO_AUDIO", "No sound in \(url.lastPathComponent)") }
        let rate = monoRate ?? basic.mSampleRate, channels = monoRate != nil ? 1 : min(2, max(1, Int(basic.mChannelsPerFrame)))
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw reader.error ?? ProtocolError("NO_AUDIO", "Unreadable sound") }
        var values: [Float] = []
        while let s = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(s) else { continue }
            let n = CMBlockBufferGetDataLength(block) / 4, pts = CMSampleBufferGetOutputPresentationTimeStamp(s), at = pts.isNumeric ? pts.seconds : 0
            if values.count < n { values = [Float](repeating: 0, count: n) }
            _ = values.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 4, destination: $0.baseAddress!) }
            guard try values.withUnsafeBufferPointer({ try take(UnsafeBufferPointer(rebasing: $0[..<n]), at, rate, channels) }) else { reader.cancelReading(); return }
        }
        guard reader.status == .completed else { throw reader.error ?? ProtocolError("NO_AUDIO", "Unreadable sound") }
    }
}
#endif
