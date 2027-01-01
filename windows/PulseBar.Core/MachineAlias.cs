using System.Globalization;
using System.Text;

namespace PulseBar;

/// 机器脚本别名：status.json 和命令行里代替匿名机器号显示的名字。只在本机设置里存，不进同步协议。
/// 这个文件被 quota 命令单独编译，不依赖别的文件。
public static class MachineAlias
{
    /// 写入侧的规范化：控制（Cc）、格式（Cf）和换行字符换成空格，去首尾空白，最多 32 个标量；全空等于清除。
    public static string? Normalize(string? input)
    {
        if (string.IsNullOrEmpty(input)) return null;
        StringBuilder text = new();
        foreach (var r in input.EnumerateRunes()) text.Append(Bad(r) ? ' ' : r.ToString());
        var trimmed = string.Concat(text.ToString().Trim().EnumerateRunes().Take(32)).Trim();
        return trimmed.Length == 0 ? null : trimmed;
    }

    /// 读取侧的校验：1 到 32 个标量，不含写入时换掉的那些字符。
    public static bool Valid(string alias)
    {
        var count = 0;
        foreach (var r in alias.EnumerateRunes())
        {
            if (++count > 32 || Bad(r)) return false;
        }
        return count > 0;
    }

    static bool Bad(Rune r) => Rune.GetUnicodeCategory(r) is UnicodeCategory.Control or UnicodeCategory.Format ||
        r.Value is '\r' or '\n' or 0x2028 or 0x2029;
}
