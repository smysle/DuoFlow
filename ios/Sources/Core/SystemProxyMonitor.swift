import CFNetwork
import Foundation
import Network

/// Reads iOS system HTTP/HTTPS/SOCKS proxy settings via `CFNetworkCopySystemProxySettings()`
/// and watches network path transitions with `NWPathMonitor`.
public final class SystemProxyMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let monitorQueue = DispatchQueue(label: "com.smysle.duoflow.system-proxy-monitor", qos: .utility)
    private var monitor: NWPathMonitor?
    private var handler: (@Sendable (String) async -> Bool)?
    private var lastReportedProxy: String?
    private var activeGeneration: UInt64 = 0
    private var reportSequence: UInt64 = 0
    private var pendingReportTask: Task<Bool, Never>?

    public init() {}

    deinit {
        stop()
    }

    /// Returns the active iOS system proxy URL (`"http://host:port"`, `"socks5://host:port"`, or `""`).
    public func currentProxyURL() -> String {
        guard let unmanaged = CFNetworkCopySystemProxySettings(),
              let settings = unmanaged.takeRetainedValue() as? [String: Any] else {
            return ""
        }
        return Self.extractProxyURL(from: settings)
    }

    /// Starts observing network path changes using an async delivery callback.
    /// `lastReportedProxy` is only cached after `onProxyChanged` returns `true`, so failed deliveries
    /// (such as while Go core is suspended) are automatically retried on the next refresh or path event.
    public func start(
        initialProxy: String? = nil,
        onProxyChanged: @escaping @Sendable (String) async -> Bool
    ) {
        stop()

        let initial = initialProxy ?? currentProxyURL()
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            self?.triggerCheck()
        }
        lock.withLock {
            self.activeGeneration &+= 1
            self.reportSequence &+= 1
            self.handler = onProxyChanged
            self.lastReportedProxy = initial
            self.monitor = pathMonitor
        }
        pathMonitor.start(queue: monitorQueue)
    }

    /// Stops observing network changes and cancels any in-flight async proxy report.
    public func stop() {
        let (existingMonitor, existingTask): (NWPathMonitor?, Task<Bool, Never>?) = lock.withLock {
            activeGeneration &+= 1
            reportSequence &+= 1
            let currentMonitor = monitor
            let currentTask = pendingReportTask
            monitor = nil
            handler = nil
            lastReportedProxy = nil
            pendingReportTask = nil
            return (currentMonitor, currentTask)
        }
        existingTask?.cancel()
        existingMonitor?.pathUpdateHandler = nil
        existingMonitor?.cancel()
    }

    /// Re-reads the active system proxy and reports it when changed (or when `force` is `true`).
    /// Updates `lastReportedProxy` only after delivery succeeds, returning `true` when up-to-date or delivered.
    @discardableResult
    public func reportCurrentProxy(force: Bool = false) async -> Bool {
        let current = currentProxyURL()
        let snapshot: (handler: @Sendable (String) async -> Bool, generation: UInt64, sequence: UInt64)? = lock.withLock {
            guard monitor != nil, let handler else { return nil }
            if !force && current == lastReportedProxy {
                return nil
            }
            reportSequence &+= 1
            return (handler, activeGeneration, reportSequence)
        }

        guard let snapshot else {
            return lock.withLock { monitor != nil && handler != nil }
        }

        let delivered = await snapshot.handler(current)

        if delivered {
            lock.withLock {
                if activeGeneration == snapshot.generation && reportSequence == snapshot.sequence {
                    lastReportedProxy = current
                }
            }
        }
        return delivered
    }

    private func triggerCheck() {
        let current = currentProxyURL()
        let shouldSchedule: Bool = lock.withLock {
            guard monitor != nil, handler != nil else { return false }
            return current != lastReportedProxy
        }
        guard shouldSchedule else { return }

        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.reportCurrentProxy(force: false)
        }
        let previousTask: Task<Bool, Never>? = lock.withLock {
            guard monitor != nil else { return task }
            let previous = pendingReportTask
            pendingReportTask = task
            return previous
        }
        previousTask?.cancel()
    }

    // MARK: - Proxy Dictionary Parsing

    public static func extractProxyURL(from settings: [String: Any]) -> String {
        if let direct = extractFromScope(settings) {
            return direct
        }
        if let scoped = settings["__SCOPED__"] as? [String: [String: Any]] {
            for key in scoped.keys.sorted(by: interfacePriorityCompare) {
                if let entry = scoped[key], let url = extractFromScope(entry) {
                    return url
                }
            }
        }
        return ""
    }

    private static func extractFromScope(_ dict: [String: Any]) -> String? {
        // HTTPS proxy (uses HTTP CONNECT on iOS/macOS, matching Go netproxy.ParseScutil)
        if let url = buildProxyURL(
            scheme: "http",
            enableValue: dict["HTTPSEnable"],
            hostValue: dict["HTTPSProxy"],
            portValue: dict["HTTPSPort"]
        ) {
            return url
        }

        // HTTP proxy
        if let url = buildProxyURL(
            scheme: "http",
            enableValue: dict[kCFNetworkProxiesHTTPEnable as String] ?? dict["HTTPEnable"],
            hostValue: dict[kCFNetworkProxiesHTTPProxy as String] ?? dict["HTTPProxy"],
            portValue: dict[kCFNetworkProxiesHTTPPort as String] ?? dict["HTTPPort"]
        ) {
            return url
        }

        // SOCKS5 proxy
        if let url = buildProxyURL(
            scheme: "socks5",
            enableValue: dict["SOCKSEnable"],
            hostValue: dict["SOCKSProxy"],
            portValue: dict["SOCKSPort"]
        ) {
            return url
        }

        return nil
    }

    private static func buildProxyURL(
        scheme: String,
        enableValue: Any?,
        hostValue: Any?,
        portValue: Any?
    ) -> String? {
        guard isEnabled(enableValue) else { return nil }
        guard let rawHost = hostValue as? String else { return nil }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }
        guard let port = parsePort(portValue), port > 0, port <= 65535 else { return nil }

        let formattedHost: String
        if host.contains(":") && !(host.hasPrefix("[") && host.hasSuffix("]")) {
            formattedHost = "[\(host)]"
        } else {
            formattedHost = host
        }
        return "\(scheme)://\(formattedHost):\(port)"
    }

    private static func isEnabled(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.intValue != 0 }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed == "1" || trimmed == "true" || trimmed == "yes"
        }
        return false
    }

    private static func parsePort(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let number = value as? NSNumber { return number.intValue }
        if let str = value as? String {
            return Int(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func interfacePriorityCompare(_ lhs: String, _ rhs: String) -> Bool {
        func rank(_ name: String) -> Int {
            if name.hasPrefix("utun") { return 0 }
            if name.hasPrefix("en") { return 1 }
            if name.hasPrefix("pdp_ip") { return 2 }
            return 3
        }
        let r1 = rank(lhs)
        let r2 = rank(rhs)
        if r1 != r2 { return r1 < r2 }
        return lhs < rhs
    }
}
