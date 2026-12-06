import Foundation
import Darwin

public struct FoxLocation: Codable, Identifiable, Sendable {
    public var id: String { code }
    public let code: String
    public let name: String
    public let server: String?
    public let pingMS: Int?
    public let pingError: String?
    enum CodingKeys: String, CodingKey {
        case code, name, server
        case pingMS = "ping_ms", pingError = "ping_error"
    }
    public var flag: String {
        let letters = code.uppercased().unicodeScalars
        guard letters.count == 2, letters.allSatisfy({ (65...90).contains($0.value) }) else { return "🌐" }
        return String(String.UnicodeScalarView(letters.compactMap { UnicodeScalar($0.value + 127397) }))
    }
}

public struct FoxSignIn: Decodable, Sendable {
    public let id: String
    public let step: String
    public let message: String
    public let error: String?
    public let captcha: String?
    public let accountID: String?
    enum CodingKeys: String, CodingKey { case id, step, message, error, captcha; case accountID = "account_id" }
}

public enum FoxError: LocalizedError {
    case unavailable(String)
    public var errorDescription: String? { if case let .unavailable(text) = self { return text }; return nil }
}

/// Each installation owns its local engine, account tokens, and selection.
/// No PTM feed, VPS, shared token cache, or cloud-panel dependency.
public actor FoxRuntime {
    public static let shared = FoxRuntime()
    public static let proxyPort = 19420
    public static let apiPort = 19421
    public static let accountEmail = "lllkarooslll@gmail.com"
    private var process: Process?
    private var input: Pipe?
    private var token = ""
    private var startup: Task<Void, Error>?
    private let session: URLSession
    public let dataDirectory: URL

    public init(dataDirectory: URL? = nil) {
        self.dataDirectory = dataDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("V2Dex/Fox", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    public func ensureStarted() async throws {
        if let startup { try await startup.value; return }
        if process?.isRunning == true, !token.isEmpty { return }
        let task = Task { try await self.startEngine() }
        startup = task
        defer { startup = nil }
        try await task.value
    }

    private func startEngine() async throws {
        token = ""
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dataDirectory.path)
        let configURL = dataDirectory.appendingPathComponent("config.json")
        if !FileManager.default.fileExists(atPath: configURL.path) {
            // A random, unretained dashboard password forces every API caller
            // to possess the private local-api.token. The app never opens it publicly.
            let hasher = Process(), stdin = Pipe(), stdout = Pipe()
            hasher.executableURL = URL(fileURLWithPath: "/usr/sbin/htpasswd")
            hasher.arguments = ["-niB", "v2dex-local"]
            hasher.standardInput = stdin; hasher.standardOutput = stdout; hasher.standardError = FileHandle.nullDevice
            try hasher.run()
            stdin.fileHandleForWriting.write(Data((UUID().uuidString + UUID().uuidString + "\n").utf8))
            try stdin.fileHandleForWriting.close()
            let result = stdout.fileHandleForReading.readDataToEndOfFile()
            hasher.waitUntilExit()
            guard hasher.terminationStatus == 0,
                  let hash = String(data: result, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").last,
                  hash.hasPrefix("$2") else { throw FoxError.unavailable("Cannot secure the local Fox API") }
            let config: [String: Any] = [
                "version": 2,
                "proxy": ["listen": "127.0.0.1:\(Self.proxyPort)", "username": "", "password": "", "transport": "h2", "country": "fastest"],
                "dashboard": ["enabled": true, "listen": "127.0.0.1:\(Self.apiPort)", "username": "v2dex-local", "password_hash": String(hash)],
                "system_proxy": ["mode": "clear"],
                "routing": ["enabled": false], "network": ["api_relay": ""], "logging": ["verbose": false]
            ]
            try Self.writePrivateJSON(config, to: configURL)
        }
        // Refuse a configuration edited to expose or delegate the local engine.
        let cfg = try Self.readJSON(configURL)
        guard let dashboard = cfg["dashboard"] as? [String: Any],
              dashboard["listen"] as? String == "127.0.0.1:\(Self.apiPort)",
              !(dashboard["username"] as? String ?? "").isEmpty,
              let proxy = cfg["proxy"] as? [String: Any],
              proxy["listen"] as? String == "127.0.0.1:\(Self.proxyPort)",
              ((cfg["network"] as? [String: Any])?["api_relay"] as? String ?? "").isEmpty else {
            throw FoxError.unavailable("Fox local settings must use this device only")
        }
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent("firefox-vpn-core"),
                          URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".local/bin/firefox-vpn-core")].compactMap { $0 }
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw FoxError.unavailable("Fox engine is missing; rebuild the complete V2Dex app")
        }
        let p = Process(), pipe = Pipe()
        p.executableURL = binary; p.arguments = ["-app", "-data-dir", dataDirectory.path]
        p.standardInput = pipe; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); process = p; input = pipe
        do {
            for _ in 0..<60 {
                guard p.isRunning else { throw FoxError.unavailable("Fox could not start; its local port may be in use") }
                if let value = try? String(contentsOf: dataDirectory.appendingPathComponent("local-api.token"), encoding: .utf8), !value.isEmpty {
                    token = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if (try? await request("status")) != nil { return }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw FoxError.unavailable("Fox local engine did not become ready")
        } catch { p.terminate(); process = nil; input = nil; token = ""; throw error }
    }

    public func request(_ path: String, method: String = "GET", body: [String: Any]? = nil, timeout: TimeInterval = 65) async throws -> [String: Any] {
        guard process?.isRunning == true, !token.isEmpty else { throw FoxError.unavailable("Fox engine is not running") }
        guard !path.contains(".."), !path.contains(":"), !path.hasPrefix("/") else { throw FoxError.unavailable("Invalid Fox API path") }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(Self.apiPort)/api/\(path)")!)
        req.httpMethod = method; req.timeoutInterval = timeout
        req.setValue(token, forHTTPHeaderField: "X-Local-Token")
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: req)
        let value = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw FoxError.unavailable(value["error"] as? String ?? "Fox request failed")
        }
        return value
    }

    public func locations() async throws -> [FoxLocation] {
        try await ensureStarted()
        let json = try await request("locations")
        return try JSONDecoder().decode([FoxLocation].self, from: JSONSerialization.data(withJSONObject: json["locations"] ?? []))
            .filter { $0.code.count == 2 }
    }
    public func ping(onResult: @Sendable (FoxLocation) async -> Void) async throws -> [FoxLocation] {
        try await ensureStarted()
        var results = try await locations()
        // The engine merges a batch only after every probe finishes. Request
        // one country at a time so each real tunnel measurement can be shown
        // immediately, keeping the cached fast locations first.
        let targets = results.sorted { ($0.pingMS ?? Int.max) < ($1.pingMS ?? Int.max) }
        for location in targets {
            try Task.checkCancellation()
            let response = try await request("locations/ping", method: "POST",
                                             body: ["codes": [location.code]], timeout: 45)
            guard let measured = (response["locations"] as? [[String: Any]])?.first(where: { $0["code"] as? String == location.code }) else {
                throw FoxError.unavailable("Fox did not return a measurement for \(location.name)")
            }
            let updated = FoxLocation(code: location.code, name: location.name, server: location.server,
                                      pingMS: measured["ping_ms"] as? Int,
                                      pingError: measured["error"] as? String)
            if let index = results.firstIndex(where: { $0.code == updated.code }) { results[index] = updated }
            await onResult(updated)
        }
        return results
    }
    public func select(_ code: String) async throws {
        guard code == "fastest" || (code.count == 2 && code.unicodeScalars.allSatisfy({ (65...90).contains($0.value) })) else { throw FoxError.unavailable("Choose a Fox location") }
        _ = try await request("location", method: "POST", body: ["country": code])
    }
    public func power(_ on: Bool) async throws { _ = try await request("power", method: "POST", body: ["on": on]) }
    public func egressAddresses() async throws -> [String] {
        let state = try await request("status")
        guard let upstream = (state["proxy"] as? [String: Any])?["upstream"] as? String,
              let host = URL(string: "https://\(upstream)")?.host else {
            throw FoxError.unavailable("Fox has no active upstream to exclude from Full Tunnel")
        }
        var hosts = [host, "vpn.mozilla.org", "api.accounts.firefox.com", "oauth.accounts.firefox.com", "firefox.settings.services.mozilla.com"]
        // The local bootstrap SOCKS is itself carried by Xray. Its remote
        // endpoint must bypass TUN or the connection loops back into itself.
        let bootstrap = dataDirectory.appendingPathComponent("bootstrap/xray.json")
        let hasBootstrap = FileManager.default.fileExists(atPath: bootstrap.path)
        if hasBootstrap {
            guard let config = try JSONSerialization.jsonObject(with: Data(contentsOf: bootstrap)) as? [String: Any],
                  let outbounds = config["outbounds"] as? [[String: Any]],
                  let addresses = outbounds.compactMap({ outbound -> String? in
                      guard outbound["protocol"] as? String == "vless",
                            let settings = outbound["settings"] as? [String: Any],
                            let servers = settings["vnext"] as? [[String: Any]] else { return nil }
                      return servers.first?["address"] as? String
                  }).first, !addresses.isEmpty else {
                throw FoxError.unavailable("Cannot read the local Fox bootstrap endpoint")
            }
            hosts.append(addresses)
        }
        return try await Task.detached {
            var addresses = Set<String>()
            for (index, name) in hosts.enumerated() {
                let found = Self.resolve(name)
                if (index == 0 || (hasBootstrap && index == hosts.count - 1)) && found.isEmpty {
                    throw FoxError.unavailable("Cannot resolve an active Fox transport for Full Tunnel")
                }
                addresses.formUnion(found)
            }
            return addresses.sorted()
        }.value
    }
    private nonisolated static func resolve(_ hostname: String) -> [String] {
        var hints = addrinfo(), result: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(hostname, nil, &hints, &result) == 0, let first = result else { return [] }
        defer { freeaddrinfo(first) }
        var addresses = Set<String>(), current: UnsafeMutablePointer<addrinfo>? = first
        while let record = current {
            defer { current = record.pointee.ai_next }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(record.pointee.ai_addr, record.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                addresses.insert(String(cString: buffer))
            }
        }
        return Array(addresses)
    }
    public func signIn(email: String, password: String) async throws -> FoxSignIn {
        try await ensureStarted()
        return try decodeSignIn(await request("signin", method: "POST", body: ["email": email, "password": password]))
    }
    public func signInState(_ id: String) async throws -> FoxSignIn { try decodeSignIn(await request("signin/\(id)")) }
    public func answer(_ id: String, value: String) async throws -> FoxSignIn {
        try decodeSignIn(await request("signin/\(id)", method: "POST", body: ["value": value]))
    }
    private func decodeSignIn(_ value: [String: Any]) throws -> FoxSignIn {
        let result = try JSONDecoder().decode(FoxSignIn.self, from: JSONSerialization.data(withJSONObject: value))
        if result.step == "done", let id = result.accountID {
            // Upstream optionally remembers an encrypted account password.
            // V2Dex retains refresh tokens only and requests sign-in if revoked.
            let file = dataDirectory.appendingPathComponent("accounts/\(id)/credentials.json")
            var credentials = try Self.readJSON(file); credentials.removeValue(forKey: "password")
            try Self.writePrivateJSON(credentials, to: file)
        }
        return result
    }
    public func shutdown() {
        startup?.cancel(); startup = nil
        try? input?.fileHandleForWriting.close(); input = nil
        process?.terminate(); process = nil; token = ""
    }
    private static func readJSON(_ url: URL) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { throw FoxError.unavailable("Invalid Fox state") }
        return value
    }
    private static func writePrivateJSON(_ value: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
