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

    public static string? Text(this SqliteDataReader r, int i) => r.IsDBNull(i) ? null : r.GetString(i);
    public static double? Real(this SqliteDataReader r, int i) => r.IsDBNull(i) ? null : r.GetDouble(i);
    /// UTC 毫秒。
    public static DateTimeOffset? Time(this SqliteDataReader r, int i) => r.IsDBNull(i) ? null : DateTimeOffset.FromUnixTimeMilliseconds(r.GetInt64(i));
    public static long? Ms(this DateTimeOffset? d) => d?.ToUnixTimeMilliseconds();
    public static long Ms(this DateTimeOffset d) => d.ToUnixTimeMilliseconds();
    /// 去掉存不下的部分，和读回来的值才能直接比较。
    public static DateTimeOffset Stored(this DateTimeOffset d) => DateTimeOffset.FromUnixTimeMilliseconds(d.Ms());
}
