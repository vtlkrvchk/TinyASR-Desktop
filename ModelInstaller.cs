using System;
using System.IO;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using System.IO.Compression;

namespace TinyASR.Desktop.Services;

internal sealed class ModelInstaller
{
    private const string BaseUrl = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/";
    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromMinutes(10) };
    private readonly string _directory;

    public ModelInstaller()
    {
        _directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TinyASR Desktop", "Models");
    }

    public string AsrPath => Path.Combine(_directory, "en-ru-uk.tzf");
    public string VadPath => Path.Combine(_directory, "silero_vad.onnx");
    public bool IsInstalled => File.Exists(AsrPath) && File.Exists(VadPath);

    public async Task InstallAsync(IProgress<string>? progress, CancellationToken cancellationToken = default)
    {
        Directory.CreateDirectory(_directory);
        await DownloadAndDecompressAsync("en-ru-uk.tzf.gz", AsrPath, progress, cancellationToken);
        await DownloadAndDecompressAsync("silero_vad.onnx.gz", VadPath, progress, cancellationToken);
    }

    private async Task DownloadAndDecompressAsync(string sourceName, string destination, IProgress<string>? progress, CancellationToken token)
    {
        if (File.Exists(destination) && new FileInfo(destination).Length > 1024)
            return;

        // Separate temporary files prevent different app instances from sharing the same in-progress file.
        var suffix = Guid.NewGuid().ToString("N");
        var compressedPath = destination + "." + suffix + ".download.gz";
        var temporaryOutput = destination + "." + suffix + ".tmp";

        try
        {
            progress?.Report($"Скачивание {sourceName}…");
            using (var response = await Http.GetAsync(
                BaseUrl + sourceName + "?download=true",
                HttpCompletionOption.ResponseHeadersRead,
                token))
            {
                response.EnsureSuccessStatusCode();
                await using var remote = await response.Content.ReadAsStreamAsync(token);
                await using var local = new FileStream(
                    compressedPath, FileMode.CreateNew, FileAccess.Write, FileShare.None,
                    81920, useAsync: true);
                await remote.CopyToAsync(local, token);
                await local.FlushAsync(token);
            }

            progress?.Report($"Распаковка {Path.GetFileName(destination)}…");

            // Windows cannot move a file while this process still has its output
            // stream open with FileShare.None. Dispose every stream before File.Move.
            await using (var compressed = new FileStream(
                compressedPath, FileMode.Open, FileAccess.Read, FileShare.Read,
                81920, useAsync: true))
            await using (var gzip = new GZipStream(compressed, CompressionMode.Decompress))
            await using (var output = new FileStream(
                temporaryOutput, FileMode.CreateNew, FileAccess.Write, FileShare.None,
                81920, useAsync: true))
            {
                await gzip.CopyToAsync(output, token);
                await output.FlushAsync(token);
            }

            // Retry short-lived sharing violations from antivirus/indexing software.
            for (var attempt = 0; ; attempt++)
            {
                try
                {
                    File.Move(temporaryOutput, destination, overwrite: true);
                    break;
                }
                catch (IOException) when (attempt < 5)
                {
                    await Task.Delay(TimeSpan.FromMilliseconds(300 * (attempt + 1)), token);
                }
            }
        }
        finally
        {
            TryDelete(compressedPath);
            TryDelete(temporaryOutput);
        }
    }

    private static void TryDelete(string path)
    {
        try
        {
            if (File.Exists(path)) File.Delete(path);
        }
        catch (IOException) { /* A later attempt uses a new unique temporary name. */ }
        catch (UnauthorizedAccessException) { /* Do not hide the original install error. */ }
    }
}
