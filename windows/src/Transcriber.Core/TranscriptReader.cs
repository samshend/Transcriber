using System.Globalization;
using System.Text.RegularExpressions;

namespace Transcriber.Core;

public sealed record ReadableTranscriptBlock(string Speaker, double? Start, string Text)
{
    public string Timestamp => Start is { } seconds ? Timecode.Label(seconds) : "—";
}

/// <summary>Reads the shared Markdown body without inventing timestamps or discarding unknown text.</summary>
public static class TranscriptReader
{
    public static IReadOnlyList<ReadableTranscriptBlock> Parse(string markdown)
    {
        var body = markdown.TrimStart('\uFEFF').Replace("\r\n", "\n");
        if (body.StartsWith("---\n", StringComparison.Ordinal))
        {
            var end = body.IndexOf("\n---\n", 3, StringComparison.Ordinal);
            if (end >= 0) body = body[(end + 5)..];
        }
        body = Regex.Replace(body.Trim(), @"\A# [^\n]+(?:\n+|$)", "");
        var result = new List<ReadableTranscriptBlock>();
        foreach (var paragraph in Regex.Split(body, @"\n\s*\n"))
        {
            var lines = paragraph.Trim().Split('\n');
            if (string.IsNullOrWhiteSpace(paragraph)) continue;
            string speaker = "";
            double? start = null;
            var skip = 0;
            if (TryTime(lines[0].Trim().Trim('*'), out var seconds))
            {
                start = seconds;
                skip = 1;
            }
            else if (lines.Length > 1 && lines[0].StartsWith("**") && lines[0].EndsWith("**")
                     && TryTime(lines[1].Trim(), out seconds))
            {
                speaker = lines[0][2..^2];
                start = seconds;
                skip = 2;
            }
            var text = string.Join("\n", lines.Skip(skip)).Trim();
            if (text.Length == 0) { text = paragraph.Trim(); start = null; speaker = ""; }
            result.Add(new(speaker, start, text));
        }
        return result;
    }

    private static bool TryTime(string value, out double seconds)
    {
        seconds = 0;
        if (!Regex.IsMatch(value, @"^\d+:\d{2}(?::\d{2})?$")) return false;
        var parts = value.Split(':');
        if (!double.TryParse(parts[0], NumberStyles.None, CultureInfo.InvariantCulture, out var first)) return false;
        var last = int.Parse(parts[^1], CultureInfo.InvariantCulture);
        if (last >= 60) return false;
        if (parts.Length == 2) seconds = first * 60 + last;
        else
        {
            var minutes = int.Parse(parts[1], CultureInfo.InvariantCulture);
            if (minutes >= 60) return false;
            seconds = first * 3600 + minutes * 60 + last;
        }
        return double.IsFinite(seconds) && seconds <= TimeSpan.MaxValue.TotalSeconds;
    }
}
