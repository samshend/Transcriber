using Transcriber.Core;

namespace Transcriber.Core.Tests;

public class WhisperCommandTests
{
    [Fact]
    public void IsolatedTrackKeepsVadWithoutForcingShortWordSegments()
    {
        var arguments = WhisperCommand.BuildArguments("model", "audio", "output",
            vadModelPath: "vad", wordTimestamps: false);

        Assert.Contains("--vad", arguments);
        Assert.Contains("-ojf", arguments);
        Assert.DoesNotContain("--max-len", arguments);
        Assert.DoesNotContain("--split-on-word", arguments);
    }

    [Fact]
    public void OverlappingTracksKeepWholePhrasesAndOriginalTimes()
    {
        // Token offsets need not share the parent timeline when VAD is enabled.
        // Sorting these words across tracks used to alternate speakers mid-sentence.
        const string localJson = """
            { "transcription": [{
              "offsets": { "from": 109000, "to": 112000 },
              "text": " Once you arrive, right?",
              "tokens": [
                { "text": " Once", "offsets": { "from": 1000, "to": 1500 } },
                { "text": " you", "offsets": { "from": 1500, "to": 2000 } },
                { "text": " arrive,", "offsets": { "from": 2000, "to": 2500 } },
                { "text": " right?", "offsets": { "from": 2500, "to": 4000 } }
              ]
            }] }
            """;
        const string remoteJson = """
            { "result": { "language": "en" }, "transcription": [{
              "offsets": { "from": 109500, "to": 113000 },
              "text": " Yes, next month.",
              "tokens": [
                { "text": " Yes,", "offsets": { "from": 200, "to": 700 } },
                { "text": " next", "offsets": { "from": 700, "to": 1200 } },
                { "text": " month.", "offsets": { "from": 1200, "to": 3700 } }
              ]
            }] }
            """;

        var local = WhisperCommand.ParseJson(localJson, wordTimestamps: false);
        var remote = WhisperCommand.ParseJson(remoteJson, wordTimestamps: false);
        var merged = SourceTrackAttribution.Merge(
            local.Segments.Select(s => (s, (string?)"You")).ToList(),
            remote.Segments.Select(s => (s, (string?)"Sam")).ToList());
        var blocks = TranscriptMerger.Merge(merged);

        Assert.Equal("en", remote.Language);
        Assert.Equal(2, blocks.Count);
        Assert.Equal("Once you arrive, right?", blocks[0].Text);
        Assert.Equal("You", blocks[0].Speaker);
        Assert.Equal(109, blocks[0].Start);
        Assert.Equal(112, blocks[0].End);
        Assert.Equal("Yes, next month.", blocks[1].Text);
        Assert.Equal("Sam", blocks[1].Speaker);
        Assert.Equal(109.5, blocks[1].Start);
        Assert.Equal(113, blocks[1].End);
    }

    [Fact]
    public void VadFlagsArePresentWhenAModelIsSupplied()
    {
        var arguments = WhisperCommand.AccuracyArguments("/models/silero.bin", null);

        Assert.Contains("--vad", arguments);
        Assert.Contains("/models/silero.bin", arguments);
        Assert.Contains("--suppress-nst", arguments);
    }

    [Fact]
    public void NoModelAndNoVocabularyAddsNoFlags()
        => Assert.Empty(WhisperCommand.AccuracyArguments(null, null));

    [Fact]
    public void BlankVocabularyDoesNotProduceAnEmptyPrompt()
    {
        // A "--prompt" with an empty value would bias decoding toward nothing and has caused
        // whisper to behave oddly; it must be omitted entirely.
        Assert.Empty(WhisperCommand.AccuracyArguments(null, "   \n "));
    }

    [Fact]
    public void VocabularyIsPassedAsOneArgumentAndCarried()
    {
        var arguments = WhisperCommand.AccuracyArguments(null, " NIE, TIE, arraigo ");

        var index = arguments.IndexOf("--prompt");
        Assert.True(index >= 0, "--prompt missing");
        Assert.Equal("NIE, TIE, arraigo", arguments[index + 1]);
        Assert.Contains("--carry-initial-prompt", arguments);
    }

    [Fact]
    public void BuildArgumentsRequestsJsonOutputAndIncludesAccuracyFlags()
    {
        var arguments = WhisperCommand.BuildArguments(
            "/m/model.bin", "/tmp/a.wav", "/tmp/out",
            language: "ru", vadModelPath: "/m/silero.bin", vocabulary: "Copilot", threads: 8);

        Assert.Contains("-ojf", arguments);
        Assert.Equal("/tmp/out", arguments[arguments.IndexOf("-of") + 1]);
        Assert.Equal("ru", arguments[arguments.IndexOf("-l") + 1]);
        Assert.Equal("8", arguments[arguments.IndexOf("-t") + 1]);
        Assert.Contains("--vad", arguments);
        Assert.Contains("--prompt", arguments);
        Assert.Contains("--split-on-word", arguments);
        Assert.Equal("50", arguments[arguments.IndexOf("--max-len") + 1]);
    }

    [Theory]
    [InlineData("whisper_print_progress_callback: progress =  35%", 0.35)]
    [InlineData("progress = 100%", 1.0)]
    public void ProgressIsParsedFromStderr(string line, double expected)
        => Assert.Equal(expected, WhisperCommand.ProgressFraction(line)!.Value, 3);

    [Theory]
    [InlineData("loading model")]
    [InlineData("")]
    public void NonProgressLinesAreIgnored(string line)
        => Assert.Null(WhisperCommand.ProgressFraction(line));

    [Fact]
    public void JsonIsParsedIntoSegmentsWithSecondsAndLanguage()
    {
        const string json = """
            {
              "result": { "language": "ru" },
              "transcription": [
                { "offsets": { "from": 1090, "to": 2090 }, "text": " Привет-привет!" },
                { "offsets": { "from": 2090, "to": 9870 }, "text": " Ну, ты правильно понял." },
                { "offsets": { "from": 9870, "to": 9999 }, "text": "   " }
              ]
            }
            """;

        var result = WhisperCommand.ParseJson(json);

        Assert.Equal("ru", result.Language);
        Assert.Equal(2, result.Segments.Count);   // the whitespace-only segment is dropped
        Assert.Equal(1.09, result.Segments[0].Start, 3);
        Assert.Equal(2.09, result.Segments[0].End, 3);
        Assert.Equal("Привет-привет!", result.Segments[0].Text);
    }

    [Fact]
    public void MissingTranscriptionArrayYieldsNoSegmentsRatherThanThrowing()
    {
        var result = WhisperCommand.ParseJson("""{ "result": { "language": "en" } }""");

        Assert.Empty(result.Segments);
        Assert.Equal("en", result.Language);
    }

    [Fact]
    public void FullJsonTokensBecomeWordTimedSegmentsOnTheParentTimeline()
    {
        const string json = """
            {
              "result": { "language": "en" },
              "transcription": [{
                "offsets": { "from": 30770, "to": 37860 },
                "text": " the appointment. Okay, got it.",
                "tokens": [
                  { "text": "[_BEG_]", "offsets": { "from": 0, "to": 0 } },
                  { "text": " the", "offsets": { "from": 23320, "to": 23550 } },
                  { "text": " appointment", "offsets": { "from": 23550, "to": 24300 } },
                  { "text": ".", "offsets": { "from": 24300, "to": 24400 } },
                  { "text": " Okay", "offsets": { "from": 28000, "to": 28400 } },
                  { "text": ",", "offsets": { "from": 28400, "to": 28450 } },
                  { "text": " got", "offsets": { "from": 28450, "to": 28700 } },
                  { "text": " it", "offsets": { "from": 28700, "to": 28900 } },
                  { "text": ".", "offsets": { "from": 28900, "to": 29000 } }
                ]
              }]
            }
            """;

        var result = WhisperCommand.ParseJson(json);

        Assert.Equal(new[] { "the", "appointment.", "Okay,", "got", "it." },
            result.Segments.Select(segment => segment.Text));
        Assert.Equal(30.77, result.Segments[0].Start, 2);
        Assert.Equal(35.45, result.Segments[2].Start, 2);
    }
}
