using System.Numerics;

namespace DenCam.Core;

/// <summary>
/// Finds where a camera's scratch audio sits inside the clean DJ master by cross-correlating onset envelopes.
/// Resolution is 5 ms. This lines up angles for editing; it is not sample-accurate sync.
/// </summary>
public static class AudioAlign
{
    public const int EnvelopeRate = 200;
    /// <summary>A sound that changes less than this from one moment to the next has nothing to compare: silence, hum, a steady tone.</summary>
    const double Steady = 0.02;
    public sealed record Match(double OffsetSeconds, double Confidence);

    /// <summary>Streams mono samples into 5 ms energy bins without keeping the audio in memory.</summary>
    public sealed class Builder(double sampleRate)
    {
        readonly List<float> energy = [];
        readonly double perBin = sampleRate / EnvelopeRate;
        double sum, next = sampleRate / EnvelopeRate;
        int inBin;
        long count;
        float last;
        readonly List<int> seams = [0];

        /// <summary>Here another file begins. What the decoder does in its first moments is not something anybody heard.</summary>
        public void Seam() => seams.Add(energy.Count);

        public void Add(float s)
        {
            var edge = s - 0.95 * last; // light pre-emphasis: phones and PA differ most in the lows
            last = s;
            sum += edge * edge;
            inBin++;
            if (++count < next) return;
            energy.Add((float)Math.Log(1e-7 + sum / inBin));
            (sum, inBin) = (0, 0);
            next += perBin;
        }

        /// <summary>Rectified energy rise, normalised to zero mean and unit variance.</summary>
        public float[] Finish()
        {
            if (energy.Count < 2) return [];
            var rise = new float[energy.Count];
            for (var i = 1; i < rise.Length; i++) rise[i] = Math.Max(0, energy[i] - energy[i - 1]);
            foreach (var s in seams) for (var i = Math.Max(0, s - 2); i < Math.Min(rise.Length, s + 14); i++) rise[i] = 0;
            var mean = rise.Average(v => (double)v);
            var sd = Math.Sqrt(rise.Average(v => (v - mean) * (v - mean)));
            for (var i = 0; i < rise.Length; i++) rise[i] = sd < Steady ? 0 : (float)((rise[i] - mean) / sd);
            return rise;
        }
    }

    public static float[] Envelope(IEnumerable<float> mono, int sampleRate)
    {
        var b = new Builder(sampleRate);
        foreach (var s in mono) b.Add(s);
        return b.Finish();
    }

    /// <summary>Offset of <paramref name="clip"/> within <paramref name="master"/>; confidence is peak height over the correlation's spread.
    /// With a clock-based guess (<paramref name="near"/>, good to <paramref name="within"/> seconds) only that stretch is searched, so a loop that repeats cannot be taken for its neighbour.</summary>
    public static Match? Find(float[] master, float[] clip, double? near = null, double within = 1)
    {
        if (master.Length < EnvelopeRate || clip.Length < EnvelopeRate * 3) return null;
        var n = 1;
        while (n < master.Length + clip.Length) n <<= 1;
        var a = new Complex[n];
        var b = new Complex[n];
        for (var i = 0; i < master.Length; i++) a[i] = master[i];
        for (var i = 0; i < clip.Length; i++) b[i] = clip[i];
        Fft(a, false);
        Fft(b, false);
        for (var i = 0; i < n; i++) a[i] *= Complex.Conjugate(b[i]);
        Fft(a, true);
        int best = 0;
        double peak = double.MinValue, sum = 0, square = 0;
        for (var i = 0; i < n; i++)
        {
            var v = a[i].Real;
            sum += v;
            square += v * v;
            if (v > peak && (near is not { } g || Math.Abs((double)(i > master.Length ? i - n : i) / EnvelopeRate - g) <= within)) (peak, best) = (v, i);
        }
        if (peak == double.MinValue) return null;
        var spread = Math.Sqrt(Math.Max(1e-12, square / n - sum / n * (sum / n)));
        var lag = best > master.Length ? best - n : best;
        return new((double)lag / EnvelopeRate, (peak - sum / n) / spread);
    }

    /// <summary>Below this the match is noise and must not be applied automatically.</summary>
    public const double MinimumConfidence = 12;

    static void Fft(Complex[] x, bool inverse)
    {
        var n = x.Length;
        for (int i = 1, j = 0; i < n; i++)
        {
            var bit = n >> 1;
            for (; (j & bit) != 0; bit >>= 1) j ^= bit;
            j ^= bit;
            if (i < j) (x[i], x[j]) = (x[j], x[i]);
        }
        for (var len = 2; len <= n; len <<= 1)
        {
            var half = len / 2;
            var w = new Complex[half];
            for (var k = 0; k < half; k++) w[k] = Complex.FromPolarCoordinates(1, (inverse ? 2 : -2) * Math.PI * k / len);
            for (var i = 0; i < n; i += len)
                for (var k = 0; k < half; k++)
                {
                    var u = x[i + k];
                    var v = x[i + k + half] * w[k];
                    x[i + k] = u + v;
                    x[i + k + half] = u - v;
                }
        }
        if (inverse) for (var i = 0; i < n; i++) x[i] /= n;
    }
}
