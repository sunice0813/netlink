import Darwin
import Foundation

/// Resolve only synthetic endpoints. Leave normal DNS, IPv6 and split DNS to OpenConnect.
enum VPNEndpoint {
    typealias Query = (String, [String]) -> String

    enum Decision: Equatable {
        case system
        case override(String)
        case unavailable
    }

    static func ipv4(_ value: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, value, &address) == 1
    }

    static func synthetic(_ value: String) -> Bool {
        ipv4(value) && (value.hasPrefix("198.18.") || value.hasPrefix("198.19."))
    }

    static func query(_ path: String, _ arguments: [String]) -> String {
        let result = Shell.run(path, arguments, timeout: 4)
        return result.ok ? result.stdout : ""
    }

    /// A static interface may have no DHCP lease. Restrict fallback to the
    /// matching scoped resolver; never use DNS from a different VPN service.
    static func scopedDNS(_ output: String, device: String) -> [String] {
        guard let scoped = output.components(separatedBy: "DNS configuration (for scoped queries)").dropFirst().first
        else { return [] }
        return scoped.components(separatedBy: "resolver #").filter { $0.contains("(\(device))") }
            .flatMap { block in
                block.split(separator: "\n").compactMap { line -> String? in
                    let parts = line.split(whereSeparator: \.isWhitespace)
                    guard parts.count == 3, parts[0].hasPrefix("nameserver[") else { return nil }
                    return String(parts[2])
                }
            }
    }

    static func resolve(_ endpoint: String, run: Query = query, log: (String) -> Void) -> Decision {
        let url = endpoint.contains("://") ? endpoint : "https://" + endpoint
        guard let host = URLComponents(string: url)?.host, !ipv4(host),
              host.contains("."), host.range(of: "^[a-zA-Z0-9][a-zA-Z0-9.-]*$", options: .regularExpression) != nil
        else { return .system }

        let output = run("/usr/bin/dscacheutil", ["-q", "host", "-a", "name", host])
        let addresses = output.split(separator: "\n").compactMap { row -> String? in
            let fields = row.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0] == "ip_address:" else { return nil }
            return String(fields[1])
        }
        guard let fake = addresses.first(where: synthetic) else { return .system }
        log("[DNS] \(host) → \(fake) (Fake IP)")

        // Re-read the active physical interfaces on every launch, including watchdog retries.
        // Never send private queries to hard-coded public resolvers.
        let nwi = run("/usr/sbin/scutil", ["--nwi"])
        let interfaces = nwi.split(separator: "\n").first { $0.hasPrefix("Network interfaces:") }?
            .split(separator: " ").dropFirst(2).map(String.init) ?? []
        var tried = Set<String>()
        for device in interfaces where device.range(of: "^en[0-9]+$", options: .regularExpression) != nil {
            func option(_ key: String) -> String {
                run("/usr/sbin/ipconfig", ["getoption", device, key]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let router = option("router")
            var servers = option("domain_name_server").split { $0.isWhitespace || $0 == "," }.map(String.init)
            if servers.isEmpty {
                servers = scopedDNS(run("/usr/sbin/scutil", ["--dns"]), device: device)
            }
            for dns in servers + [router] where ipv4(dns) && !synthetic(dns) && tried.insert(dns).inserted {
                let response = run("/usr/bin/dig", ["@"+dns, host, "A", "+short", "+time=2", "+tries=1"])
                let records = response.split(whereSeparator: \.isNewline).map(String.init)
                guard let ip = records.first(where: { ipv4($0) && !synthetic($0) && $0 != "0.0.0.0" && !$0.hasPrefix("127.") }) else {
                    if tried.count >= 4 { return .unavailable }
                    continue
                }
                log("[DNS] \(device) DNS=\(dns) \(host) → \(ip)")
                let route = run("/sbin/route", ["-n", "get", ip])
                let fields = route.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace) }
                func field(_ name: String) -> String? {
                    fields.first { $0.first == Substring(name) }?.last.map(String.init)
                }
                if field("destination:") == ip, field("interface:") == device,
                   let old = field("gateway:"), ipv4(old), ipv4(router), old != router {
                    log("[Route] \(ip) via \(old), \(device) router=\(router)")
                }
                return .override("\(host):\(ip)")
            }
        }
        return .unavailable
    }
}
