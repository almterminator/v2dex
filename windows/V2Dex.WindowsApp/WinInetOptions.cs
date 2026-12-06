using System.ComponentModel;
using System.Runtime.InteropServices;
namespace V2Dex.WindowsApp;

// WinINET connection flags are separate from the registry's AutoDetect value.
// Capture and restore them so an existing PAC/WPAD configuration survives.
internal static class WinInetOptions
{
    internal sealed record State(int Flags,string Server,string Bypass,string AutoUrl);
    [StructLayout(LayoutKind.Explicit)] private struct Value { [FieldOffset(0)] public uint Number; [FieldOffset(0)] public IntPtr Text; }
    [StructLayout(LayoutKind.Sequential)] private struct Option { public uint Id; public Value Value; }
    [StructLayout(LayoutKind.Sequential)] private struct List { public uint Size; public IntPtr Connection; public uint Count, Error; public IntPtr Options; }
    [DllImport("wininet.dll",EntryPoint="InternetQueryOptionW",SetLastError=true)] private static extern bool Query(IntPtr handle,int option,ref List list,ref uint size);
    [DllImport("wininet.dll",EntryPoint="InternetSetOptionW",SetLastError=true)] private static extern bool Set(IntPtr handle,int option,ref List list,uint size);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalFree(IntPtr pointer);
    public static State Read()
    {
        var size=Marshal.SizeOf<Option>();var memory=Marshal.AllocHGlobal(size*4);
        for(var i=0;i<4;i++)Marshal.StructureToPtr(new Option{Id=(uint)(i+1)},memory+i*size,false);
        var list=new List{Size=(uint)Marshal.SizeOf<List>(),Count=4,Options=memory};var length=list.Size;var values=new Option[4];var queried=false;
        try
        {
            if(!Query(IntPtr.Zero,75,ref list,ref length))throw new Win32Exception(Marshal.GetLastWin32Error());
            for(var i=0;i<4;i++)values[i]=Marshal.PtrToStructure<Option>(memory+i*size);queried=true;
            return new((int)values[0].Value.Number,Marshal.PtrToStringUni(values[1].Value.Text)??"",Marshal.PtrToStringUni(values[2].Value.Text)??"",Marshal.PtrToStringUni(values[3].Value.Text)??"");
        }
        finally{if(queried)for(var i=1;i<4;i++)if(values[i].Value.Text!=IntPtr.Zero)GlobalFree(values[i].Value.Text);Marshal.FreeHGlobal(memory);}
    }
    public static void Apply(State state)
    {
        var values=new[]{new Option{Id=1,Value=new Value{Number=(uint)state.Flags}},new Option{Id=2,Value=new Value{Text=Marshal.StringToHGlobalUni(state.Server)}},new Option{Id=3,Value=new Value{Text=Marshal.StringToHGlobalUni(state.Bypass)}},new Option{Id=4,Value=new Value{Text=Marshal.StringToHGlobalUni(state.AutoUrl)}}};
        var size=Marshal.SizeOf<Option>();var memory=Marshal.AllocHGlobal(size*4);
        try
        {
            for(var i=0;i<4;i++)Marshal.StructureToPtr(values[i],memory+i*size,false);
            var list=new List{Size=(uint)Marshal.SizeOf<List>(),Count=4,Options=memory};
            if(!Set(IntPtr.Zero,75,ref list,list.Size))throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        finally{for(var i=1;i<4;i++)Marshal.FreeHGlobal(values[i].Value.Text);Marshal.FreeHGlobal(memory);}
    }
}
