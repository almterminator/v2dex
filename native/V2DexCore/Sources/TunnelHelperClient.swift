import Darwin
import Foundation

/// The installed root daemon accepts only start/stop of V2Dex's generated TUN.
/// The socket is restricted to this macOS user; no administrator password is retained.
enum TunnelHelperClient {
    static let socketPath = "/var/run/com.alireza.v2dex.tunnel.sock"
    private static let servicePath = "/Library/LaunchDaemons/com.alireza.v2dex.tunnel.plist"

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: servicePath) ||
            FileManager.default.fileExists(atPath: socketPath)
    }

    static func start(configPath: String, logPath: String) throws -> Int32 {
        let reply = try request(["action": "start", "config_path": configPath, "log_path": logPath])
        guard let pid = reply["pid"] as? Int, pid > 0, pid <= Int(Int32.max) else {
            throw error("Helper did not return a TUN process ID")
        }
        return Int32(pid)
    }

    static func stop(pid: Int32) throws {
        _ = try request(["action": "stop", "pid": Int(pid)])
    }

    static func status() throws -> Int32? {
        let reply = try request(["action": "status"])
        guard let pid = reply["pid"] as? Int, pid > 0 else { return nil }
        return Int32(pid)
    }

    private static func request(_ message: [String: Any]) throws -> [String: Any] {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw error("Could not open TUN helper socket") }
        defer { Darwin.close(descriptor) }
        var timeout = timeval(tv_sec: 20, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) {
            Darwin.setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, $0,
                              socklen_t(MemoryLayout<timeval>.size))
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw error("TUN helper socket path is too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            target.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw error("TUN helper is unavailable (errno \(errno))") }
        var payload = try JSONSerialization.data(withJSONObject: message)
        payload.append(0x0A)
        try payload.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                guard written > 0 else { throw error("Could not send TUN command") }
                offset += written
            }
        }
        var answer = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while answer.count < 8192, !answer.contains(0x0A) {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count > 0 else { throw error("TUN helper did not respond") }
            answer.append(contentsOf: buffer.prefix(count))
        }
        guard let newline = answer.firstIndex(of: 0x0A),
              let reply = try JSONSerialization.jsonObject(with: answer.prefix(upTo: newline)) as? [String: Any] else {
            throw error("Invalid TUN helper response")
        }
        guard reply["ok"] as? Bool == true else {
            throw error(reply["error"] as? String ?? "TUN helper rejected the command")
        }
        return reply
    }

    private static func error(_ reason: String) -> NSError {
        NSError(domain: "V2DexTunnelHelper", code: 1,
                userInfo: [NSLocalizedDescriptionKey: reason])
    }
}
