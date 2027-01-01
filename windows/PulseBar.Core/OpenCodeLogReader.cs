using System.Text.Json;
using Microsoft.Data.Sqlite;

namespace PulseBar;

/// OpenCode：所有会话在一个库里，`opencode.db`。新版的消息在 `session_message`，1.x 的在 `message`。
/// 只读用量、模型、时间和目录，不取对话内容。每轮只读上次之后改过的行，结果只增不减：
/// 用户删掉会话、回退几轮之后，行就没有了，花掉的用量还在。格式和依据见 docs/local-usage.md 第十七节。
static class OpenCodeLogReader
{
    /// 读到过的最大 `time_updated`。
    sealed record State(long Updated);

    /// v1.3.16 起 `output` 不含推理（官方提交 280eb16e77）。这是它的发布时间，2026-04-06T03:45:09Z。
    const long reasoningSplitOut = 1_775_447_109_000;

    public static LogReadResult Read(UsageLog log, LogProgress? previous)
    {
        var version = log.Source.ParserVersion;
        var resume = previous?.ParserVersion == version ? previous : null;
        var last = resume?.ResumeState is { } text ? JsonSerializer.Deserialize<State>(text)!.Updated : 0;
        var (updated, bad) = (last, resume?.BadLines ?? 0);
        var events = Sql.ReadForeign(log.Path, db =>
        {
            List<UsageEvent> events = [];
            foreach (var query in Queries(db))
                foreach (var row in db.Rows(query, r => (Updated: r.GetInt64(0), Created: r.GetInt64(1), Session: r.GetString(2), Directory: r.Text(3), Worktree: r.Text(4), Usage: r.Text(5)), last))
                {
                    updated = Math.Max(updated, row.Updated);
                    try { if (Event(row.Usage ?? throw new FormatException("JSON"), row.Created, row.Session, Project(log.Source, row.Directory, row.Worktree)) is { Tokens: > 0 } e) events.Add(e); }
                    // 水位上的那几行每轮都会再读到，只数一次。
                    catch (Exception e) when (e is FormatException or InvalidOperationException) { if (row.Updated > last) bad++; }
                }
            return events;
        });
        return new(false, events, new(log.Path, log.Signature, 0, null, JsonSerializer.Serialize(new State(updated)), bad, version));
    }

    /// 列依次是：修改时间、创建时间、会话、目录、所属项目的目录、用量。JSON 坏了的行，用量为空。
    /// 推理文字有多长在库里算，内容不读出来。1.x 没有记生成的起止时间。
    static IEnumerable<string> Queries(SqliteConnection db)
    {
        var tables = db.Rows("SELECT name FROM sqlite_master WHERE type = 'table'", r => r.GetString(0));
        const string columns = "m.time_updated, m.time_created, m.session_id, s.directory, (SELECT worktree FROM project p WHERE p.id = s.project_id)";
        if (tables.Contains("message"))
            yield return $"""
                SELECT {columns}, CASE WHEN json_valid(m.data) THEN json_object(
                    'tokens', json_extract(m.data, '$.tokens'), 'model', json_extract(m.data, '$.modelID'), 'provider', json_extract(m.data, '$.providerID')) END
                FROM message m LEFT JOIN session s ON s.id = m.session_id
                WHERE m.time_updated >= ?1 AND (NOT json_valid(m.data) OR json_extract(m.data, '$.role') = 'assistant')
                """;
        // 没写完的不读：重试会沿用同一行，里面可能还是上一次的用量，写完时修改时间会再变。
        // Claude Agent 的对话由 Claude Code 完成，已经记在它自己的日志里；压缩上下文不留那边的日志，照算。
        // 从 1.x 升级上来的消息，编号不变，旧表也还在，以旧表为准：升级时丢了判断推理要用的 `total`。
        if (tables.Contains("session_v2"))
            yield return $"""
                SELECT {columns}, CASE WHEN json_valid(m.data) THEN json_object(
                    'tokens', json_extract(m.data, '$.tokens'), 'model', json_extract(m.data, '$.model.id'), 'provider', json_extract(m.data, '$.model.providerID'),
                    'first', json_extract(m.data, '$.time.firstToken'), 'streamed', json_extract(m.data, '$.time.streamed'),
                    'reasoning', (SELECT total(length(json_extract(c.value, '$.text'))) FROM json_each(m.data, '$.content') c WHERE c.type = 'object' AND json_extract(c.value, '$.type') = 'reasoning')) END
                FROM session_message m LEFT JOIN session_v2 s ON s.id = m.session_id
                WHERE m.time_updated >= ?1 AND m.type IN ('assistant', 'compaction') AND (NOT json_valid(m.data) OR m.type = 'compaction' OR (
                    json_extract(m.data, '$.time.completed') IS NOT NULL AND json_extract(m.data, '$.model.providerID') IS NOT 'claude-agent'))
                    {(tables.Contains("message") ? "AND NOT EXISTS (SELECT 1 FROM message o WHERE o.id = m.id)" : "")}
                """;
    }

    /// OpenCode 自己建的工作树都在它的数据目录里，算进所属的项目。WSL 里的库存的是 Linux 路径。
    static string? Project(UsageSource source, string? directory, string? worktree)
    {
        if (directory is null) return null;
        var inside = source.Distro is null ? directory.Replace('/', '\\').StartsWith(source.Root + @"\worktree\", StringComparison.OrdinalIgnoreCase)
            : directory.StartsWith("/" + string.Join('/', source.Root.Split('\\')[4..]) + "/worktree/", StringComparison.Ordinal);
        return inside ? worktree ?? directory : directory;
    }

    /// `input` 不含缓存。`output` 现在不含推理，1.3.16 以前含：有总数的按总数判断，没有的按时间。
    static UsageEvent? Event(string usage, long ts, string session, string? project)
    {
        using var doc = JsonDocument.Parse(usage);
        if (doc.RootElement.Get("tokens") is not { } tokens) return null; // 没有发出去，或者失败了
        // 官方读的时候也把负数当 0：1.x 有过缓存比输入还多的记录。
        static long Count(JsonElement e, string field) => (long)Math.Max(0, e.Number(field));
        var cache = tokens.Get("cache") ?? throw new FormatException("cache");
        long input = Count(tokens, "input"), output = Count(tokens, "output"), reasoning = Count(tokens, "reasoning"), read = Count(cache, "read"), write = Count(cache, "write");
        var included = tokens.Num("total") is { } total ? total < input + output + reasoning + read + write : ts < reasoningSplitOut;
        if (!included) output += reasoning;
        // 推理没有发回来、或者只发了摘要时，它在第一个输出之前就生成完了，却计在输出里，除下来会虚高。
        var visible = reasoning <= (doc.RootElement.Num("reasoning") ?? 0);
        var time = visible && doc.RootElement.Num("streamed") - doc.RootElement.Num("first") is { } ms ? GenerationTime.Checked(ms, output) : null;
        return new(RequestId(ts, input, output, read, write), ts, session, project, doc.RootElement.Str("model"), null, input, output, reasoning, read, write, 0,
            UsageChannel.Of(doc.RootElement.Str("provider")), time);
    }

    /// 分叉会把历史抄到新会话，消息换新编号，时间和用量不变。所以时间和用量都相同就是同一次。
    internal static string RequestId(long time, long input, long output, long cacheRead, long cacheWrite) => FormattableString.Invariant($"{time}:{input}:{output}:{cacheRead}:{cacheWrite}");
}
