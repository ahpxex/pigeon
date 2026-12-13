import Darwin
import Foundation

/// This Mac's addresses a phone on the same network could reach, for the
/// pairing code's `lan` hint (Bonjour is the main way phones find the
/// Mac; the hint covers networks where multicast doesn't get through).
///
/// Only Wi-Fi and Ethernet (`en*`): VPN and proxy tunnels (`utun*`, e.g.
/// a TUN-mode proxy's fake-IP range), virtual machines' host bridges
/// (`bridge100`…), AirDrop's `awdl` and loopback are no use to a phone.
enum LocalAddresses {
    enum Address: Equatable {
        case v4(String)
        case v6(String)

        func hostPort(_ port: UInt16) -> String {
            switch self {
            case .v4(let host): return "\(host):\(port)"
            case .v6(let host): return "[\(host)]:\(port)"
            }
        }
    }

    static func current(limit: Int = 4) -> [Address] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var v4: [Address] = []
        var v6: [Address] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.ifa_addr else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let text = String(cString: host)
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                // Link-local (no DHCP answer): unreachable from a phone.
                if !text.hasPrefix("169.254.") { v4.append(.v4(text)) }
            case AF_INET6:
                // Global and unique-local only; link-local needs a scope
                // the phone can't name.
                if !text.lowercased().hasPrefix("fe80"), !text.contains("%") { v6.append(.v6(text)) }
            default:
                break
            }
        }
        return Array((v4 + v6).prefix(limit))
    }
}
