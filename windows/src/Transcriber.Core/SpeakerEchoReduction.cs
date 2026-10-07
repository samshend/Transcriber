using System.Globalization;

namespace Transcriber.Core;

public sealed record EchoEvidence(bool Detected, int DelayMilliseconds, int MatchingWindows, double Correlation);
public sealed record EchoReductionResult(string MicrophonePath, string Status, string? Warning = null);

/// <summary>Offline, reference-based echo reduction. Never changes the captured source files.</summary>
public static class SpeakerEchoReduction
{
    // Analyze short windows throughout the call, not just the greeting. Downsampling keeps
    // the delay search bounded; requiring repeated evidence avoids filtering headphone calls.
    public static EchoEvidence Analyze(float[] microphone, float[] system, int sampleRate,
        CancellationToken cancellationToken = default)
    {
        if (sampleRate != 16000) throw new ArgumentException("Echo analysis requires 16 kHz audio.", nameof(sampleRate));
        var count = Math.Min(microphone.Length, system.Length) / 16;
        if (count < 3000) return new(false, 0, 0, 0);
        var mic = Downsample(microphone, count);
        var reference = Downsample(system, count);
        var matches = new List<(int Delay, double Correlation)>();
        for (var window = 0; window < 12; window++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var start = 600 + (int)((long)(count - 1800) * window / 11);
            double micPower = 0;
            for (var i = 0; i < 1000; i++) micPower += mic[start + i] * mic[start + i];
            if (micPower < 0.0001) continue;
            double best = 0;
            var delay = 0;
            for (var lag = -150; lag <= 500; lag++)
            {
                double dot = 0, referencePower = 0;
                for (var i = 0; i < 1000; i++)
                {
                    var value = reference[start + i - lag];
                    dot += mic[start + i] * value;
                    referencePower += value * value;
                }
                if (referencePower < 0.0001) continue;
                var correlation = Math.Abs(dot) / Math.Sqrt(micPower * referencePower);
                if (correlation > best) { best = correlation; delay = lag; }
            }
            if (best >= 0.35) matches.Add((delay, best));
        }
        if (matches.Count < 3) return new(false, 0, matches.Count, matches.Count == 0 ? 0 : matches.Max(x => x.Correlation));
        var median = matches.OrderBy(x => x.Delay).ElementAt(matches.Count / 2).Delay;
        var consistent = matches.Where(x => Math.Abs(x.Delay - median) <= 20).ToList();
        return new(consistent.Count >= 3, median, consistent.Count, consistent.Average(x => x.Correlation));
    }

    private static float[] Downsample(float[] samples, int count)
    {
        var result = new float[count];
        for (var i = 0; i < count; i++)
        {
            double total = 0;
            for (var j = 0; j < 16; j++) total += samples[i * 16 + j];
            result[i] = (float)(total / 16);
        }
        return result;
    }

    public static async Task<EchoReductionResult> PrepareAsync(string ffmpeg, string microphone,
        string system, string workDirectory, Action<string> log, CancellationToken cancellationToken)
    {
        var mic = Path.Combine(workDirectory, "echo-microphone.wav");
        var reference = Path.Combine(workDirectory, "echo-reference.wav");
        var output = Path.Combine(workDirectory, "echo-reduced.wav");
        try
        {
            foreach (var (source, target) in new[] { (microphone, mic), (system, reference) })
                await ProcessRunner.RunOrThrowAsync(ffmpeg,
                    ["-hide_banner", "-nostdin", "-y", "-i", source, "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", target],
                    "ffmpeg", cancellationToken: cancellationToken).ConfigureAwait(false);
            var (micSamples, rate) = PcmWave.ReadMono16(mic);
            var (refSamples, _) = PcmWave.ReadMono16(reference);
            var evidence = Analyze(micSamples, refSamples, rate, cancellationToken);
            log($"ECHO detected={evidence.Detected} delay_ms={evidence.DelayMilliseconds} windows={evidence.MatchingWindows} correlation={evidence.Correlation:F3}");
            if (!evidence.Detected) return new(microphone, "not-detected");
            var clean = SpeexEchoFilter.Apply(Path.Combine(Path.GetDirectoryName(Path.GetFullPath(ffmpeg))!, "libspeexdsp-1.dll"),
                micSamples, refSamples, evidence.DelayMilliseconds, cancellationToken);
            RecognitionWindows.WritePcm16(output, clean, rate);
            // Refuse gross amplification/divergence rather than sending damaged audio to ASR.
            double before = 0, after = 0;
            for (var i = 0; i < clean.Length; i++) { before += micSamples[i] * micSamples[i]; after += clean[i] * clean[i]; }
            if (after > before * 1.25) throw new InvalidDataException("Echo filter amplified the recording unexpectedly.");
            log($"ECHO applied samples={clean.Length} energy_ratio={after / Math.Max(before, 1e-12):F4}");
            return new(output, "speexdsp");
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception error) when (error is IOException or ToolFailure or InvalidDataException or DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            log("ECHO failed: " + error.Message);
            return new(microphone, "failed", "Speaker echo could not be reduced; some remote speech may be labelled as yours.");
        }
    }
}
