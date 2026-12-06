using System.Net.Http;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using V2Dex.Windows;

namespace V2Dex.WindowsApp;

public partial class MainWindow : Window
{
    private readonly AppState state = new();
    private AppPreferences preferences = new();
    private readonly V2DexWindowsBridge importer = new();
    private readonly LocalEngine engine = new(AppPreferences.Root);
    private readonly FoxClient fox = new(Path.Combine(AppPreferences.Root,"Fox"));
    private readonly ObservableCollection<FoxLocation> countries = [];
    private bool foxMode, busy, measuring, closing, mayClose, sorting, settingsReady;
    public MainWindow()
    {
        InitializeComponent(); DataContext=state; FoxList.ItemsSource=countries;
        Loaded+=(_,_)=>{
            try { engine.RecoverProxy();preferences=AppPreferences.Load();settingsReady=true;foreach(var p in preferences.Profiles)state.Profiles.Add(p);state.ActiveProfile=state.Profiles.FirstOrDefault(p=>p.Id==preferences.ActiveId)??state.Profiles.FirstOrDefault();RouterToggle.IsChecked=preferences.Router;state.StatusLine="Ready"; }
            catch(Exception e){state.StatusLine="Startup: "+e.Message;}
        };
        Closing+=OnClosing;
        var timer=new System.Windows.Threading.DispatcherTimer { Interval=TimeSpan.FromSeconds(2) };
        timer.Tick+=async(_,_)=>{if(state.Connected&&!busy&&!engine.Running){await Disconnect();state.StatusLine="The local engine stopped. Previous proxy settings restored.";}};timer.Start();
    }
    private void Save()
    {
        if(!settingsReady)return;
        preferences.Profiles=state.Profiles.ToList();preferences.ActiveId=state.ActiveProfile?.Id;preferences.Router=RouterToggle.IsChecked==true;preferences.Save();
    }
    private void SetBusy(bool value)
    {
        busy=value;state.Connecting=value;ProxyTab.IsEnabled=FoxTab.IsEnabled=!value&&!state.Connected; RouterToggle.IsEnabled=!foxMode&&!value&&!state.Connected;
        Power.IsEnabled=!value;ProfilesList.IsEnabled=FoxList.IsEnabled=FastestButton.IsEnabled=LocationButton.IsEnabled=!value&&!state.Connected;
        Power.Background=new SolidColorBrush(state.Connected?Color.FromRgb(40,160,110):foxMode?Color.FromRgb(184,78,24):Color.FromRgb(98,64,190));
    }
    private async void PowerClick(object sender,RoutedEventArgs e)
    {
        if(busy)return;if(state.Connected){await Disconnect();return;}SetBusy(true);
        try
        {
            ProxyNode node;
            if(foxMode)
            {
                state.StatusLine="Connecting Fox…";
                await fox.ConnectAsync(preferences.FoxFastest?"fastest":preferences.FoxCountry);
                node=new(){protocol="socks5",server="127.0.0.1",port=FoxClient.ProxyPort};
            }
            else if(RouterToggle.IsChecked==true)
            {
                var host=string.IsNullOrWhiteSpace(preferences.RouterHost)?LocalEngine.RouterGateway():preferences.RouterHost;
                node=new(){protocol="socks5",server=host,port=preferences.RouterPort};state.StatusLine=$"Connecting router {host}:{preferences.RouterPort}…";
            }
            else node=state.ActiveProfile?.Node??throw new InvalidOperationException("Import and select a configuration first.");
            await engine.ConnectAsync(node);state.Connected=true;state.StatusLine=foxMode?"Fox connected":$"Connected · {node.server}:{node.port}";
            state.LastPingText=$"{await engine.ProbeAsync()} ms";
        }
        catch(Exception ex)
        {
            await engine.DisconnectAsync();try{await fox.OffAsync();}catch{}
            state.Connected=false;state.StatusLine="Connect failed: "+ex.Message;
        }
        finally{SetBusy(false);}
    }
    private async Task Disconnect()
    {
        SetBusy(true);
        try{await engine.DisconnectAsync();try{await fox.OffAsync();}catch{}state.Connected=false;state.LastPingText="— ms";state.StatusLine="Disconnected · previous proxy settings restored";}
        catch(Exception e){state.StatusLine="Disconnect: "+e.Message;}
        finally{SetBusy(false);}
    }
    private async void OnClosing(object? sender,CancelEventArgs e)
    {
        if(mayClose)return;e.Cancel=true;if(closing)return;closing=true;
        try{SetBusy(true);await engine.DisconnectAsync();try{await fox.OffAsync();}catch{}await fox.DisposeAsync();Save();mayClose=true;Close();}
        catch(Exception error){closing=false;MessageBox.Show(this,error.Message,"Unable to restore proxy settings");}
    }
    private async void ImportClick(object sender,RoutedEventArgs e)
    {
        var dialog=new TextDialog("Import configurations","Paste SOCKS5, HTTP, HTTPS or VLESS links. One per line.","",true){Owner=this};
        if(dialog.ShowDialog()!=true)return;
        try
        {
            var text=dialog.Value.Trim();
            if(Uri.TryCreate(text,UriKind.Absolute,out var url)&&url.Scheme is "http" or "https"&&url.AbsolutePath!="/")
            {
                using var client=new HttpClient{Timeout=TimeSpan.FromSeconds(20)};
                using var response=await client.GetAsync(url,HttpCompletionOption.ResponseHeadersRead);response.EnsureSuccessStatusCode();
                if(response.Content.Headers.ContentLength>2*1024*1024)throw new IOException("Subscription is too large.");
                using var stream=await response.Content.ReadAsStreamAsync();using var memory=new MemoryStream();var buffer=new byte[8192];int count;
                while((count=await stream.ReadAsync(buffer))>0){if(memory.Length+count>2*1024*1024)throw new IOException("Subscription is too large.");memory.Write(buffer,0,count);}text=Encoding.UTF8.GetString(memory.ToArray());
                if(!text.Contains("://"))text=Encoding.UTF8.GetString(Convert.FromBase64String(text.Trim()));
            }
            var payload=JsonSerializer.Deserialize<ImportPayload>(await importer.ImportFromUri(text))!;
            foreach(var node in payload.nodes)state.Profiles.Add(new(){Node=node,Title=node.name});
            state.ActiveProfile??=state.Profiles.FirstOrDefault();Save();state.StatusLine=$"Imported {payload.nodes.Length} configurations";
        }catch(Exception error){state.StatusLine="Import: "+error.Message;}
    }
    private async void PingClick(object sender,RoutedEventArgs e)
    {
        if(busy)return;
        if(state.Connected)
        {
            PingButton.IsEnabled=false;
            try{state.LastPingText=$"{await engine.ProbeAsync()} ms";}catch{state.LastPingText="Timeout";}
            finally{PingButton.IsEnabled=true;}return;
        }
        if(foxMode){await MeasureFox();return;}
        if(state.ActiveProfile!=null)await PingProfile(state.ActiveProfile);
    }
    private async Task PingProfile(ProfileItem profile)
    {
        profile.Pinging=true;
        try{var latency=await LocalEngine.ProbeNodeAsync(profile.Node);profile.LatencyMs=latency;state.LastPingText=$"{latency} ms";}
        catch{profile.LatencyMs=9999;}finally{profile.Pinging=false;}
    }
    private async void PingAllClick(object sender,RoutedEventArgs e)
    {
        if(busy)return;PingAllButton.IsEnabled=false;
        try{foreach(var p in state.Profiles.ToArray())await PingProfile(p);}
        finally{PingAllButton.IsEnabled=true;}
    }
    private async void FoxTabClick(object sender,RoutedEventArgs e)
    {
        if(state.Connected||busy)return;foxMode=true;ApplyMode();
        try
        {
            state.StatusLine="Loading Fox…";var locations=await fox.LocationsAsync();countries.Clear();foreach(var l in locations)countries.Add(l);
            var status=await fox.RequestAsync("status");AccountStatus.Text=((int?)status["accounts"]?["total"]??0)>0?"Firefox account ready":"Sign in to Firefox to connect";
            state.StatusLine="Fox ready · runs on this computer";
        }catch(Exception error){state.StatusLine="Fox: "+error.Message;}
    }
    private void ProxyTabClick(object sender,RoutedEventArgs e){if(state.Connected||busy)return;foxMode=false;ApplyMode();}
    private void ApplyMode()
    {
        ProxyPanel.Visibility=foxMode?Visibility.Collapsed:Visibility.Visible;FoxPanel.Visibility=foxMode?Visibility.Visible:Visibility.Collapsed;
        Resources["Accent"]=new SolidColorBrush(foxMode?Color.FromRgb(255,137,65):Color.FromRgb(165,139,255));
        RouterToggle.IsEnabled=!foxMode&&!state.Connected;Title="V2Dex · "+(foxMode?"Fox":"Proxies");
        FastestButton.FontWeight=preferences.FoxFastest?FontWeights.Bold:FontWeights.Normal;LocationButton.FontWeight=!preferences.FoxFastest?FontWeights.Bold:FontWeights.Normal;
        SetBusy(busy);
    }
    private async void FoxPingClick(object sender,RoutedEventArgs e)=>await MeasureFox();
    private async Task MeasureFox()
    {
        if(measuring)return;measuring=true;FoxPingButton.IsEnabled=false;
        foreach(var l in countries)l.Pending=true;
        SortCountries();
        try{await fox.MeasureAsync(countries.ToArray(),_=>{SortCountries();return Task.CompletedTask;});state.StatusLine="Fox delays updated";}
        catch(Exception error){state.StatusLine="Fox ping: "+error.Message;}
        finally{foreach(var l in countries)l.Pending=false;SortCountries();FoxPingButton.IsEnabled=true;measuring=false;}
    }
    private void SortCountries()
    {
        var sorted=countries.OrderBy(l=>l.Pending?1:!string.IsNullOrEmpty(l.Error)?2:l.Latency>0?0:1).ThenBy(l=>l.Pending?int.MaxValue:l.Latency??int.MaxValue).ThenBy(l=>l.Name).ToArray();
        sorting=true;try{for(var i=0;i<sorted.Length;i++){var index=countries.IndexOf(sorted[i]);if(index!=i)countries.Move(index,i);}}finally{sorting=false;}
    }
    private void CountrySelected(object sender,SelectionChangedEventArgs e)
    {
        if(!sorting&&!busy&&!state.Connected&&FoxList.SelectedItem is FoxLocation l){preferences.FoxCountry=l.Code;preferences.FoxFastest=false;Save();ApplyMode();}
    }
    private void FastestClick(object sender,RoutedEventArgs e){preferences.FoxFastest=true;Save();ApplyMode();}
    private void LocationClick(object sender,RoutedEventArgs e){preferences.FoxFastest=false;Save();ApplyMode();}
    private async void AccountClick(object sender,RoutedEventArgs e)
    {
        var dialog=new FoxLoginDialog(fox,preferences.Email){Owner=this};dialog.ShowDialog();preferences.Email=dialog.Email;Save();
        try{var s=await fox.RequestAsync("status");AccountStatus.Text=((int?)s["accounts"]?["total"]??0)>0?"Firefox account ready":"Sign in to Firefox";}catch{}
    }
    private void RouterToggleClick(object sender,RoutedEventArgs e){if(foxMode||state.Connected||busy){RouterToggle.IsChecked=preferences.Router;return;}Save();state.StatusLine=RouterToggle.IsChecked==true?$"Router SOCKS selected · port {preferences.RouterPort}":"Saved configurations selected";}
    private void ConnectionClick(object sender,RoutedEventArgs e)
    {
        if(state.Connected||busy){MessageBox.Show(this,"Disconnect before changing the router address or port.\nLocal HTTP: 127.0.0.1:2081\nLocal SOCKS5: 127.0.0.1:2082","Connection");return;}
        var dialog=new RouterDialog(preferences.RouterHost,preferences.RouterPort){Owner=this};if(dialog.ShowDialog()==true){preferences.RouterHost=dialog.Host;preferences.RouterPort=dialog.Port;Save();state.StatusLine=$"Router SOCKS port saved: {preferences.RouterPort}";}
    }
    private void RenameClick(object sender,RoutedEventArgs e)
    {
        if((sender as FrameworkElement)?.DataContext is not ProfileItem p)return;var d=new TextDialog("Rename configuration","Name",p.Title){Owner=this};
        if(d.ShowDialog()==true&&!string.IsNullOrWhiteSpace(d.Value)){p.Title=d.Value.Trim();ProfilesList.Items.Refresh();Save();}
    }
    private void DeleteClick(object sender,RoutedEventArgs e)
    {
        if(state.Connected||busy)return;
        if((sender as FrameworkElement)?.DataContext is ProfileItem p&&MessageBox.Show(this,$"Remove {p.Title}?","Remove configuration",MessageBoxButton.YesNo)==MessageBoxResult.Yes){state.Profiles.Remove(p);if(state.ActiveProfile==p)state.ActiveProfile=state.Profiles.FirstOrDefault();Save();}
    }
}
