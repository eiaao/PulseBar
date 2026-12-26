using System.Text;

namespace PulseBar;

/// Antigravity CLI：每个对话一个 SQLite 库，用量在 protobuf 字段里。
/// 只读 `gen_metadata.data` 和 `steps.metadata`，不读对话正文；不在它的目录里留下任何文件。
static class AgyLogReader
{
    public static LogReadResult Read(UsageLog log)
    {
        var wal = File.Exists(log.Path + "-wal");
        var (events, bad) = Sql.ReadForeign(log.Path, db => Events(db, log.Id));
        return new(true, events, new(log.Path, wal ? null : log.Signature, 0, null, null, bad, log.Source.ParserVersion));
    }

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
