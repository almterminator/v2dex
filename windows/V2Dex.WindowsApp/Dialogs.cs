using System.IO;
using System.Net;
using System.Text.Json.Nodes;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
namespace V2Dex.WindowsApp;

public class PanelDialog : Window
{
    protected readonly StackPanel Panel=new(){Margin=new Thickness(24)};
    protected readonly TextBlock Status=new(){TextWrapping=TextWrapping.Wrap,Margin=new Thickness(0,12,0,12),Foreground=Brushes.LightGray};
    public PanelDialog(string title)
    {
        Title=title;Width=450;SizeToContent=SizeToContent.Height;MaxHeight=760;WindowStartupLocation=WindowStartupLocation.CenterOwner;
        Background=new SolidColorBrush(Color.FromRgb(13,13,21));Foreground=Brushes.White;FontFamily=new FontFamily("Segoe UI");FontSize=14;
        Content=new ScrollViewer{Content=Panel,VerticalScrollBarVisibility=ScrollBarVisibility.Auto};
        Panel.Children.Add(new TextBlock{Text=title,FontSize=23,FontWeight=FontWeights.Bold,Margin=new Thickness(0,0,0,18)});
    }
    protected Button AddButton(string text,RoutedEventHandler action)
    {
        var b=new Button{Content=text,Padding=new Thickness(16,9,16,9),Margin=new Thickness(0,12,0,0),HorizontalAlignment=HorizontalAlignment.Right};b.Click+=action;Panel.Children.Add(b);return b;
    }
}
public sealed class TextDialog : PanelDialog
{
    private readonly TextBox input;
    public string Value=>input.Text;
    public TextDialog(string title,string label,string value,bool multiline=false):base(title)
    {
        Panel.Children.Add(new TextBlock{Text=label,TextWrapping=TextWrapping.Wrap,Margin=new Thickness(0,0,0,10)});
        input=new(){Text=value,AcceptsReturn=multiline,TextWrapping=TextWrapping.Wrap,MinHeight=multiline?180:32,Padding=new Thickness(8),VerticalScrollBarVisibility=ScrollBarVisibility.Auto};Panel.Children.Add(input);
        AddButton(multiline?"Import":"Save",(_,_)=>DialogResult=true);Loaded+=(_,_)=>{input.Focus();if(!multiline)input.SelectAll();};
    }
}
public sealed class RouterDialog : PanelDialog
{
    private readonly TextBox host;
    private readonly RadioButton standard, alternate;
    public string Host=>host.Text.Trim();
    public int Port=>alternate.IsChecked==true?10808:43080;
    public RouterDialog(string address,int port):base("Connection · Router SOCKS")
    {
        Panel.Children.Add(new TextBlock{Text="Router address (leave blank for the active gateway)",TextWrapping=TextWrapping.Wrap});
        host=new(){Text=address,Padding=new Thickness(8),Margin=new Thickness(0,10,0,16)};Panel.Children.Add(host);
        standard=new(){Content="43080",GroupName="Port",IsChecked=port!=10808,Margin=new Thickness(0,6,0,6)};
        alternate=new(){Content="10808",GroupName="Port",IsChecked=port==10808,Margin=new Thickness(0,6,0,6)};
        Panel.Children.Add(standard);Panel.Children.Add(alternate);
        Status.Text="Enable the router toggle, then press Connect.\n\nLocal HTTP: 127.0.0.1:2081\nLocal SOCKS5: 127.0.0.1:2082\n\nDisconnect restores your previous Windows proxy settings.";Panel.Children.Add(Status);
        AddButton("Save",(_,_)=>{if(Host.Length>0&&(Uri.CheckHostName(Host)==UriHostNameType.Unknown||Host.Contains(':'))){Status.Text="Enter an IPv4 address or hostname without a port.";return;}DialogResult=true;});
    }
}
public sealed class FoxLoginDialog : PanelDialog
{
    private readonly FoxClient fox;
    private readonly TextBox email, answer;
    private readonly PasswordBox password=new(){Padding=new Thickness(8),Margin=new Thickness(0,8,0,8)};
    private readonly Image captcha=new(){MaxHeight=150,Margin=new Thickness(0,8,0,8)};
    private readonly Button login,continueButton;
    private string? id;
    private readonly CancellationTokenSource lifetime=new();
    public string Email=>email.Text.Trim();
    public FoxLoginDialog(FoxClient client,string existing):base("Firefox account")
    {
        fox=client;Panel.Children.Add(new TextBlock{Text="Email"});email=new(){Text=existing,Padding=new Thickness(8)};Panel.Children.Add(email);
        Panel.Children.Add(new TextBlock{Text="Password",Margin=new Thickness(0,12,0,0)});Panel.Children.Add(password);
        Panel.Children.Add(Status);Panel.Children.Add(captcha);
        answer=new(){Padding=new Thickness(8),Visibility=Visibility.Collapsed};Panel.Children.Add(answer);
        login=AddButton("Sign in",SignIn);continueButton=AddButton("Continue",Answer);continueButton.Visibility=Visibility.Collapsed;
        Panel.Children.Add(new TextBlock{Text="If Firefox asks for email confirmation or a code, complete it here. Tokens stay on this Windows user account.",TextWrapping=TextWrapping.Wrap,FontSize=12,Foreground=Brushes.Gray,Margin=new Thickness(0,18,0,0)});
        Closed+=(_,_)=>lifetime.Cancel();
    }
    private async void SignIn(object sender,RoutedEventArgs e)
    {
        login.IsEnabled=false;var value=password.Password;password.Clear();
        try{await fox.StartAsync();var state=await fox.RequestAsync("signin",new{email=Email,password=value});id=(string?)state["id"];await Poll(state);}
        catch(Exception error){if(!lifetime.IsCancellationRequested)Status.Text=error.Message;}
        finally{login.IsEnabled=true;}
    }
    private async Task Poll(JsonObject state)
    {
        while(!lifetime.IsCancellationRequested)
        {
            var step=(string?)state["step"]??"";Status.Text=(string?)state["error"]??(string?)state["message"]??step;
            if(step=="done") {if((string?)state["account_id"] is string account)fox.RemoveCachedPassword(account);DialogResult=true;return;}
            if(step is "failed" or "cancelled")return;
            if((string?)state["captcha"] is string image)
            {
                try{var bytes=Convert.FromBase64String(image.Contains(',')?image[(image.IndexOf(',')+1)..]:image);using var memory=new MemoryStream(bytes);var bitmap=new BitmapImage();bitmap.BeginInit();bitmap.CacheOption=BitmapCacheOption.OnLoad;bitmap.StreamSource=memory;bitmap.EndInit();captcha.Source=bitmap;}catch{}
            }
            if(step.StartsWith("need_"))
            {
                answer.Visibility=step=="need_email_link"?Visibility.Collapsed:Visibility.Visible;continueButton.Visibility=Visibility.Visible;return;
            }
            await Task.Delay(1000,lifetime.Token);state=await fox.RequestAsync("signin/"+id);
        }
    }
    private async void Answer(object sender,RoutedEventArgs e)
    {
        if(id==null)return;continueButton.IsEnabled=false;
        try{var value=answer.Text;answer.Clear();await Poll(await fox.RequestAsync("signin/"+id,new{value}));}
        catch(Exception error){if(!lifetime.IsCancellationRequested)Status.Text=error.Message;}
        finally{continueButton.IsEnabled=true;}
    }
}
