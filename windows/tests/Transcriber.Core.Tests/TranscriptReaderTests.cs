using Transcriber.Core;

namespace Transcriber.Core.Tests;

public class TranscriptReaderTests
{
    [Fact]
    public void ReadsWriterFormatWithSpeakersAndHours()
    {
        var input = "---\r\nmodel: example\r\n---\r\n\r\n# Meeting\r\n\r\n**Client**\r\n1:02:03\r\nFirst line\r\nSecond line\r\n\r\n**04:20**\r\nAnother paragraph";
        var blocks = TranscriptReader.Parse(input);
        Assert.Equal(2, blocks.Count);
        Assert.Equal("Client", blocks[0].Speaker);
        Assert.Equal(3723d, blocks[0].Start);
        Assert.Equal("First line\nSecond line", blocks[0].Text);
        Assert.Equal(260d, blocks[1].Start);
        Assert.Empty(blocks[1].Speaker);
    }

    [Theory]
    [InlineData("**99:99**\nUncertain")]
    [InlineData("Plain text without time")]
    [InlineData("---\nUnclosed metadata")]
    [InlineData("**01:20**")]
    public void PreservesUnrecognisedOrIncompleteContent(string input)
    {
        var block = Assert.Single(TranscriptReader.Parse(input));
        Assert.Null(block.Start);
        Assert.Equal(input, block.Text);
    }

    [Fact]
    public void EmptyDocumentHasNoBlocks() => Assert.Empty(TranscriptReader.Parse("# Empty\n"));
}
