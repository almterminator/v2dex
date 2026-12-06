using System.Windows;
namespace V2Dex.WindowsApp;
public partial class App : Application
{
    private Mutex? instance;
    protected override void OnStartup(StartupEventArgs e)
    {
        instance=new Mutex(true,"Local\\V2Dex-"+System.Security.Principal.WindowsIdentity.GetCurrent().User!.Value,out var first);
        if(!first){MessageBox.Show("V2Dex is already running for this Windows user.");Shutdown();return;}
        base.OnStartup(e);
    }
    protected override void OnExit(ExitEventArgs e){instance?.Dispose();base.OnExit(e);}
}
