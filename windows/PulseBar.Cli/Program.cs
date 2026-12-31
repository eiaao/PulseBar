using System.Reflection;
using System.Text;
using PulseBar.QuotaCli;

Console.OutputEncoding = new UTF8Encoding(false);
var assembly = Assembly.GetExecutingAssembly();
var version = assembly.GetName().Version!.ToString(3);
var result = QuotaCommand.Run(args, ReadStatus, DateTimeOffset.UtcNow.ToUnixTimeSeconds(), version,
    !Console.IsOutputRedirected && Environment.GetEnvironmentVariable("NO_COLOR") is null);
(result.Code < 2 ? Console.Out : Console.Error).WriteLine(result.Output);
return result.Code;

byte[] ReadStatus()
{
    var appName = assembly.GetCustomAttributes<AssemblyMetadataAttribute>().First(a => a.Key == "AppName").Value!;
    var directory = Environment.GetEnvironmentVariable("PULSEBAR_SUPPORT_DIR")
        ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), appName);
    if (!Path.IsPathFullyQualified(directory) || Path.GetPathRoot(directory)!.StartsWith(@"\\"))
        throw new IOException();
    var path = Path.Combine(directory, "status.json");
    const FileAttributes special = FileAttributes.ReparsePoint | FileAttributes.Directory | FileAttributes.Device;
    if ((File.GetAttributes(directory) & FileAttributes.ReparsePoint) != 0 || (File.GetAttributes(path) & special) != 0)
        throw new IOException();
    using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
    var bytes = new byte[file.Length];
    file.ReadExactly(bytes);
    return bytes;
}
