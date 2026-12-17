using System.Text.Json;
using System.Text.Json.Serialization;
using Ferry.Core.Protocol;

namespace Ferry.Core.Tests;

public sealed class ProtocolSerializationTests
{
    private static readonly JsonSerializerOptions Options = CreateOptions();

    [Fact]
    public void PathInfo_UsesCamelCaseWireEnum()
    {
        var json = JsonSerializer.Serialize(
            new PathInfo(
                PathKind.PeerRelay,
                "peer",
                new DateTimeOffset(2026, 12, 17, 8, 0, 0, TimeSpan.Zero)),
            Options);

        Assert.Contains("\"kind\":\"peerRelay\"", json);
        Assert.Contains("\"checkedAtUtc\":\"2026-12-17T08:00:00+00:00\"", json);
    }

    [Fact]
    public void FileTransfer_RoundTripsAllRequiredFields()
    {
        var source = new FileTransfer(
            Guid.NewGuid(),
            TransferDirection.ToWindows,
            TransferState.Uploading,
            "sample.bin",
            "application/octet-stream",
            5_000_000_000,
            new DateTimeOffset(2026, 12, 17, 8, 0, 0, TimeSpan.Zero),
            new string('a', 64),
            33_554_432,
            [new string('b', 64)],
            [0],
            new DateTimeOffset(2026, 12, 17, 8, 1, 0, TimeSpan.Zero),
            null);

        var json = JsonSerializer.Serialize(source, Options);
        var result = JsonSerializer.Deserialize<FileTransfer>(json, Options);

        Assert.Equivalent(source, result);
        Assert.Contains("\"direction\":\"toWindows\"", json);
        Assert.Contains("\"state\":\"uploading\"", json);
        Assert.DoesNotContain("\"error\"", json);
    }

    private static JsonSerializerOptions CreateOptions()
    {
        var options = new JsonSerializerOptions(JsonSerializerDefaults.Web);
        options.DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull;
        options.Converters.Add(
            new JsonStringEnumConverter(JsonNamingPolicy.CamelCase));
        return options;
    }
}
