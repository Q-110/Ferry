using Ferry.App.Infrastructure;
using Ferry.App.ViewModels;
using Ferry.Core.Clipboard;
using Ferry.Core.Protocol;
using Ferry.Core.Storage;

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
            Assert.Equal("暂无复制内容", viewModel.ClipboardSummary);
        }
        finally
        {
            services.Dispose();
        }
    }

    [Fact]
    public async Task SelectedFiles_KeepSuccessfulItems_WhenOnePathFails()
    {
        Directory.CreateDirectory(_root);
        var services = new FerryServices(new ApplicationPaths(
            Path.Combine(_root, "data"),
            Path.Combine(_root, "inbox")));
        try
        {
            var first = Path.Combine(_root, "first.jpg");
            var second = Path.Combine(_root, "second.pdf");
            await File.WriteAllBytesAsync(first, [1, 2, 3]);
            await File.WriteAllBytesAsync(second, [4, 5]);
            var missing = Path.Combine(_root, "missing.bin");
            var viewModel = new MainViewModel(services, () => { });

            await viewModel.EnqueueSelectedFilesAsync(
                [first, missing, second]);

            var queued = services.Database.ListTransfers();
            Assert.Equal(2, queued.Count);
            Assert.All(
                queued,
                transfer => Assert.Equal(
                    TransferSourceKind.Selected,
                    transfer.SourceKind));
            Assert.Contains("部分文件加入失败", viewModel.ErrorMessage);
            Assert.Contains("missing.bin", viewModel.ErrorMessage);
        }
        finally
        {
            services.Dispose();
        }
    }

    [Fact]
    public async Task HandleTransferAction_RemovesQueuedSelectedFile_AndKeepsSource()
    {
        Directory.CreateDirectory(_root);
        var services = new FerryServices(new ApplicationPaths(
            Path.Combine(_root, "data"),
            Path.Combine(_root, "inbox")));
        try
        {
            var source = Path.Combine(_root, "queued.png");
            await File.WriteAllBytesAsync(source, [1, 2, 3]);
            var viewModel = new MainViewModel(services, () => { });
            await viewModel.EnqueueSelectedFilesAsync([source]);
            viewModel.Refresh();
            var row = Assert.Single(viewModel.Transfers);
            Assert.Equal("移除", row.ActionLabel);

            await viewModel.HandleTransferActionAsync(row.Id);

            Assert.True(File.Exists(source));
            Assert.Null(services.Database.GetTransfer(row.Id));
            Assert.Empty(viewModel.Transfers);
        }
        finally
        {
            services.Dispose();
        }
    }

    [Fact]
    public async Task HandleTransferAction_CancelsUploadingIncomingTransfer()
    {
        Directory.CreateDirectory(_root);
        var services = new FerryServices(new ApplicationPaths(
            Path.Combine(_root, "data"),
            Path.Combine(_root, "inbox")));
        try
        {
            var content = "hello"u8.ToArray();
            var created = await services.Files.CreateIncomingAsync(
                new CreateFileRequest(
                    TransferDirection.ToWindows,
                    "incoming.txt",
                    "text/plain",
                    content.Length,
                    DateTimeOffset.UtcNow,
                    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
                    16,
                    [
                        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
                    ]));
            var viewModel = new MainViewModel(services, () => { });
            viewModel.Refresh();
            var row = Assert.Single(viewModel.Transfers);
            Assert.Equal("取消", row.ActionLabel);

            await viewModel.HandleTransferActionAsync(row.Id);

            Assert.Equal(
                TransferState.Canceled,
                services.Files.GetTransfer(created.Id).State);
            Assert.Empty(viewModel.Transfers);
        }
        finally
        {
            services.Dispose();
        }
    }

    [Fact]
    public async Task ChooseFiles_WhileEnqueueing_DoesNotOpenPickerAndShowsBusyMessage()
    {
        Directory.CreateDirectory(_root);
        var services = new FerryServices(new ApplicationPaths(
            Path.Combine(_root, "data"),
            Path.Combine(_root, "inbox")));
        try
        {
            var source = Path.Combine(_root, "large.bin");
            await File.WriteAllBytesAsync(source, new byte[8 * 1024 * 1024]);
            var pickerCalls = 0;
            var viewModel = new MainViewModel(
                services,
                () => { },
                filePicker: () =>
                {
                    pickerCalls++;
                    return [source];
                });

            var enqueueTask = viewModel.EnqueueSelectedFilesAsync([source]);
            await viewModel.ChooseFilesToSendAsync();

            Assert.False(viewModel.CanChooseFiles);
            Assert.Equal(0, pickerCalls);
            Assert.Equal("正在加入文件，请稍候", viewModel.ErrorMessage);

            await enqueueTask;
            Assert.True(viewModel.CanChooseFiles);
        }
        finally
        {
            services.Dispose();
        }
    }

    [Fact]
    public async Task OperationError_ExpiresAndNewRuntimeErrorReplacesIt()
    {
        Directory.CreateDirectory(_root);
        var services = new FerryServices(new ApplicationPaths(
            Path.Combine(_root, "data"),
            Path.Combine(_root, "inbox")));
        try
        {
            var clock = new TestTimeProvider(
                new DateTimeOffset(
                    2026,
                    12,
                    17,
                    8,
                    0,
                    0,
                    TimeSpan.Zero));
            var viewModel = new MainViewModel(
                services,
                () => { },
                clock);
            var missing = Path.Combine(_root, "missing.bin");

            await viewModel.EnqueueSelectedFilesAsync([missing]);
            Assert.Contains("missing.bin", viewModel.ErrorMessage);

            clock.Now = clock.Now.AddSeconds(9);
            viewModel.Refresh();
            Assert.Equal(string.Empty, viewModel.ErrorMessage);

            await viewModel.EnqueueSelectedFilesAsync([missing]);
            Assert.Contains("missing.bin", viewModel.ErrorMessage);
            services.Runtime.SetError("证书服务失败");
            viewModel.Refresh();
            Assert.Equal("证书服务失败", viewModel.ErrorMessage);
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

    private sealed class TestTimeProvider : TimeProvider
    {
        public TestTimeProvider(DateTimeOffset now)
        {
            Now = now;
        }

        public DateTimeOffset Now
        {
            get;
            set;
        }

        public override DateTimeOffset GetUtcNow()
        {
            return Now;
        }
    }
}
