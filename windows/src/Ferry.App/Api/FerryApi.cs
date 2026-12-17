using System.Text.Json;
using Ferry.App.Infrastructure;
using Ferry.Core.Clipboard;
using Ferry.Core.Domain;
using Ferry.Core.Files;
using Ferry.Core.Protocol;
using Ferry.Core.Storage;

namespace Ferry.App.Api;

/**
 * Ferry HTTP API 管道与端点
 */
public static class FerryApi
{
    private const string ApiRoot = "/api/v1";
    private const string Version = "1.0.0";

    public static void MapFerryApi(
        WebApplication app,
        FerryServices services)
    {
        app.Use(ExceptionMiddleware);
        app.Use(RequestBodyLimitMiddleware);
        app.Use(async (context, next) =>
        {
            if (!RequiresAuthentication(context.Request.Path) ||
                TryAuthenticate(context, services))
            {
                await next(context);
                return;
            }

            await WriteErrorAsync(
                context,
                401,
                new ApiError("unauthorized", "配对令牌无效"));
        });

        var api = app.MapGroup(ApiRoot);
        MapSystem(api, services);
        MapClipboard(api, services);
        MapFiles(api, services);
    }

    private static void MapSystem(
        RouteGroupBuilder api,
        FerryServices services)
    {
        api.MapGet("/health", () =>
            Results.Ok(new HealthResponse(
                "ok",
                Environment.MachineName,
                Version)));

        api.MapPost("/pair", (PairRequest request) =>
        {
            var response = services.Pairing.CompletePairing(request);
            services.Runtime.ResetConnection();
            return Results.Ok(response);
        });

        api.MapPost("/unpair", () =>
        {
            services.Pairing.Unpair();
            services.Runtime.ResetConnection();
            return Results.NoContent();
        });

        api.MapGet("/path", async (HttpContext context) =>
        {
            var path = await ApiHttp.RefreshPathAsync(
                context,
                services);
            return Results.Ok(path);
        });

        api.MapGet("/events", async (
            HttpContext context,
            long? cursor,
            int? waitMs) =>
        {
            var after = cursor ?? 0;
            if (after < 0)
            {
                throw new ApiException(
                    400,
                    "invalid_cursor",
                    "cursor 不能小于零");
            }

            var wait = Math.Clamp(waitMs ?? 25000, 0, 30000);
            var deadline = DateTimeOffset.UtcNow.AddMilliseconds(wait);
            var revision = (long)(
                context.Items[ApiHttp.PairingRevisionItem] ??
                throw new InvalidOperationException("配对修订号缺失"));
            while (true)
            {
                EnsurePairingRevision(services, revision);
                var events = services.Database.GetEventsAfter(after);
                if (events.Count > 0)
                {
                    EnsurePairingRevision(services, revision);
                    return Results.Ok(new EventsResponse(
                        events[^1].Id,
                        events));
                }

                var remaining = deadline - DateTimeOffset.UtcNow;
                if (remaining <= TimeSpan.Zero)
                {
                    EnsurePairingRevision(services, revision);
                    return Results.Ok(new EventsResponse(
                        after,
                        Array.Empty<FerryEvent>()));
                }

                var delay = remaining < TimeSpan.FromMilliseconds(250)
                    ? remaining
                    : TimeSpan.FromMilliseconds(250);
                await Task.Delay(delay, context.RequestAborted);
            }
        });
    }

    private static void MapClipboard(
        RouteGroupBuilder api,
        FerryServices services)
    {
        api.MapPost("/clipboard", async (
            HttpContext context,
            CreateClipboardRequest request) =>
        {
            await ApiHttp.RequirePayloadPathAsync(
                context,
                services);
            var snapshot = services.Clipboard.CreateSnapshot(request);
            return Results.Created(
                $"{ApiRoot}/clipboard/{snapshot.Id:D}",
                snapshot);
        });

        api.MapGet("/clipboard/latest", (
            HttpContext context) =>
        {
            var origin = ApiHttp.ReadOrigin(context);
            var snapshot = services.Clipboard.GetLatest(origin) ??
                throw new ApiException(
                    404,
                    "clipboard_not_found",
                    "该来源尚无剪贴板快照");
            return Results.Ok(snapshot);
        });

        api.MapGet("/clipboard/recent", (
            HttpContext context,
            int? limit) =>
        {
            var origin = ApiHttp.ReadOrigin(context);
            var snapshots = services.Clipboard.ListRecent(
                origin,
                Math.Clamp(limit ?? 10, 1, 20));
            var items = snapshots
                .Select(snapshot => new ClipboardHistoryItem(
                    snapshot.Id,
                    snapshot.Origin,
                    snapshot.CreatedAtUtc,
                    snapshot.Complete,
                    snapshot.SourceFileName,
                    snapshot.Representations,
                    services.Clipboard.GetTextPreview(snapshot.Id)))
                .ToArray();
            return Results.Ok(new ClipboardHistoryResponse(items));
        });

        api.MapDelete("/clipboard/{id:guid}", (
            Guid id) =>
        {
            var deleted = services.Clipboard.DeleteSnapshot(
                id,
                ClipboardOrigin.Windows);
            if (!deleted)
            {
                throw new ApiException(
                    404,
                    "clipboard_not_found",
                    "Windows 剪贴板快照不存在");
            }

            return Results.NoContent();
        });

        api.MapGet("/clipboard/{id:guid}", (
            Guid id) =>
        {
            var snapshot = services.Clipboard.GetSnapshot(id) ??
                throw new ApiException(
                    404,
                    "clipboard_not_found",
                    "剪贴板快照不存在");
            return Results.Ok(snapshot);
        });

        api.MapPut("/clipboard/{id:guid}/assets/{assetId}", async (
            HttpContext context,
            Guid id,
            string assetId) =>
        {
            await ApiHttp.RequirePayloadPathAsync(
                context,
                services);
            var snapshot = await services.Clipboard.UploadAssetAsync(
                id,
                assetId,
                context.Request.Body,
                context.RequestAborted);
            return Results.Ok(snapshot);
        });

        api.MapGet("/clipboard/{id:guid}/assets/{assetId}", async (
            HttpContext context,
            Guid id,
            string assetId) =>
        {
            await ApiHttp.RequirePayloadPathAsync(
                context,
                services);
            var bytes = services.Clipboard.ReadAsset(id, assetId);
            return Results.File(
                bytes,
                "application/octet-stream",
                enableRangeProcessing: false);
        });
    }

    private static void MapFiles(
        RouteGroupBuilder api,
        FerryServices services)
    {
        api.MapGet("/files", () =>
            Results.Ok(new FileListResponse(
                services.Files.ListTransfers())));

        api.MapPost("/files", async (
            HttpContext context,
            CreateFileRequest request) =>
        {
            await ApiHttp.RequirePayloadPathAsync(
                context,
                services);
            var transfer = await services.Files.CreateIncomingAsync(
                request,
                context.RequestAborted);
            return Results.Created(
                $"{ApiRoot}/files/{transfer.Id:D}",
                transfer);
        });

        api.MapGet("/files/{id:guid}", (Guid id) =>
            Results.Ok(services.Files.GetTransfer(id)));

        api.MapPut("/files/{id:guid}/chunks/{index:int}", async (
            HttpContext context,
            Guid id,
            int index) =>
        {
            await ApiHttp.RequirePayloadPathAsync(
                context,
                services);
            var transfer = services.Files.GetTransfer(id);
            if (transfer.Direction != TransferDirection.ToWindows)
            {
                throw new ApiException(
                    400,
                    "invalid_direction",
                    "该传输不接受上传分块");
            }

            var expectedLength = ChunkPlanner.ChunkLength(
                transfer.Length,
                transfer.ChunkSize,
                index);
            ApiHttp.SetRequestBodyLimit(context, expectedLength);
            var updated = await services.Files.UploadChunkAsync(
                id,
                index,
                context.Request.Body,
                context.RequestAborted);
            return Results.Ok(updated);
        });

        api.MapGet("/files/{id:guid}/chunks/{index:int}", async (
            HttpContext context,
            Guid id,
            int index) =>
        {
            await ApiHttp.RequirePayloadPathAsync(
                context,
                services);
            var chunk = services.Files.GetChunkForDownload(
                id,
                index);
            context.Response.ContentType = "application/octet-stream";
            context.Response.ContentLength = chunk.Length;
            await context.Response.SendFileAsync(
                chunk.SourcePath,
                chunk.Offset,
                chunk.Length,
                context.RequestAborted);
            return Results.Empty;
        });

        api.MapPost("/files/{id:guid}/complete", async (
            HttpContext context,
            Guid id) =>
        {
            await ApiHttp.RequirePayloadPathAsync(
                context,
                services);
            var transfer = await services.Files.CompleteAsync(
                id,
                context.RequestAborted);
            return Results.Ok(transfer);
        });

        api.MapPost("/files/{id:guid}/cancel", async (Guid id) =>
            Results.Ok(await services.Files.CancelAsync(id)));

        api.MapDelete("/files/{id:guid}", async (Guid id) =>
        {
            await services.Files.DeleteAsync(id);
            return Results.NoContent();
        });
    }

    private static bool RequiresAuthentication(PathString path)
    {
        if (!path.StartsWithSegments(ApiRoot, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        if (path.Equals(
                ApiRoot + "/health",
                StringComparison.OrdinalIgnoreCase) ||
            path.Equals(
                ApiRoot + "/pair",
                StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        return true;
    }

    private static bool TryAuthenticate(
        HttpContext context,
        FerryServices services)
    {
        var authorization = context.Request.Headers.Authorization.ToString();
        const string prefix = "Bearer ";
        if (!authorization.StartsWith(
            prefix,
            StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        var token = authorization[prefix.Length..].Trim();
        if (!services.Pairing.ValidateTokenAndGetRevision(
            token,
            out var revision))
        {
            return false;
        }

        context.Items[ApiHttp.PairingRevisionItem] = revision;
        return true;
    }

    private static void EnsurePairingRevision(
        FerryServices services,
        long revision)
    {
        if (services.Pairing.GetRevision() != revision)
        {
            throw new ApiException(
                401,
                "unauthorized",
                "配对已失效");
        }
    }

    private static async Task ExceptionMiddleware(
        HttpContext context,
        RequestDelegate next)
    {
        context.Response.Headers.CacheControl = "no-store";
        try
        {
            await next(context);
        }
        catch (ApiException exception) when (!context.Response.HasStarted)
        {
            await WriteErrorAsync(
                context,
                exception.StatusCode,
                exception.ToError());
        }
        catch (BadHttpRequestException exception) when (!context.Response.HasStarted)
        {
            var statusCode = exception.StatusCode is >= 400 and <= 599
                ? exception.StatusCode
                : 400;
            await WriteErrorAsync(
                context,
                statusCode,
                new ApiError(
                    statusCode == 413 ? "request_too_large" : "bad_request",
                    exception.Message));
        }
        catch (JsonException exception) when (!context.Response.HasStarted)
        {
            await WriteErrorAsync(
                context,
                400,
                new ApiError("bad_request", exception.Message));
        }
        catch (OperationCanceledException) when (context.RequestAborted.IsCancellationRequested)
        {
        }
        catch (Exception exception) when (!context.Response.HasStarted)
        {
            var logger = context.RequestServices
                .GetRequiredService<ILoggerFactory>()
                .CreateLogger("Ferry.Api");
            logger.LogError(exception, "处理 Ferry API 请求时发生错误");
            await WriteErrorAsync(
                context,
                500,
                new ApiError("internal_error", "服务器内部错误"));
        }
    }

    private static async Task WriteErrorAsync(
        HttpContext context,
        int statusCode,
        ApiError error)
    {
        context.Response.StatusCode = statusCode;
        context.Response.ContentType = "application/json; charset=utf-8";
        await context.Response.WriteAsJsonAsync(
            error,
            context.RequestAborted);
    }

    private static async Task RequestBodyLimitMiddleware(
        HttpContext context,
        RequestDelegate next)
    {
        var path = context.Request.Path;
        var method = context.Request.Method;
        long? limit = null;
        if (path.Equals(
                ApiRoot + "/pair",
                StringComparison.OrdinalIgnoreCase) &&
            HttpMethods.IsPost(method))
        {
            limit = ApiHttp.PairBodyLimit;
        }
        else if (HttpMethods.IsPut(method) &&
                 path.StartsWithSegments(
                     ApiRoot + "/clipboard",
                     StringComparison.OrdinalIgnoreCase) &&
                 path.Value?.Contains(
                     "/assets/",
                     StringComparison.OrdinalIgnoreCase) == true)
        {
            limit = ClipboardService.MaxRepresentationBytes;
        }
        else if (HttpMethods.IsPut(method) &&
                 path.StartsWithSegments(
                     ApiRoot + "/files",
                     StringComparison.OrdinalIgnoreCase) &&
                 path.Value?.Contains(
                     "/chunks/",
                     StringComparison.OrdinalIgnoreCase) == true)
        {
            limit = ChunkPlanner.MaximumChunkSize;
        }
        else if (path.Equals(
                     ApiRoot + "/clipboard",
                     StringComparison.OrdinalIgnoreCase) ||
                 path.Equals(
                     ApiRoot + "/files",
                     StringComparison.OrdinalIgnoreCase))
        {
            limit = HttpMethods.IsPost(method)
                ? ApiHttp.JsonBodyLimit
                : null;
        }
        else if (path.StartsWithSegments(
                     ApiRoot,
                     StringComparison.OrdinalIgnoreCase) &&
                 HttpMethods.IsPost(method))
        {
            limit = ApiHttp.ControlBodyLimit;
        }

        if (limit is not null)
        {
            ApiHttp.SetRequestBodyLimit(context, limit.Value);
        }

        await next(context);
    }
}
