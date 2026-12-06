import XCTest
@testable import V2DexCore

final class SmokeTests: XCTestCase {
    func testRouterConnectionSelectsUSBWhileWiFiIsDefault() {
        let wifi = RouterSocksTarget(service: "Wi-Fi", interface: "en0", host: "10.0.0.1")
        let usb = RouterSocksTarget(service: "GOD USB 2", interface: "feth52", host: "10.1.0.1")
        let candidates: [(RouterSocksTarget, RouterConnection)] = [(wifi, .wifi), (usb, .usb)]
        XCTAssertEqual(MacSystemProxyController.selectRouterTarget(connection: .usb, primaryInterface: "en0", candidates: candidates), usb)
        XCTAssertEqual(MacSystemProxyController.selectRouterTarget(connection: .wifi, primaryInterface: "feth52", candidates: candidates), wifi)
        XCTAssertEqual(MacSystemProxyController.selectRouterTarget(connection: .automatic, primaryInterface: "en0", candidates: candidates), wifi)
        XCTAssertEqual(MacSystemProxyController.selectRouterTarget(connection: .automatic, primaryInterface: "feth52", candidates: candidates), usb)
        XCTAssertNil(MacSystemProxyController.selectRouterTarget(connection: .usb, primaryInterface: "en0", candidates: [(wifi, .wifi)]))
    }

    func testRouterConnectionPreferenceRoundTrips() throws {
        for connection in RouterConnection.allCases {
            XCTAssertEqual(try JSONDecoder().decode(RouterConnection.self, from: JSONEncoder().encode(connection)), connection)
        }
    }

    func testPerAppConfigRoutesOnlySelectedProcessesThroughProxy() throws {
        let node = ProxyNode(
            id: "1",
            name: "Node",
            protocolType: "vless",
            server: "example.invalid",
            port: 443,
            security: "tls",
            transport: "ws",
            sni: nil,
            path: "/"
        )

        let data = try SingboxConfigBuilder.build(
            node: node,
            mode: .perApp,
            appRules: [
                AppRouteRule(bundleId: "com.google.Chrome", name: "Chrome", processName: "Google Chrome", enabled: true)
            ]
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let route = try XCTUnwrap(json["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let processRule = try XCTUnwrap(rules.first { $0["process_name"] != nil })
        let processNames = try XCTUnwrap(processRule["process_name"] as? [String])

        XCTAssertEqual(route["final"] as? String, "proxy")
        XCTAssertEqual(processRule["action"] as? String, "route")
        XCTAssertEqual(processRule["outbound"] as? String, "proxy")
        XCTAssertTrue(processNames.contains("Google Chrome"))
        XCTAssertTrue(processNames.contains("Google Chrome Helper"))
    }

    func testSingboxConfigUsesLeanSystemProxyRouting() throws {
        let node = ProxyNode(
            id: "1",
            name: "Node",
            protocolType: "vless",
            server: "example.invalid",
            port: 443,
            security: "tls",
            transport: "ws",
            sni: nil,
            path: "/"
        )

        let data = try SingboxConfigBuilder.build(node: node, mode: .full, appRules: [])

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let log = try XCTUnwrap(json["log"] as? [String: Any])
        let dns = try XCTUnwrap(json["dns"] as? [String: Any])
        let route = try XCTUnwrap(json["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let outbounds = try XCTUnwrap(json["outbounds"] as? [[String: Any]])
        let proxy = try XCTUnwrap(outbounds.first { $0["tag"] as? String == "proxy" })

        XCTAssertEqual(log["level"] as? String, "warn")
        XCTAssertEqual(dns["strategy"] as? String, "prefer_ipv4")
        XCTAssertNotNil(route["default_domain_resolver"])
        XCTAssertFalse(rules.contains { $0["action"] as? String == "resolve" })
        XCTAssertFalse(rules.contains { $0["action"] as? String == "sniff" })
        XCTAssertNil(proxy["tcp_fast_open"])
        XCTAssertNil(proxy["udp_fragment"])
        XCTAssertNotNil(proxy["domain_resolver"])
    }

    func testFullTunConfigDoesNotEnableSystemProxy() throws {
        let node = ProxyNode(
            id: "1",
            name: "Node",
            protocolType: "vless",
            server: "example.invalid",
            port: 443,
            security: "tls",
            transport: "ws",
            sni: nil,
            path: "/"
        )

        let data = try SingboxConfigBuilder.build(
            node: node,
            mode: .full,
            appRules: [],
            forceTun: true,
            setSystemProxy: false
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let inbounds = try XCTUnwrap(json["inbounds"] as? [[String: Any]])
        let route = try XCTUnwrap(json["route"] as? [String: Any])
        let tunInbound = try XCTUnwrap(inbounds.first { $0["type"] as? String == "tun" })
        let mixedInbound = try XCTUnwrap(inbounds.first { $0["tag"] as? String == "mixed-in" })

        XCTAssertEqual(route["final"] as? String, "proxy")
        XCTAssertEqual(tunInbound["auto_route"] as? Bool, true)
        XCTAssertEqual(tunInbound["strict_route"] as? Bool, true)
        XCTAssertEqual(mixedInbound["set_system_proxy"] as? Bool, false)
    }

    func testXrayBackedTunRoutesToLocalSocksWithoutSystemProxy() throws {
        let data = try SingboxConfigBuilder.buildTunToLocalSocks(
            directServer: "104.17.196.239",
            systemDNSServer: "10.22.19.75"
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let dns = try XCTUnwrap(json["dns"] as? [String: Any])
        let dnsServers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
        let inbounds = try XCTUnwrap(json["inbounds"] as? [[String: Any]])
        let outbounds = try XCTUnwrap(json["outbounds"] as? [[String: Any]])
        let route = try XCTUnwrap(json["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let tunInbound = try XCTUnwrap(inbounds.first { $0["type"] as? String == "tun" })
        let proxyOutbound = try XCTUnwrap(outbounds.first { $0["tag"] as? String == "proxy" })

        XCTAssertEqual(inbounds.count, 1)
        XCTAssertEqual(route["final"] as? String, "proxy")
        XCTAssertEqual(tunInbound["auto_route"] as? Bool, true)
        XCTAssertEqual(tunInbound["route_exclude_address"] as? [String], ["104.17.196.239/32"])
        XCTAssertTrue((tunInbound["route_address"] as? [String])?.contains("10.22.19.75/32") == true)
        XCTAssertEqual(dns["final"] as? String, "remote")
        XCTAssertEqual(dnsServers.first?["type"] as? String, "https")
        XCTAssertEqual(dnsServers.first?["detour"] as? String, "proxy")
        XCTAssertEqual(proxyOutbound["type"] as? String, "socks")
        XCTAssertEqual(proxyOutbound["server"] as? String, "127.0.0.1")
        XCTAssertEqual(proxyOutbound["server_port"] as? Int, XrayConfigBuilder.localSocksProxyPort)
        XCTAssertTrue(rules.contains { ($0["process_name"] as? [String])?.contains("xray") == true && $0["outbound"] as? String == "direct" })
        XCTAssertTrue(rules.contains { ($0["ip_cidr"] as? [String])?.contains("104.17.196.239/32") == true && $0["outbound"] as? String == "direct" })
        XCTAssertTrue(rules.contains { $0["protocol"] as? String == "dns" && $0["action"] as? String == "hijack-dns" })
    }

    func testPerAppConfigKeepsLocalProxyInboundOnProxyOutbound() throws {
        let node = ProxyNode(
            id: "1",
            name: "Node",
            protocolType: "vless",
            server: "example.invalid",
            port: 443,
            security: "tls",
            transport: "ws",
            sni: nil,
            path: "/"
        )

        let data = try SingboxConfigBuilder.build(
            node: node,
            mode: .perApp,
            appRules: [
                AppRouteRule(bundleId: "com.openai.codex", name: "Codex", processName: "Codex", enabled: true)
            ]
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let route = try XCTUnwrap(json["route"] as? [String: Any])

        XCTAssertEqual(route["final"] as? String, "proxy")
    }

    func testPerAppConfigIncludesCodexProcessPathRegexes() throws {
        let node = ProxyNode(
            id: "1",
            name: "Node",
            protocolType: "vless",
            server: "example.invalid",
            port: 443,
            security: "tls",
            transport: "ws",
            sni: nil,
            path: "/"
        )

        let data = try SingboxConfigBuilder.build(
            node: node,
            mode: .perApp,
            appRules: [
                AppRouteRule(bundleId: "com.openai.codex", name: "Codex", processName: "Codex", enabled: true)
            ]
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let route = try XCTUnwrap(json["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let regexRule = try XCTUnwrap(rules.first(where: { $0["process_path_regex"] != nil }))
        let regexes = try XCTUnwrap(regexRule["process_path_regex"] as? [String])

        XCTAssertTrue(regexes.contains(#"^/.*/Codex\.app/Contents/Resources/codex$"#))
        XCTAssertTrue(regexes.contains(#"^/.*/Codex\.app/Contents/Resources/node_repl$"#))
    }

    func testPerAppTelegramDoesNotRequireTunOrAdminPrivileges() throws {
        let node = ProxyNode(
            id: "1",
            name: "Node",
            protocolType: "vless",
            server: "example.invalid",
            port: 443,
            security: "tls",
            transport: "ws",
            sni: nil,
            path: "/"
        )

        let data = try SingboxConfigBuilder.build(
            node: node,
            mode: .perApp,
            appRules: [
                AppRouteRule(bundleId: "ru.keepcoder.Telegram", name: "Telegram", processName: "Telegram", enabled: true)
            ]
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let inbounds = try XCTUnwrap(json["inbounds"] as? [[String: Any]])
        let route = try XCTUnwrap(json["route"] as? [String: Any])
        XCTAssertFalse(inbounds.contains { ($0["type"] as? String) == "tun" })
        XCTAssertEqual(route["final"] as? String, "proxy")
    }

    func testFullModeUsesLocalProxyInboundForSystemProxy() throws {
        let node = ProxyNode(
            id: "1",
            name: "Node",
            protocolType: "vless",
            server: "example.invalid",
            port: 443,
            security: "tls",
            transport: "ws",
            sni: nil,
            path: "/"
        )

        let data = try SingboxConfigBuilder.build(node: node, mode: .full, appRules: [])

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let inbounds = try XCTUnwrap(json["inbounds"] as? [[String: Any]])
        let route = try XCTUnwrap(json["route"] as? [String: Any])

        XCTAssertFalse(inbounds.contains { ($0["type"] as? String) == "tun" })
        XCTAssertTrue(inbounds.contains { ($0["type"] as? String) == "mixed" })
        XCTAssertEqual(route["final"] as? String, "proxy")
    }

    func testFullModeIgnoresPerAppRules() throws {
        let node = ProxyNode(
            id: "1",
            name: "Node",
            protocolType: "vless",
            server: "example.invalid",
            port: 443,
            security: "tls",
            transport: "ws",
            sni: nil,
            path: "/"
        )

        let data = try SingboxConfigBuilder.build(
            node: node,
            mode: .full,
            appRules: [
                AppRouteRule(bundleId: "com.google.Chrome", name: "Chrome", processName: "Google Chrome", enabled: true),
                AppRouteRule(bundleId: "ru.keepcoder.Telegram", name: "Telegram", processName: "Telegram", enabled: true)
            ]
        )

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let inbounds = try XCTUnwrap(json["inbounds"] as? [[String: Any]])
        let route = try XCTUnwrap(json["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])

        XCTAssertFalse(inbounds.contains { ($0["type"] as? String) == "tun" })
        XCTAssertEqual(route["final"] as? String, "proxy")
        XCTAssertFalse(rules.contains { rule in
            guard let processNames = rule["process_name"] as? [String] else {
                return false
            }
            return processNames.contains("Telegram") || processNames.contains("Google Chrome")
        })
    }

    func testImportsVLESSWebSocketUriWithEncodedQueryInPath() async throws {
        let raw = "vless://6abf5757-ba4d-4737-a67d-5aae28a08e05@104.16.74.34:2096?encryption=none&host=still-sea-119b.karoos12345.workers.dev&type=ws&security=tls&path=%2FeyJqdW5rIjoieUViT1JmTTIiLCJwcm90b2NvbCI6InZsIiwibW9kZSI6InByb3h5aXAiLCJwYW5lbElQcyI6W119%3Fed%3D2560&sni=StILl-SEa-119b.KArOos12345.WoRKERs.dev&fp=chrome&alpn=http%2F1.1#%252525F0%2525259F%25252592%252525A6%2525252012%25252520-%25252520VLESS%25252520-%25252520IPv4%25252520:%252525202096"

        let nodes = try await SubscriptionImporter.importRaw(raw)
        let node = try XCTUnwrap(nodes.first)

        XCTAssertEqual(node.protocolType, "vless")
        XCTAssertEqual(node.name, "\u{1F4A6} 12 - VLESS - IPv4 : 2096")
        XCTAssertEqual(node.server, "104.16.74.34")
        XCTAssertEqual(node.port, 2096)
        XCTAssertEqual(node.uuid, "6abf5757-ba4d-4737-a67d-5aae28a08e05")
        XCTAssertEqual(node.security, "tls")
        XCTAssertEqual(node.transport, "ws")
        XCTAssertEqual(node.wsHost, "still-sea-119b.karoos12345.workers.dev")
        XCTAssertEqual(node.sni, "StILl-SEa-119b.KArOos12345.WoRKERs.dev")
        XCTAssertEqual(node.fingerprint, "chrome")
        XCTAssertEqual(node.alpn, ["http/1.1"])
        XCTAssertEqual(
            node.path,
            "/eyJqdW5rIjoieUViT1JmTTIiLCJwcm90b2NvbCI6InZsIiwibW9kZSI6InByb3h5aXAiLCJwYW5lbElQcyI6W119?ed=2560"
        )

        let data = try SingboxConfigBuilder.build(node: node, mode: .full, appRules: [])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let outbounds = try XCTUnwrap(json["outbounds"] as? [[String: Any]])
        let proxy = try XCTUnwrap(outbounds.first { $0["tag"] as? String == "proxy" })
        let tls = try XCTUnwrap(proxy["tls"] as? [String: Any])
        let transport = try XCTUnwrap(proxy["transport"] as? [String: Any])
        let headers = try XCTUnwrap(transport["headers"] as? [String: String])

        XCTAssertEqual(tls["server_name"] as? String, "StILl-SEa-119b.KArOos12345.WoRKERs.dev")
        XCTAssertEqual(
            transport["path"] as? String,
            "/eyJqdW5rIjoieUViT1JmTTIiLCJwcm90b2NvbCI6InZsIiwibW9kZSI6InByb3h5aXAiLCJwYW5lbElQcyI6W119"
        )
        XCTAssertEqual(transport["max_early_data"] as? Int, 2560)
        XCTAssertEqual(transport["early_data_header_name"] as? String, "Sec-WebSocket-Protocol")
        XCTAssertEqual(headers["Host"], "still-sea-119b.karoos12345.workers.dev")
    }

    func testImportsAuthenticatedSocksUriWithBase64UserInfo() async throws {
        let raw = "socks://aG9tZV9jNTFmNzliYTo2N2E0MDE2ZjA1YmJiNmE2OThmYjk4ZjM%3D@5.160.218.99:21810#VPS"

        let nodes = try await SubscriptionImporter.importRaw(raw)
        let node = try XCTUnwrap(nodes.first)

        XCTAssertEqual(node.protocolType, "socks5")
        XCTAssertEqual(node.name, "VPS")
        XCTAssertEqual(node.server, "5.160.218.99")
        XCTAssertEqual(node.port, 21810)
        XCTAssertEqual(node.username, "home_c51f79ba")
        XCTAssertEqual(node.password, "67a4016f05bbb6a698fb98f3")

        let data = try XrayConfigBuilder.build(node: node)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let outbounds = try XCTUnwrap(json["outbounds"] as? [[String: Any]])
        let proxy = try XCTUnwrap(outbounds.first { $0["tag"] as? String == "proxy" })
        let settings = try XCTUnwrap(proxy["settings"] as? [String: Any])
        let servers = try XCTUnwrap(settings["servers"] as? [[String: Any]])
        let users = try XCTUnwrap(servers.first?["users"] as? [[String: String]])

        XCTAssertEqual(proxy["protocol"] as? String, "socks")
        XCTAssertEqual(users.first?["user"], "home_c51f79ba")
        XCTAssertEqual(users.first?["pass"], "67a4016f05bbb6a698fb98f3")
    }
}
