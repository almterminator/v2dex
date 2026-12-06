using System.Net.Http;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace V2Dex.WindowsApp;

public sealed class LocalEngine(string root)
{
    private Process? process;
    private string? configPath;
    private readonly WindowsProxy proxy = new(root);
    public bool Running => process is { HasExited: false };
    public void RecoverProxy() => proxy.Restore();
    public async Task ConnectAsync(ProxyNode node)
    {
        await DisconnectAsync();
        var executable = Path.Combine(AppContext.BaseDirectory, "xray.exe");
        if (!File.Exists(executable)) throw new FileNotFoundException("xray.exe must be next to V2Dex.exe.");
        Directory.CreateDirectory(root);
        configPath = Path.Combine(root, "xray-session.json");
        await File.WriteAllTextAsync(configPath, XrayFactory.Build(node));
        var start = new ProcessStartInfo(executable) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
        start.ArgumentList.Add("run"); start.ArgumentList.Add("-config"); start.ArgumentList.Add(configPath);
        process = Process.Start(start) ?? throw new InvalidOperationException("Xray could not start.");
        ProcessJob.Attach(process);
        var stdout = process.StandardOutput.ReadToEndAsync(); var stderr = process.StandardError.ReadToEndAsync();
        try
        {
            var ready = false;
            for (var attempt = 0; attempt < 60; attempt++)
            {
                if (process.HasExited) throw new InvalidOperationException("Xray exited before its local proxy was ready. Check the imported configuration.");
                try { using var socket = new TcpClient(); using var limit = new CancellationTokenSource(150); await socket.ConnectAsync("127.0.0.1", 2081, limit.Token); ready = true; break; }
                catch (SocketException) { } catch (OperationCanceledException) { }
                await Task.Delay(100);
            }
            if (!ready) throw new TimeoutException("Xray did not open 127.0.0.1:2081. Another application may be using the port.");
            // A listener alone is insufficient. Verify egress before routing Windows.
            await ProbeAsync(); proxy.Enable();
        }
        catch { await DisconnectAsync(); throw; }
    }
    public async Task<int> ProbeAsync()
    {
        using var handler = new HttpClientHandler { Proxy = new WebProxy("http://127.0.0.1:2081"), UseProxy = true };
        using var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(6) };
        var watch = Stopwatch.StartNew();
        using var response = await client.GetAsync("https://www.gstatic.com/generate_204", HttpCompletionOption.ResponseHeadersRead);
        if (response.StatusCode != HttpStatusCode.NoContent) throw new IOException("The selected tunnel did not return a valid internet probe.");
        return Math.Max(1, (int)watch.ElapsedMilliseconds);
    }
    public async Task DisconnectAsync()
    {
        try
        {
            proxy.Restore();
        }
        finally
        {
            if (process != null)
            {
                try { if (!process.HasExited) { process.Kill(true); await process.WaitForExitAsync(); } }
                finally { process.Dispose(); process = null; }
            }
            if (configPath != null) { File.Delete(configPath); configPath = null; }
        }
    }
    public static async Task<int> ProbeNodeAsync(ProxyNode node)
    {
        static int FreePort(){var listener=new TcpListener(IPAddress.Loopback,0);listener.Start();var port=((IPEndPoint)listener.LocalEndpoint).Port;listener.Stop();return port;}
        var httpPort=FreePort();var socksPort=FreePort();while(socksPort==httpPort)socksPort=FreePort();
        var folder=Path.Combine(AppPreferences.Root,"Probes");Directory.CreateDirectory(folder);var path=Path.Combine(folder,Guid.NewGuid()+".json");
        await File.WriteAllTextAsync(path,XrayFactory.Build(node,httpPort,socksPort));Process? child=null;
        try
        {
            var start=new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory,"xray.exe")){UseShellExecute=false,CreateNoWindow=true,RedirectStandardError=true,RedirectStandardOutput=true};
            foreach(var argument in new[]{"run","-config",path})start.ArgumentList.Add(argument);
            child=Process.Start(start)??throw new IOException("Xray probe could not start.");ProcessJob.Attach(child);
            _=child.StandardError.ReadToEndAsync();_=child.StandardOutput.ReadToEndAsync();
            var ready=false;
            for(var i=0;i<50;i++)
            {
                if(child.HasExited)throw new IOException("Xray probe rejected this configuration.");
                try{using var socket=new TcpClient();using var limit=new CancellationTokenSource(100);await socket.ConnectAsync("127.0.0.1",httpPort,limit.Token);ready=true;break;}
                catch(SocketException){}catch(OperationCanceledException){}await Task.Delay(100);
            }
            if(!ready)throw new TimeoutException("Probe listener did not become ready.");
            using var handler=new HttpClientHandler{Proxy=new WebProxy("http://127.0.0.1:"+httpPort),UseProxy=true};using var client=new HttpClient(handler){Timeout=TimeSpan.FromSeconds(6)};
            var watch=Stopwatch.StartNew();using var response=await client.GetAsync("https://www.gstatic.com/generate_204",HttpCompletionOption.ResponseHeadersRead);
            if(response.StatusCode!=HttpStatusCode.NoContent)throw new IOException("Probe did not reach the internet.");return Math.Max(1,(int)watch.ElapsedMilliseconds);
        }
        finally{if(child!=null){if(!child.HasExited){child.Kill(true);await child.WaitForExitAsync();}child.Dispose();}File.Delete(path);}
    }
    public static string RouterGateway()
    {
        using var socket = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp);
        socket.Connect("1.1.1.1", 53); // Route lookup only: no packet is sent.
        var local = ((IPEndPoint)socket.LocalEndPoint!).Address;
        var network = NetworkInterface.GetAllNetworkInterfaces().FirstOrDefault(n => n.OperationalStatus == OperationalStatus.Up && n.GetIPProperties().UnicastAddresses.Any(a => a.Address.Equals(local)));
        var gateway = network?.GetIPProperties().GatewayAddresses.FirstOrDefault(a => a.Address.AddressFamily == AddressFamily.InterNetwork && !a.Address.Equals(IPAddress.Any));
        return gateway?.Address.ToString() ?? throw new IOException("Cannot find the active IPv4 router. Enter its address in Connection settings.");
    }
}
