import Foundation

/// Finds where a camera's scratch audio sits inside the clean DJ master by cross-correlating onset envelopes.
/// Resolution is 5 ms. This lines up angles for editing; it is not sample-accurate sync.
public enum AudioAlign {
    public static let envelopeRate = 200
    /// Below this the match is noise and must not be applied automatically.
    public static let minimumConfidence = 12.0
    /// A sound that changes less than this from one moment to the next has nothing to compare: silence, hum, a steady tone.
    static let steady = 0.02
    public struct Match: Sendable { public let offsetSeconds: Double, confidence: Double }

    /// Streams mono samples into 5 ms energy bins without keeping the audio in memory.
    public struct EnvelopeBuilder: Sendable {
        private var energy: [Float] = [], sum = 0.0, inBin = 0, count = 0, last: Float = 0, seams = [0]
        private let perBin: Double
        private var next: Double
        public init(sampleRate: Double) { perBin = sampleRate / Double(envelopeRate); next = perBin }

        public mutating func add(_ s: Float) {
            let edge = Double(s) - 0.95 * Double(last) // light pre-emphasis: phones and PA differ most in the lows
            last = s
            sum += edge * edge
            inBin += 1
            count += 1
            guard Double(count) >= next else { return }
            energy.append(Float(log(1e-7 + sum / Double(inBin))))
            sum = 0
            inBin = 0
            next += perBin
        }

        /// Here another file begins. What the decoder does in its first moments is not something anybody heard.
        public mutating func seam() { seams.append(energy.count) }

        /// Rectified energy rise, normalised to zero mean and unit variance.
        public func finish() -> [Float] {
            guard energy.count > 1 else { return [] }
            var rise = [Float](repeating: 0, count: energy.count)
            for i in 1..<energy.count { rise[i] = max(0, energy[i] - energy[i - 1]) }
            for s in seams { for i in max(0, s - 2)..<max(0, s - 2, min(rise.count, s + 14)) { rise[i] = 0 } }
            let mean = rise.reduce(0) { $0 + Double($1) } / Double(rise.count)
            let sd = (rise.reduce(0) { $0 + (Double($1) - mean) * (Double($1) - mean) } / Double(rise.count)).squareRoot()
            return rise.map { sd < steady ? 0 : Float((Double($0) - mean) / sd) }
        }
    }

    public static func envelope(_ mono: [Float], sampleRate: Double) -> [Float] {
        var b = EnvelopeBuilder(sampleRate: sampleRate)
        for s in mono { b.add(s) }
        return b.finish()
    }

    /// Offset of `clip` within `master`; confidence is peak height over the correlation's spread. With a clock-based guess (`near`,
    /// good to `within` seconds) only that stretch is searched, so a loop that repeats cannot be taken for its neighbour.
    public static func find(master: [Float], clip: [Float], near: Double? = nil, within: Double = 1) -> Match? {
        guard master.count >= envelopeRate, clip.count >= envelopeRate * 3 else { return nil }
        var n = 1
        while n < master.count + clip.count { n <<= 1 }
        // Both inputs are real, so one complex transform carries both: x = master + i·clip.
        var re = [Double](repeating: 0, count: n), im = re
        for i in master.indices { re[i] = Double(master[i]) }
        for i in clip.indices { im[i] = Double(clip[i]) }
        fft(&re, &im)
        var cr = [Double](repeating: 0, count: n), ci = cr
        for k in 0..<n {
            let j = (n - k) & (n - 1)
            let ar = (re[k] + re[j]) / 2, ai = (im[k] - im[j]) / 2       // master spectrum
            let br = (im[k] + im[j]) / 2, bi = (re[j] - re[k]) / 2       // clip spectrum
            cr[k] = ar * br + ai * bi
            ci[k] = -(ai * br - ar * bi)                                 // conjugated: a forward transform then inverts
        }
        fft(&cr, &ci)
        var best = 0, peak = -Double.infinity, sum = 0.0, square = 0.0
        for i in 0..<n {
            let v = cr[i] / Double(n)
            sum += v
            square += v * v
            if v > peak, near == nil || abs(Double(i > master.count ? i - n : i) / Double(envelopeRate) - near!) <= within { peak = v; best = i }
        }
        guard peak.isFinite else { return nil }
        let mean = sum / Double(n), spread = max(1e-12, square / Double(n) - mean * mean).squareRoot()
        let lag = best > master.count ? best - n : best
        return Match(offsetSeconds: Double(lag) / Double(envelopeRate), confidence: (peak - mean) / spread)
    }

    private static func fft(_ re: inout [Double], _ im: inout [Double]) {
        let n = re.count
        re.withUnsafeMutableBufferPointer { re in
            im.withUnsafeMutableBufferPointer { im in
                var j = 0
                for i in 1..<n {
                    var bit = n >> 1
                    while j & bit != 0 { j ^= bit; bit >>= 1 }
                    j ^= bit
                    if i < j { re.swapAt(i, j); im.swapAt(i, j) }
                }
                let wr = (0..<n / 2).map { cos(-2 * .pi * Double($0) / Double(n)) }, wi = (0..<n / 2).map { sin(-2 * .pi * Double($0) / Double(n)) }
                var len = 2
                while len <= n {
                    let half = len / 2, step = n / len
                    var i = 0
                    while i < n {
                        for k in 0..<half {
                            let a = i + k, b = a + half, r = wr[k * step], s = wi[k * step]
                            let vr = re[b] * r - im[b] * s, vi = re[b] * s + im[b] * r
                            re[b] = re[a] - vr; im[b] = im[a] - vi
                            re[a] += vr; im[a] += vi
                        }
                        i += len
                    }
                    len <<= 1
                }
            }
        }
    }
}
