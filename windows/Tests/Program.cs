using System.Text;
using System.Text.Json;
using V2Dex.Windows;
using V2Dex.WindowsApp;
if(args.Length==2&&args[0]=="--validate-links")
{
 var raw=File.ReadAllText(args[1]);var payload=JsonSerializer.Deserialize<ImportPayload>(await new V2DexWindowsBridge().ImportFromUri(raw))!;
 foreach(var node in payload.nodes){using var config=JsonDocument.Parse(XrayFactory.Build(node));if(string.IsNullOrEmpty(node.server))throw new Exception("Missing host");}
 Console.WriteLine($"Validated {payload.nodes.Length} actual connection links without printing credentials or changing network settings.");return;
}
var count=0;
void Check(bool condition,string message){if(!condition)throw new Exception(message);count++;Console.WriteLine("PASS "+message);}
async Task<ProxyNode> Import(string uri){var json=await new V2DexWindowsBridge().ImportFromUri(uri);return JsonSerializer.Deserialize<ImportPayload>(json)!.nodes.Single();}
var socks=await Import("socks5://alice:p%40ss%3Aword@192.0.2.10:43080#Router");
Check(socks.username=="alice"&&socks.password=="p@ss:word","SOCKS percent-encoded credentials survive import");
Check(socks.name=="Router"&&socks.port==43080,"SOCKS name and port survive import");
var encoded=Convert.ToBase64String(Encoding.UTF8.GetBytes("phone:password"));
var base64=await Import("socks://"+Uri.EscapeDataString(encoded)+"@192.0.2.20:10808#India");
Check(base64.username=="phone"&&base64.password=="password"&&base64.port==10808,"V2Box-style base64 SOCKS import");
var unpadded=await Import("socks://"+encoded.TrimEnd('=').Replace('+','-').Replace('/','_')+"@192.0.2.20:10808#Test");
Check(unpadded.username=="phone"&&unpadded.password=="password","URL-safe unpadded SOCKS credentials");
var plain=await Import("http://192.0.2.11:8080#HTTP");Check(plain.protocol=="http"&&plain.username==null,"HTTP without credentials");
var secure=await Import("https://alice:pass@proxy.example:443#TLS");
using(var cfg=JsonDocument.Parse(XrayFactory.Build(secure))){var outbound=cfg.RootElement.GetProperty("outbounds")[0];Check(outbound.GetProperty("streamSettings").GetProperty("security").GetString()=="tls","HTTPS enables verified TLS to the proxy");Check(!outbound.GetProperty("streamSettings").GetProperty("tlsSettings").GetProperty("allowInsecure").GetBoolean(),"Certificate checks remain enabled");}
foreach(var port in new[]{10808,43080})
{
 using var cfg=JsonDocument.Parse(XrayFactory.Build(new(){protocol="socks5",server="192.0.2.1",port=port}));
 Check(cfg.RootElement.GetProperty("outbounds")[0].GetProperty("settings").GetProperty("servers")[0].GetProperty("port").GetInt32()==port,$"Router target port {port} is used by the local bridge");
}
var prefs=new AppPreferences{RouterPort=10808};var restored=JsonSerializer.Deserialize<AppPreferences>(JsonSerializer.Serialize(prefs))!;Check(restored.RouterPort==10808,"Router port persists through saved preferences");restored.RouterPort=80;Check(restored.RouterPort==43080,"Invalid stored router ports use the safe default");
var vless=await Import("vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@192.0.2.30:8443?security=tls&type=ws&host=worker.example&sni=worker.example&path=%2Ftest#VLESS");
using(var cfg=JsonDocument.Parse(XrayFactory.Build(vless))){var stream=cfg.RootElement.GetProperty("outbounds")[0].GetProperty("streamSettings");Check(stream.GetProperty("wsSettings").GetProperty("path").GetString()=="/test","VLESS WS path preserved");Check(stream.GetProperty("tlsSettings").GetProperty("serverName").GetString()=="worker.example","VLESS SNI preserved");}
try{XrayFactory.Build(new(){protocol="unsupported",server="192.0.2.10",port=443});throw new Exception("Unsupported protocol accepted");}catch(NotSupportedException){Check(true,"Unsupported protocols fail instead of silently connecting directly");}
Check(new ProfileItem{Node=socks,LatencyMs=1400}.LatencyText=="1400 ms","A valid slower response is not mislabeled as Timeout");
if(args.Length>0){Directory.CreateDirectory(args[0]);foreach(var (name,node) in new[]{("socks",socks),("http",plain),("https",secure),("vless",vless)})File.WriteAllText(Path.Combine(args[0],name+".json"),XrayFactory.Build(node));}
Console.WriteLine($"All {count} checks passed. No Windows registry or network settings were changed.");
