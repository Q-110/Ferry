using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using Ferry.App.Api;
using Ferry.App.Infrastructure;
using Ferry.Core.Clipboard;
using Ferry.Core.Protocol;

namespace Ferry.App.Tests;

[Collection("FerryServer")]
public sealed class ApiIntegrationTests
{
    private static readonly JsonSerializerOptions JsonOptions =
        CreateJsonOptions();

    [Fact]
    public async Task HttpsApi_PairsAuthenticates_TransfersAndRequiresRelayConsent()
    {
        var root = Path.Combine(
            Path.GetTempPath(),
            "Ferry.ApiTests",
            Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            var data = Path.Combine(root, "data");
            var inbox = Path.Combine(root, "inbox");
            Directory.CreateDirectory(data);
            var paths = new ApplicationPaths(data, inbox);
            WriteSelfSignedCertificate(
                paths.CertificatePath,
                paths.PrivateKeyPath);
            using var services = new FerryServices(paths);
            await using var host = new FerryServerHost();
            await host.StartAsync(
                new TailscaleEndpoint(
                    IPAddress.Loopback,
                    "localhost",
                    "https://localhost:47820"),
                services,
                services.Certificates,
                CancellationToken.None);
            try
            {
                using var client = CreateClient();
                await RunApiFlowAsync(client, services);
            }
            finally
            {
                await host.StopAsync();
            }
        }
        finally
        {
            try
            {
                Directory.Delete(root, recursive: true);
            }
            catch
            {
            }
        }
    }

    private static async Task RunApiFlowAsync(
        HttpClient client,
        FerryServices services)
    {
        var health = await client.GetAsync("health");
        Assert.Equal(HttpStatusCode.OK, health.StatusCode);
        Assert.Contains("\"status\":\"ok\"", await health.Content.ReadAsStringAsync());

        var unauthorized = await client.GetAsync("path");
        Assert.Equal(HttpStatusCode.Unauthorized, unauthorized.StatusCode);

        var oversizedPair = await client.PostAsync(
            "pair",
            new StringContent(
                new string('x', (int)ApiHttp.PairBodyLimit + 1),
                Encoding.UTF8,
                "application/json"));
        Assert.Equal(
            HttpStatusCode.RequestEntityTooLarge,
            oversizedPair.StatusCode);

        var offer = services.Pairing.CreateOffer("https://localhost:47820");
        var pair = await client.PostAsync(
            "pair",
            Json(new PairRequest(
                offer.Code,
                Guid.NewGuid(),
                "测试 iPhone")));
        pair.EnsureSuccessStatusCode();
        var paired = await ReadAsync<PairResponse>(pair);
        client.DefaultRequestHeaders.Authorization =
            new AuthenticationHeaderValue("Bearer", paired.Token);

        using var oldPollClient = CreateClient();
        oldPollClient.DefaultRequestHeaders.Authorization =
            new AuthenticationHeaderValue("Bearer", paired.Token);
        var oldPollTask = oldPollClient.GetAsync(
            $"events?cursor={long.MaxValue}&waitMs=30000");
        await Task.Delay(500);
        var replacementOffer = services.Pairing.CreateOffer(
            "https://localhost:47820");
        var replacementResponse = await client.PostAsync(
            "pair",
            Json(new PairRequest(
                replacementOffer.Code,
                Guid.NewGuid(),
                "替换后的 iPhone")));
        replacementResponse.EnsureSuccessStatusCode();
        paired = await ReadAsync<PairResponse>(replacementResponse);
        var invalidatedPoll = await oldPollTask.WaitAsync(
            TimeSpan.FromSeconds(5));
        Assert.Equal(
            HttpStatusCode.Unauthorized,
            invalidatedPoll.StatusCode);
        client.DefaultRequestHeaders.Authorization =
            new AuthenticationHeaderValue("Bearer", paired.Token);

        var path = await ReadAsync<PathInfo>(
            await client.GetAsync("path"));
        Assert.Equal(PathKind.Unknown, path.Kind);

        var relayBlocked = await client.PostAsync(
            "clipboard",
            Json(CreateClipboardRequest()));
        Assert.Equal(HttpStatusCode.Conflict, relayBlocked.StatusCode);
        var relayError = JsonSerializer.Deserialize<ApiError>(
            await relayBlocked.Content.ReadAsStringAsync(),
            JsonOptions)!;
        Assert.Equal("relay_required", relayError.Code);

        var oversizedJson = new ByteArrayContent(
            new byte[ApiHttp.JsonBodyLimit + 1]);
        oversizedJson.Headers.ContentType =
            new MediaTypeHeaderValue("application/json");
        var oversizedJsonResponse = await client.PostAsync(
            "clipboard?allowRelay=true",
            oversizedJson);
        Assert.Equal(
            HttpStatusCode.RequestEntityTooLarge,
            oversizedJsonResponse.StatusCode);

        var oversizedClipboard = CreateClipboardRequest() with
        {
            Representations =
            [
                CreateClipboardRequest().Representations[0] with
                {
                    Length = ClipboardService.MaxRepresentationBytes + 1
                }
            ]
        };
        var oversizedClipboardResponse = await client.PostAsync(
            "clipboard?allowRelay=true",
            Json(oversizedClipboard));
        Assert.Equal(
            HttpStatusCode.RequestEntityTooLarge,
            oversizedClipboardResponse.StatusCode);

        var clipboardRequest = CreateClipboardRequest();
        var createdResponse = await client.PostAsync(
            "clipboard?allowRelay=true",
            Json(clipboardRequest));
        Assert.Equal(HttpStatusCode.Created, createdResponse.StatusCode);
        var created = await ReadAsync<ClipboardSnapshot>(createdResponse);
        var text = "接口测试"u8.ToArray();
        var oversizedAsset = await client.PutAsync(
            $"clipboard/{created.Id:D}/assets/text-plain?allowRelay=true",
            new ByteArrayContent(text.Concat(new byte[] { 0 }).ToArray()));
        Assert.Equal(HttpStatusCode.BadRequest, oversizedAsset.StatusCode);
        var uploaded = await client.PutAsync(
            $"clipboard/{created.Id:D}/assets/text-plain?allowRelay=true",
            new ByteArrayContent(text));
        uploaded.EnsureSuccessStatusCode();
        var completed = await ReadAsync<ClipboardSnapshot>(uploaded);
        Assert.True(completed.Complete);

        var latest = await ReadAsync<ClipboardSnapshot>(
            await client.GetAsync("clipboard/latest?origin=iphone"));
        Assert.Equal(created.Id, latest.Id);
        var downloadedText = await client.GetByteArrayAsync(
            $"clipboard/{created.Id:D}/assets/text-plain?allowRelay=true");
        Assert.Equal(text, downloadedText);

        var windowsSnapshot = await services.Clipboard.SaveLocalAsync(
            ClipboardOrigin.Windows,
            DateTimeOffset.UtcNow.AddSeconds(1),
            null,
            [
                new ClipboardCaptureRepresentation(
                    "text-plain",
                    "text/plain",
                    text)
            ]);
        var history = await ReadAsync<ClipboardHistoryResponse>(
            await client.GetAsync("clipboard/recent?origin=windows&limit=10"));
        Assert.Single(history.Items);
        Assert.Equal(windowsSnapshot.Id, history.Items[0].Id);
        Assert.Equal("接口测试", history.Items[0].PreviewText);
        var deletedHistory = await client.DeleteAsync(
            $"clipboard/{windowsSnapshot.Id:D}");
        Assert.Equal(HttpStatusCode.NoContent, deletedHistory.StatusCode);
        var emptyHistory = await ReadAsync<ClipboardHistoryResponse>(
            await client.GetAsync("clipboard/recent?origin=windows&limit=10"));
        Assert.Empty(emptyHistory.Items);

        var fileBytes = "0123456789"u8.ToArray();
        var manifest = CreateManifest(fileBytes, "api.bin", 4);
        var createdFileResponse = await client.PostAsync(
            "files?allowRelay=true",
            Json(manifest));
        Assert.Equal(HttpStatusCode.Created, createdFileResponse.StatusCode);
        var transfer = await ReadAsync<FileTransfer>(createdFileResponse);
        var blockedChunk = await client.PutAsync(
            $"files/{transfer.Id:D}/chunks/0",
            new ByteArrayContent(fileBytes, 0, 4));
        Assert.Equal(HttpStatusCode.Conflict, blockedChunk.StatusCode);
        var oversizedChunk = await client.PutAsync(
            $"files/{transfer.Id:D}/chunks/0?allowRelay=true",
            new ByteArrayContent([1, 2, 3, 4, 5]));
        Assert.Equal(
            HttpStatusCode.RequestEntityTooLarge,
            oversizedChunk.StatusCode);
        for (var index = 0; index < manifest.ChunkHashes.Count; index++)
        {
            var start = index * manifest.ChunkSize;
            var length = Math.Min(
                manifest.ChunkSize,
                fileBytes.Length - start);
            var chunk = await client.PutAsync(
                $"files/{transfer.Id:D}/chunks/{index}?allowRelay=true",
                new ByteArrayContent(fileBytes, start, length));
            chunk.EnsureSuccessStatusCode();
        }

        var completedFile = await ReadAsync<FileTransfer>(
            await client.PostAsync(
                $"files/{transfer.Id:D}/complete?allowRelay=true",
                null));
        Assert.Equal(TransferState.Completed, completedFile.State);
        Assert.Equal(
            fileBytes,
            await File.ReadAllBytesAsync(Path.Combine(
                services.Settings.InboxDirectory,
                "api.bin")));

        var source = Path.Combine(
            services.Settings.DataDirectory,
            "outgoing.bin");
        await File.WriteAllBytesAsync(source, "outgoing"u8.ToArray());
        var outbox = await services.Files.EnqueueOutboundAsync(source);
        var outboxChunk = await client.GetByteArrayAsync(
            $"files/{outbox.Id:D}/chunks/0?allowRelay=true");
        Assert.Equal("outgoing"u8.ToArray(), outboxChunk);

        var events = await ReadAsync<EventsResponse>(
            await client.GetAsync("events?cursor=0&waitMs=0"));
        Assert.Contains(
            events.Events,
            item => item.Type == EventTypes.Clipboard &&
                    item.EntityId == created.Id);
        Assert.Contains(
            events.Events,
            item => item.Type == EventTypes.File &&
                    item.EntityId == transfer.Id);
        Assert.True(events.Cursor >= events.Events[^1].Id);

        var delete = await client.DeleteAsync($"files/{transfer.Id:D}");
        Assert.Equal(HttpStatusCode.NoContent, delete.StatusCode);
        Assert.False(File.Exists(Path.Combine(Inbox(services), "api.bin")));

        var finalPollClient = CreateClient();
        finalPollClient.DefaultRequestHeaders.Authorization =
            client.DefaultRequestHeaders.Authorization;
        var finalPollTask = finalPollClient.GetAsync(
            $"events?cursor={long.MaxValue}&waitMs=30000");
        await Task.Delay(500);
        var unpair = await client.PostAsync("unpair", null);
        Assert.Equal(HttpStatusCode.NoContent, unpair.StatusCode);
        var finalPoll = await finalPollTask.WaitAsync(
            TimeSpan.FromSeconds(5));
        Assert.Equal(HttpStatusCode.Unauthorized, finalPoll.StatusCode);
        var afterUnpair = await client.GetAsync("path");
        Assert.Equal(HttpStatusCode.Unauthorized, afterUnpair.StatusCode);
    }

    private static string Inbox(FerryServices services)
    {
        return services.Settings.InboxDirectory;
    }

    private static CreateClipboardRequest CreateClipboardRequest()
    {
        var text = "接口测试"u8.ToArray();
        return new CreateClipboardRequest(
            ClipboardOrigin.Iphone,
            DateTimeOffset.UtcNow,
            null,
            [
                new ClipboardRepresentation(
                    "text-plain",
                    "text/plain",
                    text.Length,
                    Convert.ToHexString(SHA256.HashData(text))
                        .ToLowerInvariant())
            ]);
    }

    private static CreateFileRequest CreateManifest(
        byte[] content,
        string name,
        int chunkSize)
    {
        var chunks = new List<string>();
        for (var offset = 0; offset < content.Length; offset += chunkSize)
        {
            var slice = content.AsSpan(
                offset,
                Math.Min(chunkSize, content.Length - offset))
                .ToArray();
            chunks.Add(
                Convert.ToHexString(SHA256.HashData(slice))
                    .ToLowerInvariant());
        }

        return new CreateFileRequest(
            TransferDirection.ToWindows,
            name,
            "application/octet-stream",
            content.Length,
            new DateTimeOffset(
                2026,
                12,
                17,
                8,
                0,
                0,
                TimeSpan.Zero),
            Convert.ToHexString(SHA256.HashData(content))
                .ToLowerInvariant(),
            chunkSize,
            chunks);
    }

    private static HttpClient CreateClient()
    {
        var handler = new HttpClientHandler
        {
            ServerCertificateCustomValidationCallback =
                HttpClientHandler.DangerousAcceptAnyServerCertificateValidator
        };
        return new HttpClient(handler)
        {
            BaseAddress = new Uri("https://localhost:47820/api/v1/"),
            DefaultRequestVersion = HttpVersion.Version20,
            DefaultVersionPolicy = HttpVersionPolicy.RequestVersionExact
        };
    }

    private static JsonContent Json<T>(T value)
    {
        return JsonContent.Create(value, options: JsonOptions);
    }

    private static async Task<T> ReadAsync<T>(HttpResponseMessage response)
    {
        var content = await response.Content.ReadAsStringAsync();
        Assert.True(
            response.IsSuccessStatusCode,
            $"{(int)response.StatusCode}: {content}");
        return JsonSerializer.Deserialize<T>(content, JsonOptions) ??
            throw new InvalidOperationException("响应为空");
    }

    private static JsonSerializerOptions CreateJsonOptions()
    {
        var options = new JsonSerializerOptions(JsonSerializerDefaults.Web);
        ApiHttp.ConfigureJson(options);
        return options;
    }

    private static void WriteSelfSignedCertificate(
        string certificatePath,
        string keyPath)
    {
        Directory.CreateDirectory(
            Path.GetDirectoryName(certificatePath)!);
        using var rsa = RSA.Create(2048);
        var request = new CertificateRequest(
            "CN=localhost",
            rsa,
            HashAlgorithmName.SHA256,
            RSASignaturePadding.Pkcs1);
        request.CertificateExtensions.Add(
            new X509BasicConstraintsExtension(
                certificateAuthority: false,
                hasPathLengthConstraint: false,
                pathLengthConstraint: 0,
                critical: true));
        request.CertificateExtensions.Add(
            new X509KeyUsageExtension(
                X509KeyUsageFlags.DigitalSignature |
                X509KeyUsageFlags.KeyEncipherment,
                critical: false));
        request.CertificateExtensions.Add(
            new X509EnhancedKeyUsageExtension(
                [new System.Security.Cryptography.Oid("1.3.6.1.5.5.7.3.1")],
                critical: false));
        var subjectAlternativeName = new SubjectAlternativeNameBuilder();
        subjectAlternativeName.AddDnsName("localhost");
        request.CertificateExtensions.Add(
            subjectAlternativeName.Build());
        using var certificate = request.CreateSelfSigned(
            DateTimeOffset.UtcNow.AddDays(-1),
            DateTimeOffset.UtcNow.AddDays(60));
        File.WriteAllText(
            certificatePath,
            certificate.ExportCertificatePem());
        File.WriteAllText(
            keyPath,
            rsa.ExportPkcs8PrivateKeyPem());
    }
}
