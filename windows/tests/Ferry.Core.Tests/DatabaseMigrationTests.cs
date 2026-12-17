using Ferry.Core.Protocol;
using Ferry.Core.Storage;
using Microsoft.Data.Sqlite;

namespace Ferry.Core.Tests;

public sealed class DatabaseMigrationTests
{
    [Fact]
    public void ExistingClipboardTable_GainsCaptureSequenceColumn()
    {
        using var directory = new TemporaryDirectory();
        var path = Path.Combine(directory.Path, "old.db");
        var id = Guid.NewGuid();
        using (var connection = new SqliteConnection(
            $"Data Source={path}"))
        {
            connection.Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                CREATE TABLE clipboard_snapshots (
                    Id TEXT PRIMARY KEY,
                    Origin TEXT NOT NULL,
                    CreatedAtUtc TEXT NOT NULL,
                    Complete INTEGER NOT NULL,
                    SourceFileName TEXT NULL,
                    RepresentationsJson TEXT NOT NULL
                );
                INSERT INTO clipboard_snapshots
                    (Id, Origin, CreatedAtUtc, Complete, SourceFileName,
                     RepresentationsJson)
                VALUES
                    ($id, 'windows', '2026-12-17T08:00:00.0000000+00:00',
                     0, NULL,
                     '[{"assetId":"text-plain","mediaType":"text/plain","length":1,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]')
                """;
            command.Parameters.AddWithValue("$id", id.ToString("D"));
            command.ExecuteNonQuery();
        }

        using var database = new FerryDatabase(path);
        var migrated = database.GetClipboard(id);

        Assert.NotNull(migrated);
        Assert.Equal(0, migrated.CaptureSequence);
        Assert.Equal(ClipboardOrigin.Windows, migrated.Origin);
    }

    [Fact]
    public void ExistingTransferTable_GainsClipboardSourceColumn()
    {
        using var directory = new TemporaryDirectory();
        var path = Path.Combine(directory.Path, "old-transfers.db");
        var id = Guid.NewGuid();
        using (var connection = new SqliteConnection(
            $"Data Source={path}"))
        {
            connection.Open();
            using var command = connection.CreateCommand();
            command.CommandText =
                """
                CREATE TABLE file_transfers (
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
                    Error TEXT NULL
                );
                INSERT INTO file_transfers
                    (Id, Direction, State, Name, MediaType, Length,
                     LastModifiedUtc, Sha256, ChunkSize, ChunkHashesJson,
                     CompletedChunksJson, CreatedAtUtc, SourcePath,
                     DestinationPath, Error)
                VALUES
                    ($id, 'toIphone', 'ready', 'old.png', 'image/png', 3,
                     '2026-12-17T08:00:00.0000000+00:00',
                     'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
                     33554432, '["bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"]',
                     '[]', '2026-12-17T08:00:00.0000000+00:00',
                     'C:\old.png', NULL, NULL)
                """;
            command.Parameters.AddWithValue("$id", id.ToString("D"));
            command.ExecuteNonQuery();
        }

        using var database = new FerryDatabase(path);
        var migrated = database.GetTransfer(id);

        Assert.NotNull(migrated);
        Assert.Equal(TransferSourceKind.Clipboard, migrated.SourceKind);
        Assert.Equal("old.png", migrated.Name);
    }
}
