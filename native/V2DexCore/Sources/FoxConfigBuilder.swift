import Foundation

public enum FoxConfigBuilder {
    public static func xray(httpPort: Int = XrayConfigBuilder.localHTTPProxyPort,
                            socksPort: Int = XrayConfigBuilder.localSocksProxyPort) throws -> Data {
        let node = ProxyNode(id: "v2dex-local-fox", name: "Fox", protocolType: "socks5",
            server: "127.0.0.1", port: FoxRuntime.proxyPort, security: nil, transport: nil, sni: nil, path: nil)
        var json = try JSONSerialization.jsonObject(with: XrayConfigBuilder.build(node: node, httpPort: httpPort, socksPort: socksPort)) as! [String: Any]
        var routing = json["routing"] as! [String: Any]
        // Give domain names to the remote SOCKS resolver. Local ISP DNS must
        // not turn a blocked website into a private/direct IP destination.
        routing["domainStrategy"] = "AsIs"
        var rules = routing["rules"] as! [[String: Any]]
        rules.insert(["type": "field", "network": "udp", "outboundTag": "block"], at: 0)
        routing["rules"] = rules; json["routing"] = routing
        return try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    }
    public static func tun(socksPort: Int = 2092, egressAddresses: [String] = []) throws -> Data {
        let data = try SingboxConfigBuilder.buildTunToLocalSocks(socksPort: socksPort,
            directProcessNames: ["xray", "firefox-vpn-core"])
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var inbounds = json["inbounds"] as! [[String: Any]]
        var tun = inbounds[0]
        tun["address"] = [SingboxConfigBuilder.tunAddress, "fdfe:dcba:9876::1/126"]
        tun["route_address"] = (tun["route_address"] as! [String]) + ["::/1", "8000::/1"]
        let exclusions = egressAddresses.map { $0 + ($0.contains(":") ? "/128" : "/32") }
        if !exclusions.isEmpty { tun["route_exclude_address"] = exclusions }
        inbounds[0] = tun; json["inbounds"] = inbounds
        if !exclusions.isEmpty {
            var route = json["route"] as! [String: Any]
            var rules = route["rules"] as! [[String: Any]]
            rules.insert(["ip_cidr": exclusions, "action": "route", "outbound": "direct"], at: 0)
            route["rules"] = rules; json["route"] = route
        }
        return try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    }
}
