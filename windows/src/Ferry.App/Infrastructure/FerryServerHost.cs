using System.Net;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Ferry.App.Api;

namespace Ferry.App.Infrastructure;

/**
 * 仅绑定 Tailscale IPv4 地址的 Kestrel HTTPS 服务
 */
public sealed class FerryServerHost : IAsyncDisposable
{
    public const int Port = 47820;
    private WebApplication? _application;

    public TailscaleEndpoint? Endpoint
    {
        get;
        private set;
    }

    public string? CertificateThumbprint
    {
        get;
        private set;
    }

    public async Task StartAsync(
        TailscaleEndpoint endpoint,
        FerryServices services,
        CertificateManager certificates,
        CancellationToken cancellationToken)
    {
        if (_application is not null)
        {
            await StopAsync();
        }

        if (certificates.CurrentCertificate is null)
        {
            throw new InvalidOperationException("HTTPS 证书尚未就绪");
        }

        var builder = WebApplication.CreateBuilder(
            new WebApplicationOptions
            {
                Args = Array.Empty<string>(),
                ApplicationName = typeof(FerryServerHost).Assembly.GetName().Name,
                ContentRootPath = AppContext.BaseDirectory
            });
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(options =>
        {
            options.Limits.MaxRequestBodySize = null;
            options.Listen(
                endpoint.Address,
                Port,
                listenOptions =>
                {
                    listenOptions.Protocols =
                        HttpProtocols.Http1AndHttp2;
                    listenOptions.UseHttps(httpsOptions =>
                    {
                        var current = certificates.CurrentCertificate ??
                            throw new InvalidOperationException(
                                "HTTPS 证书尚未就绪");
                        var chain = certificates.CurrentChain;
                        httpsOptions.ServerCertificate = current;
                        httpsOptions.ServerCertificateChain =
                            chain.Count == 0 ? null : chain;
                    });
                });
        });
        builder.Services.ConfigureHttpJsonOptions(options =>
            ApiHttp.ConfigureJson(options.SerializerOptions));

        var application = builder.Build();
        FerryApi.MapFerryApi(application, services);
        try
        {
            await application.StartAsync(cancellationToken);
        }
        catch
        {
            await application.DisposeAsync();
            throw;
        }

        _application = application;
        Endpoint = endpoint;
        CertificateThumbprint =
            certificates.CurrentCertificate?.Thumbprint;
    }

    public async Task StopAsync()
    {
        var application = _application;
        _application = null;
        Endpoint = null;
        CertificateThumbprint = null;
        if (application is null)
        {
            return;
        }

        try
        {
            using var timeout = new CancellationTokenSource(
                TimeSpan.FromSeconds(5));
            await application.StopAsync(timeout.Token);
        }
        finally
        {
            await application.DisposeAsync();
        }
    }

    public async ValueTask DisposeAsync()
    {
        await StopAsync();
    }
}
