import AppKit
import Foundation
import SystemConfiguration
import IOKit

public enum RouterConnection: String, Codable, CaseIterable, Sendable {
    case automatic, wifi, usb
    public var title: String {
        switch self { case .automatic: return "Automatic"; case .wifi: return "Wi-Fi"; case .usb: return "USB" }
    }
}

public struct RouterSocksTarget: Equatable, Sendable {
    public let service: String
    public let interface: String
    public let host: String
}

final class MacSystemProxyController {
    private let networksetupPath = "/usr/sbin/networksetup"
    private let stateQueue = DispatchQueue(label: "V2DexCore.MacSystemProxyController")
    private var routerState: (target: RouterSocksTarget, original: ProxyState)?
    private var savedState: [String: ProxyState] = [:]

    func enableProxy(host: String, port: Int) throws {
        let services = try activeNetworkServices()
        let previousState = try Dictionary(uniqueKeysWithValues: services.map { service in
            (service, try currentState(for: service))
        })

        do {
            for service in services {
                try runNetworksetup(["-setwebproxy", service, host, String(port)])
                try runNetworksetup(["-setsecurewebproxy", service, host, String(port)])
                try runNetworksetup(["-setsocksfirewallproxy", service, host, String(port)])
                try runNetworksetup(["-setwebproxystate", service, "on"])
                try runNetworksetup(["-setsecurewebproxystate", service, "on"])
                try runNetworksetup(["-setsocksfirewallproxystate", service, "on"])
            }
            stateQueue.sync {
                savedState = previousState
            }
        } catch {
            try? restore(previousState)
            throw error
        }
    }

    func disableProxy() throws {
        let previousState = stateQueue.sync { savedState }
        defer {
            stateQueue.sync {
                savedState.removeAll()
            }
        }

        if previousState.isEmpty {
            try forceDisableAllProxies()
        } else {
            try restore(previousState)
        }
    }

    func forceDisableAllProxies() throws {
        let services = try activeNetworkServices()
        for service in services {
            try runNetworksetup(["-setwebproxystate", service, "off"])
            try runNetworksetup(["-setsecurewebproxystate", service, "off"])
            try runNetworksetup(["-setsocksfirewallproxystate", service, "off"])
            try runNetworksetup(["-setautoproxystate", service, "off"])
            try runNetworksetup(["-setproxyautodiscovery", service, "off"])
        }
    }

    func disableV2DexProxySettings() throws {
        let services = try primaryProxyCleanupServices()
        try runProxyCommands(services.flatMap { service in
            [
                ["-setwebproxystate", service, "off"],
                ["-setsecurewebproxystate", service, "off"],
                ["-setsocksfirewallproxystate", service, "off"]
            ]
        })
    }

    func enableV2DexProxySettings(host: String, port: Int) throws {
        try enableV2DexProxySettings(host: host, httpPort: port, socksPort: port)
    }

    func enableV2DexProxySettings(host: String, httpPort: Int, socksPort: Int) throws {
        let services = try primaryProxyCleanupServices()
        let httpPortValue = String(httpPort)
        let socksPortValue = String(socksPort)
        try runProxyCommands(services.flatMap { service in
            [
                ["-setwebproxy", service, host, httpPortValue],
                ["-setsecurewebproxy", service, host, httpPortValue],
                ["-setsocksfirewallproxy", service, host, socksPortValue],
                ["-setwebproxystate", service, "on"],
                ["-setsecurewebproxystate", service, "on"],
                ["-setsocksfirewallproxystate", service, "on"]
            ]
        })
    }

    func enableV2DexSocksOnlyProxySettings(host: String, socksPort: Int) throws {
        let services = try primaryProxyCleanupServices()
        let socksPortValue = String(socksPort)
        try runProxyCommands(services.flatMap { service in
            [
                ["-setsocksfirewallproxy", service, host, socksPortValue],
                ["-setwebproxystate", service, "off"],
                ["-setsecurewebproxystate", service, "off"],
                ["-setsocksfirewallproxystate", service, "on"]
            ]
        })
    }

    static func selectRouterTarget(connection: RouterConnection, primaryInterface: String,
                                   candidates: [(RouterSocksTarget, RouterConnection)]) -> RouterSocksTarget? {
        let matches = candidates.filter { connection == .automatic ? $0.0.interface == primaryInterface : $0.1 == connection }
        return matches.first(where: { $0.0.interface == primaryInterface })?.0 ?? matches.first?.0
    }

    private func isUSBInterface(_ name: String) -> Bool {
        if name.hasPrefix("feth") { return true }
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, name) else { return false }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        while entry != 0 {
            if IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 || IOObjectConformsTo(entry, "IOUSBDevice") != 0 {
                IOObjectRelease(entry); return true
            }
            var parent: io_registry_entry_t = 0
            let result = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry); entry = result == KERN_SUCCESS ? parent : 0
        }
        return false
    }

    func activeRouterSocksTarget(connection: RouterConnection = .automatic) throws -> RouterSocksTarget {
        guard let store = SCDynamicStoreCreate(nil, "V2Dex Router" as CFString, nil, nil),
              let route = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let primaryInterface = route["PrimaryInterface"] as? String,
              let keys = SCDynamicStoreCopyKeyList(store, "Setup:/Network/Service/[^/]+/Interface" as CFString) as? [String] else {
            throw MacSystemProxyControllerError.routerGatewayNotFound
        }
        func read(_ key: String) -> [String: Any]? { SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any] }
        var candidates: [(RouterSocksTarget, RouterConnection)] = []
        for key in keys.sorted() {
            let base = String(key.dropLast("/Interface".count))
            guard let interfaceSetup = read(key), let interface = interfaceSetup["DeviceName"] as? String,
                  let setup = read(base), setup["__INACTIVE__"] == nil,
                  let service = setup["UserDefinedName"] as? String, !service.isEmpty else { continue }
            // RNDIS publishes DHCP-fethNN as PrimaryService, while proxy
            // settings belong to a configured UUID service on that device.
            let stateBase = base.replacingOccurrences(of: "Setup:", with: "State:")
            let ipv4 = read(stateBase + "/IPv4")
                ?? read("State:/Network/Service/DHCP-\(interface)/IPv4")
                ?? (interface == primaryInterface ? route : nil)
            guard let host = ipv4?["Router"] as? String, isIPv4Address(host) else { continue }
            let addresses = (ipv4?["Addresses"] as? [String])
                ?? (read("State:/Network/Interface/\(interface)/IPv4")?["Addresses"] as? [String]) ?? []
            guard interface == primaryInterface || !addresses.isEmpty else { continue }
            let kind: RouterConnection = isUSBInterface(interface) ? .usb
                : interfaceSetup["Hardware"] as? String == "AirPort" ? .wifi : .automatic
            candidates.append((RouterSocksTarget(service: service, interface: interface, host: host), kind))
        }
        guard let target = Self.selectRouterTarget(connection: connection, primaryInterface: primaryInterface, candidates: candidates) else {
            throw MacSystemProxyControllerError.routerConnectionUnavailable(connection)
        }
        return target
    }

    func enableRouterSocksProxySettings(target: RouterSocksTarget, port: Int, connection: RouterConnection = .automatic) throws {
        guard try activeRouterSocksTarget(connection: connection) == target else {
            throw MacSystemProxyControllerError.routerGatewayNotFound
        }
        try disableRouterSocksProxySettings()
        let service = target.service
        let original = try currentState(for: service)
        guard !original.socks.authenticated else {
            throw MacSystemProxyControllerError.authenticatedRouterProxy(service)
        }
        routerState = (target, original)
        do {
            try runNetworksetup(["-setsocksfirewallproxy", service, target.host, String(port)])
            try runNetworksetup(["-setwebproxystate", service, "off"])
            try runNetworksetup(["-setsecurewebproxystate", service, "off"])
            try runNetworksetup(["-setsocksfirewallproxystate", service, "on"])
        } catch {
            try disableRouterSocksProxySettings()
            throw error
        }
    }

    func disableRouterSocksProxySettings() throws {
        guard let state = routerState else { return }
        let service = state.target.service
        var commands = [
            ["-setwebproxystate", service, state.original.web.enabled ? "on" : "off"],
            ["-setsecurewebproxystate", service, state.original.secureWeb.enabled ? "on" : "off"],
        ]
        let socks = state.original.socks
        commands.append(["-setsocksfirewallproxy", service, socks.host, String(socks.port)])
        commands.append(["-setsocksfirewallproxystate", service, socks.enabled ? "on" : "off"])
        try runProxyCommands(commands)
        routerState = nil
    }

    private func activeNetworkServices() throws -> [String] {
        let output = try runNetworksetup(["-listallnetworkservices"])
        return output
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("An asterisk") && !$0.hasPrefix("*") }
    }

    private func primaryProxyCleanupServices() throws -> [String] {
        let services = try activeNetworkServices()
        let wifiServices = services.filter { service in
            let name = service.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return name == "wi-fi" || name.hasPrefix("wi-fi ")
        }
        return wifiServices.isEmpty ? services : wifiServices
    }

    private func isIPv4Address(_ value: String) -> Bool {
        let octets = value.split(separator: ".")
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { octet in
            guard let number = Int(octet), number >= 0, number <= 255 else { return false }
            return String(number) == String(octet) || octet == "0"
        }
    }

    private func currentState(for service: String) throws -> ProxyState {
        ProxyState(
            web: try proxyRecord(for: service, kind: .web),
            secureWeb: try proxyRecord(for: service, kind: .secureWeb),
            socks: try proxyRecord(for: service, kind: .socks)
        )
    }

    private func restore(_ states: [String: ProxyState]) throws {
        for (service, state) in states {
            try restore(state.web, service: service)
            try restore(state.secureWeb, service: service)
            try restore(state.socks, service: service)
        }
    }

    private func restore(_ record: ProxyRecord, service: String) throws {
        let host = record.host.isEmpty ? "127.0.0.1" : record.host
        switch record.kind {
        case .web:
            try runNetworksetup(["-setwebproxy", service, host, String(record.port)])
            try runNetworksetup(["-setwebproxystate", service, record.enabled ? "on" : "off"])
        case .secureWeb:
            try runNetworksetup(["-setsecurewebproxy", service, host, String(record.port)])
            try runNetworksetup(["-setsecurewebproxystate", service, record.enabled ? "on" : "off"])
        case .socks:
            try runNetworksetup(["-setsocksfirewallproxy", service, host, String(record.port)])
            try runNetworksetup(["-setsocksfirewallproxystate", service, record.enabled ? "on" : "off"])
        }
    }

    private func proxyRecord(for service: String, kind: ProxyKind) throws -> ProxyRecord {
        let output = try runNetworksetup([kind.getArgument, service])
        let parsed = parseProxyOutput(output)
        return ProxyRecord(
            kind: kind,
            enabled: parsed.enabled,
            host: parsed.host,
            port: parsed.port,
            authenticated: parsed.authenticated
        )
    }

    private func parseProxyOutput(_ output: String) -> (enabled: Bool, host: String, port: Int, authenticated: Bool) {
        var enabled = false
        var host = ""
        var port = 0
        var authenticated = false

        for line in output.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)

            switch key {
            case "Enabled":
                enabled = value.caseInsensitiveCompare("Yes") == .orderedSame
                    || value.caseInsensitiveCompare("On") == .orderedSame
            case "Server":
                host = value
            case "Authenticated Proxy Enabled":
                authenticated = value == "1" || value.caseInsensitiveCompare("Yes") == .orderedSame
            case "Port":
                port = Int(value) ?? 0
            default:
                break
            }
        }

        return (enabled, host, port, authenticated)
    }

    @discardableResult
    private func runNetworksetup(_ arguments: [String]) throws -> String {
        try runCommand(path: networksetupPath, arguments: arguments)
    }

    @discardableResult
    private func runCommand(path: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        process.waitUntilExit()

        let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errorOutput = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        guard process.terminationStatus == 0 else {
            throw MacSystemProxyControllerError.commandFailed(
                arguments: arguments,
                message: errorOutput.isEmpty ? output.trimmingCharacters(in: .whitespacesAndNewlines) : errorOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        return output
    }

    private func runProxyCommands(_ commands: [[String]]) throws {
        var errors: [String] = []
        for command in commands {
            do {
                try runNetworksetup(command)
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        if !errors.isEmpty {
            throw MacSystemProxyControllerError.cleanupFailed(messages: errors)
        }
    }
}

private struct ProxyState {
    let web: ProxyRecord
    let secureWeb: ProxyRecord
    let socks: ProxyRecord
}

private struct ProxyRecord {
    let kind: ProxyKind
    let enabled: Bool
    let host: String
    let port: Int
    let authenticated: Bool
}

private enum ProxyKind {
    case web
    case secureWeb
    case socks

    var getArgument: String {
        switch self {
        case .web:
            return "-getwebproxy"
        case .secureWeb:
            return "-getsecurewebproxy"
        case .socks:
            return "-getsocksfirewallproxy"
        }
    }
}

enum MacSystemProxyControllerError: LocalizedError {
    case commandFailed(arguments: [String], message: String)
    case cleanupFailed(messages: [String])
    case routerGatewayNotFound
    case routerConnectionUnavailable(RouterConnection)
    case authenticatedRouterProxy(String)

    var errorDescription: String? {
        switch self {
        case let .commandFailed(arguments, message):
            let detail = message.isEmpty ? "unknown error" : message
            return "macOS proxy update failed for \(arguments.joined(separator: " ")): \(detail)"
        case let .cleanupFailed(messages):
            return "macOS proxy cleanup failed: \(messages.joined(separator: "; "))"
        case .routerGatewayNotFound:
            return "Could not detect the active network service and its IPv4 router."
        case .routerConnectionUnavailable(let connection):
            return "No connected \(connection.title) network with an IPv4 router is available."
        case let .authenticatedRouterProxy(service):
            return "An authenticated SOCKS proxy is already configured for \(service)."
        }
    }
}
