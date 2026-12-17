using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using Ferry.Core.Protocol;
using Microsoft.Data.Sqlite;

namespace Ferry.Core.Storage;

/**
 * 已配对设备
 */
public sealed record PairedDevice(
    Guid DeviceId,
    string DeviceName,
    string TokenHash,
    DateTimeOffset PairedAtUtc);

/**
 * 数据库中的剪贴板快照
 */
public sealed record ClipboardEntity(
    Guid Id,
    ClipboardOrigin Origin,
    DateTimeOffset CreatedAtUtc,
    bool Complete,
    string? SourceFileName,
    IReadOnlyList<ClipboardRepresentation> Representations,
    long CaptureSequence)
{
    public ClipboardSnapshot ToSnapshot()
    {
        return new ClipboardSnapshot(
            Id,
            Origin,
            CreatedAtUtc,
            Complete,
            SourceFileName,
            Representations);
    }
}

/**
 * 数据库中的文件传输
 */
public sealed record TransferEntity(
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
    string? SourcePath,
    string? DestinationPath,
    string? Error,
    TransferSourceKind SourceKind = TransferSourceKind.Clipboard)
{
    public FileTransfer ToDto()
    {
        return new FileTransfer(
            Id,
            Direction,
            State,
            Name,
            MediaType,
            Length,
            LastModifiedUtc,
            Sha256,
            ChunkSize,
            ChunkHashes,
            CompletedChunks,
            CreatedAtUtc,
            Error);
    }
}

/**
 * Ferry SQLite 持久化
 */
public sealed class FerryDatabase : IDisposable
{
    private static readonly JsonSerializerOptions JsonOptions = CreateJsonOptions();
    private readonly object _gate = new();
    private readonly string _connectionString;
    private readonly SqliteConnection _keepAlive;

    public FerryDatabase(string databasePath)
    {
        var directory = Path.GetDirectoryName(databasePath);
        if (!string.IsNullOrWhiteSpace(directory))
        {
            Directory.CreateDirectory(directory);
        }

        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = databasePath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Shared,
            Pooling = true
        }.ToString();
        _keepAlive = new SqliteConnection(_connectionString);
        _keepAlive.Open();
        Initialize();
    }

    public string GetSetting(
        string key,
        string defaultValue)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText = "SELECT Value FROM settings WHERE Key = $key";
            command.Parameters.AddWithValue("$key", key);
            var value = command.ExecuteScalar();
            return value is string text ? text : defaultValue;
        }
    }

    public void SetSetting(
        string key,
        string value)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                INSERT INTO settings (Key, Value)
                VALUES ($key, $value)
                ON CONFLICT(Key) DO UPDATE SET Value = excluded.Value
                """;
            command.Parameters.AddWithValue("$key", key);
            command.Parameters.AddWithValue("$value", value);
            command.ExecuteNonQuery();
        }
    }

    public PairedDevice? GetPairedDevice()
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                SELECT DeviceId, DeviceName, TokenHash, PairedAtUtc
                FROM paired_device
                WHERE Singleton = 1
                """;
            using var reader = command.ExecuteReader();
            if (!reader.Read())
            {
                return null;
            }

            return new PairedDevice(
                Guid.Parse(reader.GetString(0)),
                reader.GetString(1),
                reader.GetString(2),
                ParseDate(reader.GetString(3)));
        }
    }

    public void SavePairedDevice(PairedDevice device)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var transaction = connection.BeginTransaction();
            using var command = connection.CreateCommand();
            command.Transaction = transaction;
            command.CommandText =
                """
                DELETE FROM paired_device;
                INSERT INTO paired_device
                    (Singleton, DeviceId, DeviceName, TokenHash, PairedAtUtc)
                VALUES
                    (1, $deviceId, $deviceName, $tokenHash, $pairedAtUtc)
                """;
            command.Parameters.AddWithValue(
                "$deviceId",
                device.DeviceId.ToString("D"));
            command.Parameters.AddWithValue("$deviceName", device.DeviceName);
            command.Parameters.AddWithValue("$tokenHash", device.TokenHash);
            command.Parameters.AddWithValue(
                "$pairedAtUtc",
                FormatDate(device.PairedAtUtc));
            command.ExecuteNonQuery();
            transaction.Commit();
        }
    }

    public void ClearPairedDevice()
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText = "DELETE FROM paired_device";
            command.ExecuteNonQuery();
        }
    }

    public void CreateClipboard(ClipboardEntity snapshot)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                INSERT INTO clipboard_snapshots
                    (Id, Origin, CreatedAtUtc, Complete, SourceFileName,
                     RepresentationsJson, CaptureSequence)
                VALUES
                    ($id, $origin, $createdAtUtc, $complete, $sourceFileName,
                     $representations, $captureSequence)
                """;
            command.Parameters.AddWithValue("$id", snapshot.Id.ToString("D"));
            command.Parameters.AddWithValue("$origin", ToWire(snapshot.Origin));
            command.Parameters.AddWithValue(
                "$createdAtUtc",
                FormatDate(snapshot.CreatedAtUtc));
            command.Parameters.AddWithValue(
                "$complete",
                snapshot.Complete ? 1 : 0);
            command.Parameters.AddWithValue(
                "$sourceFileName",
                (object?)snapshot.SourceFileName ?? DBNull.Value);
            command.Parameters.AddWithValue(
                "$representations",
                JsonSerializer.Serialize(
                    snapshot.Representations,
                    JsonOptions));
            command.Parameters.AddWithValue(
                "$captureSequence",
                snapshot.CaptureSequence);
            command.ExecuteNonQuery();
        }
    }

    public ClipboardEntity? GetClipboard(Guid id)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                SELECT Id, Origin, CreatedAtUtc, Complete,
                       SourceFileName, RepresentationsJson, CaptureSequence
                FROM clipboard_snapshots
                WHERE Id = $id
                """;
            command.Parameters.AddWithValue("$id", id.ToString("D"));
            using var reader = command.ExecuteReader();
            return reader.Read() ? ReadClipboard(reader) : null;
        }
    }

    public ClipboardEntity? GetLatestClipboard(ClipboardOrigin origin)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                SELECT snapshot.Id, snapshot.Origin, snapshot.CreatedAtUtc,
                       snapshot.Complete, snapshot.SourceFileName,
                       snapshot.RepresentationsJson, snapshot.CaptureSequence
                FROM clipboard_latest AS latest
                JOIN clipboard_snapshots AS snapshot
                  ON snapshot.Id = latest.SnapshotId
                WHERE latest.Origin = $origin
                """;
            command.Parameters.AddWithValue("$origin", ToWire(origin));
            using var reader = command.ExecuteReader();
            return reader.Read() ? ReadClipboard(reader) : null;
        }
    }

    /**
     * 清除指定来源的最新剪贴板指针 不删除历史快照
     */
    public void ClearLatestClipboard(ClipboardOrigin origin)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                "DELETE FROM clipboard_latest WHERE Origin = $origin";
            command.Parameters.AddWithValue("$origin", ToWire(origin));
            command.ExecuteNonQuery();
        }
    }

    public long CompleteClipboard(
        Guid id,
        ClipboardOrigin origin,
        DateTimeOffset completedAtUtc)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var transaction = connection.BeginTransaction();
            using var update = connection.CreateCommand();
            update.Transaction = transaction;
            update.CommandText =
                "UPDATE clipboard_snapshots SET Complete = 1 WHERE Id = $id";
            update.Parameters.AddWithValue("$id", id.ToString("D"));
            update.ExecuteNonQuery();

            using var latest = connection.CreateCommand();
            latest.Transaction = transaction;
            latest.CommandText =
                """
                INSERT INTO clipboard_latest (Origin, SnapshotId)
                VALUES ($origin, $id)
                ON CONFLICT(Origin) DO UPDATE SET SnapshotId = excluded.SnapshotId
                """;
            latest.Parameters.AddWithValue("$origin", ToWire(origin));
            latest.Parameters.AddWithValue("$id", id.ToString("D"));
            latest.ExecuteNonQuery();

            var eventId = InsertEvent(
                connection,
                transaction,
                EventTypes.Clipboard,
                id,
                completedAtUtc);
            transaction.Commit();
            return eventId;
        }
    }

    /**
     * 列出指定来源最近若干条已完成的剪贴板快照 按完成时间倒序
     */
    public IReadOnlyList<ClipboardEntity> ListRecentClipboards(
        ClipboardOrigin origin,
        int limit)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                SELECT snapshot.Id, snapshot.Origin, snapshot.CreatedAtUtc,
                       snapshot.Complete, snapshot.SourceFileName,
                       snapshot.RepresentationsJson, snapshot.CaptureSequence
                FROM clipboard_snapshots AS snapshot
                WHERE snapshot.Origin = $origin
                  AND snapshot.Complete = 1
                ORDER BY snapshot.CreatedAtUtc DESC, snapshot.Id DESC
                LIMIT $limit
                """;
            command.Parameters.AddWithValue("$origin", ToWire(origin));
            command.Parameters.AddWithValue("$limit", Math.Max(1, limit));
            using var reader = command.ExecuteReader();
            var result = new List<ClipboardEntity>();
            while (reader.Read())
            {
                result.Add(ReadClipboard(reader));
            }

            return result;
        }
    }

    /**
     * 删除指定来源的旧剪贴板快照 仅保留指定数量 返回被删除的快照 Id
     */
    public IReadOnlyList<Guid> PruneClipboards(
        ClipboardOrigin origin,
        int keep)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var transaction = connection.BeginTransaction();
            using var select = connection.CreateCommand();
            select.Transaction = transaction;
            select.CommandText =
                """
                SELECT Id FROM clipboard_snapshots
                WHERE Origin = $origin
                  AND Complete = 1
                  AND Id NOT IN (
                      SELECT Id FROM clipboard_snapshots
                      WHERE Origin = $origin AND Complete = 1
                      ORDER BY CreatedAtUtc DESC, Id DESC
                      LIMIT $keep
                  )
                """;
            select.Parameters.AddWithValue("$origin", ToWire(origin));
            select.Parameters.AddWithValue("$keep", Math.Max(1, keep));
            var ids = new List<Guid>();
            using (var reader = select.ExecuteReader())
            {
                while (reader.Read())
                {
                    ids.Add(Guid.Parse(reader.GetString(0)));
                }
            }

            if (ids.Count > 0)
            {
                using var delete = connection.CreateCommand();
                delete.Transaction = transaction;
                delete.CommandText =
                    """
                    DELETE FROM clipboard_snapshots
                    WHERE Id IN (
                        SELECT Id FROM clipboard_snapshots
                        WHERE Origin = $origin
                          AND Complete = 1
                          AND Id NOT IN (
                              SELECT Id FROM clipboard_snapshots
                              WHERE Origin = $origin AND Complete = 1
                              ORDER BY CreatedAtUtc DESC, Id DESC
                              LIMIT $keep
                          )
                    )
                    """;
                delete.Parameters.AddWithValue("$origin", ToWire(origin));
                delete.Parameters.AddWithValue("$keep", Math.Max(1, keep));
                delete.ExecuteNonQuery();
                foreach (var id in ids)
                {
                    using var latest = connection.CreateCommand();
                    latest.Transaction = transaction;
                    latest.CommandText =
                        "DELETE FROM clipboard_latest WHERE SnapshotId = $id";
                    latest.Parameters.AddWithValue("$id", id.ToString("D"));
                    latest.ExecuteNonQuery();

                    using var events = connection.CreateCommand();
                    events.Transaction = transaction;
                    events.CommandText =
                        "DELETE FROM events WHERE Type = $type AND EntityId = $id";
                    events.Parameters.AddWithValue("$type", EventTypes.Clipboard);
                    events.Parameters.AddWithValue("$id", id.ToString("D"));
                    events.ExecuteNonQuery();
                }
            }

            transaction.Commit();
            return ids;
        }
    }

    public long GetMaxCaptureSequence()
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                "SELECT COALESCE(MAX(CaptureSequence), 0) FROM clipboard_snapshots";
            return (long)(command.ExecuteScalar() ?? 0L);
        }
    }

    public IReadOnlyList<Guid> ListClipboardIds(ClipboardOrigin origin)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                SELECT Id
                FROM clipboard_snapshots
                WHERE Origin = $origin
                ORDER BY CreatedAtUtc ASC
                """;
            command.Parameters.AddWithValue("$origin", ToWire(origin));
            using var reader = command.ExecuteReader();
            var result = new List<Guid>();
            while (reader.Read())
            {
                result.Add(Guid.Parse(reader.GetString(0)));
            }

            return result;
        }
    }

    public void DeleteClipboard(Guid id)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var transaction = connection.BeginTransaction();
            string? origin = null;
            using (var findOrigin = connection.CreateCommand())
            {
                findOrigin.Transaction = transaction;
                findOrigin.CommandText =
                    "SELECT Origin FROM clipboard_snapshots WHERE Id = $id";
                findOrigin.Parameters.AddWithValue("$id", id.ToString("D"));
                origin = findOrigin.ExecuteScalar() as string;
            }

            var wasLatest = false;
            if (origin is not null)
            {
                using var checkLatest = connection.CreateCommand();
                checkLatest.Transaction = transaction;
                checkLatest.CommandText =
                    """
                    SELECT 1 FROM clipboard_latest
                    WHERE Origin = $origin AND SnapshotId = $id
                    """;
                checkLatest.Parameters.AddWithValue("$origin", origin);
                checkLatest.Parameters.AddWithValue("$id", id.ToString("D"));
                wasLatest = checkLatest.ExecuteScalar() is not null;
            }

            using var latest = connection.CreateCommand();
            latest.Transaction = transaction;
            latest.CommandText = "DELETE FROM clipboard_latest WHERE SnapshotId = $id";
            latest.Parameters.AddWithValue("$id", id.ToString("D"));
            latest.ExecuteNonQuery();

            using var snapshot = connection.CreateCommand();
            snapshot.Transaction = transaction;
            snapshot.CommandText = "DELETE FROM clipboard_snapshots WHERE Id = $id";
            snapshot.Parameters.AddWithValue("$id", id.ToString("D"));
            snapshot.ExecuteNonQuery();

            using var events = connection.CreateCommand();
            events.Transaction = transaction;
            events.CommandText =
                """
                DELETE FROM events
                WHERE Type = $type AND EntityId = $id
                """;
            events.Parameters.AddWithValue("$type", EventTypes.Clipboard);
            events.Parameters.AddWithValue("$id", id.ToString("D"));
            events.ExecuteNonQuery();

            if (wasLatest && origin is not null)
            {
                using var next = connection.CreateCommand();
                next.Transaction = transaction;
                next.CommandText =
                    """
                    SELECT Id FROM clipboard_snapshots
                    WHERE Origin = $origin AND Complete = 1
                    ORDER BY CreatedAtUtc DESC, CaptureSequence DESC, Id DESC
                    LIMIT 1
                    """;
                next.Parameters.AddWithValue("$origin", origin);
                var nextId = next.ExecuteScalar() as string;
                using var restore = connection.CreateCommand();
                restore.Transaction = transaction;
                if (nextId is not null)
                {
                    restore.CommandText =
                        """
                        INSERT INTO clipboard_latest (Origin, SnapshotId)
                        VALUES ($origin, $id)
                        ON CONFLICT(Origin) DO UPDATE SET SnapshotId = excluded.SnapshotId
                        """;
                    restore.Parameters.AddWithValue("$origin", origin);
                    restore.Parameters.AddWithValue("$id", nextId);
                }
                else
                {
                    restore.CommandText =
                        "DELETE FROM clipboard_latest WHERE Origin = $origin";
                    restore.Parameters.AddWithValue("$origin", origin);
                }

                restore.ExecuteNonQuery();
            }

            transaction.Commit();
        }
    }

    public long AddEvent(
        string type,
        Guid entityId,
        DateTimeOffset createdAtUtc)
    {
        lock (_gate)
        {
            using var connection = Open();
            return InsertEvent(
                connection,
                null,
                type,
                entityId,
                createdAtUtc);
        }
    }

    public IReadOnlyList<FerryEvent> GetEventsAfter(
        long cursor,
        int limit = 200)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                SELECT Id, Type, EntityId, CreatedAtUtc
                FROM events
                WHERE Id > $cursor
                ORDER BY Id ASC
                LIMIT $limit
                """;
            command.Parameters.AddWithValue("$cursor", cursor);
            command.Parameters.AddWithValue("$limit", Math.Clamp(limit, 1, 1000));
            using var reader = command.ExecuteReader();
            var result = new List<FerryEvent>();
            while (reader.Read())
            {
                result.Add(new FerryEvent(
                    reader.GetInt64(0),
                    reader.GetString(1),
                    Guid.Parse(reader.GetString(2)),
                    ParseDate(reader.GetString(3))));
            }

            return result;
        }
    }

    public void CreateTransfer(TransferEntity transfer)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                INSERT INTO file_transfers
                    (Id, Direction, State, Name, MediaType, Length,
                     LastModifiedUtc, Sha256, ChunkSize, ChunkHashesJson,
                     CompletedChunksJson, CreatedAtUtc, SourcePath,
                     DestinationPath, Error, SourceKind)
                VALUES
                    ($id, $direction, $state, $name, $mediaType, $length,
                     $lastModifiedUtc, $sha256, $chunkSize, $chunkHashes,
                     $completedChunks, $createdAtUtc, $sourcePath,
                     $destinationPath, $error, $sourceKind)
                """;
            AddTransferParameters(command, transfer);
            command.ExecuteNonQuery();
        }
    }

    public TransferEntity? GetTransfer(Guid id)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                SELECT Id, Direction, State, Name, MediaType, Length,
                       LastModifiedUtc, Sha256, ChunkSize, ChunkHashesJson,
                       CompletedChunksJson, CreatedAtUtc, SourcePath,
                       DestinationPath, Error, SourceKind
                FROM file_transfers
                WHERE Id = $id
                """;
            command.Parameters.AddWithValue("$id", id.ToString("D"));
            using var reader = command.ExecuteReader();
            return reader.Read() ? ReadTransfer(reader) : null;
        }
    }

    public IReadOnlyList<TransferEntity> ListTransfers()
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                SELECT Id, Direction, State, Name, MediaType, Length,
                       LastModifiedUtc, Sha256, ChunkSize, ChunkHashesJson,
                       CompletedChunksJson, CreatedAtUtc, SourcePath,
                       DestinationPath, Error, SourceKind
                FROM file_transfers
                ORDER BY CreatedAtUtc DESC
                """;
            using var reader = command.ExecuteReader();
            var result = new List<TransferEntity>();
            while (reader.Read())
            {
                result.Add(ReadTransfer(reader));
            }

            return result;
        }
    }

    public void UpdateTransfer(TransferEntity transfer)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                UPDATE file_transfers
                SET Direction = $direction,
                    State = $state,
                    Name = $name,
                    MediaType = $mediaType,
                    Length = $length,
                    LastModifiedUtc = $lastModifiedUtc,
                    Sha256 = $sha256,
                    ChunkSize = $chunkSize,
                    ChunkHashesJson = $chunkHashes,
                    CompletedChunksJson = $completedChunks,
                    CreatedAtUtc = $createdAtUtc,
                    SourcePath = $sourcePath,
                    DestinationPath = $destinationPath,
                    Error = $error,
                    SourceKind = $sourceKind
                WHERE Id = $id
                """;
            AddTransferParameters(command, transfer);
            command.ExecuteNonQuery();
        }
    }

    public void DeleteTransfer(Guid id)
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText = "DELETE FROM file_transfers WHERE Id = $id";
            command.Parameters.AddWithValue("$id", id.ToString("D"));
            command.ExecuteNonQuery();
        }
    }

    public void Dispose()
    {
        _keepAlive.Dispose();
        SqliteConnection.ClearAllPools();
    }

    private void Initialize()
    {
        lock (_gate)
        {
            using var connection = Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                PRAGMA journal_mode = WAL;
                PRAGMA synchronous = NORMAL;
                CREATE TABLE IF NOT EXISTS settings (
                    Key TEXT PRIMARY KEY,
                    Value TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS paired_device (
                    Singleton INTEGER PRIMARY KEY CHECK (Singleton = 1),
                    DeviceId TEXT NOT NULL,
                    DeviceName TEXT NOT NULL,
                    TokenHash TEXT NOT NULL,
                    PairedAtUtc TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS clipboard_snapshots (
                    Id TEXT PRIMARY KEY,
                    Origin TEXT NOT NULL,
                    CreatedAtUtc TEXT NOT NULL,
                    Complete INTEGER NOT NULL,
                    SourceFileName TEXT NULL,
                    RepresentationsJson TEXT NOT NULL,
                    CaptureSequence INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS clipboard_latest (
                    Origin TEXT PRIMARY KEY,
                    SnapshotId TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS events (
                    Id INTEGER PRIMARY KEY AUTOINCREMENT,
                    Type TEXT NOT NULL,
                    EntityId TEXT NOT NULL,
                    CreatedAtUtc TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS file_transfers (
                    Id TEXT PRIMARY KEY,
                    Direction TEXT NOT NULL,
                    State TEXT NOT NULL,
                    Name TEXT NOT NULL,
                    MediaType TEXT NOT NULL,
                    Length INTEGER NOT NULL,
                    LastModifiedUtc TEXT NOT NULL,
                    Sha256 TEXT NOT NULL,
                    ChunkSize INTEGER NOT NULL,
                    ChunkHashesJson TEXT NOT NULL,
                    CompletedChunksJson TEXT NOT NULL,
                    CreatedAtUtc TEXT NOT NULL,
                    SourcePath TEXT NULL,
                    DestinationPath TEXT NULL,
                    Error TEXT NULL,
                    SourceKind TEXT NOT NULL DEFAULT 'clipboard'
                );
                """;
            command.ExecuteNonQuery();
            EnsureClipboardSequenceColumn(connection);
            EnsureTransferSourceColumn(connection);
        }
    }

    private SqliteConnection Open()
    {
        var connection = new SqliteConnection(_connectionString);
        connection.Open();
        return connection;
    }

    private static long InsertEvent(
        SqliteConnection connection,
        SqliteTransaction? transaction,
        string type,
        Guid entityId,
        DateTimeOffset createdAtUtc)
    {
        using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText =
            """
            INSERT INTO events (Type, EntityId, CreatedAtUtc)
            VALUES ($type, $entityId, $createdAtUtc);
            SELECT last_insert_rowid();
            """;
        command.Parameters.AddWithValue("$type", type);
        command.Parameters.AddWithValue("$entityId", entityId.ToString("D"));
        command.Parameters.AddWithValue(
            "$createdAtUtc",
            FormatDate(createdAtUtc));
        return (long)(command.ExecuteScalar() ?? 0L);
    }

    private static ClipboardEntity ReadClipboard(SqliteDataReader reader)
    {
        return new ClipboardEntity(
            Guid.Parse(reader.GetString(0)),
            ParseOrigin(reader.GetString(1)),
            ParseDate(reader.GetString(2)),
            reader.GetInt64(3) != 0,
            reader.IsDBNull(4) ? null : reader.GetString(4),
            JsonSerializer.Deserialize<List<ClipboardRepresentation>>(
                reader.GetString(5),
                JsonOptions) ?? [],
            reader.GetInt64(6));
    }

    private static void EnsureClipboardSequenceColumn(
        SqliteConnection connection)
    {
        using var check = connection.CreateCommand();
        check.CommandText = "PRAGMA table_info(clipboard_snapshots)";
        using var reader = check.ExecuteReader();
        var exists = false;
        while (reader.Read())
        {
            if (string.Equals(
                reader.GetString(1),
                "CaptureSequence",
                StringComparison.OrdinalIgnoreCase))
            {
                exists = true;
                break;
            }
        }

        reader.Close();
        if (exists)
        {
            return;
        }

        using var alter = connection.CreateCommand();
        alter.CommandText =
            "ALTER TABLE clipboard_snapshots ADD COLUMN CaptureSequence INTEGER NOT NULL DEFAULT 0";
        alter.ExecuteNonQuery();
    }

    private static void EnsureTransferSourceColumn(
        SqliteConnection connection)
    {
        using var check = connection.CreateCommand();
        check.CommandText = "PRAGMA table_info(file_transfers)";
        using var reader = check.ExecuteReader();
        var exists = false;
        while (reader.Read())
        {
            if (string.Equals(
                reader.GetString(1),
                "SourceKind",
                StringComparison.OrdinalIgnoreCase))
            {
                exists = true;
                break;
            }
        }

        reader.Close();
        if (exists)
        {
            return;
        }

        using var alter = connection.CreateCommand();
        alter.CommandText =
            "ALTER TABLE file_transfers ADD COLUMN SourceKind TEXT NOT NULL DEFAULT 'clipboard'";
        alter.ExecuteNonQuery();
    }

    private static TransferEntity ReadTransfer(SqliteDataReader reader)
    {
        return new TransferEntity(
            Guid.Parse(reader.GetString(0)),
            ParseDirection(reader.GetString(1)),
            ParseState(reader.GetString(2)),
            reader.GetString(3),
            reader.GetString(4),
            reader.GetInt64(5),
            ParseDate(reader.GetString(6)),
            reader.GetString(7),
            reader.GetInt32(8),
            JsonSerializer.Deserialize<List<string>>(
                reader.GetString(9),
                JsonOptions) ?? [],
            JsonSerializer.Deserialize<List<int>>(
                reader.GetString(10),
                JsonOptions) ?? [],
            ParseDate(reader.GetString(11)),
            reader.IsDBNull(12) ? null : reader.GetString(12),
            reader.IsDBNull(13) ? null : reader.GetString(13),
            reader.IsDBNull(14) ? null : reader.GetString(14),
            ParseSourceKind(reader.IsDBNull(15) ? null : reader.GetString(15)));
    }

    private static void AddTransferParameters(
        SqliteCommand command,
        TransferEntity transfer)
    {
        command.Parameters.AddWithValue("$id", transfer.Id.ToString("D"));
        command.Parameters.AddWithValue("$direction", ToWire(transfer.Direction));
        command.Parameters.AddWithValue("$state", ToWire(transfer.State));
        command.Parameters.AddWithValue("$name", transfer.Name);
        command.Parameters.AddWithValue("$mediaType", transfer.MediaType);
        command.Parameters.AddWithValue("$length", transfer.Length);
        command.Parameters.AddWithValue(
            "$lastModifiedUtc",
            FormatDate(transfer.LastModifiedUtc));
        command.Parameters.AddWithValue("$sha256", transfer.Sha256);
        command.Parameters.AddWithValue("$chunkSize", transfer.ChunkSize);
        command.Parameters.AddWithValue(
            "$chunkHashes",
            JsonSerializer.Serialize(transfer.ChunkHashes, JsonOptions));
        command.Parameters.AddWithValue(
            "$completedChunks",
            JsonSerializer.Serialize(transfer.CompletedChunks, JsonOptions));
        command.Parameters.AddWithValue(
            "$createdAtUtc",
            FormatDate(transfer.CreatedAtUtc));
        command.Parameters.AddWithValue(
            "$sourcePath",
            (object?)transfer.SourcePath ?? DBNull.Value);
        command.Parameters.AddWithValue(
            "$destinationPath",
            (object?)transfer.DestinationPath ?? DBNull.Value);
        command.Parameters.AddWithValue(
            "$error",
            (object?)transfer.Error ?? DBNull.Value);
        command.Parameters.AddWithValue(
            "$sourceKind",
            ToWire(transfer.SourceKind));
    }

    private static JsonSerializerOptions CreateJsonOptions()
    {
        var options = new JsonSerializerOptions(JsonSerializerDefaults.Web);
        options.Converters.Add(
            new JsonStringEnumConverter(JsonNamingPolicy.CamelCase));
        return options;
    }

    private static string FormatDate(DateTimeOffset value)
    {
        return value.ToUniversalTime().ToString("O", CultureInfo.InvariantCulture);
    }

    private static DateTimeOffset ParseDate(string value)
    {
        return DateTimeOffset.Parse(
            value,
            CultureInfo.InvariantCulture,
            DateTimeStyles.RoundtripKind).ToUniversalTime();
    }

    private static string ToWire(ClipboardOrigin origin)
    {
        return origin == ClipboardOrigin.Windows ? "windows" : "iphone";
    }

    private static ClipboardOrigin ParseOrigin(string value)
    {
        return string.Equals(value, "windows", StringComparison.OrdinalIgnoreCase)
            ? ClipboardOrigin.Windows
            : ClipboardOrigin.Iphone;
    }

    private static string ToWire(TransferDirection direction)
    {
        return direction == TransferDirection.ToWindows
            ? "toWindows"
            : "toIphone";
    }

    private static TransferDirection ParseDirection(string value)
    {
        return string.Equals(value, "toWindows", StringComparison.OrdinalIgnoreCase)
            ? TransferDirection.ToWindows
            : TransferDirection.ToIphone;
    }

    private static string ToWire(TransferState state)
    {
        return state.ToString().ToLowerInvariant();
    }

    private static TransferState ParseState(string value)
    {
        return Enum.TryParse<TransferState>(
            value,
            ignoreCase: true,
            out var state)
            ? state
            : TransferState.Failed;
    }

    private static string ToWire(TransferSourceKind sourceKind)
    {
        return sourceKind switch
        {
            TransferSourceKind.Selected => "selected",
            TransferSourceKind.Remote => "remote",
            _ => "clipboard"
        };
    }

    private static TransferSourceKind ParseSourceKind(string? value)
    {
        if (string.Equals(
            value,
            "selected",
            StringComparison.OrdinalIgnoreCase))
        {
            return TransferSourceKind.Selected;
        }

        if (string.Equals(
            value,
            "remote",
            StringComparison.OrdinalIgnoreCase))
        {
            return TransferSourceKind.Remote;
        }

        return TransferSourceKind.Clipboard;
    }
}
