using Microsoft.Data.Sqlite;

namespace PulseBar;

static class Sql
{
    static Sql() => SQLitePCL.Batteries_V2.Init();

    /// `path` 可以是 file: 开头的 URI。
    public static SqliteConnection Open(string path, bool readOnly = false)
    {
        var db = new SqliteConnection(new SqliteConnectionStringBuilder { DataSource = path, Pooling = false, Mode = readOnly ? SqliteOpenMode.ReadOnly : SqliteOpenMode.ReadWriteCreate, DefaultTimeout = 5 }.ToString());
        try { db.Open(); } catch { db.Dispose(); throw; }
        return db;
    }

    /// 在一个读事务里读别的程序的 WAL 模式的库，不影响它写入，也不在它的目录里留下任何文件。
    public static T ReadForeign<T>(string path, Func<SqliteConnection, T> body)
    {
        var wal = File.Exists(path + "-wal");
        // 只有 -wal 时，普通只读会在那个目录里新建 -shm；WSL 里正在用的库隔着网络共享打不开，会等到超时。
        if (wal && (!File.Exists(path + "-shm") || Wsl.DistroOf(path) is not null)) throw new MsgException(Msg.Of("error.usage.walWithoutShm"));
        static string Escape(string part) => part.Length == 2 && part[1] == ':' ? part : Uri.EscapeDataString(part);
        var before = FileSignature.Of(path);
        var uri = "file:" + (path.StartsWith(@"\\") ? "//" : "/") + string.Join('/', path.Replace('\\', '/').Split('/').Select(Escape)) + (wal ? "" : "?immutable=1");
        T result;
        using (var db = Open(uri, readOnly: true))
        using (db.BeginTransaction(deferred: true)) result = body(db);
        // immutable 不加锁，读完要确认期间没有人写过。
        if (!wal && (File.Exists(path + "-wal") || FileSignature.Of(path) != before)) throw new MsgException(Msg.Of("error.usage.changedWhileReading"));
        return result;
    }

    public static SqliteCommand Command(SqliteConnection db, string sql, params object?[] args)
    {
        var c = db.CreateCommand();
        c.CommandText = sql;
        for (var i = 0; i < args.Length; i++) c.Parameters.AddWithValue($"?{i + 1}", args[i] ?? DBNull.Value);
        return c;
    }

    public static void Run(this SqliteConnection db, string sql, params object?[] args) { using var c = Command(db, sql, args); c.ExecuteNonQuery(); }

    public static List<T> Rows<T>(this SqliteConnection db, string sql, Func<SqliteDataReader, T> read, params object?[] args)
    {
        using var c = Command(db, sql, args);
        using var r = c.ExecuteReader();
        List<T> rows = [];
        while (r.Read()) rows.Add(read(r));
        return rows;
    }

    /// 旧库补上后来加的列，已有的行为空。返回这次有没有补。
    public static bool AddColumns(this SqliteConnection db, string table, params string[] columns)
    {
        List<string> Missing() => [.. columns.ExceptBy(db.Rows($"SELECT name FROM pragma_table_info('{table}')", r => r.GetString(0)), c => c.Split(' ')[0])];
        if (Missing().Count == 0) return false;
        using var tx = db.BeginTransaction(); // 别的连接可能同时在补，拿到写锁以后再看一次
        var missing = Missing();
        foreach (var column in missing) db.Run($"ALTER TABLE {table} ADD COLUMN {column}");
        tx.Commit();
        return missing.Count > 0;
    }

    public static string? Text(this SqliteDataReader r, int i) => r.IsDBNull(i) ? null : r.GetString(i);
    public static double? Real(this SqliteDataReader r, int i) => r.IsDBNull(i) ? null : r.GetDouble(i);
    public static long? Whole(this SqliteDataReader r, int i) => r.IsDBNull(i) ? null : r.GetInt64(i);
    /// UTC 毫秒。
    public static DateTimeOffset? Time(this SqliteDataReader r, int i) => r.IsDBNull(i) ? null : DateTimeOffset.FromUnixTimeMilliseconds(r.GetInt64(i));
    /// UTC 秒，小数到毫秒。
    public static DateTimeOffset? Seconds(this SqliteDataReader r, int i) => r.IsDBNull(i) ? null : DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(r.GetDouble(i) * 1000));
    public static double? Seconds(this DateTimeOffset? d) => d?.Ms() / 1000.0;
    public static double Seconds(this DateTimeOffset d) => d.Ms() / 1000.0;
    public static long? Ms(this DateTimeOffset? d) => d?.Ms();
    /// 四舍五入到毫秒，和 macOS 版相同。
    public static long Ms(this DateTimeOffset d) => (long)Math.Round((d - DateTimeOffset.UnixEpoch).Ticks / (double)TimeSpan.TicksPerMillisecond, MidpointRounding.AwayFromZero);
    /// 去掉存不下的部分，和读回来的值才能直接比较。
    public static DateTimeOffset Stored(this DateTimeOffset d) => DateTimeOffset.FromUnixTimeMilliseconds(d.Ms());
}
