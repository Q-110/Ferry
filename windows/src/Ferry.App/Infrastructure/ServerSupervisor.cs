namespace Ferry.App.Infrastructure;

/**
 * Tailscale 就绪 证书续期与 Kestrel 生命周期监督
 */
public sealed class ServerSupervisor : IAsyncDisposable
{
    private readonly FerryServices _services;
    private readonly FerryServerHost _host;
    private readonly CancellationTokenSource _shutdown = new();
    private readonly SemaphoreSlim _wake = new(0, 1);
    private Task? _loopTask;

    public ServerSupervisor(FerryServices services)
    {
        _services = services;
        _host = new FerryServerHost();
    }

    public void Start()
    {
        _loopTask ??= Task.Run(
            () => RunAsync(_shutdown.Token));
    }

    public void RequestImmediateCheck()
    {
        _services.Certificates.ResetBackoff();
        if (_wake.CurrentCount == 0)
        {
            try
            {
                _wake.Release();
            }
            catch (SemaphoreFullException)
            {
            }
        }
    }

    public async ValueTask DisposeAsync()
    {
        _shutdown.Cancel();
        if (_loopTask is not null)
        {
            try
            {
                await _loopTask;
            }
            catch (OperationCanceledException)
            {
            }
        }

        await _host.DisposeAsync();
        _shutdown.Dispose();
        _wake.Dispose();
    }

    private async Task RunAsync(CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            try
            {
                var endpoint =
                    await _services.Tailscale.GetLocalEndpointAsync(
                        cancellationToken);
                var warning =
                    await _services.Certificates.EnsureAsync(
                        endpoint,
                        cancellationToken);
                var currentThumbprint =
                    _services.Certificates.CurrentCertificate?.Thumbprint;
                if (_host.Endpoint is null ||
                    !Equals(_host.Endpoint, endpoint) ||
                    !string.Equals(
                        _host.CertificateThumbprint,
                        currentThumbprint,
                        StringComparison.OrdinalIgnoreCase))
                {
                    await _host.StartAsync(
                        endpoint,
                        _services,
                        _services.Certificates,
                        cancellationToken);
                }

                _services.Runtime.SetServerRunning(endpoint.BaseUrl);
                if (!string.IsNullOrWhiteSpace(warning))
                {
                    _services.Runtime.SetError(warning);
                }
            }
            catch (OperationCanceledException)
                when (cancellationToken.IsCancellationRequested)
            {
                break;
            }
            catch (Exception exception)
            {
                try
                {
                    await _host.StopAsync();
                }
                catch
                {
                }

                _services.Runtime.SetServerStopped(
                    exception.Message);
            }

            try
            {
                await _wake.WaitAsync(
                    TimeSpan.FromSeconds(20),
                    cancellationToken);
            }
            catch (OperationCanceledException)
                when (cancellationToken.IsCancellationRequested)
            {
                break;
            }
        }

        await _host.StopAsync();
    }
}
