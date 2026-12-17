using Ferry.App.Infrastructure;
using Ferry.App.ViewModels;
using Ferry.Core.Clipboard;
using Ferry.Core.Protocol;

namespace Ferry.App.Tests;

public sealed class MainViewModelTests : IDisposable
{
    private readonly string _root = Path.Combine(
        Path.GetTempPath(),
        "Ferry.App.Tests.ViewModels",
        Guid.NewGuid().ToString("N"));

    [Fact]
    public async Task ClipboardCard_ShowsLastSystemSnapshot_AndRefreshesForPhoneWrite()
    {
        Directory.CreateDirectory(_root);
        var services = new FerryServices(new ApplicationPaths(
            Path.Combine(_root, "data"),
            Path.Combine(_root, "inbox")));
        try
        {
            var viewModel = new MainViewModel(services, () => { });
            var phone = await services.Clipboard.SaveLocalAsync(
                ClipboardOrigin.Iphone,
                DateTimeOffset.UtcNow,
                null,
                [
                    new ClipboardCaptureRepresentation(
                        "text-plain",
                        "text/plain",
                        "手机写入"u8.ToArray())
                ]);

            services.Runtime.SetSystemClipboardSnapshot(
                ClipboardOrigin.Iphone,
                phone.Id,
                DateTimeOffset.UtcNow);

            Assert.Equal("手机写入", viewModel.ClipboardSummary);
            Assert.Contains("iPhone", viewModel.ClipboardDetail);

            var windows = await services.Clipboard.SaveLocalAsync(
                ClipboardOrigin.Windows,
                DateTimeOffset.UtcNow,
                null,
                [
                    new ClipboardCaptureRepresentation(
                        "text-plain",
                        "text/plain",
                        "Windows 写入"u8.ToArray())
                ]);
            services.Runtime.SetSystemClipboardSnapshot(
                ClipboardOrigin.Windows,
                windows.Id,
                DateTimeOffset.UtcNow);

            Assert.Equal("Windows 写入", viewModel.ClipboardSummary);
            Assert.Contains("Windows", viewModel.ClipboardDetail);

            services.Runtime.ClearSystemClipboardSnapshot();
            Assert.Equal("等待复制", viewModel.ClipboardSummary);
        }
        finally
        {
            services.Dispose();
        }
    }

    public void Dispose()
    {
        try
        {
            Directory.Delete(_root, recursive: true);
        }
        catch
        {
        }
    }
}
