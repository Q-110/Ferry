using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using Ferry.Core.Domain;
using Ferry.Core.Protocol;

namespace Ferry.App.Infrastructure;

/**
 * Tailscale 本机节点地址
 */
public sealed record TailscaleEndpoint(
    IPAddress Address,
    string DnsName,
    string BaseUrl);

/**
 * Tailscale 命令执行结果
 */
public sealed record TailscaleCommandResult(
    int ExitCode,
    string StandardOutput,
    string StandardError);

/**
 * Tailscale CLI 状态与证书调用
 */
public sealed class TailscaleClient : ICertificateIssuer
{
    private readonly SemaphoreSlim _processGate = new(1, 1);
    private readonly TimeProvider _clock;
    private readonly string? _configuredExecutable;

    public TailscaleClient(TimeProvider? clock = null)
    {
        _clock = clock ?? TimeProvider.System;
        _configuredExecutable = Environment.GetEnvironmentVariable(
            "FERRY_TAILSCALE_PATH");
    }

    public async Task<TailscaleStatusInfo> GetStatusAsync(
        CancellationToken cancellationToken = default)
    {
        var result = await RunAsync(
            ["status", "--json"],
            cancellationToken);
        if (result.ExitCode != 0)
        {
            throw new InvalidOperationException(
                string.IsNullOrWhiteSpace(result.StandardError)
                    ? "Tailscale 状态命令执行失败"
                    : result.StandardError.Trim());
        }

        return PathPolicy.ParseStatus(result.StandardOutput);
    }

    public async Task<TailscaleEndpoint> GetLocalEndpointAsync(
        CancellationToken cancellationToken = default)
    {
        var status = await GetStatusAsync(cancellationToken);
        if (!status.Running)
        {
            throw new InvalidOperationException("Tailscale 尚未连接");
        }

        var address = status.Addresses.FirstOrDefault(
            candidate => candidate.AddressFamily == AddressFamily.InterNetwork) ??
            throw new InvalidOperationException("Tailscale 未提供 IPv4 地址");
        if (!status.DnsName.EndsWith(".ts.net", StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException(
                "请先启用 MagicDNS 并设置节点的 .ts.net 名称");
        }

        return new TailscaleEndpoint(
            address,
            status.DnsName,
            $"https://{status.DnsName}:47820");
    }

    public async Task<PathInfo> GetPathAsync(
        IPAddress? remoteAddress,
        CancellationToken cancellationToken = default)
    {
        var checkedAt = _clock.GetUtcNow();
        try
        {
            var status = await GetStatusAsync(cancellationToken);
            return PathPolicy.Resolve(
                status,
                remoteAddress,
                checkedAt);
        }
        catch (Exception) when (!cancellationToken.IsCancellationRequested)
        {
            return new PathInfo(
                PathKind.Unknown,
                null,
                checkedAt);
        }
    }

    public async Task IssueCertificateAsync(
        string dnsName,
        string certificatePath,
        string keyPath,
        CancellationToken cancellationToken = default)
    {
        TailscaleCommandResult result;
        try
        {
            result = await RunAsync(
                [
                    "cert",
                    "--cert-file=" + certificatePath,
                    "--key-file=" + keyPath,
                    dnsName
                ],
                cancellationToken);
        }
        catch (FileNotFoundException exception)
        {
            throw new CertificateIssuanceException(
                CertificateFailureKind.Configuration,
                "未找到 Tailscale 客户端",
                exception);
        }
        catch (TimeoutException exception)
        {
            throw new CertificateIssuanceException(
                CertificateFailureKind.Transient,
                "Tailscale 证书命令执行超时",
                exception);
        }
        catch (InvalidOperationException exception)
        {
            throw new CertificateIssuanceException(
                CertificateFailureKind.Transient,
                exception.Message,
                exception);
        }

        if (result.ExitCode != 0)
        {
            var detail = string.IsNullOrWhiteSpace(result.StandardError)
                ? result.StandardOutput
                : result.StandardError;
            detail = detail.Trim();
            throw new CertificateIssuanceException(
                CertificateFailureClassifier.Classify(detail),
                string.IsNullOrWhiteSpace(detail)
                    ? "Tailscale 证书申请失败"
                    : detail);
        }
    }

    private async Task<TailscaleCommandResult> RunAsync(
        IReadOnlyList<string> arguments,
        CancellationToken cancellationToken)
    {
        var executable = LocateExecutable() ??
            throw new FileNotFoundException("未找到 Tailscale 客户端");
        await _processGate.WaitAsync(cancellationToken);
        try
        {
            using var process = new Process
            {
                StartInfo = new ProcessStartInfo
                {
                    FileName = executable,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    StandardOutputEncoding = Encoding.UTF8,
                    StandardErrorEncoding = Encoding.UTF8
                }
            };
            foreach (var argument in arguments)
            {
                process.StartInfo.ArgumentList.Add(argument);
            }

            if (!process.Start())
            {
                throw new InvalidOperationException("无法启动 Tailscale 客户端");
            }

            var standardOutput = process.StandardOutput.ReadToEndAsync(
                cancellationToken);
            var standardError = process.StandardError.ReadToEndAsync(
                cancellationToken);
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(
                cancellationToken);
            timeout.CancelAfter(TimeSpan.FromSeconds(40));
            try
            {
                await process.WaitForExitAsync(timeout.Token);
            }
            catch (OperationCanceledException)
            {
                if (!process.HasExited)
                {
                    process.Kill(entireProcessTree: true);
                }

                if (!cancellationToken.IsCancellationRequested)
                {
                    throw new TimeoutException("Tailscale 命令执行超时");
                }

                throw;
            }

            return new TailscaleCommandResult(
                process.ExitCode,
                await standardOutput,
                await standardError);
        }
        finally
        {
            _processGate.Release();
        }
    }

    private string? LocateExecutable()
    {
        if (!string.IsNullOrWhiteSpace(_configuredExecutable) &&
            File.Exists(_configuredExecutable))
        {
            return _configuredExecutable;
        }

        var candidates = new[]
        {
            Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                "Tailscale",
                "tailscale.exe"),
            Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86),
                "Tailscale",
                "tailscale.exe")
        };
        foreach (var candidate in candidates)
        {
            if (File.Exists(candidate))
            {
                return candidate;
            }
        }

        var path = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        foreach (var directory in path.Split(
            Path.PathSeparator,
            StringSplitOptions.RemoveEmptyEntries))
        {
            var candidate = Path.Combine(directory, "tailscale.exe");
            if (File.Exists(candidate))
            {
                return candidate;
            }
        }

        return null;
    }
}
