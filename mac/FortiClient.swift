import CommonCrypto
import Foundation

struct FortiClientProfile: Equatable {
    var name: String
    var server: String
    var port: Int
    var user: String
    var warnInvalidCert: Bool

    var hostURL: String {
        if port > 0 && port != 443 {
            return "https://\(server):\(port)"
        }
        return "https://\(server)"
    }
}

/// 读取 FortiClient 的 SSL VPN 配置并协助迁移到 openconnect（--protocol=fortinet）。
/// 不再启动 FortiClient.app，也不再调用 Node / guimessenger_jyp.node。
enum FortiClient {
    static let profilePlist = "/Library/Application Support/Fortinet/FortiClient/conf/vpn.plist"

    static var credentialPath: String {
        ConfigStore.directory.appendingPathComponent("credentials/forticlient").path
    }

    static func hasLogin() -> Bool { savedLogin() != nil }

    static func savedLogin() -> VPNCredential? {
        Credentials.load(file: credentialPath)
    }

    static func sslProfiles() -> [FortiClientProfile] {
        let url = URL(fileURLWithPath: profilePlist)
        guard let data = try? Data(contentsOf: url),
              let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let profiles = root["Profiles"] as? [String: Any] else {
            return []
        }
        return profiles.keys.sorted().compactMap { key in
            guard let item = profiles[key] as? [String: Any],
                  integer(item["VpnType"]) == 0 else {
                return nil
            }
            let server = (item["Server"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !server.isEmpty else { return nil }
            let port = integer(item["ServerPort"]) ?? 443
            let user = (item["User"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let warnInvalid = (integer(item["WarnInvalidServerCertificate"]) ?? 0) != 0
            return FortiClientProfile(
                name: key,
                server: server,
                port: port > 0 ? port : 443,
                user: user,
                warnInvalidCert: warnInvalid
            )
        }
    }

    static func parseHostPort(_ raw: String) -> (host: String, port: Int)? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let schemeRange = text.range(of: "://") {
            text = String(text[schemeRange.upperBound...])
        }
        if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }
        let host: String
        let port: Int
        if let colon = text.lastIndex(of: ":") {
            host = String(text[..<colon])
            guard let parsedPort = Int(text[text.index(after: colon)...]), (1...65535).contains(parsedPort) else {
                return nil
            }
            port = parsedPort
        } else {
            host = text
            port = 443
        }
        guard !host.isEmpty,
              !host.hasPrefix("-"),
              host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }) else {
            return nil
        }
        return (host, port)
    }

    static func spkiPin(fromPublicKeyPEM pem: String) -> String? {
        let base64 = pem
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("-----") }
            .joined()
        guard !base64.isEmpty, let der = Data(base64Encoded: base64) else { return nil }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        der.withUnsafeBytes { buffer in
            if let base = buffer.baseAddress {
                _ = CC_SHA256(base, CC_LONG(buffer.count), &digest)
            }
        }
        return "pin-sha256:" + Data(digest).base64EncodedString()
    }

    static func fetchServerCertPin(host: String) -> String? {
        guard let target = parseHostPort(host) else { return nil }
        let sClient = Shell.run(
            "/usr/bin/openssl",
            ["s_client", "-connect", "\(target.host):\(target.port)", "-servername", target.host],
            stdin: Data(),
            timeout: 8
        )
        let output = sClient.stdout + "\n" + sClient.stderr
        guard let start = output.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = output.range(of: "-----END CERTIFICATE-----", range: start.lowerBound..<output.endIndex) else {
            return nil
        }
        let certPEM = String(output[start.lowerBound..<end.upperBound]) + "\n"
        let pubkey = Shell.run(
            "/usr/bin/openssl",
            ["x509", "-pubkey", "-noout"],
            stdin: Data(certPEM.utf8),
            timeout: 5
        )
        guard pubkey.ok else { return nil }
        return spkiPin(fromPublicKeyPEM: pubkey.stdout)
    }

    static func extractServerCertHint(from logText: String) -> String? {
        guard let range = logText.range(of: "pin-sha256:[A-Za-z0-9+/=]+", options: .regularExpression) else {
            return nil
        }
        return String(logText[range])
    }

    /// 如果旧的 FortiClient 系统 VPN 隧道还在连接，先尝试用 scutil 断开，不拉起 FortiClient.app。
    @discardableResult
    static func disconnectLegacyIfRunning() -> Bool {
        let status = Engine.systemVPNStatus("VPN")
        if status != "Connected" { return true }
        _ = Shell.run("/usr/sbin/scutil", ["--nc", "stop", "VPN"], timeout: 8)
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if Engine.systemVPNStatus("VPN") != "Connected" { return true }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return Engine.systemVPNStatus("VPN") != "Connected"
    }

    /// 迁移旧版 credentials/forticlient：若 host 还是配置名（不含 . 或 :），改为实际服务器 URL，保留账号和密码。
    static func migrateCredentialIfNeeded(hostURL: String) {
        guard let saved = savedLogin(),
              !saved.host.contains("."),
              !saved.host.contains(":") else {
            return
        }
        try? Credentials.update(file: credentialPath, host: hostURL, user: saved.user, newPassword: nil)
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        return nil
    }
}
