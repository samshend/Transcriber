using System.Text.Json;
using System.Text.RegularExpressions;

namespace Transcriber.Core;

public static class TranscriptParticipants
{
    public static readonly string[] Roles = ["Counsel", "Client"];

    public static Dictionary<string, string> Read(string markdown)
    {
        var raw = TranscriptFrontmatter.Parse(markdown.TrimStart('\uFEFF')).GetValueOrDefault("participant_roles");
        try
        {
            return (JsonSerializer.Deserialize<Dictionary<string, string>>(raw ?? "{}") ?? [])
                .Where(pair => Roles.Contains(pair.Value)).ToDictionary(pair => pair.Key, pair => pair.Value);
        }
        catch (JsonException) { return []; }
    }

    public static string Write(string markdown, IReadOnlyDictionary<string, string> roles)
    {
        var valid = roles.Where(pair => Roles.Contains(pair.Value)).ToDictionary(pair => pair.Key, pair => pair.Value);
        var newline = markdown.Contains("\r\n") ? "\r\n" : "\n";
        var field = "participant_roles: " + JsonSerializer.Serialize(valid);
        var header = Regex.Match(markdown, @"\A\uFEFF?---\r?\n[\s\S]*?\r?\n---(?=\r?\n|$)");
        if (!header.Success) return "---" + newline + field + newline + "---" + newline + newline + markdown;
        var lines = header.Value.Split('\n').ToList();
        lines.RemoveAll(line => line.StartsWith("participant_roles:", StringComparison.OrdinalIgnoreCase));
        lines.Insert(lines.Count - 1, field + (newline == "\r\n" ? "\r" : ""));
        return string.Join("\n", lines) + markdown[header.Length..];
    }
}
