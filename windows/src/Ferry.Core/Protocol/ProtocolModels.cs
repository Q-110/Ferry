using System.Text.Json.Serialization;

namespace Ferry.Core.Protocol;

/**
 * 路径类型
 */
[JsonConverter(typeof(JsonStringEnumConverter<PathKind>))]
public enum PathKind
{
    Direct,
    Derp,
    PeerRelay,
    Unknown
}

/**
 * 剪贴板来源
 */
[JsonConverter(typeof(JsonStringEnumConverter<ClipboardOrigin>))]
public enum ClipboardOrigin
{
    Windows,
    Iphone
}

/**
 * 文件传输方向
 */
[JsonConverter(typeof(JsonStringEnumConverter<TransferDirection>))]
public enum TransferDirection
{
    ToWindows,
    ToIphone
}

/**
 * 文件传输状态
 */
[JsonConverter(typeof(JsonStringEnumConverter<TransferState>))]
public enum TransferState
{
    Uploading,
    Ready,
    Completed,
    Canceled,
    Failed
}

/**
 * 事件类型
 */
public static class EventTypes
{
    public const string Clipboard = "clipboard";
    public const string File = "file";
}

/**
 * 健康检查响应
 */
public sealed record HealthResponse(
    string Status,
    string ServerName,
    string Version);

/**
 * 配对请求
 */
public sealed record PairRequest(
    string Code,
    Guid DeviceId,
    string DeviceName);

/**
 * 配对响应
 */
public sealed record PairResponse(
    string Token,
    Guid ServerId,
    string ServerName,
    DateTimeOffset PairedAtUtc);

/**
 * 接口错误响应
 */
public sealed record ApiError(
    string Code,
    string Message);

/**
 * Tailscale 路径信息
 */
public sealed record PathInfo(
    PathKind Kind,
    string? Relay,
    DateTimeOffset CheckedAtUtc);

/**
 * 剪贴板单个表示
 */
public sealed record ClipboardRepresentation(
    string AssetId,
    string MediaType,
    long Length,
    string Sha256);

/**
 * 创建剪贴板快照请求
 */
public sealed record CreateClipboardRequest(
    ClipboardOrigin Origin,
    DateTimeOffset CreatedAtUtc,
    string? SourceFileName,
    IReadOnlyList<ClipboardRepresentation> Representations);

/**
 * 剪贴板快照
 */
public sealed record ClipboardSnapshot(
    Guid Id,
    ClipboardOrigin Origin,
    DateTimeOffset CreatedAtUtc,
    bool Complete,
    string? SourceFileName,
    IReadOnlyList<ClipboardRepresentation> Representations);

/**
 * 剪贴板历史单项 包含文本预览
 */
public sealed record ClipboardHistoryItem(
    Guid Id,
    ClipboardOrigin Origin,
    DateTimeOffset CreatedAtUtc,
    bool Complete,
    string? SourceFileName,
    IReadOnlyList<ClipboardRepresentation> Representations,
    string? PreviewText);

/**
 * 剪贴板历史列表响应
 */
public sealed record ClipboardHistoryResponse(
    IReadOnlyList<ClipboardHistoryItem> Items);

/**
 * 增量事件
 */
public sealed record FerryEvent(
    long Id,
    string Type,
    Guid EntityId,
    DateTimeOffset CreatedAtUtc);

/**
 * 事件轮询响应
 */
public sealed record EventsResponse(
    long Cursor,
    IReadOnlyList<FerryEvent> Events);

/**
 * 创建文件传输清单请求
 */
public sealed record CreateFileRequest(
    TransferDirection Direction,
    string Name,
    string MediaType,
    long Length,
    DateTimeOffset LastModifiedUtc,
    string Sha256,
    int ChunkSize,
    IReadOnlyList<string> ChunkHashes);

/**
 * 文件传输状态
 */
public sealed record FileTransfer(
    Guid Id,
    TransferDirection Direction,
    TransferState State,
    string Name,
    string MediaType,
    long Length,
    DateTimeOffset LastModifiedUtc,
    string Sha256,
    int ChunkSize,
    IReadOnlyList<string> ChunkHashes,
    IReadOnlyList<int> CompletedChunks,
    DateTimeOffset CreatedAtUtc,
    string? Error);

/**
 * 文件传输列表
 */
public sealed record FileListResponse(
    IReadOnlyList<FileTransfer> Transfers);
