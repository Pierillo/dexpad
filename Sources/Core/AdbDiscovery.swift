import Foundation
import Darwin

public struct AdbService: Identifiable, Equatable, Hashable {
    public let name: String, host: String, port: Int, pairing: Bool
    public var id: String { (pairing ? "pair:" : "connect:") + name }
    /// Stable prefix across Android Wireless Debugging port rotations (e.g. "adb-R5CY1234-" from "adb-R5CY1234-AbCdEf").
    public var servicePrefix: String { AdbDiscovery.servicePrefix(for: name) }
    public init(name: String, host: String, port: Int, pairing: Bool) {
        self.name = name; self.host = host; self.port = port; self.pairing = pairing
    }
}

/// Bonjour callbacks are scheduled on the main run loop. Pairing and TLS I/O
/// stay on background threads; the browser never blocks the UI run loop.
public final class AdbDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    public var onChange: (([AdbService]) -> Void)?
    public var onError: (() -> Void)?
    private var browsers: [NetServiceBrowser] = []
    private var resolving: [String: NetService] = [:]
    private var retries: [String: Int] = [:]
    private var generation = 0
    public private(set) var services: [AdbService] = []
    public var connectServices: [AdbService] { services.filter { !$0.pairing } }
    public var pairingServices: [AdbService] { services.filter(\.pairing) }

    public static func servicePrefix(for name: String) -> String {
        guard name.hasPrefix("adb-"), let lastDash = name.lastIndex(of: "-") else { return name }
        let prefix = String(name[...lastDash])
        // Ensure we have at least "adb-<serial>-" (not just "adb-")
        return prefix.count > 4 ? prefix : name
    }

    public func start() {
        guard browsers.isEmpty else { return }
        generation &+= 1
        for type in ["_adb-tls-pairing._tcp.", "_adb-tls-connect._tcp."] {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browsers.append(browser)
            browser.searchForServices(ofType: type, inDomain: "local.")
        }
    }

    public func stop() {
        generation &+= 1
        browsers.forEach { $0.stop() }; browsers = []
        resolving.values.forEach { $0.stop() }; resolving = [:]
        retries = [:]
        services = []
        onChange?([])
    }

    public func restart() {
        stop()
        start()
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        let key = service.type + service.name
        resolving[key]?.stop()
        resolving[key] = service
        retries[key] = 0
        service.delegate = self
        service.resolve(withTimeout: 8)
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let key = service.type + service.name
        resolving.removeValue(forKey: key)?.stop()
        retries.removeValue(forKey: key)
        services.removeAll { $0.name == service.name && $0.pairing == service.type.contains("pairing") }
        onChange?(services)
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        onError?()
    }

    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let key = sender.type + sender.name
        guard resolving[key] === sender else { return }
        sender.stop()
        let attempt = (retries[key] ?? 0) + 1
        guard attempt <= 3 else {
            resolving.removeValue(forKey: key)
            retries.removeValue(forKey: key)
            return
        }
        retries[key] = attempt
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 * Double(attempt)) { [weak self] in
            guard let self, self.generation == gen, self.resolving[key] === sender else { return }
            sender.resolve(withTimeout: 8)
        }
    }

    public func netServiceDidResolveAddress(_ sender: NetService) {
        let key = sender.type + sender.name
        guard resolving[key] === sender, sender.port > 0 else { return }
        retries.removeValue(forKey: key)
        guard let host = Self.bestHost(from: sender.addresses ?? []) else { return }
        let service = AdbService(name: sender.name, host: host, port: sender.port, pairing: sender.type.contains("pairing"))
        services.removeAll { $0.id == service.id }
        services.append(service)
        services.sort { $0.name < $1.name }
        onChange?(services)
    }

    /// Prefer routable IPv4 (skipping 169.254.x.x / 127.x.x.x), then routable IPv6 (skipping fe80:: / ::1),
    /// falling back to link-local only if no routable address is advertised.
    static func bestHost(from addresses: [Data]) -> String? {
        var routableV4: [String] = []
        var routableV6: [String] = []
        var fallback: [String] = []
        for data in addresses {
            guard data.count >= 2 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = data.withUnsafeBytes { raw -> Int32 in
                guard let address = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return -1 }
                return getnameinfo(address, socklen_t(data.count), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST)
            }
            guard result == 0 else { continue }
            let ip = String(cString: buffer)
            let family = Int32(data[1])
            if family == AF_INET {
                if ip.hasPrefix("169.254.") || ip.hasPrefix("127.") { fallback.append(ip) }
                else { routableV4.append(ip) }
            } else if family == AF_INET6 {
                let lower = ip.lowercased()
                if lower.hasPrefix("fe80:") || lower == "::1" { fallback.append(ip) }
                else { routableV6.append(ip) }
            }
        }
        return routableV4.first ?? routableV6.first ?? fallback.first
    }
}
