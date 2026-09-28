import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Адрес телефона в домашней сети — чтобы показать его на экране.
public enum LocalAddress {
    /// IPv4 интерфейса Wi-Fi (en0 на iPhone и iPad); если его нет — первый
    /// частный адрес любого поднятого интерфейса (симулятор живёт в сети Mac).
    public static func ipv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var candidates: [(name: String, address: String)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard TransferSecurity.isLocal(text), !text.hasPrefix("127.") else { continue }
            candidates.append((String(cString: entry.ifa_name), text))
        }
        // Wi-Fi, затем проводная сеть Mac, затем что угодно, кроме link-local.
        if let wifi = candidates.first(where: { $0.name == "en0" }) { return wifi.address }
        if let wired = candidates.first(where: { $0.name.hasPrefix("en") && !$0.address.hasPrefix("169.254.") }) { return wired.address }
        return candidates.first(where: { !$0.address.hasPrefix("169.254.") })?.address ?? candidates.first?.address
    }

    /// Имя устройства в сети Bonjour: «Maxs-iPhone.local». nil — если система
    /// не отдаёт имя (тогда остаётся адрес IP).
    public static func bonjourHostName() -> String? {
        let name = ProcessInfo.processInfo.hostName.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !name.isEmpty, name != "localhost", !name.contains(":"),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) else { return nil }
        if name.hasSuffix(".local") { return name }
        // Имя без домена — это имя в .local; с чужим доменом — не наше дело.
        return name.contains(".") ? nil : name + ".local"
    }
}
