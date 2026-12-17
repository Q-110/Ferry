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
}
