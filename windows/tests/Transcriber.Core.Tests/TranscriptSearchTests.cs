using Transcriber.Core;

namespace Transcriber.Core.Tests;

public class TranscriptSearchTests
{
    [Fact]
    public void FindsEveryOccurrenceWithCorrectOffsetsAcrossParagraphs()
    {
        ReadableTranscriptBlock[] blocks = [new("Sam", 0, "Visa, VISA."), new("Natasha", 5, "A visa application")];
        Assert.Equal(new[] { new TranscriptMatch(0, 0, 4), new TranscriptMatch(0, 6, 4), new TranscriptMatch(1, 2, 4) },
            TranscriptSearch.Find(blocks, "visa"));
    }

    [Theory]
    [InlineData("")]
    [InlineData(" ")]
    [InlineData("missing")]
    public void EmptyOrMissingQueryHasNoMatches(string query)
        => Assert.Empty(TranscriptSearch.Find([new("", null, "Some text")], query));

    [Fact]
    public void SearchesCyrillicAndLiteralPunctuation()
    {
        ReadableTranscriptBlock[] blocks = [new("", null, "ВИЗА (a+b)")];
        Assert.Equal(new TranscriptMatch(0, 0, 4), Assert.Single(TranscriptSearch.Find(blocks, "виза")));
        Assert.Equal(new TranscriptMatch(0, 5, 5), Assert.Single(TranscriptSearch.Find(blocks, "(a+b)")));
    }
}
