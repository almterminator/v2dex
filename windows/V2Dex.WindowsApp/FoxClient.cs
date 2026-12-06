using System.Net.Http;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;

namespace V2Dex.WindowsApp;

public sealed class FoxLocation : System.ComponentModel.INotifyPropertyChanged
{
    public string Code { get; init; } = "";
    public string Name { get; init; } = "";
    private int? latency;
    private string? error;
    private bool pending;
    public int? Latency { get => latency; set { latency = value; Changed(); } }
    public string? Error { get => error; set { error = value; Changed(); } }
    public bool Pending { get => pending; set { pending = value; Changed(); } }
    public string Delay => Pending ? "Testing…" : !string.IsNullOrEmpty(Error) ? "Timeout" : Latency is int ms ? $"{ms} ms" : "—";
    public string FlagPath => Path.Combine(AppContext.BaseDirectory, "flags", Code.ToLowerInvariant() + ".png");
    public event System.ComponentModel.PropertyChangedEventHandler? PropertyChanged;
    private void Changed() => PropertyChanged?.Invoke(this, new(nameof(Delay)));
}

public sealed class FoxClient(string root) : IAsyncDisposable
{
    public const int ProxyPort = 19420;
    private readonly HttpClient http = new(new HttpClientHandler { UseProxy = false });
    private Process? process;
    private string token = "";
    public async Task StartAsync()
    {
        if (process is { HasExited: false } && token.Length > 0) return;
        Directory.CreateDirectory(root);
        var configFile = Path.Combine(root, "config.json");
        if (!File.Exists(configFile))
        {
            var password = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
            var config = new {
                version = 2,
                proxy = new { listen = $"127.0.0.1:{ProxyPort}", username = "", password = "", transport = "h2", country = "fastest" },
                dashboard = new { enabled = true, listen = "127.0.0.1:19421", username = "v2dex-local", password_hash = BCrypt.Net.BCrypt.HashPassword(password) },
                system_proxy = new { mode = "clear" }, routing = new { enabled = false }, network = new { api_relay = "" }, logging = new { verbose = false }
            };
            await File.WriteAllTextAsync(configFile, System.Text.Json.JsonSerializer.Serialize(config));
        }
        var existing = JsonNode.Parse(await File.ReadAllTextAsync(configFile))!;
        if ((string?)existing["dashboard"]?["listen"] != "127.0.0.1:19421" || (string?)existing["proxy"]?["listen"] != "127.0.0.1:19420" || !string.IsNullOrEmpty((string?)existing["network"]?["api_relay"]))
            throw new InvalidOperationException("Fox configuration must keep its control API and proxy on this computer only.");
        var executable = Path.Combine(AppContext.BaseDirectory, "firefox-vpn-core.exe");
        if (!File.Exists(executable)) throw new FileNotFoundException("firefox-vpn-core.exe must be next to V2Dex.exe.");
        var start = new ProcessStartInfo(executable) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
        start.ArgumentList.Add("-app"); start.ArgumentList.Add("-data-dir"); start.ArgumentList.Add(root);
        process = Process.Start(start) ?? throw new IOException("Fox could not start.");
        ProcessJob.Attach(process);
        _ = process.StandardOutput.ReadToEndAsync(); _ = process.StandardError.ReadToEndAsync();
        for (var i = 0; i < 80; i++)
        {
            if (process.HasExited) throw new IOException("Fox exited. Its local ports may already be in use.");
            try
            {
                token = (await File.ReadAllTextAsync(Path.Combine(root, "local-api.token"))).Trim();
                await RequestAsync("status", timeout: 2); return;
            }
            catch (Exception e) when (e is IOException or HttpRequestException or TaskCanceledException) { }
            await Task.Delay(100);
        }
        await DisposeAsync(); throw new TimeoutException("Fox local engine did not become ready.");
    }
    public async Task<JsonObject> RequestAsync(string path, object? body = null, int timeout = 65)
    {
        if (process is not { HasExited: false } || string.IsNullOrEmpty(token)) throw new IOException("Fox engine is not running.");
        if (path.Contains("..") || path.Contains(':') || path.StartsWith('/')) throw new ArgumentException("Invalid Fox API path.");
        using var request = new HttpRequestMessage(body == null ? HttpMethod.Get : HttpMethod.Post, "http://127.0.0.1:19421/api/" + path);
        request.Headers.Add("X-Local-Token", token);
        if (body != null) request.Content = new StringContent(System.Text.Json.JsonSerializer.Serialize(body), Encoding.UTF8, "application/json");
        using var cancellation = new CancellationTokenSource(TimeSpan.FromSeconds(timeout));
        using var response = await http.SendAsync(request, cancellation.Token);
        var value = JsonNode.Parse(await response.Content.ReadAsStringAsync(cancellation.Token))?.AsObject() ?? new JsonObject();
        if (!response.IsSuccessStatusCode) throw new IOException((string?)value["error"] ?? "Fox request failed.");
        return value;
    }
    public async Task<List<FoxLocation>> LocationsAsync()
    {
        await StartAsync();
        var data = await RequestAsync("locations");
        return data["locations"]!.AsArray().Where(x => ((string?)x?["code"])?.Length == 2).Select(x => new FoxLocation {
            Code = (string)x!["code"]!, Name = (string?)x["name"] ?? (string)x["code"]!,
            Latency = (int?)x["ping_ms"], Error = (string?)x["ping_error"]
        }).ToList();
    }
    public async Task MeasureAsync(IEnumerable<FoxLocation> locations, Func<FoxLocation, Task> completed)
    {
        foreach (var location in locations.OrderBy(x => x.Latency ?? int.MaxValue).ToArray())
        {
            var response = await RequestAsync("locations/ping", new { codes = new[] { location.Code } }, 45);
            var measured = response["locations"]!.AsArray().First(x => (string?)x?["code"] == location.Code)!;
            location.Latency = (int?)measured["ping_ms"]; location.Error = (string?)measured["error"]; location.Pending = false;
            await completed(location);
        }
    }
    public async Task ConnectAsync(string country)
    {
        await StartAsync(); await RequestAsync("location", new { country }); await RequestAsync("power", new { on = true });
    }
    public async Task OffAsync()
    {
        if (process is { HasExited: false }) await RequestAsync("power", new { on = false }, 5);
    }
    public void RemoveCachedPassword(string accountId)
    {
        if (accountId.Any(c => !char.IsAsciiLetterOrDigit(c) && c is not '-' and not '_')) return;
        var path = Path.Combine(root, "accounts", accountId, "credentials.json");
        if (!File.Exists(path)) return;
        var json = JsonNode.Parse(File.ReadAllText(path))!.AsObject();
        json.Remove("password"); File.WriteAllText(path, json.ToJsonString());
    }
    public async ValueTask DisposeAsync()
    {
        if (process != null)
        {
            if (!process.HasExited)
            {
                process.StandardInput.Close();
                try { await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(3)); }
                catch (TimeoutException) { if (!process.HasExited) process.Kill(true); }
            }
            process.Dispose(); process = null;
        }
        token = "";
    }
}
