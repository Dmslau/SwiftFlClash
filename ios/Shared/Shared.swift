import Foundation

enum Shared {
    static let messageSession = "session"
    static let messageMemory = "memory"
    static let noticeURL = "url"

    /// The Core's home, which the app and the packet tunnel both read.
    static func home() throws -> URL {
        let home = try container().appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    /// Kept short: a Unix socket address holds 103 bytes.
    static func socket() throws -> URL { try container().appendingPathComponent("c.sock") }

    static func systemDNS() -> [String] {
        var buffer = [CChar](repeating: 0, count: 512)
        guard flc_system_dns(&buffer, buffer.count) > 0 else { return [] }
        return String(cString: buffer).split(separator: ",").map(String.init)
    }

    /// The session the tunnel leaves for the app, in case a provider message goes unanswered.
    static func savedSession() -> [String: Any]? {
        guard let home = try? home(),
            let data = try? Data(contentsOf: home.appendingPathComponent("session.json")),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            json["path"] is String, json["token"] is String
        else { return nil }
        return json
    }

    static func writeSession(_ session: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(session), let home = try? home(),
            let data = try? JSONSerialization.data(withJSONObject: session) else { return }
        try? data.write(to: home.appendingPathComponent("session.json"), options: .atomic)
    }

    static func clearSession() {
        guard let home = try? home() else { return }
        try? FileManager.default.removeItem(at: home.appendingPathComponent("session.json"))
    }

    /// The tunnel's memory as last sampled, in case a provider message goes unanswered.
    static func savedMemory() -> [String: Any]? {
        guard let home = try? home(),
            let data = try? Data(contentsOf: home.appendingPathComponent("memory.json")),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            json["footprint"] is NSNumber
        else { return nil }
        return json
    }

    static func writeMemory(_ memory: [String: Int]) {
        guard JSONSerialization.isValidJSONObject(memory), let home = try? home(),
            let data = try? JSONSerialization.data(withJSONObject: memory) else { return }
        try? data.write(to: home.appendingPathComponent("memory.json"), options: .atomic)
    }

    private static func container() throws -> URL {
        let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String ?? ""
        var candidates = [group]
        for candidate in entitlementGroups() + profileGroups()
        where !candidate.isEmpty && !candidates.contains(candidate) {
            candidates.append(candidate)
        }
        for candidate in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: candidate) {
                return url
            }
        }
        throw CoreError("App Group \(candidates.joined(separator: ",")) is unavailable")
    }

    /// The groups this process's own signature grants, which is what the system checks.
    private static func entitlementGroups() -> [String] {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard flc_entitlement_groups(&buffer, buffer.count) > 0 else { return [] }
        return String(cString: buffer).split(separator: ",").map(String.init).sorted()
    }

    /// Re-signing an IPA grants the groups of the signer's profile and leaves the one in Info.plist behind.
    private static func profileGroups() -> [String] {
        guard let file = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            let data = try? Data(contentsOf: file),
            let start = data.range(of: Data("<?xml".utf8)),
            let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
            let plist = try? PropertyListSerialization.propertyList(
                from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
            let entitlements = plist["Entitlements"] as? [String: Any]
        else { return [] }
        return (entitlements["com.apple.security.application-groups"] as? [String] ?? []).sorted()
    }
}

/// What `encodeTunnelOptions` in lib/core/ios/tunnel_options.dart wrote for the packet tunnel.
struct TunnelOptions: Decodable {
    static let key = "options"
    let mtu: Int
    let congestionController: String
    let includedRoutes: [String]
    let excludedRoutes: [String]
    let reflect: Bool?

    /// Loon's `[IP Rewrite] 10.7.0.1 = reflect`; on unless the switch is off or an older build saved no key.
    var loopback: Bool { reflect ?? true }
}

/// Whether apps reach services on the phone through `10.7.0.1`, kept in the app's defaults for the settings toggle.
enum Loopback {
    private static let key = "reflectLoopback"

    static var isWanted: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    static func want(_ on: Bool) { UserDefaults.standard.set(on, forKey: key) }
}

struct CoreError: LocalizedError, CustomNSError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: errorDescription ?? ""] }
}
