import CFNetwork
import Foundation
import Network

/// Reads iOS system HTTP/HTTPS/SOCKS proxy settings via `CFNetworkCopySystemProxySettings()`
/// and watches network path transitions with `NWPathMonitor`.
public final class SystemProxyMonitor: @unchecked Sendable {
    private enum DeliveryHandler: Sendable {
        case sync(@Sendable (String) -> Void)
        case async(@Sendable (String) async -> Bool)
    }

    private let lock = NSLock()
    private let monitorQueue = DispatchQueue(label: "com.smysle.duoflow.system-proxy-monitor", qos: .utility)
    private var monitor: NWPathMonitor?
    private var handler: DeliveryHandler?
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

    /// Starts observing network path changes and invokes `onChange` whenever the resolved proxy URL changes.
    /// Prefer `start(initialProxy:onProxyChanged:)` when delivery is async so failed reports are not cached.
    public func start(onChange: @escaping @Sendable (String) -> Void) {
        startInternal(initialProxy: nil, handler: .sync(onChange))
    }

    /// Starts observing network path changes using an async delivery callback.
    /// `lastReportedProxy` is only cached after `onProxyChanged` returns `true`, so failed deliveries
    /// (such as while Go core is suspended) are automatically retried on the next refresh or path event.
    public func start(
        initialProxy: String? = nil,
        onProxyChanged: @escaping @Sendable (String) async -> Bool
    ) {
        startInternal(initialProxy: initialProxy, handler: .async(onProxyChanged))
    }

    private func startInternal(initialProxy: String?, handler: DeliveryHandler) {
        stop()

        let initial = initialProxy ?? currentProxyURL()
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            self?.triggerCheck(forceReport: false)
        }
        lock.withLock {
            self.activeGeneration &+= 1
            self.reportSequence &+= 1
            self.handler = handler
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

    /// Clears the cached last-reported proxy so the next refresh or `reportCurrentProxy()` call
    /// is guaranteed to deliver the current system proxy.
    public func invalidateReportedProxy() {
        lock.withLock {
            reportSequence &+= 1
            lastReportedProxy = nil
        }
    }

    /// Forces an immediate re-read of system proxy settings (for example on foreground resume).
    public func refreshNow(forceReport: Bool = false) {
        triggerCheck(forceReport: forceReport)
    }

    /// Re-reads the active system proxy and reports it when changed (or when `force` is `true`).
    /// Updates `lastReportedProxy` only after delivery succeeds, returning `true` when up-to-date or delivered.
    @discardableResult
    public func reportCurrentProxy(force: Bool = false) async -> Bool {
        let current = currentProxyURL()
        let snapshot: (handler: DeliveryHandler, generation: UInt64, sequence: UInt64)? = lock.withLock {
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

        let delivered: Bool
        switch snapshot.handler {
        case .async(let asyncHandler):
            delivered = await asyncHandler(current)
        case .sync(let syncHandler):
            syncHandler(current)
            delivered = true
        }

        if delivered {
            lock.withLock {
                if activeGeneration == snapshot.generation && reportSequence == snapshot.sequence {
                    lastReportedProxy = current
                }
            }
        }
        return delivered
    }

    private func triggerCheck(forceReport: Bool) {
        let current = currentProxyURL()
        enum Action {
            case none
            case invokeSync(@Sendable (String) -> Void, generation: UInt64, sequence: UInt64)
            case scheduleAsync
        }

        let action: Action = lock.withLock {
            guard monitor != nil, let handler else { return .none }
            guard forceReport || current != lastReportedProxy else { return .none }
            switch handler {
            case .sync(let syncHandler):
                reportSequence &+= 1
                return .invokeSync(syncHandler, generation: activeGeneration, sequence: reportSequence)
            case .async:
                return .scheduleAsync
            }
        }

        switch action {
        case .none:
            return
        case .invokeSync(let syncHandler, let generation, let sequence):
            syncHandler(current)
            lock.withLock {
                if activeGeneration == generation && reportSequence == sequence {
                    lastReportedProxy = current
                }
            }
        case .scheduleAsync:
            let task = Task<Bool, Never> { [weak self] in
                guard let self else { return false }
                return await self.reportCurrentProxy(force: forceReport)
            }
            let previousTask: Task<Bool, Never>? = lock.withLock {
                guard monitor != nil else { return task }
                let previous = pendingReportTask
                pendingReportTask = task
                return previous
            }
            previousTask?.cancel()
        }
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
