using System.Text;

namespace PulseBar;

/// Antigravity CLI：每个对话一个 SQLite 库，用量在 protobuf 字段里。
/// 只读 `gen_metadata.data` 和 `steps.metadata`，不读对话正文；不在它的目录里留下任何文件。
static class AgyLogReader
{
    public static LogReadResult Read(UsageLog log)
    {
        bool wal = File.Exists(log.Path + "-wal"), shm = File.Exists(log.Path + "-shm");
        // 只有 -wal 时，普通只读会在 agy 目录里新建 -shm；WSL 里正在用的库隔着网络共享没法安全读。
        if (wal && (!shm || log.Source.Distro is not null)) throw new IOException(Msg.Of("error.usage.walWithoutShm").Encoded);
        var before = Signature(log.Path);
        var uri = "file:" + (log.Path.StartsWith(@"\\") ? "//" : "/") + string.Join('/', log.Path.Replace('\\', '/').Split('/').Select(Escape)) + (wal ? "" : "?immutable=1");
        List<UsageEvent> events;
        int bad;
        using (var db = Sql.Open(uri, readOnly: true))
        using (db.BeginTransaction(deferred: true)) (events, bad) = Events(db, log.Id);
        // immutable 不加锁，读完要确认期间没有人写过。
        if (!wal && (File.Exists(log.Path + "-wal") || Signature(log.Path) != before)) throw new IOException(Msg.Of("error.usage.changedWhileReading").Encoded);
        // 正在使用的库，主文件的状态不能代表已提交的内容，所以每轮都重读。
        return new(true, events, new(log.Path, wal ? null : before, 0, null, null, bad, UsageSource.ParserVersion));
    }

    static string Escape(string part) => part.Length == 2 && part[1] == ':' ? part : Uri.EscapeDataString(part);
    static FileSignature Signature(string path) => new FileInfo(path) is var f ? new(f.Length, f.LastWriteTimeUtc.Ticks) : null!;

    static (List<UsageEvent>, int) Events(Microsoft.Data.Sqlite.SqliteConnection db, string session)
    {
        Dictionary<long, long> times = [];
        List<(long Step, Proto Usage)> steps = [];
        var bad = 0;
        foreach (var (step, blob) in db.Rows("SELECT idx, metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx", r => (r.GetInt64(0), r.GetFieldValue<byte[]>(1))))
            try
            {
                var meta = new Proto(blob);
                if ((meta.Message(1) ?? meta.Message(8)) is { } time && time.Int(1) is { } seconds) times[step] = seconds * 1000 + (time.Int(2) ?? 0) / 1_000_000;
                if (meta.Message(9) is { } usage) steps.Add((step, usage));
                foreach (var retry in meta.Messages(28)) if (retry.Message(2) is { } again) steps.Add((step, again));
            }
            catch (FormatException) { bad++; }

        Dictionary<string, UsageEvent> events = [];
        List<(long LastStep, string? Model)> generations = [];
        foreach (var blob in db.Rows("SELECT data FROM gen_metadata ORDER BY idx", r => r.GetFieldValue<byte[]>(0)))
            try
            {
                if (new Proto(blob).Message(1) is not { } chat || chat.Message(4) is not { } usage) continue;
                var model = chat.Text(19) ?? chat.Text(21);
                long? last = long.TryParse(chat.Messages(20).FirstOrDefault(m => m.Text(1) == "last_step_index")?.Text(2), out var n) ? n : null;
                if (last is { } l) generations.Add((l, model));
                if (usage.Text(11) is not { } id) continue;
                if (last is not { } step || !times.TryGetValue(step, out var ts)) throw new FormatException();
                events[id] = Event(id, ts, session, model, usage);
            }
            catch (FormatException) { bad++; }

        // 步骤里大多是同一批请求；只补上生成记录里没有的（例如上下文压缩的重试）。
        foreach (var (step, usage) in steps)
        {
            if (usage.Text(11) is not { } id || events.ContainsKey(id)) continue;
            if (!times.TryGetValue(step, out var ts)) { bad++; continue; }
            // 步骤不写模型，沿用在它之前的最近一次生成。
            events[id] = Event(id, ts, session, generations.LastOrDefault(g => g.LastStep <= step).Model, usage);
        }
        return ([.. events.Values.Where(e => e.Tokens > 0)], bad);
    }

    static UsageEvent Event(string id, long ts, string session, string? model, Proto u) =>
        new(id, ts, session, null, model, null, u.Int(2) ?? 0, u.Int(3) ?? 0, u.Int(9), u.Int(5) ?? 0, u.Int(4) ?? 0, 0);

    /// 只够读用量字段的 protobuf 解码。
    sealed class Proto
    {
        readonly Dictionary<int, long> ints = [];
        readonly Dictionary<int, List<byte[]>> bytes = [];

        public Proto(byte[] data)
        {
            var i = 0;
            ulong Varint()
            {
                ulong value = 0;
                for (var shift = 0; i < data.Length && shift < 64; shift += 7)
                {
                    var b = data[i++];
                    value |= (ulong)(b & 0x7F) << shift;
                    if (b < 0x80) return value;
                }
                throw new FormatException("protobuf");
            }
            byte[] Take(ulong count)
            {
                if (count > (ulong)(data.Length - i)) throw new FormatException("protobuf");
                i += (int)count;
                return data[(i - (int)count)..i];
            }
            while (i < data.Length)
            {
                var key = Varint();
                var field = (int)(key >> 3);
                switch (key & 7)
                {
                    case 0: ints[field] = (long)Varint(); break;
                    case 1: Take(8); break;
                    case 2: if (!bytes.TryGetValue(field, out var list)) bytes[field] = list = []; list.Add(Take(Varint())); break;
                    case 5: Take(4); break;
                    default: throw new FormatException("protobuf");
                }
            }
        }

        public long? Int(int field) => ints.TryGetValue(field, out var v) ? v : null;
        public string? Text(int field) => bytes.TryGetValue(field, out var v) ? Encoding.UTF8.GetString(v[0]) : null;
        public Proto? Message(int field) => bytes.TryGetValue(field, out var v) ? new(v[0]) : null;
        public IEnumerable<Proto> Messages(int field) => bytes.TryGetValue(field, out var v) ? v.Select(b => new Proto(b)) : [];
    }
}
