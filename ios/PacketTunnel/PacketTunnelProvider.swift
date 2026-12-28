import Foundation
import Network
import NetworkExtension
import WidgetKit
import os

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    /// In the app: an extension may not carry frameworks of its own.
    private static let tailscaleLibrary = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Frameworks/ConcordTsnet.framework/ConcordTsnet").path

    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "tunnel", category: "tunnel")
    private let core = CoreSession()
    private let peak = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var pressure: DispatchSourceMemoryPressure?
    private var sampler: DispatchSourceTimer?
    private var monitor: NWPathMonitor?
    private var lastUplink: Uplink?
    private let pathQueue = DispatchQueue(label: "tunnel.path")
    private var options: TunnelOptions?
    private var coreIPv6 = true
    private var declaresIPv6 = false
    private var settingsUpdate: Task<Void, Never>?
    private var resolver: SystemResolver?
    private var session: [String: Any] = [:]
    private var encodedOptions: String?

    override func startTunnel(options: [String: NSObject]? = nil) async throws {
        Shared.clearSession()
        do {
            try await boot()
            reloadControl()
            log.notice("tunnel up, footprint \(flc_footprint())")
        } catch {
            log.error("start failed: \(error.localizedDescription, privacy: .public)")
            await shutDown()
            throw error
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        log.notice("stopping, reason \(reason.rawValue)")
        await shutDown()
    }

    /// The Core's clock stands still while the phone sleeps, so a cached address may be hours past its time.
    override func wake() {
        tell("network.reset")
        tell("dns.clearCache")
    }

    override func handleAppMessage(_ messageData: Data) async -> Data? {
        let message = String(decoding: messageData, as: UTF8.self)
        let reply: [String: Any]
        switch message {
        case Shared.messageSession:
            reply = await currentSession()
        case Shared.messageMemory:
            reply = [
                "footprint": Int(clamping: flc_footprint()),
                "peak": Int(clamping: peak.withLock { $0 }),
                "available": Int(clamping: os_proc_available_memory()),
            ]
        default:
            return nil
        }
        guard JSONSerialization.isValidJSONObject(reply) else {
            return nil
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: reply)
            return data
        } catch {
            log.error("reply: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func boot() async throws {
        let resolver = try SystemResolver()
        self.resolver = resolver
        startSampler()
        setenv("CONCORD_TSNET_LIB", Self.tailscaleLibrary, 1)
        flc_file_memory(FileManager.default.temporaryDirectory.path)
        try core.open()
        startPressure()
        try await core.call("core.hello", [
            "protocol": ["min": 1, "max": 1],
            "client": ["name": "flclash-tunnel", "version": "1"],
        ])
        try await core.call("core.init", ["home": try Shared.home().path])
        try await core.call("network.update", ["dnsServers": [resolver.address]])
        let applied = try await core.call("config.apply", ["source": ["replay": [:] as [String: Any]]], timeout: 45)
        do {
            try await core.watchEvents { [weak self] event in
                ScriptNotice.post(event)
                self?.followIPv6(event)
            }
        } catch {
            log.error("events: \(error.localizedDescription, privacy: .public)")
        }
        try await core.call("engine.start")
        let options = try readOptions()
        await readCoreIPv6()
        let routed = await Uplink.current()?.routesIPv6 ?? false
        pathQueue.sync {
            self.options = options
            declaresIPv6 = routed && coreIPv6
        }
        try await setTunnelNetworkSettings(networkSettings(options, ipv6: declaresIPv6))
        try await startTun(options)
        try listen(digest: applied["digest"] as? String)
        startMonitor()
    }

    private func readOptions() throws -> TunnelOptions {
        let settings = protocolConfiguration as? NETunnelProviderProtocol
        encodedOptions = settings?.providerConfiguration?[TunnelOptions.key] as? String
        guard let encodedOptions else {
            // Saved by a version that kept none.
            return TunnelOptions(
                mtu: 1500, congestionController: "cubic", includedRoutes: ["0.0.0.0/0", "::/0"], excludedRoutes: [],
                reflect: true)
        }
        return try JSONDecoder().decode(TunnelOptions.self, from: Data(encodedOptions.utf8))
    }

    private func startTun(_ options: TunnelOptions) async throws {
        let fd = flc_utun_fd()
        guard fd >= 0 else { throw CoreError("no utun descriptor in this process") }
        // The Core closes the descriptor it adopts, and the system closes its own.
        let owned = dup(fd)
        guard owned >= 0 else { throw CoreError("dup: \(String(cString: strerror(errno)))") }
        let handle = concord_adopt_fd(owned)
        guard handle != 0 else { throw CoreError("the Core did not adopt the descriptor") }
        try await core.call("tun.start", [
            "source": ["kind": "inherited", "handle": handle],
            "mtu": options.mtu,
            "congestionController": options.congestionController,
            "reflect": options.loopback,
            "address": ["198.18.0.1/30", "fdfe:dcba:9876::1/126"],
            "dns": ["0.0.0.0"],
        ])
    }

    private func listen(digest: String?) throws {
        var random = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            throw CoreError("no random bytes for the session token")
        }
        let token = random.map { String(format: "%02x", $0) }.joined()
        let path = try Shared.socket().path
        var code = concord_listen(path, token)
        if code == -5 {
            // A file that is not a socket at the path is left alone; it is ours to clear.
            try? FileManager.default.removeItem(atPath: path)
            code = concord_listen(path, token)
        }
        guard code == 0 else { throw CoreError("the Core does not listen: \(code) (\(Self.listenReason(code)))") }
        session = ["path": path, "token": token, "startedAt": Int(Date().timeIntervalSince1970 * 1000)]
        // Only strings and numbers go into the reply: a wrapped Optional is not JSON, and JSONSerialization raises
        // on one instead of returning an error.
        if let digest { session["digest"] = digest }
        if let encodedOptions { session["options"] = encodedOptions }
        Shared.writeSession(session)
    }

    private static func listenReason(_ code: Int32) -> String {
        switch code {
        case -1: return "the core is not running"
        case -2: return "bad path or token"
        case -3: return "the path is too long for a Unix socket"
        case -4: return "the core is listening already"
        case -5: return "the path holds a file that is not a socket"
        case -6: return "the socket could not be created"
        case -7: return "the core has listened and stopped already"
        default: return "unknown"
        }
    }

    /// Without its digest after a listener failed, so that the app applies the profile again: the app's own Core may
    /// have held the port until then.
    private func currentSession() async -> [String: Any] {
        var failed = false
        do {
            let answer = try await core.call("engine.state", timeout: 5, once: true)
            let state = answer["snapshot"] as? [String: Any]
            failed = (state?["faults"] as? [Any])?.isEmpty == false
        } catch {
        }
        return failed ? session.filter { $0.key != "digest" } : session
    }

    private func shutDown() async {
        monitor?.cancel()
        monitor = nil
        Shared.clearSession()
        concord_listen_stop()
        // The Core holds the profile's DNS port until another profile, and this process may outlive the tunnel.
        let idle = FileManager.default.temporaryDirectory.appendingPathComponent("idle").path
        let steps: [(String, [String: Any])] = [
            ("tun.stop", [:]), ("engine.stop", [:]), ("core.init", ["home": idle]),
            ("config.apply", ["source": ["fallback": ["reason": "the tunnel has stopped"]]]),
        ]
        for (method, params) in steps {
            do { try await core.call(method, params, timeout: 5) } catch {
                log.error("\(method, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        core.close()
        resolver?.stop()
        pressure?.cancel()
        sampler?.cancel()
        reloadControl()
    }

    /// The app may not be running to do it.
    private func reloadControl() {
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadAllControls() }
    }

    private func networkSettings(_ options: TunnelOptions, ipv6: Bool) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: options.mtu)
        let v4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
        // The tunnel's own subnet stays in it, whatever the options leave out: its resolver is there.
        // With the loopback switch on, 10.7.0.1 is turned round to the local stack by the Core, so it has to
        // reach the tunnel too.
        var included = options.includedRoutes + ["198.18.0.0/30"]
        var excluded = options.excludedRoutes
        if options.loopback {
            included.append(Self.reflectRoute)
            excluded = Self.withoutReflect(excluded)
        }
        v4.includedRoutes = Self.v4Routes(included)
        v4.excludedRoutes = Self.v4Routes(excluded)
        settings.ipv4Settings = v4
        if ipv6 {
            let v6 = NEIPv6Settings(addresses: ["fdfe:dcba:9876::1"], networkPrefixLengths: [126])
            v6.includedRoutes = Self.v6Routes(options.includedRoutes + ["fdfe:dcba:9876::/126"])
            v6.excludedRoutes = Self.v6Routes(options.excludedRoutes)
            settings.ipv6Settings = v6
        }
        let dns = NEDNSSettings(servers: ["198.18.0.2"])
        dns.matchDomains = [""]
        settings.dnsSettings = dns
        return settings
    }

    /// Loon's `[IP Rewrite] 10.7.0.1 = reflect`, which the Core does for this address.
    private static let reflectRoute = "10.7.0.1/32"
    private static let reflectValue: UInt64 = 0x0A07_0001

    /// [cidrs] with the reflect address cut out, so a private-range bypass does not keep it from
    /// the tunnel; a block that does not hold it is kept as it is.
    private static func withoutReflect(_ cidrs: [String]) -> [String] {
        var result: [String] = []
        for cidr in cidrs {
            guard let (address, prefix) = split([cidr], ipv6: false).first,
                let base = ipv4Value(address), (0...32).contains(prefix)
            else {
                result.append(cidr)
                continue
            }
            let first = UInt64(base)
            let last = first + (UInt64(1) << UInt64(32 - prefix)) - 1
            guard first <= reflectValue, reflectValue <= last else {
                result.append(cidr)
                continue
            }
            result += rangeCidrs(from: first, to: reflectValue - 1)
            result += rangeCidrs(from: reflectValue + 1, to: last)
        }
        return result
    }

    private static func ipv4Value(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 <= 255 }) else { return nil }
        return parts.reduce(UInt32(0)) { ($0 << 8) | $1 }
    }

    /// The CIDRs that cover `first...last` (inclusive, in one address space).
    private static func rangeCidrs(from first: UInt64, to last: UInt64) -> [String] {
        guard first <= last else { return [] }
        var result: [String] = []
        var start = first
        while start <= last {
            var prefix = 32
            while prefix > 0 {
                let span = UInt64(1) << UInt64(32 - (prefix - 1))
                if start % span == 0 && start + span - 1 <= last {
                    prefix -= 1
                } else {
                    break
                }
            }
            let value = UInt32(start)
            result.append("\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)/\(prefix)")
            start += UInt64(1) << UInt64(32 - prefix)
        }
        return result
    }

    private static func v4Routes(_ cidrs: [String]) -> [NEIPv4Route] {
        split(cidrs, ipv6: false).map { address, prefix in
            let mask = prefix == 0 ? 0 : UInt32.max << (32 - UInt32(prefix))
            let octets = [24, 16, 8, 0].map { String(mask >> $0 & 0xFF) }
            return NEIPv4Route(destinationAddress: address, subnetMask: octets.joined(separator: "."))
        }
    }

    private static func v6Routes(_ cidrs: [String]) -> [NEIPv6Route] {
        split(cidrs, ipv6: true).map {
            NEIPv6Route(destinationAddress: $0, networkPrefixLength: NSNumber(value: $1))
        }
    }

    private static func split(_ cidrs: [String], ipv6: Bool) -> [(String, Int)] {
        cidrs.compactMap { cidr in
            let parts = cidr.split(separator: "/")
            guard parts.count == 2, let prefix = Int(parts[1]), parts[0].contains(":") == ipv6 else { return nil }
            return (String(parts[0]), prefix)
        }
    }

    /// The system warns for the whole device, and the Core answers a level with 60 s without MITM.
    private func startPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())
        source.setEventHandler { [weak self, weak source] in
            guard let self, let event = source?.data else { return }
            let footprint = flc_footprint()
            self.log.notice("memory pressure \(event.rawValue), footprint \(footprint)")
            if footprint >= CoreSession.memoryArmed {
                concord_memory_pressure(event.contains(.critical) ? 3 : 2)
            } else {
                Task { try? await self.core.call("core.releaseMemory") }
            }
        }
        source.resume()
        pressure = source
    }

    private func startSampler() {
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now(), repeating: .seconds(5), leeway: .seconds(1))
        let (memoryLog, heapRelief) = (MemoryLog(), HeapRelief())
        let lastWrite = OSAllocatedUnfairLock(initialState: 0.0)
        timer.setEventHandler { [peak] in
            let now = flc_footprint()
            let highest = peak.withLock { value -> UInt64 in
                value = max(value, now)
                return value
            }
            memoryLog.sample(now)
            heapRelief.sample(now)
            let seconds = Date().timeIntervalSinceReferenceDate
            var due = false
            lastWrite.withLock { last in
                if seconds - last >= 0.9 {
                    last = seconds
                    due = true
                }
            }
            if due {
                Shared.writeMemory([
                    "footprint": Int(clamping: now),
                    "peak": Int(clamping: highest),
                    "available": Int(clamping: os_proc_available_memory()),
                ])
            }
        }
        timer.resume()
        sampler = timer
    }

    private func startMonitor() {
        let monitor = Uplink.monitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, let network = Uplink(path) else { return }
            defer { self.lastUplink = network }
            self.declareIPv6(through: network)
            guard let last = self.lastUplink else { return }
            let moved = network.replaces(last)
            self.log.notice("network \(last.name, privacy: .public) -> \(network.name, privacy: .public), moved \(moved)")
            self.updateNetwork(moved: moved)
        }
        monitor.start(queue: pathQueue)
        self.monitor = monitor
    }

    private func followIPv6(_ event: [String: Any]) {
        guard event["type"] as? String == "stateChanged", let change = event["change"] as? [String: Any],
              ["general", "applied"].contains(change["type"] as? String) else { return }
        Task { await readCoreIPv6() }
    }

    private func readCoreIPv6() async {
        guard let ipv6 = try? await core.call("config.general")["ipv6"] as? Bool else { return }
        pathQueue.sync {
            coreIPv6 = ipv6
            if let lastUplink { declareIPv6(through: lastUplink) }
        }
    }

    /// Apps try IPv6 wherever the tunnel offers it, and some never fall back to IPv4.
    private func declareIPv6(through network: Uplink) {
        let ipv6 = network.routesIPv6 && coreIPv6
        guard let options, ipv6 != declaresIPv6 else { return }
        declaresIPv6 = ipv6
        settingsUpdate = Task { [previous = settingsUpdate] in
            await previous?.value
            do {
                try await setTunnelNetworkSettings(networkSettings(options, ipv6: ipv6))
                log.notice("IPv6 \(ipv6 ? "on" : "off", privacy: .public)")
            } catch {
                log.error("network settings: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Only another network strands the open connections; otherwise they are the Core's to judge.
    private func updateNetwork(moved: Bool) {
        tell("network.update", ["interfaceChanged": moved])
    }

    private func tell(_ method: String, _ params: [String: Any] = [:]) {
        Task {
            do { try await core.call(method, params) } catch {
                log.error("\(method, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
