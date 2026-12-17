using Ferry.App.Clipboard;

namespace Ferry.App.Tests;

public sealed class ClipboardRetryPolicyTests
{
    [Fact]
    public void RetryDelays_AreIncreasingAndFinite()
    {
        var delays = Enumerable.Range(1, 5)
            .Select(retry => ClipboardRetryPolicy.GetDelay(retry)!.Value)
            .ToArray();

        Assert.True(delays[0] < delays[1]);
        Assert.True(delays[1] < delays[2]);
        Assert.True(delays[2] < delays[3]);
        Assert.True(delays[3] < delays[4]);
        Assert.Null(ClipboardRetryPolicy.GetDelay(6));
    }
}
