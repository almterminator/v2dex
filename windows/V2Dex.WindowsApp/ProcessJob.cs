using System.Diagnostics;
using System.Runtime.InteropServices;
namespace V2Dex.WindowsApp;
// Child engines terminate even if the UI is force-closed or crashes.
internal static class ProcessJob
{
    [StructLayout(LayoutKind.Sequential)] private struct Basic { public long ProcessTime, JobTime; public uint Flags; public UIntPtr Min, Max; public uint Active; public UIntPtr Affinity; public uint Priority, Scheduling; }
    [StructLayout(LayoutKind.Sequential)] private struct Io { public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes; }
    [StructLayout(LayoutKind.Sequential)] private struct Extended { public Basic Basic; public Io Io; public UIntPtr ProcessMemory, JobMemory, PeakProcess, PeakJob; }
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] private static extern IntPtr CreateJobObject(IntPtr attributes, string? name);
    [DllImport("kernel32.dll", SetLastError=true)] private static extern bool SetInformationJobObject(IntPtr job, int type, ref Extended info, uint length);
    [DllImport("kernel32.dll", SetLastError=true)] private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);
    private static readonly IntPtr Handle = Create();
    private static IntPtr Create()
    {
        var job=CreateJobObject(IntPtr.Zero,null); var info=new Extended { Basic=new Basic { Flags=0x2000 } };
        if(job==IntPtr.Zero || !SetInformationJobObject(job,9,ref info,(uint)Marshal.SizeOf<Extended>())) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        AppDomain.CurrentDomain.ProcessExit+=(_,_)=>CloseHandle(job);return job;
    }
    public static void Attach(Process process)
    {
        if(!AssignProcessToJobObject(Handle,process.Handle)) { if(!process.HasExited)process.Kill(true);throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()); }
    }
}
