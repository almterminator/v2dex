using System.Text.Json;

namespace V2Dex.WindowsApp;

public static class XrayFactory
{
    public static string Build(ProxyNode node, int httpPort = 2081, int socksPort = 2082)
    {
        if (string.IsNullOrWhiteSpace(node.server) || node.port is < 1 or > 65535)
            throw new InvalidOperationException("A valid proxy host and port are required.");
        object settings;
        string protocol;
        switch (node.protocol.ToLowerInvariant())
        {
            case "socks": case "socks5": case "http": case "https":
                protocol = node.protocol.StartsWith("socks") ? "socks" : "http";
                var server = new Dictionary<string, object> { ["address"] = node.server, ["port"] = node.port };
                if (!string.IsNullOrEmpty(node.username))
                    server["users"] = new[] { new { user = node.username, pass = node.password ?? "" } };
                settings = new { servers = new[] { server } };
                break;
            case "vless":
                if (!Guid.TryParse(node.uuid, out _)) throw new InvalidOperationException("Invalid VLESS UUID.");
                protocol = "vless";
                var user = new Dictionary<string, object> { ["id"] = node.uuid!, ["encryption"] = "none" };
                if (!string.IsNullOrWhiteSpace(node.flow)) user["flow"] = node.flow;
                settings = new { vnext = new[] { new { address = node.server, port = node.port, users = new[] { user } } } };
                break;
            default: throw new NotSupportedException("Supported protocols: VLESS, SOCKS5, HTTP and HTTPS.");
        }
        var stream = new Dictionary<string, object> { ["network"] = node.transport ?? "tcp", ["security"] = "none" };
        if (node.protocol == "https" || node.security is "tls" or "reality")
        {
            var tls = new Dictionary<string, object> { ["serverName"] = node.sni ?? node.wsHost ?? node.server, ["allowInsecure"] = node.allowInsecure == true };
            if (!string.IsNullOrEmpty(node.fingerprint)) tls["fingerprint"] = node.fingerprint;
            if (node.alpn is { Length: > 0 }) tls["alpn"] = node.alpn;
            if (node.security == "reality")
            {
                tls["publicKey"] = node.publicKey ?? ""; tls["shortId"] = node.shortId ?? "";
                stream["security"] = "reality"; stream["realitySettings"] = tls;
            }
            else { stream["security"] = "tls"; stream["tlsSettings"] = tls; }
        }
        if (node.transport == "ws")
            stream["wsSettings"] = new { path = node.path ?? "/", headers = new Dictionary<string, string> { ["Host"] = node.wsHost ?? node.sni ?? node.server } };
        else if (node.transport == "grpc")
            stream["grpcSettings"] = new { serviceName = (node.path ?? "").TrimStart('/') };
        else if (node.transport is not (null or "tcp" or "raw"))
            throw new NotSupportedException("This Windows build supports TCP, WebSocket and gRPC transports.");
        return JsonSerializer.Serialize(new
        {
            log = new { loglevel = "warning" },
            inbounds = new object[] {
                new { tag = "local-http", listen = "127.0.0.1", port = httpPort, protocol = "http" },
                new { tag = "local-socks", listen = "127.0.0.1", port = socksPort, protocol = "socks", settings = new { auth = "noauth", udp = false } }
            },
            outbounds = new object[] { new { tag = "proxy", protocol, settings, streamSettings = stream } },
            routing = new { domainStrategy = "AsIs", rules = new[] { new { type = "field", network = "tcp,udp", outboundTag = "proxy" } } }
        }, new JsonSerializerOptions { WriteIndented = true });
    }
}
