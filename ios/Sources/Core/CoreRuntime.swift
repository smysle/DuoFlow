import CoreMedia
import Foundation
import DuoFlowCore
import UIKit
import VideoToolbox

public enum CoreRuntimeError: LocalizedError, Equatable, Sendable {
    case encodingFailed(String)
    case startFailed(String)
    case resumeFailed(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed(let message):
            return "启动配置编码失败：\(message)"
        case .startFailed(let message):
            return message.isEmpty ? "内核启动失败" : message
        case .resumeFailed(let message):
            return message.isEmpty ? "内核恢复失败" : message
        case .invalidResponse(let message):
            return message.isEmpty ? "内核返回了无效的启动结果" : message
        }
    }
}

/// Manages the in-process Go core lifecycle over the `DuoFlowCore` C FFI,
/// including App Support / Caches directories, crash breadcrumbs, and AV1 probing.
public final class CoreRuntime: @unchecked Sendable {
    private static let startingMarkerName = "starting"
    private static let crashLogName = "crash.log"
    private static let stderrLogName = "core-stderr.log"
    private static let stderrPrevLogName = "core-stderr.prev.log"
    private static let fallbackStderrLogName = "stderr.log"
    private static let deviceIdDefaultsKey = "duoflow.core.deviceId"
    private static let maxCrashLines = 16
    private static let maxStderrLines = 12
    private static let maxStderrTailBytes = 16 * 1024
    private static let maxStderrLogBytes: Int64 = 2 * 1024 * 1024

    private static let stderrGate = StderrRedirectGate()

    private let dataDirURL: URL
    private let cacheDirURL: URL
    private let userDefaults: UserDefaults
    private let stateLock = NSLock()
    private let lifecycleLock = NSLock()
    private var cachedDeviceName: String?

    public init(
        dataDir: URL? = nil,
        cacheDir: URL? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        let fm = FileManager.default
        if let dataDir {
            self.dataDirURL = dataDir
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            self.dataDirURL = appSupport.appendingPathComponent("DuoFlowCore/data", isDirectory: true)
        }
        if let cacheDir {
            self.cacheDirURL = cacheDir
        } else {
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            self.cacheDirURL = caches.appendingPathComponent("DuoFlowCore/cache", isDirectory: true)
        }
        self.userDefaults = userDefaults
        if Thread.isMainThread {
            let trimmed = MainActor.assumeIsolated { UIDevice.current.name }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                self.cachedDeviceName = trimmed
            }
        }
    }

    public static func detectAV1HardwareSupport() -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        #endif
    }

    public func pendingCrashReport() -> CoreCrashReport? {
        let markerURL = dataDirURL.appendingPathComponent(Self.startingMarkerName)
        guard FileManager.default.fileExists(atPath: markerURL.path) else {
            return nil
        }

        let rawStage = (try? String(contentsOf: markerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stage = rawStage.isEmpty ? "start" : rawStage

        let crashLogURL = dataDirURL.appendingPathComponent(Self.crashLogName)
        let crashLog = Self.readCrashLogSummary(at: crashLogURL, maxLines: Self.maxCrashLines)

        let primaryStderrURL = dataDirURL.appendingPathComponent(Self.stderrLogName)
        let fallbackStderrURL = dataDirURL.appendingPathComponent(Self.fallbackStderrLogName)
        let stderrURL = FileManager.default.fileExists(atPath: primaryStderrURL.path)
            ? primaryStderrURL
            : fallbackStderrURL
        let stderrTail = Self.readTailLines(
            at: stderrURL,
            maxBytes: Self.maxStderrTailBytes,
            maxLines: Self.maxStderrLines
        )

        return CoreCrashReport(stage: stage, crashLog: crashLog, stderrTail: stderrTail)
    }

    public func clearCrashMarker() {
        let fm = FileManager.default
        let markerURL = dataDirURL.appendingPathComponent(Self.startingMarkerName)
        let crashLogURL = dataDirURL.appendingPathComponent(Self.crashLogName)
        try? fm.removeItem(at: markerURL)
        try? fm.removeItem(at: crashLogURL)
    }

    public func start(
        systemProxy: String = "",
        supportsAV1: Bool = CoreRuntime.detectAV1HardwareSupport()
    ) throws -> CoreEndpoint {
        // Resolve UIDevice.current.name before acquiring lifecycleLock to avoid lock-order inversion with the main thread.
        let deviceName = resolveDeviceName()
        return try lifecycleLock.withLock {
            let fm = FileManager.default
            try fm.createDirectory(at: dataDirURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: cacheDirURL, withIntermediateDirectories: true)

            redirectStderrIfStandalone()

            let crashLogURL = dataDirURL.appendingPathComponent(Self.crashLogName)
            try? fm.removeItem(at: crashLogURL)

            let markerURL = dataDirURL.appendingPathComponent(Self.startingMarkerName)
            try "start".write(to: markerURL, atomically: true, encoding: .utf8)
            defer {
                try? fm.removeItem(at: markerURL)
            }

            let config = CoreStartConfig(
                deviceId: stableDeviceId(),
                deviceName: deviceName,
                appVersion: resolveAppVersion(),
                systemProxy: systemProxy,
                enableRemoteWeb: false,
                apiPort: 0,
                remotePort: 0,
                supportsAV1: supportsAV1
            )

            let configJSON: String
            do {
                let encoded = try JSONEncoder().encode(config)
                guard let text = String(data: encoded, encoding: .utf8) else {
                    throw CoreRuntimeError.encodingFailed("UTF-8 编码失败")
                }
                configJSON = text
            } catch let error as CoreRuntimeError {
                throw error
            } catch {
                throw CoreRuntimeError.encodingFailed(error.localizedDescription)
            }

            let rawJSON = invokeStartCore(
                dataPath: dataDirURL.path,
                cachePath: cacheDirURL.path,
                configJSON: configJSON
            )
            return try decodeEndpoint(rawJSON, isResume: false)
        }
    }

    public func suspend() {
        lifecycleLock.withLock {
            DuoFlowSuspendCore()
        }
    }

    public func resume() throws -> CoreEndpoint {
        try lifecycleLock.withLock {
            rotateStderrIfOversized()
            let rawJSON = invokeResumeCore()
            return try decodeEndpoint(rawJSON, isResume: true)
        }
    }

    public func trimMemory(level: Int, keeping sessionID: String = "") {
        sessionID.withCString { DuoFlowTrimKeeping(Int32(clamping: level), UnsafeMutablePointer(mutating: $0)) }
        rotateStderrIfOversized()
    }

    public func stop() {
        lifecycleLock.withLock {
            DuoFlowStopCore()
        }
    }

    // MARK: - C FFI Wrappers

    private func invokeStartCore(dataPath: String, cachePath: String, configJSON: String) -> String {
        var dataC = Array(dataPath.utf8CString)
        var cacheC = Array(cachePath.utf8CString)
        var configC = Array(configJSON.utf8CString)

        let rawPtr: UnsafeMutablePointer<CChar>? = dataC.withUnsafeMutableBufferPointer { dBuf in
            cacheC.withUnsafeMutableBufferPointer { cBuf in
                configC.withUnsafeMutableBufferPointer { cfgBuf in
                    DuoFlowStartCore(dBuf.baseAddress, cBuf.baseAddress, cfgBuf.baseAddress)
                }
            }
        }
        defer {
            if let rawPtr {
                DuoFlowFreeString(rawPtr)
            }
        }
        guard let rawPtr else { return "" }
        return String(cString: rawPtr)
    }

    private func invokeResumeCore() -> String {
        let rawPtr = DuoFlowResumeCore()
        defer {
            if let rawPtr {
                DuoFlowFreeString(rawPtr)
            }
        }
        guard let rawPtr else { return "" }
        return String(cString: rawPtr)
    }

    private func decodeEndpoint(_ rawJSON: String, isResume: Bool) throws -> CoreEndpoint {
        guard !rawJSON.isEmpty, let data = rawJSON.data(using: .utf8) else {
            throw CoreRuntimeError.invalidResponse(isResume ? "resumeCore 返回为空" : "startCore 返回为空")
        }
        let endpoint: CoreEndpoint
        do {
            endpoint = try JSONDecoder().decode(CoreEndpoint.self, from: data)
        } catch {
            throw CoreRuntimeError.invalidResponse(
                isResume ? "resumeCore 返回了无法解析的结果" : "startCore 返回了无法解析的结果"
            )
        }
        if !endpoint.error.isEmpty {
            throw isResume
                ? CoreRuntimeError.resumeFailed(endpoint.error)
                : CoreRuntimeError.startFailed(endpoint.error)
        }
        if endpoint.apiBaseUrl.isEmpty || endpoint.token.isEmpty {
            throw CoreRuntimeError.invalidResponse(
                isResume ? "resumeCore 未返回 apiBaseUrl/token" : "startCore 未返回 apiBaseUrl/token"
            )
        }
        return endpoint
    }

    // MARK: - Device Identity & Metadata

    private func stableDeviceId() -> String {
        if let existing = userDefaults.string(forKey: Self.deviceIdDefaultsKey), !existing.isEmpty {
            return existing
        }
        let generated = "ios-duo-\(UUID().uuidString.lowercased())"
        userDefaults.set(generated, forKey: Self.deviceIdDefaultsKey)
        return generated
    }

    private func resolveDeviceName() -> String {
        if let cached = stateLock.withLock({ cachedDeviceName }), !cached.isEmpty {
            return cached
        }
        let resolved: String
        if Thread.isMainThread {
            resolved = MainActor.assumeIsolated { UIDevice.current.name }
        } else {
            resolved = DispatchQueue.main.sync {
                MainActor.assumeIsolated { UIDevice.current.name }
            }
        }
        let trimmed = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "iPhone" : trimmed
        stateLock.withLock {
            cachedDeviceName = finalName
        }
        return finalName
    }

    private func resolveAppVersion() -> String {
        if let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !shortVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return shortVersion
        }
        return "0.3.13"
    }

    // MARK: - Crash Log & Stderr Helpers

    private func redirectStderrIfStandalone() {
        let env = ProcessInfo.processInfo.environment
        guard env["XCTestConfigurationFilePath"] == nil,
              env["OS_ACTIVITY_DT_MODE"] == nil,
              isatty(STDERR_FILENO) == 0 else {
            return
        }

        let currentURL = dataDirURL.appendingPathComponent(Self.stderrLogName)
        let prevURL = dataDirURL.appendingPathComponent(Self.stderrPrevLogName)
        Self.stderrGate.redirectOnce {
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: currentURL.path),
               let size = attrs[.size] as? NSNumber,
               size.int64Value > 0 {
                try? fm.removeItem(at: prevURL)
                try? fm.moveItem(at: currentURL, to: prevURL)
            }

            let fd = open(currentURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o600)
            guard fd >= 0 else { return false }
            _ = dup2(fd, STDERR_FILENO)
            close(fd)
            return true
        }
    }

    private func rotateStderrIfOversized() {
        let currentURL = dataDirURL.appendingPathComponent(Self.stderrLogName)
        let prevURL = dataDirURL.appendingPathComponent(Self.stderrPrevLogName)
        Self.stderrGate.withLock { isRedirected in
            let fm = FileManager.default
            guard let attrs = try? fm.attributesOfItem(atPath: currentURL.path),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value > Self.maxStderrLogBytes else {
                return
            }
            try? fm.removeItem(at: prevURL)
            if (try? fm.moveItem(at: currentURL, to: prevURL)) != nil {
                if isRedirected {
                    let fd = open(currentURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0o600)
                    if fd >= 0 {
                        _ = dup2(fd, STDERR_FILENO)
                        close(fd)
                    }
                }
            } else {
                _ = truncate(currentURL.path, 0)
            }
        }
    }

    private static func readCrashLogSummary(at url: URL, maxLines: Int) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        let nonBlank = text
            .split(whereSeparator: \.isNewline)
            .map { String($0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonBlank.isEmpty else { return "" }

        var selected = nonBlank.prefix(maxLines).map(redactSecrets)
        if nonBlank.count > maxLines {
            selected.append("…（共 \(nonBlank.count) 行）")
        }
        return selected.joined(separator: "\n")
    }

    private static func readTailLines(at url: URL, maxBytes: Int, maxLines: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return ""
        }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return "" }

        let startOffset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        do {
            try handle.seek(toOffset: startOffset)
        } catch {
            return ""
        }
        guard let data = try? handle.readToEnd(), !data.isEmpty else {
            return ""
        }
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.split(whereSeparator: \.isNewline).map(String.init)
        if startOffset > 0 && !lines.isEmpty {
            lines.removeFirst()
        }
        let tail = lines
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(maxLines)
            .map(redactSecrets)
        return tail.joined(separator: "\n")
    }

    private static let secretRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)(token|cookie|sessionid|authorization)(\s*[=:]\s*)[^\s&;,)"']+"#
    )

    private static func redactSecrets(_ line: String) -> String {
        guard let regex = secretRegex else { return line }
        let range = NSRange(line.startIndex..., in: line)
        return regex.stringByReplacingMatches(in: line, range: range, withTemplate: "$1$2***")
    }
}

private final class StderrRedirectGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func redirectOnce(_ body: () -> Bool) {
        lock.withLock {
            guard !claimed else { return }
            if body() {
                claimed = true
            }
        }
    }

    func withLock<T>(_ body: (_ isRedirected: Bool) -> T) -> T {
        lock.withLock {
            body(claimed)
        }
    }
}
