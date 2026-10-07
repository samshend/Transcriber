using System.Net;
using System.Security.Cryptography;
using Transcriber.Core;

namespace Transcriber.Core.Tests;

public sealed class ModelDownloaderTests : IDisposable
{
    private readonly string _folder = Path.Combine(Path.GetTempPath(), "model-download-test-" + Guid.NewGuid().ToString("N"));
    private string Destination => Path.Combine(_folder, "model.bin");
    private static readonly byte[] Payload = Enumerable.Range(0, 10000).Select(index => (byte)index).ToArray();
    private static string Hash => Convert.ToHexString(SHA256.HashData(Payload));

    [Fact]
    public async Task TinyNetworkReadsAreThrottledAndVerificationHasItsOwnStage()
    {
        using var client = new HttpClient(new Handler(new TinyReads(Payload)));
        var progress = new CaptureProgress();
        await new ModelDownloader(client).DownloadAsync("https://example.test/model", Destination, Payload.Length, Hash, progress, default);
        Assert.Equal(Payload, await File.ReadAllBytesAsync(Destination));
        Assert.Equal(ModelDownloadStage.Connecting, progress.Values[0].Stage);
        Assert.Equal(ModelDownloadStage.Verifying, progress.Values[^2].Stage);
        Assert.Equal(ModelDownloadStage.Complete, progress.Values[^1].Stage);
        Assert.True(progress.Values.Count < 100, "UI notifications must not follow every network read.");
        Assert.Empty(Directory.GetFiles(_folder, "*.download"));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task InvalidDownloadNeverReplacesExistingModel(bool wrongSize)
    {
        Directory.CreateDirectory(_folder);
        await File.WriteAllTextAsync(Destination, "existing model");
        using var client = new HttpClient(new Handler(new MemoryStream(Payload)));
        await Assert.ThrowsAsync<InvalidDataException>(() => new ModelDownloader(client).DownloadAsync(
            "https://example.test/model", Destination, wrongSize ? Payload.Length + 1 : Payload.Length,
            wrongSize ? Hash : "BAD", null, default));
        Assert.Equal("existing model", await File.ReadAllTextAsync(Destination));
        Assert.Empty(Directory.GetFiles(_folder, "*.download"));
    }

    [Fact]
    public async Task StalledReadTimesOutAndRemovesPartialFile()
    {
        using var client = new HttpClient(new Handler(new StalledReads()));
        await Assert.ThrowsAsync<TimeoutException>(() => new ModelDownloader(client, TimeSpan.FromMilliseconds(100))
            .DownloadAsync("https://example.test/model", Destination, Payload.Length, Hash, null, default));
        Assert.False(File.Exists(Destination));
        Assert.Empty(Directory.GetFiles(_folder, "*.download"));
    }

    [Fact]
    public async Task CancellationInterruptsStalledReadAndRemovesPartialFile()
    {
        using var client = new HttpClient(new Handler(new StalledReads()));
        using var cancellation = new CancellationTokenSource();
        var progress = new CaptureProgress(value =>
        {
            if (value.Stage == ModelDownloadStage.Downloading) cancellation.Cancel();
        });
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => new ModelDownloader(client)
            .DownloadAsync("https://example.test/model", Destination, Payload.Length, Hash, progress, cancellation.Token));
        Assert.False(File.Exists(Destination));
        Assert.Empty(Directory.GetFiles(_folder, "*.download"));
    }

    private sealed class CaptureProgress(Action<ModelDownloadProgress>? onReport = null) : IProgress<ModelDownloadProgress>
    {
        public List<ModelDownloadProgress> Values { get; } = [];
        public void Report(ModelDownloadProgress value) { Values.Add(value); onReport?.Invoke(value); }
    }

    private sealed class Handler(Stream stream) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
            => Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StreamContent(stream) });
    }

    private sealed class TinyReads(byte[] bytes) : MemoryStream(bytes)
    {
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
            => base.ReadAsync(buffer[..Math.Min(1, buffer.Length)], cancellationToken);
    }

    private sealed class StalledReads : MemoryStream
    {
        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            await Task.Delay(Timeout.InfiniteTimeSpan, cancellationToken);
            return 0;
        }
    }

    public void Dispose() { if (Directory.Exists(_folder)) Directory.Delete(_folder, recursive: true); }
}
