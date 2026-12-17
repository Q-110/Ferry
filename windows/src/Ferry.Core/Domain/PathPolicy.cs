using System.Net;
using System.Text.Json;
using Ferry.Core.Protocol;

namespace Ferry.Core.Domain;

/**
 * Tailscale 对端连接信息
 */
public sealed record TailscalePeerInfo(
    IReadOnlyList<IPAddress> Addresses,
    string? CurrentAddress,
    string? Relay,
    string? PeerRelay);

/**
 * Tailscale 本机状态
 */
public sealed record TailscaleStatusInfo(
    bool Running,
    string HostName,
    string DnsName,
    IReadOnlyList<IPAddress> Addresses,
    IReadOnlyList<TailscalePeerInfo> Peers);

/**
 * Tailscale 状态解析与路径判定
 */
public static class PathPolicy
{
    public static bool RequiresRelayConsent(PathInfo path)
    {
        return path.Kind != PathKind.Direct;
    }

    public static void EnsureAllowed(PathInfo path, bool allowRelay)
    {
        if (RequiresRelayConsent(path) && !allowRelay)
        {
            throw new ApiException(
                409,
                "relay_required",
                "当前连接无法确认直连，需要用户允许本次使用中继");
        }
    }

    public static TailscaleStatusInfo ParseStatus(string json)
    {
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        var backend = ReadString(root, "BackendState");
        var running = string.Equals(backend, "Running", StringComparison.OrdinalIgnoreCase);
        var self = TryGetProperty(root, "Self", out var selfElement)
            ? selfElement
            : default;
        var hostName = self.ValueKind == JsonValueKind.Object
            ? ReadString(self, "HostName") ?? Environment.MachineName
            : Environment.MachineName;
        var dnsName = self.ValueKind == JsonValueKind.Object
            ? ReadString(self, "DNSName")?.TrimEnd('.') ?? string.Empty
            : string.Empty;
        var addresses = self.ValueKind == JsonValueKind.Object
            ? ReadAddresses(self, "TailscaleIPs")
            : Array.Empty<IPAddress>();
        var peers = new List<TailscalePeerInfo>();
        if (TryGetProperty(root, "Peer", out var peersElement) &&
            peersElement.ValueKind == JsonValueKind.Object)
        {
            foreach (var peer in peersElement.EnumerateObject())
            {
                var value = peer.Value;
                if (value.ValueKind != JsonValueKind.Object)
                {
                    continue;
                }

                peers.Add(new TailscalePeerInfo(
                    ReadAddresses(value, "TailscaleIPs"),
                    ReadString(value, "CurAddr"),
                    ReadString(value, "Relay"),
                    ReadPeerRelay(value)));
            }
        }

        return new TailscaleStatusInfo(
            running,
            hostName,
            dnsName,
            addresses,
            peers);
    }

    public static PathInfo Resolve(
        TailscaleStatusInfo status,
        IPAddress? remoteAddress,
        DateTimeOffset checkedAtUtc)
    {
        if (!status.Running || remoteAddress is null)
        {
            return new PathInfo(PathKind.Unknown, null, checkedAtUtc);
        }

        var normalizedRemote = Normalize(remoteAddress)!;
        var peer = status.Peers.FirstOrDefault(
            candidate => candidate.Addresses.Any(
                address => Normalize(address)!.Equals(normalizedRemote)));
        if (peer is null)
        {
            return new PathInfo(PathKind.Unknown, null, checkedAtUtc);
        }

        if (!string.IsNullOrWhiteSpace(peer.CurrentAddress))
        {
            return new PathInfo(PathKind.Direct, null, checkedAtUtc);
        }

        if (!string.IsNullOrWhiteSpace(peer.PeerRelay))
        {
            return new PathInfo(PathKind.PeerRelay, peer.PeerRelay, checkedAtUtc);
        }

        if (!string.IsNullOrWhiteSpace(peer.Relay))
        {
            return new PathInfo(PathKind.Derp, peer.Relay, checkedAtUtc);
        }

        return new PathInfo(PathKind.Unknown, null, checkedAtUtc);
    }

    public static IPAddress? Normalize(IPAddress? address)
    {
        if (address is null)
        {
            return null;
        }

        return address.IsIPv4MappedToIPv6
            ? address.MapToIPv4()
            : address;
    }

    private static IReadOnlyList<IPAddress> ReadAddresses(
        JsonElement element,
        string propertyName)
    {
        if (!TryGetProperty(element, propertyName, out var values) ||
            values.ValueKind != JsonValueKind.Array)
        {
            return Array.Empty<IPAddress>();
        }

        var result = new List<IPAddress>();
        foreach (var value in values.EnumerateArray())
        {
            if (value.ValueKind == JsonValueKind.String &&
                IPAddress.TryParse(value.GetString(), out var address))
            {
                result.Add(address);
            }
        }

        return result;
    }

    private static string? ReadPeerRelay(JsonElement peer)
    {
        if (!TryGetProperty(peer, "PeerRelay", out var relay) ||
            relay.ValueKind == JsonValueKind.Null ||
            relay.ValueKind == JsonValueKind.False)
        {
            return null;
        }

        if (relay.ValueKind == JsonValueKind.String)
        {
            var text = relay.GetString();
            return string.IsNullOrWhiteSpace(text) ? null : text;
        }

        if (relay.ValueKind is JsonValueKind.Object or JsonValueKind.True)
        {
            return "peer";
        }

        return null;
    }

    private static string? ReadString(JsonElement element, string propertyName)
    {
        if (!TryGetProperty(element, propertyName, out var property))
        {
            return null;
        }

        return property.ValueKind == JsonValueKind.String
            ? property.GetString()
            : null;
    }

    private static bool TryGetProperty(
        JsonElement element,
        string name,
        out JsonElement value)
    {
        if (element.ValueKind == JsonValueKind.Object &&
            element.TryGetProperty(name, out value))
        {
            return true;
        }

        value = default;
        return false;
    }
}
