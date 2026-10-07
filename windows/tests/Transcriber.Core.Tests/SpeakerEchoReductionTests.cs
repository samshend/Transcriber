using Transcriber.Core;

namespace Transcriber.Core.Tests;

public class SpeakerEchoReductionTests
{
    private static float[] Noise(int seed, int seconds)
    {
        var random = new Random(seed);
        return Enumerable.Range(0, seconds * 16000).Select(_ => (float)(random.NextDouble() - 0.5) * 0.5f).ToArray();
    }

    [Theory]
    [InlineData(43, 1)]
    [InlineData(230, -1)]
    [InlineData(-60, 1)]
    public void DetectsRepeatedDelayedEchoEvenWithIndependentLocalSpeech(int delay, int polarity)
    {
        var reference = Noise(1, 15);
        var local = Noise(2, 15);
        var mic = new float[reference.Length];
        for (var i = 0; i < mic.Length; i++)
        {
            var source = i - delay * 16;
            mic[i] = local[i] * 0.2f + (source >= 0 && source < reference.Length ? reference[source] * polarity * 0.7f : 0);
        }
        var result = SpeakerEchoReduction.Analyze(mic, reference, 16000);
        Assert.True(result.Detected);
        Assert.InRange(result.DelayMilliseconds, delay - 1, delay + 1);
    }

    [Fact]
    public void IndependentSpeakersAreNotTreatedAsEcho()
        => Assert.False(SpeakerEchoReduction.Analyze(Noise(1, 15), Noise(2, 15), 16000).Detected);

    [Fact]
    public void SilenceAndShortClipsAreLeftAlone()
    {
        Assert.False(SpeakerEchoReduction.Analyze(new float[160000], new float[160000], 16000).Detected);
        var shortClip = Noise(1, 1);
        Assert.False(SpeakerEchoReduction.Analyze(shortClip, shortClip, 16000).Detected);
    }

    [Fact]
    public void CancellationStopsAnalysis()
    {
        using var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        Assert.Throws<OperationCanceledException>(() => SpeakerEchoReduction.Analyze(Noise(1, 5), Noise(2, 5), 16000, cancellation.Token));
    }

}
