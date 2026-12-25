using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace PulseBar;

/// 用户填的 API key，存在 Windows 凭据管理器里，只有当前用户能读。
public static class SecretStore
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Credential
    {
        public int Flags, Type; public string TargetName; public string? Comment; public long LastWritten;
        public int BlobSize; public IntPtr Blob; public int Persist, AttributeCount; public IntPtr Attributes; public string? Alias, UserName;
    }
    [DllImport("advapi32", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CredWriteW(ref Credential credential, int flags);
    [DllImport("advapi32", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CredReadW(string target, int type, int flags, out IntPtr credential);
    [DllImport("advapi32", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool CredDeleteW(string target, int type, int flags);
    [DllImport("advapi32")] static extern void CredFree(IntPtr credential);

    const int Generic = 1, LocalMachine = 2, NotFound = 1168;
    static string Target(string id) => $"{App.Name}/{id}";

    public static void Save(string id, string secret)
    {
        var bytes = Encoding.UTF8.GetBytes(secret);
        var blob = Marshal.AllocHGlobal(bytes.Length);
        try
        {
            Marshal.Copy(bytes, 0, blob, bytes.Length);
            var c = new Credential { Type = Generic, TargetName = Target(id), BlobSize = bytes.Length, Blob = blob, Persist = LocalMachine, UserName = "PulseBar" };
            if (!CredWriteW(ref c, 0)) throw new MsgException(Msg.Of("error.keychain.saveFailed", ("reason", new Win32Exception().Message)));
        }
        finally { Marshal.FreeHGlobal(blob); }
    }

    public static string? Read(string id)
    {
        if (!CredReadW(Target(id), Generic, 0, out var p))
        {
            var error = Marshal.GetLastPInvokeError();
            return error == NotFound ? null : throw new ProviderException(Msg.Of("error.keychain.readFailed", ("reason", new Win32Exception(error).Message)));
        }
        try
        {
            var c = Marshal.PtrToStructure<Credential>(p);
            var bytes = new byte[c.BlobSize];
            if (c.BlobSize > 0) Marshal.Copy(c.Blob, bytes, 0, c.BlobSize);
            return Encoding.UTF8.GetString(bytes);
        }
        finally { CredFree(p); }
    }

    public static void Delete(string id) => CredDeleteW(Target(id), Generic, 0);

    public static void DeleteOrThrow(string id)
    {
        if (!CredDeleteW(Target(id), Generic, 0) && Marshal.GetLastPInvokeError() is not NotFound and var error)
            throw new MsgException(Msg.Of("error.keychain.deleteFailed", ("reason", new Win32Exception(error).Message)));
    }
}

/// Electron safeStorage 在 Windows 上的格式："v10" + 12 字节随机数 + AES-256-GCM 密文 + 16 字节校验。
/// 钥匙在应用的 Local State 里，由系统按当前用户加密。
public static class SafeStorage
{
    [StructLayout(LayoutKind.Sequential)] struct Blob { public int Size; public IntPtr Data; }
    [DllImport("crypt32", SetLastError = true)] static extern bool CryptUnprotectData(ref Blob input, IntPtr description, IntPtr entropy, IntPtr reserved, IntPtr prompt, int flags, out Blob output);
    [DllImport("kernel32")] static extern IntPtr LocalFree(IntPtr p);

    static byte[] Unprotect(byte[] sealedKey)
    {
        var pin = GCHandle.Alloc(sealedKey, GCHandleType.Pinned);
        try
        {
            var input = new Blob { Size = sealedKey.Length, Data = pin.AddrOfPinnedObject() };
            if (!CryptUnprotectData(ref input, 0, 0, 0, 0, 1, out var output)) throw new CryptographicException();
            var key = new byte[output.Size];
            Marshal.Copy(output.Data, key, 0, key.Length);
            LocalFree(output.Data);
            return key;
        }
        finally { pin.Free(); }
    }

    /// `home` 是应用的数据目录，里面有 Local State。
    public static string Decrypt(string base64, string home, string app)
    {
        byte[] data;
        try { data = Convert.FromBase64String(base64); } catch (FormatException) { data = []; }
        if (data.Length < 3 + 12 + 16 || !data.AsSpan(0, 3).SequenceEqual("v10"u8)) throw new ProviderException(Msg.Of("provider.grokbot.unknownTokenFormat", ("app", app)));
        var state = Path.Combine(home, "Local State");
        if (!File.Exists(state)) throw new ProviderException(Msg.Of("provider.grokbot.noKeychainItem", ("item", state)));
        try
        {
            using var doc = JsonDocument.Parse(ProviderInfo.ReadFile(state));
            var wrapped = Convert.FromBase64String((doc.RootElement.Get("os_crypt") ?? throw new FormatException("os_crypt")).Need("encrypted_key"));
            return Open(data, Unprotect(wrapped[5..])); // 前 5 个字节是 "DPAPI"
        }
        catch (Exception e) when (e is CryptographicException or FormatException or JsonException or ArgumentException) { throw new ProviderException(Msg.Of("provider.grokbot.decryptFailed", ("app", app))); }
    }

    public static string Open(byte[] data, byte[] key)
    {
        var plain = new byte[data.Length - 3 - 12 - 16];
        using var aes = new AesGcm(key, 16);
        aes.Decrypt(data.AsSpan(3, 12), data.AsSpan(15, plain.Length), data.AsSpan(15 + plain.Length), plain);
        return Encoding.UTF8.GetString(plain).Trim();
    }
}
