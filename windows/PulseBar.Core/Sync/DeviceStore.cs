using Microsoft.Data.Sqlite;

namespace PulseBar;

/// `devices.sqlite`：和别的机器往来的记录，表结构和 macOS 版相同。目前只有已移除名单。
public sealed class DeviceStore : IDisposable
{
    readonly SqliteConnection db;

    public DeviceStore(string path)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        db = Sql.Open(path);
        db.Run("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS removed_devices (id TEXT PRIMARY KEY, name TEXT NOT NULL, address TEXT) WITHOUT ROWID;
            """);
    }

    public void Dispose() => db.Dispose();

    public bool IsRemoved(string device) => db.Rows("SELECT 1 FROM removed_devices WHERE id=?1", _ => 0, device).Count > 0;
    public void Remove(string device, string name) => db.Run("INSERT OR REPLACE INTO removed_devices VALUES (?1,?2,NULL)", device, name);
    /// 退出同步：已移除名单也不留。
    public void Clear() => db.Run("DELETE FROM removed_devices");
}
