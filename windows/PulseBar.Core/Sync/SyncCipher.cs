using System.Buffers.Binary;
using System.IO.Compression;
using System.Security.Cryptography;

namespace PulseBar;

public sealed class SyncException(Msg message) : MsgException(message)
{
    /// 开头不是 `PBS1`，或帧的长度、压缩内容不对。
    public static SyncException Malformed => new(Msg.Of("error.sync.malformed"));
    /// 解不开：多半是同步码不同。
    public static SyncException Undecryptable => new(Msg.Of("error.sync.undecryptable"));
    public static SyncException Closed => new(Msg.Of("error.sync.closed"));
    public static SyncException Timeout => new(Msg.Of("error.sync.timeout"));
    public static SyncException Removed => new(Msg.Of("error.sync.removed"));
    /// 内容不符合协议，附上是哪一项。
    public static SyncException Invalid(string what) => new(Msg.Of("error.sync.invalid", ("what", what)));
}

/// 一条连接的加解密，见协议第三节。两个方向各有密钥和计数器，顺序错了就解不开。
public sealed class SyncCipher : IDisposable
{
    public const int GreetingLength = 36, MaxFrame = 16 << 20, MaxPlain = 64 << 20;
    const int TagLength = 16;
    static ReadOnlySpan<byte> Magic => "PBS1"u8;
    readonly AesGcm send, receive;
    ulong sent, received;

    public static byte[] Greeting() => [.. Magic, .. RandomNumberGenerator.GetBytes(32)];

    /// `mine`、`theirs` 是握手时两边发出的 36 个字节。
    public SyncCipher(SyncGroup group, byte[] mine, byte[] theirs, bool client)
    {
        if (theirs.Length != GreetingLength || !theirs.AsSpan(0, 4).SequenceEqual(Magic)) throw SyncException.Malformed;
        byte[] salt = client ? [.. mine[4..], .. theirs[4..]] : [.. theirs[4..], .. mine[4..]];
        var keys = HKDF.DeriveKey(HashAlgorithmName.SHA256, group.Key, 64, salt, "pulsebar-session-v1"u8.ToArray());
        AesGcm up = new(keys.AsSpan(0, 32), TagLength), down = new(keys.AsSpan(32), TagLength);
        (send, receive) = client ? (up, down) : (down, up);
    }

    public void Dispose() { send.Dispose(); receive.Dispose(); }

    /// 压缩、加密成一帧，含开头 4 个字节的长度。
    public byte[] Seal(byte[] plain)
    {
        using var packed = new MemoryStream();
        using (var deflate = new DeflateStream(packed, CompressionLevel.Optimal, leaveOpen: true)) deflate.Write(plain);
        var length = (int)packed.Length;
        if (length + TagLength > MaxFrame || plain.Length > MaxPlain) throw SyncException.Malformed;
        var frame = new byte[4 + length + TagLength];
        BinaryPrimitives.WriteInt32BigEndian(frame, length + TagLength);
        send.Encrypt(Nonce(sent++), packed.GetBuffer().AsSpan(0, length), frame.AsSpan(4, length), frame.AsSpan(4 + length), frame.AsSpan(0, 4));
        return frame;
    }

    /// 帧开头的长度，不含这 4 个字节自己。
    public static int BodyLength(ReadOnlySpan<byte> length) => BinaryPrimitives.ReadUInt32BigEndian(length) is >= TagLength and <= MaxFrame and var count ? (int)count : throw SyncException.Malformed;

    /// `frame` 含开头的长度。
    public byte[] Open(ReadOnlySpan<byte> frame)
    {
        var packed = new byte[frame.Length - 4 - TagLength];
        try { receive.Decrypt(Nonce(received), frame[4..^TagLength], frame[^TagLength..], packed, frame[..4]); }
        catch (AuthenticationTagMismatchException) { throw SyncException.Undecryptable; }
        received++;
        return Inflate(packed);
    }

    /// 边解压边检查大小，免得很小的一帧撑满内存。
    static byte[] Inflate(byte[] packed)
    {
        using var deflate = new DeflateStream(new MemoryStream(packed), CompressionMode.Decompress);
        using var plain = new MemoryStream();
        var buffer = new byte[1 << 16];
        try
        {
            for (int count; (count = deflate.Read(buffer)) > 0;)
            {
                if (plain.Length + count > MaxPlain) throw SyncException.Malformed;
                plain.Write(buffer, 0, count);
            }
        }
        catch (InvalidDataException) { throw SyncException.Malformed; }
        return plain.ToArray();
    }

    static byte[] Nonce(ulong counter)
    {
        var nonce = new byte[12];
        BinaryPrimitives.WriteUInt64BigEndian(nonce.AsSpan(4), counter);
        return nonce;
    }
}
