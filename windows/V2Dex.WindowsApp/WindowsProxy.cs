using Microsoft.Win32;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace V2Dex.WindowsApp;

// Changes only this user's WinINET proxy, never machine-wide WinHTTP settings.
public sealed class WindowsProxy
{
    private const string KeyPath = @"Software\Microsoft\Windows\CurrentVersion\Internet Settings";
    public const string AppliedServer = "http=127.0.0.1:2081;https=127.0.0.1:2081;socks=127.0.0.1:2082";
    private static readonly string[] Names = ["ProxyEnable", "ProxyServer", "ProxyOverride", "AutoConfigURL", "AutoDetect"];
    private readonly string snapshotPath;
    private sealed record Value(bool Exists, RegistryValueKind Kind, string? Text, int Number);
    public WindowsProxy(string root) => snapshotPath = Path.Combine(root, "proxy-before.json");
    [DllImport("wininet.dll", SetLastError = true)]
    private static extern bool InternetSetOption(IntPtr handle, int option, IntPtr buffer, int length);
    private static void Notify()
    {
        InternetSetOption(IntPtr.Zero, 39, IntPtr.Zero, 0);
        InternetSetOption(IntPtr.Zero, 37, IntPtr.Zero, 0);
    }
    public void Enable()
    {
        using var key = Registry.CurrentUser.CreateSubKey(KeyPath, true);
        if (File.Exists(snapshotPath)) throw new InvalidOperationException("A previous proxy session must be restored first.");
        var existing = key.GetValueNames();
        var data = Names.ToDictionary(name => name, name => {
            if (!existing.Contains(name)) return new Value(false, RegistryValueKind.String, null, 0);
            var kind = key.GetValueKind(name); var value = key.GetValue(name, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
            return new Value(true, kind, value as string, value is int number ? number : 0);
        });
        var native=WinInetOptions.Read();
        data["__flags"]=new(true,RegistryValueKind.DWord,null,native.Flags);
        data["__server"]=new(true,RegistryValueKind.String,native.Server,0);
        data["__bypass"]=new(true,RegistryValueKind.String,native.Bypass,0);
        data["__url"]=new(true,RegistryValueKind.String,native.AutoUrl,0);
        Directory.CreateDirectory(Path.GetDirectoryName(snapshotPath)!);
        File.WriteAllText(snapshotPath + ".tmp", JsonSerializer.Serialize(data)); File.Move(snapshotPath + ".tmp", snapshotPath, true);
        try
        {
            key.SetValue("ProxyServer", AppliedServer, RegistryValueKind.String);
            key.SetValue("ProxyEnable", 1, RegistryValueKind.DWord);
            key.SetValue("ProxyOverride", "<local>;localhost;127.*;[::1]", RegistryValueKind.String);
            key.DeleteValue("AutoConfigURL", false); key.SetValue("AutoDetect", 0, RegistryValueKind.DWord);
            WinInetOptions.Apply(new(3,AppliedServer,"<local>;localhost;127.*;[::1]",""));
            Notify();
        }
        catch { Restore(force: true); throw; }
    }
    public void Restore(bool force = false)
    {
        if (!File.Exists(snapshotPath)) return;
        using var key = Registry.CurrentUser.CreateSubKey(KeyPath, true);
        // Respect a proxy another application or the user installed meanwhile.
        if (force || string.Equals(key.GetValue("ProxyServer") as string, AppliedServer, StringComparison.Ordinal))
        {
            var data = JsonSerializer.Deserialize<Dictionary<string, Value>>(File.ReadAllText(snapshotPath))!;
            if(data.TryGetValue("__flags",out var flags))WinInetOptions.Apply(new(flags.Number,data["__server"].Text??"",data["__bypass"].Text??"",data["__url"].Text??""));
            foreach (var (name, value) in data.Where(pair=>!pair.Key.StartsWith("__")))
                if (!value.Exists) key.DeleteValue(name, false);
                else key.SetValue(name, value.Kind is RegistryValueKind.DWord ? value.Number : value.Text ?? "", value.Kind);
            Notify();
        }
        File.Delete(snapshotPath);
    }
}
