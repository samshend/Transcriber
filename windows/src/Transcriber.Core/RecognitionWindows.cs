namespace Transcriber.Core;

internal static class RecognitionWindows
{
    public static void WritePcm16(string path, ReadOnlySpan<float> samples, int rate)
    {
        using var writer = new BinaryWriter(File.Create(path));
        writer.Write("RIFF"u8); writer.Write(36 + samples.Length * 2); writer.Write("WAVEfmt "u8);
        writer.Write(16); writer.Write((short)1); writer.Write((short)1); writer.Write(rate);
        writer.Write(rate * 2); writer.Write((short)2); writer.Write((short)16);
        writer.Write("data"u8); writer.Write(samples.Length * 2);
        foreach (var sample in samples) writer.Write((short)Math.Clamp((int)Math.Round(sample * 32768), short.MinValue, short.MaxValue));
    }
}
