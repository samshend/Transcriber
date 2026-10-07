using System.Diagnostics;
using System.Security.Cryptography;

namespace Transcriber.Core;

public enum ModelDownloadStage { Connecting, Downloading, Verifying, Complete }
public sealed record ModelDownloadProgress(ModelDownloadStage Stage, long Received, long Total)
{
    public double Percent => Total > 0 ? Math.Clamp(Received * 100d / Total, 0, 100) : 0;
}

/// <summary>Downloads and verifies on a worker thread; stalled reads time out and partial files never become models.</summary>
public sealed class ModelDownloader(HttpClient client, TimeSpan? stallTimeout = null)
{
    private readonly TimeSpan _stallTimeout = stallTimeout ?? TimeSpan.FromSeconds(30);

    public Task DownloadAsync(string url, string destination, long expectedBytes, string sha256,
        IProgress<ModelDownloadProgress>? progress, CancellationToken cancellationToken)
        => Task.Run(() => DownloadCoreAsync(url, destination, expectedBytes, sha256, progress, cancellationToken), cancellationToken);

    private async Task DownloadCoreAsync(string url, string destination, long expectedBytes, string sha256,
        IProgress<ModelDownloadProgress>? progress, CancellationToken cancellationToken)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(destination))!);
        var temporary = destination + "." + Guid.NewGuid().ToString("N") + ".download";
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        try
        {
            progress?.Report(new(ModelDownloadStage.Connecting, 0, expectedBytes));
            timeout.CancelAfter(_stallTimeout);
            using var response = await client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, timeout.Token).ConfigureAwait(false);
            response.EnsureSuccessStatusCode();
            await using var source = await response.Content.ReadAsStreamAsync(timeout.Token).ConfigureAwait(false);
            long received = 0;
            var updates = Stopwatch.StartNew();
            progress?.Report(new(ModelDownloadStage.Downloading, 0, expectedBytes));
            await using (var target = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.None,
                128 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan))
            {
                var buffer = new byte[128 * 1024];
                while (true)
                {
                    timeout.CancelAfter(_stallTimeout);
                    var count = await source.ReadAsync(buffer, timeout.Token).ConfigureAwait(false);
                    timeout.CancelAfter(Timeout.InfiniteTimeSpan);
                    if (count == 0) break;
                    received += count;
                    if (received > expectedBytes) throw new InvalidDataException("The downloaded model has an unexpected size.");
                    await target.WriteAsync(buffer.AsMemory(0, count), cancellationToken).ConfigureAwait(false);
                    // Network reads can be only a few bytes. Never enqueue a UI update per read.
                    if (updates.ElapsedMilliseconds >= 150)
                    {
                        progress?.Report(new(ModelDownloadStage.Downloading, received, expectedBytes));
                        updates.Restart();
                    }
                }
            }
            if (received != expectedBytes) throw new InvalidDataException("The downloaded model has an unexpected size.");
            progress?.Report(new(ModelDownloadStage.Verifying, received, expectedBytes));
            await using (var verification = new FileStream(temporary, FileMode.Open, FileAccess.Read, FileShare.Read,
                128 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan))
            {
                var hash = Convert.ToHexString(await SHA256.HashDataAsync(verification, cancellationToken).ConfigureAwait(false));
                if (!hash.Equals(sha256, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("The downloaded model failed its integrity check.");
            }
            cancellationToken.ThrowIfCancellationRequested();
            File.Move(temporary, destination, overwrite: true);
            progress?.Report(new(ModelDownloadStage.Complete, received, expectedBytes));
        }
        catch (OperationCanceledException error) when (!cancellationToken.IsCancellationRequested && timeout.IsCancellationRequested)
        {
            throw new TimeoutException("The model download stopped responding for 30 seconds. Check your connection and try again.", error);
        }
        finally
        {
            try { File.Delete(temporary); } catch { }
        }
    }
}
