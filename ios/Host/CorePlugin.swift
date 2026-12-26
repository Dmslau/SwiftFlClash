import Flutter
import Network
import NetworkExtension
import WidgetKit

/// What lib/core/ios/tunnel.dart calls: the Core in this process and the packet tunnel's lifecycle.
@MainActor
final class CorePlugin {
    private static let startTimeout: TimeInterval = 60
    private static let stopTimeout: TimeInterval = 15
    private static let startAttempts = 3
    private let channel: FlutterMethodChannel
    private let monitor = NWPathMonitor()
    private let installer = CertificateInstaller()
    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    /// What the status notifications say about the start in flight; a start that fails in under a poll interval
    /// goes connecting -> disconnected between two reads of `connection.status`, and only the reports see it.
    private var attempt: Attempt?

    private final class Attempt {
        let connection: NEVPNConnection
        var connecting = false
        var ended = false
        var error: Error?

        init(_ connection: NEVPNConnection) {
            self.connection = connection
        }
    }

    init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(name: "com.follow.clash/ios_core", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            Task { @MainActor in
                do { result(try await self?.handle(call.method, call.arguments)) } catch {
                    result(FlutterError(code: "ios_core", message: error.localizedDescription, details: nil))
                }
            }
        }
    }

    private func handle(_ method: String, _ arguments: Any?) async throws -> Any? {
        switch method {
        case "homePath": return try Shared.home().path
        case "startCore": try startCore()
        case "systemDns": return Shared.systemDNS()
        case "watch": watch()
        case "certificateTrust": return try await certificateTrust(arguments)
        case "installCertificate":
            guard let certificate = arguments as? FlutterStandardTypedData else { throw CoreError("no certificate") }
            try await installer.open(certificate.data)
        case "status": return Self.name(try await loaded()?.connection.status ?? .invalid)
        case "diagnostic": return Shared.diagnostic() ?? ""
        case "start": try await start(options: arguments as? String)
        case "stop": try await stop()
        case "alwaysOn": return OnDemand.isWanted
        case "setAlwaysOn":
            manager = nil
            try await OnDemand.want(arguments as? Bool ?? false, loaded())
        case "setStyle": WindowStyle.set(arguments as? String)
        case "askNotifications": try await ScriptNoticeCenter.shared.ask()
        case "keepAwake": BackgroundTime.take()
        case Shared.messageSession, Shared.messageMemory: return try await ask(method)
        default: return FlutterMethodNotImplemented
        }
        return nil
    }

    /// The name of a Dart `MitmTrust`. An installed root passes the basic policy at once, and the SSL one only
    /// after the user turns on full trust.
    private func certificateTrust(_ arguments: Any?) async throws -> String {
        guard let map = arguments as? [String: Any], let host = map["host"] as? String,
              let leaf = map["leaf"] as? FlutterStandardTypedData, let ca = map["ca"] as? FlutterStandardTypedData
        else { throw CoreError("certificateTrust: bad arguments") }
        let chain = [leaf.data, ca.data]
        return try await Task.detached {
            let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard certificates.count == chain.count else { throw CoreError("the certificate cannot be read") }
            func passes(_ policy: SecPolicy) throws -> Bool {
                var trust: SecTrust?
                guard SecTrustCreateWithCertificates(certificates as CFArray, policy, &trust) == errSecSuccess,
                      let trust
                else { throw CoreError("the certificate cannot be checked") }
                return SecTrustEvaluateWithError(trust, nil)
            }
            if try passes(SecPolicyCreateSSL(true, host as CFString)) { return "ready" }
            return try passes(SecPolicyCreateBasicX509()) ? "untrusted" : "notInstalled"
        }.value
    }

    private func startCore() throws {
        // The app has no 50 MiB limit, unlike the extension the Core's defaults are for.
        var options = ConcordIosOptions(worker_threads: 4, memory_limit: 1 << 30, memory_safety_margin: 128 << 20)
        ScriptHost.install()
        guard concord_start(&options) == 0 else { throw CoreError("the Core did not start") }
    }

    private func watch() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let connection = note.object as? NEVPNConnection else { return }
            Task { @MainActor in await self?.report(connection) }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let state: [String: Any] = [
                "wifi": path.usesInterfaceType(.wifi) || path.availableInterfaces.contains { $0.type == .wifi },
                "vpn": path.usesInterfaceType(.other),
            ]
            Task { @MainActor in self?.channel.invokeMethod("network", arguments: state) }
        }
        monitor.start(queue: .main)
    }

    private func report(_ connection: NEVPNConnection) async {
        let status = connection.status
        if let attempt = attempt, connection === attempt.connection {
            switch status {
            case .connecting: attempt.connecting = true
            case .disconnected where attempt.connecting: attempt.ended = true
            default: break
            }
        }
        let error = status == .disconnected ? await Self.lastError(connection) : nil
        if let attempt = attempt, connection === attempt.connection, status == .disconnected, let error = error {
            attempt.error = error
        }
        Shared.note("app: report \(status.rawValue), error \(error?.localizedDescription ?? "-")")
        channel.invokeMethod("status", arguments: [
            "status": Self.name(status), "error": error?.localizedDescription ?? NSNull(),
        ])
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadAllControls() }
    }

    private func loaded() async throws -> NETunnelProviderManager? {
        // The simulator has no VPN service to ask.
        #if !targetEnvironment(simulator)
        if manager == nil {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            let provider = Bundle.main.bundleIdentifier! + ".tunnel"
            manager = all.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == provider
            } ?? all.first
        }
        #endif
        return manager
    }

    private func start(options: String?) async throws {
        manager = nil
        let saved = try await loaded()
        let manager = saved ?? NETunnelProviderManager()
        if manager.connection.status == .connected { return await OnDemand.resume(manager) }
        let settings = NETunnelProviderProtocol()
        settings.providerBundleIdentifier = Bundle.main.bundleIdentifier! + ".tunnel"
        settings.serverAddress = "SwiftFlClash"
        settings.providerConfiguration = options.map { [TunnelOptions.key: $0] }
        let current = manager.protocolConfiguration as? NETunnelProviderProtocol
        // Saving the preferences and starting at once is what the VPN daemon tends to refuse; only save when
        // something actually changed, so the usual start skips that step altogether.
        let unchanged = saved != nil && manager.isEnabled && !manager.isOnDemandEnabled
            && manager.localizedDescription == "SwiftFlClash"
            && current?.providerBundleIdentifier == settings.providerBundleIdentifier
            && current?.serverAddress == settings.serverAddress
            && (current?.providerConfiguration?[TunnelOptions.key] as? String) == options
            && (manager.onDemandRules == nil) == !OnDemand.isWanted
        if !unchanged {
            manager.protocolConfiguration = settings
            manager.localizedDescription = "SwiftFlClash"
            manager.isEnabled = true
            manager.onDemandRules = OnDemand.rules
            manager.isOnDemandEnabled = false
            try await manager.saveToPreferences()
            // A manager saved for the first time starts only after it is loaded again.
            try await manager.loadFromPreferences()
        }
        self.manager = manager
        Shared.clearNote()
        Shared.clearSession()
        Shared.note("app: starting, options \(options?.count ?? -1) chars")
        // The VPN daemon can refuse the first start after the preferences were saved ("internal error"), or leave
        // it sitting in connecting while the provider never comes up; a fresh start, a moment later, gets through.
        // So an attempt that fails early is retried at once instead of being waited on until the timeout.
        try? await Task.sleep(nanoseconds: 500_000_000)
        var failure: Error?
        let connection = manager.connection
        for tries in 1...Self.startAttempts {
            let state = Attempt(connection)
            attempt = state
            let started = Date()
            let running: Bool
            do {
                try connection.startVPNTunnel()
                running = true
            } catch {
                running = false
                attempt = nil
                failure = error
                Shared.note("app: start attempt \(tries) refused, error \(error.localizedDescription)")
                await Self.settleStop(connection, quiet: 3)
            }
            if running {
                let outcome = await awaitStart(state, started)
                attempt = nil
                switch outcome {
                case .connected:
                    return await OnDemand.resume(manager)
                case .stopped(let error):
                    failure = error
                    Shared.note("app: start attempt \(tries) failed, error \(error?.localizedDescription ?? "-")")
                    await Self.settleStop(connection, quiet: 3)
                case .timedOut:
                    failure = CoreError("the tunnel did not start in \(Int(Self.startTimeout))s" + Self.note())
                    Shared.note("app: start attempt \(tries) timed out")
                    await Self.settleStop(connection, quiet: Self.stopTimeout)
                }
            }
            guard tries < Self.startAttempts else { break }
            Shared.note("app: retrying the start (\(tries + 1) of \(Self.startAttempts))")
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        attempt = nil
        if let failure { throw CoreError(failure.localizedDescription + Self.note()) }
        throw CoreError("the tunnel did not start in \(Int(Self.startTimeout))s" + Self.note())
    }

    private enum TunnelStart {
        case connected
        case stopped(Error?)
        case timedOut
    }

    /// Waits for the connection to settle. The deadline is "no news" rather than a fixed span: while the tunnel
    /// is still writing its stages it is booting, and a cold boot can take longer than a minute.
    /// A start that never reaches connecting within this long of the call has failed just as surely as one that
    /// came back to disconnected: the system only stalls without a word like that when the session is refused.
    private static let connectGrace: TimeInterval = 5

    private func awaitStart(_ state: Attempt, _ started: Date) async -> TunnelStart {
        let connection = state.connection
        var last: NEVPNStatus = .invalid
        var seen = Shared.diagnostic() ?? ""
        var lastNews = Date()
        var connecting = false
        while Date() < lastNews.addingTimeInterval(Self.startTimeout) {
            try? await Task.sleep(nanoseconds: 100_000_000)
            let status = connection.status
            if status != last {
                last = status
                Shared.note("app: status \(status.rawValue)")
            }
            if status == .connecting || state.connecting { connecting = true }
            switch status {
            case .connected: return .connected
            case .disconnected:
                if connecting || state.ended || state.connecting
                    || Date() >= started.addingTimeInterval(Self.connectGrace) {
                    var reason = state.error
                    if reason == nil { reason = await Self.lastError(connection) }
                    return .stopped(reason)
                }
            default: break
            }
            let now = Shared.diagnostic() ?? ""
            if now != seen {
                seen = now
                lastNews = Date()
            }
        }
        return .timedOut
    }

    /// Stops a start that went wrong and waits (at most [quiet] seconds) for the system to let it go before the
    /// next one, since a new start on a connection that is still winding down is refused.
    private static func settleStop(_ connection: NEVPNConnection, quiet: TimeInterval) async {
        connection.stopVPNTunnel()
        let deadline = Date().addingTimeInterval(quiet)
        while Date() < deadline, connection.status != .disconnected, connection.status != .invalid {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func stop() async throws {
        manager = nil
        guard let manager = try await loaded() else { return }
        try await OnDemand.pause(manager)
        let connection = manager.connection
        connection.stopVPNTunnel()
        let deadline = Date().addingTimeInterval(Self.stopTimeout)
        while connection.status != .disconnected && connection.status != .invalid {
            guard Date() < deadline else { throw CoreError("the tunnel did not stop in \(Int(Self.stopTimeout))s") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func ask(_ message: String) async throws -> Any? {
        guard let session = try await loaded()?.connection as? NETunnelProviderSession else {
            throw CoreError("no tunnel is configured")
        }
        Shared.note("app: ask '\(message)', status \(session.status.rawValue)")
        let reply: Data? = try await withCheckedThrowingContinuation { continuation in
            do {
                try session.sendProviderMessage(Data(message.utf8)) { continuation.resume(returning: $0) }
            } catch { continuation.resume(throwing: error) }
        }
        Shared.note("app: reply \(message) \(reply?.count ?? -1) bytes")
        if let reply { return try JSONSerialization.jsonObject(with: reply) }
        // The tunnel leaves its session in the App Group, so a dropped message does not keep the VPN down.
        if message == Shared.messageSession, let saved = Shared.savedSession() {
            Shared.note("app: no reply, using the session the tunnel saved")
            return saved
        }
        throw CoreError(Self.unanswered())
    }

    /// The tunnel's own account of why it stopped, when it left one.
    private static func unanswered() -> String {
        "the tunnel did not answer" + note()
    }

    private static func note() -> String {
        guard let note = Shared.diagnostic() else { return "" }
        var lines = note.split(separator: "\n").map { line -> String in
            let parts = line.split(separator: " ", maxSplits: 1)
            return parts.count == 2 ? String(parts[1]) : String(line)
        }
        while lines.count > 1 && lines.joined(separator: " | ").count > 1500 { lines.removeFirst() }
        return " [tunnel: " + lines.joined(separator: " | ") + "]"
    }

    private static func lastError(_ connection: NEVPNConnection) async -> Error? {
        await withCheckedContinuation { continuation in
            connection.fetchLastDisconnectError { continuation.resume(returning: $0) }
        }
    }

    private static func name(_ status: NEVPNStatus) -> String {
        switch status {
        case .connected, .reasserting: return "connected"
        case .connecting: return "connecting"
        case .disconnecting: return "disconnecting"
        default: return "disconnected"
        }
    }
}
