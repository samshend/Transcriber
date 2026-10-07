namespace Transcriber.Core;

public readonly record struct TranscriptMatch(int Block, int Start, int Length);

public static class TranscriptSearch
{
    public static IReadOnlyList<TranscriptMatch> Find(IReadOnlyList<ReadableTranscriptBlock> blocks, string query)
    {
        if (string.IsNullOrWhiteSpace(query)) return [];
        var matches = new List<TranscriptMatch>();
        for (var block = 0; block < blocks.Count; block++)
        {
            var text = blocks[block].Text;
            for (var offset = 0; offset <= text.Length - query.Length;)
            {
                var found = text.IndexOf(query, offset, StringComparison.OrdinalIgnoreCase);
                if (found < 0) break;
                matches.Add(new(block, found, query.Length));
                offset = found + query.Length;
            }
        }
        return matches;
    }
}
