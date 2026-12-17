using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.AspNetCore.Http.Features;
using Ferry.Core.Domain;
using Ferry.Core.Protocol;

namespace Ferry.App.Api;

/**
 * Ferry API 请求辅助与统一 JSON 约定
 */
public static class ApiHttp
{
    public const long PairBodyLimit = 4 * 1024;
    public const long JsonBodyLimit = 8 * 1024 * 1024;
    public const long ControlBodyLimit = 1024;
    public const string PairingRevisionItem = "Ferry.PairingRevision";

    public static void ConfigureJson(JsonSerializerOptions options)
    {
        options.PropertyNamingPolicy = JsonNamingPolicy.CamelCase;
        options.PropertyNameCaseInsensitive = true;
        options.DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull;
        options.Converters.Add(
            new JsonStringEnumConverter(JsonNamingPolicy.CamelCase));
    }

    public static async Task<PathInfo> RequirePayloadPathAsync(
        HttpContext context,
        Infrastructure.FerryServices services)
    {
        var path = await RefreshPathAsync(context, services);
        PathPolicy.EnsureAllowed(path, ReadAllowRelay(context));
        return path;
    }

    public static async Task<PathInfo> RefreshPathAsync(
        HttpContext context,
        Infrastructure.FerryServices services)
    {
        var remote = PathPolicy.Normalize(
            context.Connection.RemoteIpAddress);
        var path = await services.Tailscale.GetPathAsync(
            remote,
            context.RequestAborted);
        services.Runtime.UpdatePath(
            path,
            DateTimeOffset.UtcNow);
        return path;
    }

    public static bool ReadAllowRelay(HttpContext context)
    {
        if (!context.Request.Query.TryGetValue(
            "allowRelay",
            out var values))
        {
            return false;
        }

        if (values.Count != 1 ||
            !bool.TryParse(values[0], out var allowRelay))
        {
            throw new ApiException(
                400,
                "invalid_allow_relay",
                "allowRelay 必须是 true 或 false");
        }

        return allowRelay;
    }

    public static ClipboardOrigin ReadOrigin(HttpContext context)
    {
        var value = context.Request.Query["origin"].ToString();
        if (string.Equals(value, "windows", StringComparison.OrdinalIgnoreCase))
        {
            return ClipboardOrigin.Windows;
        }

        if (string.Equals(value, "iphone", StringComparison.OrdinalIgnoreCase))
        {
            return ClipboardOrigin.Iphone;
        }

        throw new ApiException(
            400,
            "invalid_origin",
            "origin 必须是 windows 或 iphone");
    }

    public static void SetRequestBodyLimit(
        HttpContext context,
        long limit)
    {
        var feature = context.Features.Get<IHttpMaxRequestBodySizeFeature>();
        if (feature is not null && !feature.IsReadOnly)
        {
            feature.MaxRequestBodySize = limit;
        }
    }
}
