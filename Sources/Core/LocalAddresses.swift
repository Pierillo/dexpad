import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct LocalAddress: Identifiable {
    public let interface: String
    public let address: String
    public var id: String { interface + " " + address }
    public static func all() -> [LocalAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var current = head, result = [LocalAddress]()
        while let item = current {
            defer { current = item.pointee.ifa_next }
            guard let addr = item.pointee.ifa_addr, item.pointee.ifa_flags & UInt32(IFF_UP) != 0, [AF_INET, AF_INET6].contains(Int32(addr.pointee.sa_family)) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            #if canImport(Darwin)
            let length = socklen_t(addr.pointee.sa_len)
            #else
            let length = socklen_t(Int32(addr.pointee.sa_family) == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
            #endif
            guard getnameinfo(addr, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            result.append(LocalAddress(interface: String(cString: item.pointee.ifa_name), address: String(cString: host)))
        }
        return result.sorted { $0.id < $1.id }
    }

    /// Best-effort IPv4 default gateway for Mobile Hotspot / Wi-Fi travel quick-connect.
    /// Queries BSD routing table when permitted (macOS / permissive sandbox), falling back to the
    /// active `en0` IPv4 subnet `.1` gateway address (always the host phone on Android Mobile Hotspot).
    public static func defaultGatewayIPv4() -> String? {
        #if canImport(Darwin)
        if let routeGateway = darwinRouteGatewayIPv4() { return routeGateway }
        #endif
        return wifiSubnetGatewayIPv4()
    }

    private static func wifiSubnetGatewayIPv4() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var current = head
        var fallback: String?
        while let item = current {
            defer { current = item.pointee.ifa_next }
            let flags = item.pointee.ifa_flags
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0,
                  let addr = item.pointee.ifa_addr, Int32(addr.pointee.sa_family) == AF_INET,
                  let maskAddr = item.pointee.ifa_netmask else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard (ip >> 16) != 0xa9fe, (ip >> 24) != 127 else { continue } // skip link-local & loopback
            let mask = maskAddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard mask != 0 && mask != 0xffffffff else { continue }
            let gw = (ip & mask) | 1
            guard gw != ip else { continue }
            let text = "\(gw >> 24).\((gw >> 16) & 0xff).\((gw >> 8) & 0xff).\(gw & 0xff)"
            let name = String(cString: item.pointee.ifa_name)
            if name == "en0" { return text }
            if fallback == nil && name.hasPrefix("en") { fallback = text }
        }
        return fallback
    }

    #if canImport(Darwin)
    /// Query BSD routing table via raw `sysctl` ABI constants (avoids `<net/route.h>`, which is unavailable on iOS SDK).
    private static func darwinRouteGatewayIPv4() -> String? {
        // CTL_NET=4, PF_ROUTE=17, protocol=0, AF_INET=2, NET_RT_FLAGS=2, RTF_GATEWAY=0x2
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, 2, 0x2]
        var needed = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0) == 0, needed > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: needed)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &needed, nil, 0) == 0 else { return nil }

        // Darwin 64-bit `struct rt_msghdr` layout:
        //   0: rtm_msglen (u16), 2: rtm_version (u8), 3: rtm_type (u8), 4: rtm_index (u16),
        //   8: rtm_flags (i32), 12: rtm_addrs (i32), total header size = 92 bytes.
        let rtmHeaderSize = 92
        let rtaDst: Int32 = 0x1
        let rtaGateway: Int32 = 0x2
        let align = MemoryLayout<UInt32>.size // Darwin routing socket rounds sockaddr up to 4 bytes

        func roundUp(_ len: Int) -> Int { len > 0 ? ((len - 1) | (align - 1)) + 1 : align }

        var offset = 0
        while offset + rtmHeaderSize <= needed {
            let msgLen = Int(UInt16(buffer[offset]) | (UInt16(buffer[offset + 1]) << 8))
            guard msgLen >= rtmHeaderSize, offset + msgLen <= needed else { break }
            let addrs = Int32(buffer[offset + 12]) | (Int32(buffer[offset + 13]) << 8)
                | (Int32(buffer[offset + 14]) << 16) | (Int32(buffer[offset + 15]) << 24)

            if (addrs & rtaDst) != 0 && (addrs & rtaGateway) != 0 {
                var saOffset = offset + rtmHeaderSize
                var dstIsDefault = false
                var gatewayIP: String?
                for bit in 0..<8 {
                    let mask: Int32 = 1 << bit
                    guard (addrs & mask) != 0 else { continue }
                    guard saOffset + 2 <= offset + msgLen else { break }
                    let saLen = Int(buffer[saOffset])
                    let saFamily = Int32(buffer[saOffset + 1])
                    if saFamily == AF_INET && saOffset + 8 <= offset + msgLen {
                        let a = buffer[saOffset + 4], b = buffer[saOffset + 5], c = buffer[saOffset + 6], d = buffer[saOffset + 7]
                        if mask == rtaDst && a == 0 && b == 0 && c == 0 && d == 0 {
                            dstIsDefault = true
                        } else if mask == rtaGateway && a != 0 && a != 127 {
                            gatewayIP = "\(a).\(b).\(c).\(d)"
                        }
                    }
                    saOffset += roundUp(saLen)
                }
                if dstIsDefault, let gatewayIP { return gatewayIP }
            }
            offset += msgLen
        }
        return nil
    }
    #endif
}
