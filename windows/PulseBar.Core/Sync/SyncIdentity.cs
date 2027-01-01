using System.Globalization;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32;

namespace PulseBar;

/// 设备、账号、来源的标识，见 docs/sync-protocol.md 第一节。Mac 版要算出相同的结果。
public static class SyncId
{
    public static string Hash(params string[] lines) => Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(string.Join('\n', lines))));
    public static string Device(string hardware, string user) => Hash("pulsebar-device-v1", hardware.ToLowerInvariant(), user)[..32];
    public static string Account(string provider, string site, string account) => Hash("pulsebar-account-v1", provider, site, account);
    /// 匿名机器号：导出和命令行只认这个，不泄露设备 ID 和设备名。前缀按系统：mac、windows，其余一律 device。
    public static string Machine(string os, string device) => (os switch { "macos" => "mac", "windows" => "windows", _ => "device" })
        + "-" + Hash("pulsebar-machine-v1", device)[..6];
    /// 内置来源用固定的名字，其余哈希：本机的来源 ID 不外传，WSL 的里面有用户名。
    public static string Source(string device, string local) => local is "claude" or "codex" or "agy" or "copilot" or "kimi" or "opencode" ? local : Hash("pulsebar-source-v1", device, local)[..16];

    /// 这台电脑上当前用户的设备 ID。
    public static string ThisDevice()
    {
        if (!OperatingSystem.IsWindows()) throw new PlatformNotSupportedException();
        // 32 位和 64 位程序看到的注册表不同，写明用 64 位的。
        using var root = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64);
        using var key = root.OpenSubKey(@"SOFTWARE\Microsoft\Cryptography")!;
        using var user = WindowsIdentity.GetCurrent();
        return Device((string)key.GetValue("MachineGuid")!, user.User!.Value);
    }
}

/// 几台机器共用的同步码，同时是加密密钥的来源。`Text` 是归一后的 16 个字符。
public sealed record SyncCode
{
    const int Length = 16;
    const string Alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    public string Text { get; }
    SyncCode(string text) => Text = text;

    public static SyncCode Generate() => new(RandomNumberGenerator.GetString(Alphabet, Length));

    /// 接受小写、空格、横线，以及容易看错的 O、I、L。不是一个完整的码时为空。
    public static SyncCode? Parse(string input)
    {
        var text = string.Concat(input.ToUpperInvariant().Where(c => !char.IsWhiteSpace(c) && c != '-').Select(c => c switch { 'O' => '0', 'I' or 'L' => '1', _ => c }));
        return text.Length == Length && text.All(Alphabet.Contains) ? new(text) : null;
    }

    /// 每 4 个一组，中间加横线。
    public string Display => string.Join('-', Text.Chunk(4).Select(c => new string(c)));
}

/// 由同步码算出的组密钥。`Tag` 是广播里的组标签，只用来认出同组的机器，不能反推出同步码。
public sealed class SyncGroup
{
    public byte[] Key { get; }
    public string Tag { get; }

    public SyncGroup(SyncCode code)
    {
        Key = HKDF.DeriveKey(HashAlgorithmName.SHA256, Encoding.UTF8.GetBytes(code.Text), 32, "pulsebar-sync-v1"u8.ToArray(), "group"u8.ToArray());
        Tag = SyncId.Hash("pulsebar-group-v1", Convert.ToHexStringLower(Key))[..16];
    }
}
