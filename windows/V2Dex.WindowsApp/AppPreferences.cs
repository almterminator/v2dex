using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;

namespace V2Dex.WindowsApp;

public sealed class AppPreferences
{
    public List<ProfileItem> Profiles { get; set; } = [];
    public string? ActiveId { get; set; }
    private int routerPort = 43080;
    public int RouterPort { get => routerPort; set => routerPort = value is 10808 or 43080 ? value : 43080; }
    public string RouterHost { get; set; } = "";
    public bool Router { get; set; }
    public string FoxCountry { get; set; } = "DE";
    public bool FoxFastest { get; set; } = true;
    public string Email { get; set; } = "";
    public static string Root => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "V2Dex");
    private static string FilePath => Path.Combine(Root, "windows-state.dpapi");
    public static AppPreferences Load() => File.Exists(FilePath) ? JsonSerializer.Deserialize<AppPreferences>(ProtectedStorage.Unprotect(File.ReadAllBytes(FilePath))) ?? new() : new();
    public void Save()
    {
        Directory.CreateDirectory(Root);
        File.WriteAllBytes(FilePath + ".tmp", ProtectedStorage.Protect(JsonSerializer.SerializeToUtf8Bytes(this)));
        File.Move(FilePath + ".tmp", FilePath, true);
    }
}

// Windows DPAPI binds saved proxy credentials to the signed-in Windows user.
public static class ProtectedStorage
{
    [StructLayout(LayoutKind.Sequential)] private struct Blob { public int Length; public IntPtr Data; }
    [DllImport("crypt32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    private static extern bool CryptProtectData(ref Blob input, string? description, IntPtr entropy, IntPtr reserved, IntPtr prompt, int flags, out Blob output);
    [DllImport("crypt32.dll", SetLastError=true)]
    private static extern bool CryptUnprotectData(ref Blob input, IntPtr description, IntPtr entropy, IntPtr reserved, IntPtr prompt, int flags, out Blob output);
    [DllImport("kernel32.dll")] private static extern IntPtr LocalFree(IntPtr memory);
    public static byte[] Protect(byte[] bytes) => Transform(bytes, true);
    public static byte[] Unprotect(byte[] bytes) => Transform(bytes, false);
    private static byte[] Transform(byte[] bytes, bool protect)
    {
        var input = new Blob { Length = bytes.Length, Data = Marshal.AllocHGlobal(bytes.Length) };
        Marshal.Copy(bytes,0,input.Data,bytes.Length); Blob output = default;
        try
        {
            var ok = protect ? CryptProtectData(ref input,null,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,1,out output) : CryptUnprotectData(ref input,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,IntPtr.Zero,1,out output);
            if (!ok) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            var result = new byte[output.Length]; Marshal.Copy(output.Data,result,0,result.Length); return result;
        }
        finally { Marshal.FreeHGlobal(input.Data); if (output.Data != IntPtr.Zero) LocalFree(output.Data); }
    }
}
