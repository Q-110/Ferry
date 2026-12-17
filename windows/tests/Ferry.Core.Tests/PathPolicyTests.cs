using System.Net;
using Ferry.Core.Domain;
using Ferry.Core.Protocol;

namespace Ferry.Core.Tests;

public sealed class PathPolicyTests
{
    private static readonly DateTimeOffset Now =
        new(2026, 12, 17, 8, 0, 0, TimeSpan.Zero);

    [Fact]
    public void ParseAndResolve_DirectPeer_ReturnsDirect()
    {
        var status = PathPolicy.ParseStatus(
            """
            {
              "BackendState": "Running",
              "Self": {
                "HostName": "ferry-pc",
                "DNSName": "ferry-pc.tail123.ts.net.",
                "TailscaleIPs": ["100.64.0.1", "fd7a::1"]
              },
              "Peer": {
                "nodekey:abc": {
                  "TailscaleIPs": ["100.64.0.2"],
                  "CurAddr": "192.168.1.9:41641",
                  "Relay": "hkg"
                }
              }
            }
            """);

        var path = PathPolicy.Resolve(
            status,
            IPAddress.Parse("100.64.0.2"),
            Now);

        Assert.Equal("ferry-pc", status.HostName);
        Assert.Equal("ferry-pc.tail123.ts.net", status.DnsName);
        Assert.Equal(PathKind.Direct, path.Kind);
        Assert.Null(path.Relay);
    }

    [Fact]
    public void ParseAndResolve_Derp_ReturnsRelayCode()
    {
        var status = ParsePeer(
            """
            "TailscaleIPs": ["100.64.0.2"],
            "CurAddr": "",
            "Relay": "hkg"
            """);

        var path = PathPolicy.Resolve(
            status,
            IPAddress.Parse("100.64.0.2"),
            Now);

        Assert.Equal(PathKind.Derp, path.Kind);
        Assert.Equal("hkg", path.Relay);
    }

    [Fact]
    public void ParseAndResolve_PeerRelay_ReturnsPeerRelay()
    {
        var status = ParsePeer(
            """
            "TailscaleIPs": ["100.64.0.2"],
            "CurAddr": "",
            "Relay": "hkg",
            "PeerRelay": "peer-1"
            """);

        var path = PathPolicy.Resolve(
            status,
            IPAddress.Parse("100.64.0.2"),
            Now);

        Assert.Equal(PathKind.PeerRelay, path.Kind);
        Assert.Equal("peer-1", path.Relay);
    }

    [Fact]
    public void Resolve_MappedIpv6AndLoopback_MatchesExpectedPeer()
    {
        var status = ParsePeer(
            """
            "TailscaleIPs": ["100.64.0.2"],
            "CurAddr": "203.0.113.4:41641"
            """);

        var path = PathPolicy.Resolve(
            status,
            IPAddress.Parse("::ffff:100.64.0.2"),
            Now);

        Assert.Equal(PathKind.Direct, path.Kind);
        Assert.Equal(
            PathKind.Unknown,
            PathPolicy.Resolve(
                status,
                IPAddress.Parse("100.64.0.9"),
                Now).Kind);
    }

    [Fact]
    public void Resolve_StoppedOrMissingPeer_IsUnknown()
    {
        var status = new TailscaleStatusInfo(
            false,
            "pc",
            "pc.tail.ts.net",
            [],
            []);

        Assert.Equal(
            PathKind.Unknown,
            PathPolicy.Resolve(
                status,
                IPAddress.Parse("100.64.0.2"),
                Now).Kind);
    }

    [Theory]
    [InlineData(PathKind.Derp)]
    [InlineData(PathKind.PeerRelay)]
    [InlineData(PathKind.Unknown)]
    public void EnsureAllowed_NonDirectRequiresConsent(PathKind kind)
    {
        var path = new PathInfo(kind, "relay", Now);

        var exception = Assert.Throws<ApiException>(
            () => PathPolicy.EnsureAllowed(path, false));
        Assert.Equal(409, exception.StatusCode);
        Assert.Equal("relay_required", exception.Code);

        PathPolicy.EnsureAllowed(path, true);
    }

    private static TailscaleStatusInfo ParsePeer(string peerProperties)
    {
        return PathPolicy.ParseStatus(
            $$"""
            {
              "BackendState": "Running",
              "Self": {
                "HostName": "pc",
                "DNSName": "pc.tail.ts.net.",
                "TailscaleIPs": ["100.64.0.1"]
              },
              "Peer": {
                "nodekey:peer": {
                  {{peerProperties}}
                }
              }
            }
            """);
    }
}
