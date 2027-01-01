using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;

namespace PulseBar;

/// 仅在本机设置中存放。文件号区分同一路径上的替换文件，修改时间和长度识别原地编辑。
sealed record StatusIdentity(uint Volume, ulong FileId, long Created, long Modified, ulong Length);

static class StatusExport
{
    public static StatusIdentity Write(string path, StatusFile status)
    {
        var directory = Path.GetDirectoryName(path)!;
        Directory.CreateDirectory(directory);
        var temp = Path.Combine(directory, Path.GetRandomFileName());
        var stream = new FileStream(temp, FileMode.CreateNew, FileAccess.Write);
        try
        {
            using (stream) JsonSerializer.Serialize(stream, status, StatusFile.Format);
            // NTFS 可能在改名时沿用刚删除的同名文件的创建时间。在改名后读原句柄。
            using var file = File.OpenHandle(temp, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            File.Move(temp, path, overwrite: true);
            return Identify(file);
        }
        catch { File.Delete(temp); throw; }
    }

    /// 重试期间路径上的文件可能已被替换。按句柄检查和删除同一个文件，不能查完再按名称删除。
    public static bool Remove(string path, StatusIdentity? owner)
    {
        try
        {
            var attributes = File.GetAttributes(path);
            if (owner == null || (attributes & (FileAttributes.ReparsePoint | FileAttributes.Directory)) != 0) return false;
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException) { return true; }
        const uint delete = 0x10000, readAttributes = 0x80, openExisting = 3, openReparsePoint = 0x00200000;
        using var file = CreateFile(path, readAttributes | delete, FileShare.Read, IntPtr.Zero, openExisting, openReparsePoint, IntPtr.Zero);
        if (file.IsInvalid)
        {
            var code = Marshal.GetLastWin32Error();
            if (code is 2 or 3) return true;
            throw new Win32Exception(code);
        }
        if (owner != Identify(file)) return false;
        const int fileDispositionInfo = 4;
        int remove = 1;
        if (!SetFileInformationByHandle(file, fileDispositionInfo, ref remove, sizeof(int))) throw new Win32Exception();
        return true;
    }

    static StatusIdentity Identify(SafeFileHandle file)
    {
        if (!GetFileInformationByHandle(file, out var info)) throw new Win32Exception();
        if ((info.Attributes & FileAttributes.ReparsePoint) != 0) throw new IOException();
        static ulong Pair(uint hi, uint lo) => ((ulong)hi << 32) | lo;
        return new(info.Volume, Pair(info.IndexHigh, info.IndexLow), info.Created, info.Modified, Pair(info.SizeHigh, info.SizeLow));
    }

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct FileInfo
    {
        public FileAttributes Attributes;
        public long Created, Accessed, Modified;
        public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFile(string path, uint access, FileShare sharing, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfo info);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFileInformationByHandle(SafeFileHandle file, int kind, ref int value, int size);
}
