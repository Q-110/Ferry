using Ferry.Core.Domain;
using Ferry.Core.Protocol;
using Ferry.Core.Services;

namespace Ferry.Core.Tests;

public sealed class PairingServiceTests : IDisposable
{
    private readonly TestWorkspace _workspace = new();
    private readonly ManualTimeProvider _clock = new(
        new DateTimeOffset(2026, 12, 17, 8, 0, 0, TimeSpan.Zero));

    [Fact]
    public void Offer_CanBeConsumedOnce_AndTokenValidates()
    {
        var service = new PairingService(_workspace.Database, _clock);
        var offer = service.CreateOffer("https://pc.tail.ts.net:47820");

        Assert.Equal(8, offer.Code.Length);
        Assert.Contains("ferry://pair?", offer.PairingUri);
        Assert.Contains(Uri.EscapeDataString(offer.Code), offer.PairingUri);

        var response = service.CompletePairing(new PairRequest(
            offer.Code,
            Guid.NewGuid(),
            "小海的 iPhone"));

        Assert.True(service.ValidateToken(response.Token));
        Assert.False(service.ValidateToken("wrong"));
        Assert.Equal("小海的 iPhone", service.GetPairedDevice()!.DeviceName);
        Assert.Equal(64, service.GetPairedDevice()!.TokenHash.Length);
        Assert.NotEqual(response.Token, service.GetPairedDevice()!.TokenHash);
        Assert.Throws<ApiException>(() =>
            service.CompletePairing(new PairRequest(
                offer.Code,
                Guid.NewGuid(),
                "另一台")));
    }

    [Fact]
    public void Offer_ExpiresAfterFiveMinutes()
    {
        var service = new PairingService(_workspace.Database, _clock);
        var offer = service.CreateOffer("https://pc.tail.ts.net:47820");
        _clock.Now = _clock.Now.AddMinutes(5).AddSeconds(1);

        var exception = Assert.Throws<ApiException>(() =>
            service.CompletePairing(new PairRequest(
                offer.Code,
                Guid.NewGuid(),
                "iPhone")));

        Assert.Equal(401, exception.StatusCode);
        Assert.Null(service.GetActiveOffer());
    }

    [Fact]
    public void NewPairing_InvalidatesPreviousToken_AndUnpairRevokesCurrent()
    {
        var service = new PairingService(_workspace.Database, _clock);
        var firstOffer = service.CreateOffer("https://pc.tail.ts.net:47820");
        var first = service.CompletePairing(new PairRequest(
            firstOffer.Code,
            Guid.NewGuid(),
            "旧手机"));

        var secondOffer = service.CreateOffer("https://pc.tail.ts.net:47820");
        var second = service.CompletePairing(new PairRequest(
            secondOffer.Code,
            Guid.NewGuid(),
            "新手机"));

        Assert.False(service.ValidateToken(first.Token));
        Assert.True(service.ValidateToken(second.Token));

        service.Unpair();
        Assert.False(service.ValidateToken(second.Token));
        Assert.Null(service.GetPairedDevice());
    }

    [Fact]
    public void PairReplacementAndUnpair_AdvancePairingRevision()
    {
        var service = new PairingService(_workspace.Database, _clock);
        var firstOffer = service.CreateOffer("https://pc.tail.ts.net:47820");
        var first = service.CompletePairing(new PairRequest(
            firstOffer.Code,
            Guid.NewGuid(),
            "旧手机"));
        Assert.True(service.ValidateTokenAndGetRevision(
            first.Token,
            out var firstRevision));

        var secondOffer = service.CreateOffer("https://pc.tail.ts.net:47820");
        var second = service.CompletePairing(new PairRequest(
            secondOffer.Code,
            Guid.NewGuid(),
            "新手机"));
        Assert.True(service.ValidateTokenAndGetRevision(
            second.Token,
            out var secondRevision));
        Assert.True(secondRevision > firstRevision);
        Assert.Equal(secondRevision, service.GetRevision());

        service.Unpair();
        Assert.True(service.GetRevision() > secondRevision);
    }

    public void Dispose()
    {
        _workspace.Dispose();
    }
}
