import Darwin
import Network
import SwiftUI
import UIKit

// MARK: - Native iOS Bonjour Companion Discovery (_mydouyin-companion._tcp)

/// Discovers desktop/NAS MyDouyin Companions over Bonjour (`_mydouyin-companion._tcp`)
/// using `Network.framework` (`NWBrowser` + short-lived `NWConnection` endpoint resolution),
/// which works cleanly with `NSBonjourServices` without requiring Apple's restricted multicast entitlement.
@MainActor
private final class CompanionBonjourScanner: ObservableObject {
    @Published private(set) var peers: [CompanionPeer] = []
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var notice: String = ""

    private let worker: BonjourBrowserWorker
    private var scanGeneration: UInt64 = 0

    init() {
        self.worker = BonjourBrowserWorker()
        self.worker.onUpdate = { [weak self] generation, peers in
            Task { @MainActor in
                guard let self, self.scanGeneration == generation else { return }
                self.peers = peers
            }
        }
        self.worker.onNotice = { [weak self] generation, message in
            Task { @MainActor in
                guard let self, self.scanGeneration == generation else { return }
                self.notice = message
            }
        }
        self.worker.onScanningStopped = { [weak self] generation, message in
            Task { @MainActor in
                guard let self, self.scanGeneration == generation else { return }
                self.isScanning = false
                if let message {
                    self.notice = message
                }
            }
        }
    }

    deinit {
        worker.stop()
    }

    func start() {
        scanGeneration &+= 1
        let generation = scanGeneration
        isScanning = true
        peers = []
        notice = ""
        worker.start(generation: generation)
    }

    func stop() {
        scanGeneration &+= 1
        isScanning = false
        peers = []
        worker.stop()
    }
}

private final class BonjourBrowserWorker: @unchecked Sendable {
    static let serviceType = "_mydouyin-companion._tcp"

    var onUpdate: (@Sendable (UInt64, [CompanionPeer]) -> Void)?
    var onNotice: (@Sendable (UInt64, String) -> Void)?
    var onScanningStopped: (@Sendable (UInt64, String?) -> Void)?

    private let queue = DispatchQueue(label: "com.smysle.duoflow.companion.bonjour")
    private var browser: NWBrowser?
    private var currentGeneration: UInt64 = 0
    private var resolvers: [String: NWConnection] = [:]
    private var resolvedPeers: [String: CompanionPeer] = [:]

    deinit {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        for (_, conn) in resolvers {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        resolvers.removeAll()
        resolvedPeers.removeAll()
    }

    func start(generation: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked(emitEmpty: false)
            self.currentGeneration = generation
            let params = NWParameters()
            params.includePeerToPeer = false
            let browser = NWBrowser(
                for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil),
                using: params
            )
            browser.stateUpdateHandler = { [weak self, weak browser] state in
                guard let self, let browser, self.browser === browser, self.currentGeneration == generation else { return }
                switch state {
                case .failed(let error):
                    browser.stateUpdateHandler = nil
                    browser.browseResultsChangedHandler = nil
                    browser.cancel()
                    self.browser = nil
                    self.onScanningStopped?(
                        generation,
                        "Bonjour 局域网发现受限（\(error.localizedDescription)），已回退到 Core 探测与手动输入。"
                    )
                case .cancelled:
                    browser.stateUpdateHandler = nil
                    browser.browseResultsChangedHandler = nil
                    self.browser = nil
                    self.onScanningStopped?(generation, nil)
                case .waiting(let error):
                    self.onNotice?(generation, "等待局域网权限或网络就绪（\(error.localizedDescription)）…")
                case .ready:
                    self.onNotice?(generation, "")
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
                guard let self, let browser, self.browser === browser, self.currentGeneration == generation else { return }
                self.handleResultsLocked(results)
            }
            self.browser = browser
            browser.start(queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked(emitEmpty: true)
        }
    }

    private func stopLocked(emitEmpty: Bool) {
        let generation = currentGeneration
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
        for (_, conn) in resolvers {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        resolvers.removeAll()
        resolvedPeers.removeAll()
        if emitEmpty {
            onUpdate?(generation, [])
        }
    }

    private func handleResultsLocked(_ results: Set<NWBrowser.Result>) {
        var activeKeys = Set<String>()

        for result in results {
            guard case .service(let serviceName, let type, let domain, _) = result.endpoint else {
                continue
            }
            let key = "\(serviceName)|\(type)|\(domain)"
            activeKeys.insert(key)

            var txtDict: [String: String] = [:]
            if case .bonjour(let txtRecord) = result.metadata {
                txtDict = txtRecord.dictionary
            }

            let peerId = txtDict["id"] ?? ""
            let peerName = (txtDict["name"]?.isEmpty == false) ? (txtDict["name"] ?? serviceName) : serviceName
            let peerVersion = txtDict["ver"] ?? ""

            if var existing = resolvedPeers[key] {
                if !peerId.isEmpty { existing.id = peerId }
                if !peerName.isEmpty { existing.name = peerName }
                if !peerVersion.isEmpty { existing.version = peerVersion }
                resolvedPeers[key] = existing
                continue
            }

            guard resolvers[key] == nil else { continue }
            resolveEndpointLocked(
                key: key,
                endpoint: result.endpoint,
                peerId: peerId,
                peerName: peerName,
                peerVersion: peerVersion
            )
        }

        // Remove vanished services and cancel any in-flight resolvers for them
        let staleKeys = Set(resolvedPeers.keys)
            .union(resolvers.keys)
            .subtracting(activeKeys)
        for key in staleKeys {
            resolvedPeers.removeValue(forKey: key)
            if let conn = resolvers.removeValue(forKey: key) {
                conn.stateUpdateHandler = nil
                conn.cancel()
            }
        }
        emitPeersLocked()
    }

    private func resolveEndpointLocked(
        key: String,
        endpoint: NWEndpoint,
        peerId: String,
        peerName: String,
        peerVersion: String
    ) {
        let tcpParams = NWParameters.tcp
        tcpParams.includePeerToPeer = false
        let conn = NWConnection(to: endpoint, using: tcpParams)
        resolvers[key] = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                if let remote = conn.currentPath?.remoteEndpoint,
                   let (host, port) = Self.extractHostPort(from: remote) {
                    let peer = CompanionPeer(
                        id: peerId.isEmpty ? "\(host):\(port)" : peerId,
                        name: peerName,
                        host: host,
                        port: port,
                        version: peerVersion
                    )
                    self.resolvedPeers[key] = peer
                    self.emitPeersLocked()
                }
                conn.stateUpdateHandler = nil
                conn.cancel()
                if self.resolvers[key] === conn {
                    self.resolvers.removeValue(forKey: key)
                }
            case .failed:
                conn.stateUpdateHandler = nil
                conn.cancel()
                if self.resolvers[key] === conn {
                    self.resolvers.removeValue(forKey: key)
                }
            case .cancelled:
                conn.stateUpdateHandler = nil
                if self.resolvers[key] === conn {
                    self.resolvers.removeValue(forKey: key)
                }
            default:
                break
            }
        }

        conn.start(queue: queue)

        // Safety timeout so unresolved services do not hold sockets open
        queue.asyncAfter(deadline: .now() + 3.0) { [weak self, weak conn] in
            guard let self, let conn, self.resolvers[key] === conn else { return }
            self.resolvers.removeValue(forKey: key)
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
    }

    private func emitPeersLocked() {
        let sorted = resolvedPeers.values.sorted { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        onUpdate?(currentGeneration, sorted)
    }

    private static func extractHostPort(from endpoint: NWEndpoint) -> (String, Int)? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let portInt = Int(port.rawValue)
        guard portInt > 0 else { return nil }

        switch host {
        case .ipv4(let v4):
            guard let str = ipv4String(from: v4.rawValue) else { return nil }
            return (str, portInt)
        case .ipv6(let v6):
            let raw = v6.rawValue
            // Unwrap IPv4-mapped IPv6 addresses (::ffff:a.b.c.d) to clean IPv4
            if raw.count == 16 {
                let bytes = [UInt8](raw)
                let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
                if isIPv4Mapped, let v4 = ipv4String(from: Data(bytes[12..<16])) {
                    return (v4, portInt)
                }
            }
            guard let str = ipv6String(from: raw) else { return nil }
            // Preserve scope ID (%interface) on link-local IPv6 addresses so URL construction never drops it.
            if v6.isLinkLocal, let ifaceName = v6.interface?.name, !ifaceName.isEmpty {
                return ("\(str)%\(ifaceName)", portInt)
            }
            return (str, portInt)
        case .name(let hostname, _):
            return (hostname, portInt)
        @unknown default:
            return nil
        }
    }

    private static func ipv4String(from data: Data) -> String? {
        guard data.count == 4 else { return nil }
        var addr = in_addr()
        _ = withUnsafeMutableBytes(of: &addr) { dst in
            data.copyBytes(to: dst)
        }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }

    private static func ipv6String(from data: Data) -> String? {
        guard data.count == 16 else { return nil }
        var addr = in6_addr()
        _ = withUnsafeMutableBytes(of: &addr) { dst in
            data.copyBytes(to: dst)
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return nil
        }
        return String(cString: buffer)
    }
}

// MARK: - Companion Pairing & Sync View

/// Companion discovery (Bonjour + Go Core probe), manual `host:port` pairing,
/// 6-digit PIN entry, paired device card, sync, and unpair controls.
public struct CompanionPairView: View {
    public let client: any CoreClientProtocol
    public let status: CompanionStatus
    public let onCompanionChanged: () -> Void
    public let accent: Color
    public let onAccent: Color
    public let oledBlack: Bool
    public let isActive: Bool
    public let onToast: ((String) -> Void)?

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var bonjourScanner = CompanionBonjourScanner()

    @State private var goDiscoveredPeers: [CompanionPeer] = []
    @State private var isGoDiscovering: Bool = false
    @State private var discoveryTask: Task<Void, Never>?
    @State private var discoveryGeneration: Int = 0
    @State private var discoveryError: String = ""
    @State private var hasSearchedOnce: Bool = false

    @State private var showManualEntry: Bool = false
    @State private var manualInput: String = ""
    @State private var manualError: String = ""

    @State private var pairingTarget: CompanionPeer?
    @State private var pinCode: String = ""
    @State private var isPairing: Bool = false
    @State private var pairingError: String = ""
    @FocusState private var pinFieldFocused: Bool

    @State private var isSyncing: Bool = false
    @State private var isUnpairing: Bool = false
    @State private var confirmUnpair: Bool = false
    @State private var activatingPeerId: String?
    @State private var removingPeerId: String?
    @State private var pendingRemoveCompanion: SavedCompanion?
    @State private var feedbackMessage: String = ""
    @State private var feedbackIsError: Bool = false

    public init(
        client: any CoreClientProtocol,
        status: CompanionStatus,
        onCompanionChanged: @escaping () -> Void,
        accent: Color = DuoTheme.accent,
        onAccent: Color = DuoTheme.textPrimary,
        oledBlack: Bool = false,
        isActive: Bool = true,
        onToast: ((String) -> Void)? = nil
    ) {
        self.client = client
        self.status = status
        self.onCompanionChanged = onCompanionChanged
        self.accent = accent
        self.onAccent = onAccent
        self.oledBlack = oledBlack
        self.isActive = isActive
        self.onToast = onToast
    }

    private static let pinEntryCardAnchorID = "companion_pin_entry_card"

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var mergedPeers: [CompanionPeer] {
        Self.mergePeers(bonjour: bonjourScanner.peers, corePeers: goDiscoveredPeers)
    }

    private var isMutatingCompanion: Bool {
        isPairing || isSyncing || isUnpairing || activatingPeerId != nil || removingPeerId != nil
    }

    private func displayName(for item: SavedCompanion) -> String {
        if !item.peerName.isEmpty { return item.peerName }
        if !item.host.isEmpty { return item.host }
        return item.peerId.isEmpty ? "客厅伴侣" : item.peerId
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                contentStack
                    .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(canvasBackground)
            .onChange(of: pinFieldFocused) { _, focused in
                guard focused, pairingTarget != nil else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(Self.pinEntryCardAnchorID, anchor: .bottom)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                guard isActive, pinFieldFocused, pairingTarget != nil else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(Self.pinEntryCardAnchorID, anchor: .bottom)
                }
            }
        }
        .onAppear {
            syncDiscoveryLifecycle()
        }
        .onChange(of: isActive) { _, nextActive in
            if !nextActive {
                pinFieldFocused = false
            }
            syncDiscoveryLifecycle()
        }
        .onChange(of: scenePhase) { _, _ in
            syncDiscoveryLifecycle()
        }
        .onChange(of: status.paired) { _, _ in
            syncDiscoveryLifecycle()
        }
        .onDisappear {
            stopDiscovery()
        }
        .alert("确认断开连接？", isPresented: $confirmUnpair) {
            Button("取消", role: .cancel) {}
            Button("断开连接", role: .destructive) {
                Task { await performUnpair() }
            }
        } message: {
            Text("断开与「\(status.peerName.isEmpty ? "桌面伴侣" : status.peerName)」的当前连接后，该设备与离线快照仍会保留在「已配对历史」中，随时可一键切换回来。")
        }
        .alert(
            "确认移除已保存伴侣？",
            isPresented: Binding(
                get: { pendingRemoveCompanion != nil },
                set: { if !$0 { pendingRemoveCompanion = nil } }
            ),
            presenting: pendingRemoveCompanion
        ) { target in
            Button("取消", role: .cancel) {
                pendingRemoveCompanion = nil
            }
            Button("移除", role: .destructive) {
                pendingRemoveCompanion = nil
                Task { await performRemoveSaved(target) }
            }
        } message: { target in
            Text("移除「\(displayName(for: target))」后将一并清除本机保存的配对凭证与离线配置快照，下次使用需重新 6 位码配对。")
        }
    }

    private var contentStack: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("电脑或 NAS 上的 DuoFlow / MyDouyin 开启「客厅伴侣服务」后，可一键同步片源、账号与观看记录，并将 YouTube/抖音/TikTok 签名与 MyTV Type-3 引擎交给伴侣协同处理。")
                .font(.footnote)
                .foregroundStyle(DuoTheme.textSecondary)

            pairedStatusCard

            if !status.saved.isEmpty {
                savedCompanionsSection
            }

            if !feedbackMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(feedbackIsError ? DuoTheme.danger : DuoTheme.ok)
                    Text(feedbackMessage)
                        .font(.footnote)
                        .foregroundStyle(DuoTheme.textPrimary)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(feedbackIsError ? DuoTheme.danger.opacity(0.16) : DuoTheme.ok.opacity(0.14))
                )
            }

            if let target = pairingTarget {
                pinEntryCard(for: target)
                    .id(Self.pinEntryCardAnchorID)
            } else {
                discoveryControls
                if showManualEntry {
                    manualAddressCard
                }
                discoveredPeersSection
            }
        }
    }

    private var pairedStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Circle()
                    .fill(status.online ? DuoTheme.ok : (status.paired ? DuoTheme.warning : DuoTheme.textTertiary))
                    .frame(width: 12, height: 12)

                VStack(alignment: .leading, spacing: 3) {
                    Text(statusHeadline)
                        .font(.headline)
                        .foregroundStyle(DuoTheme.textPrimary)
                    if !status.host.isEmpty {
                        Text("地址：\(Self.formatHostPort(host: status.host, port: status.port))")
                            .font(.caption.monospaced())
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if !status.lastSyncAt.isEmpty {
                        Text("上次同步：\(Self.formatSyncTimestamp(status.lastSyncAt))")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.textSecondary)
                    }
                }

                Spacer(minLength: 0)

                if status.paired {
                    DuoTagBadge(
                        status.online ? "在线" : "离线",
                        foreground: status.online ? DuoTheme.ok : DuoTheme.warning,
                        background: (status.online ? DuoTheme.ok : DuoTheme.warning).opacity(0.16),
                        font: .caption.weight(.semibold),
                        horizontalPadding: 10,
                        verticalPadding: 4
                    )
                }
            }

            if !status.capabilities.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(status.capabilities, id: \.self) { cap in
                            DuoTagBadge(
                                cap,
                                font: .caption2.weight(.medium),
                                horizontalPadding: 8,
                                verticalPadding: 4
                            )
                        }
                    }
                }
            }

            if status.paired {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(accent)
                        .padding(.top, 1)
                    Text("配对后抖音网页签名将优先由已配对桌面端代签，以保护桌面登录态不被挤下线。")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DuoTheme.surfaceElevated.opacity(0.65)))

                HStack(spacing: 10) {
                    Button {
                        Task { await performSync() }
                    } label: {
                        HStack(spacing: 6) {
                            if isSyncing {
                                ProgressView().controlSize(.small).tint(DuoTheme.textPrimary)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(isSyncing ? "同步中…" : "立即同步")
                        }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                    .disabled(isMutatingCompanion)

                    Button {
                        confirmUnpair = true
                    } label: {
                        HStack(spacing: 6) {
                            if isUnpairing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "link.badge.minus")
                            }
                            Text("断开连接")
                        }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                    .disabled(isMutatingCompanion)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
    }

    private var savedCompanionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("已配对历史（支持多设备与离线快照切换）")
                .font(.caption.weight(.medium))
                .foregroundStyle(DuoTheme.textSecondary)

            VStack(spacing: 8) {
                ForEach(status.saved) { item in
                    savedCompanionRow(item)
                }
            }
        }
    }

    private func savedCompanionRow(_ item: SavedCompanion) -> some View {
        let name = displayName(for: item)
        let showRePair = item.active && !item.online && !item.host.isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(item.online ? DuoTheme.ok : (item.active ? DuoTheme.warning : DuoTheme.textTertiary))
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(1)

                    if !item.host.isEmpty {
                        Text(Self.formatHostPort(host: item.host, port: item.port))
                            .font(.caption2.monospaced())
                            .foregroundStyle(DuoTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    if !item.lastSyncAt.isEmpty {
                        Text("上次同步：\(Self.formatSyncTimestamp(item.lastSyncAt))")
                            .font(.caption2)
                            .foregroundStyle(DuoTheme.textTertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if item.active {
                    DuoTagBadge(
                        "当前",
                        foreground: accent,
                        background: accent.opacity(0.18),
                        horizontalPadding: 6
                    )
                }
            }

            HStack(spacing: 8) {
                if item.hasSnapshot {
                    DuoTagBadge(
                        item.snapshotFiles > 0 ? "离线快照 · \(item.snapshotFiles)" : "离线快照",
                        font: .caption2.weight(.medium),
                        horizontalPadding: 6
                    )
                }

                Spacer(minLength: 4)

                if !item.active {
                    Button {
                        Task { await performActivateSaved(peerId: item.peerId, fallbackName: name) }
                    } label: {
                        if activatingPeerId == item.peerId {
                            ProgressView().controlSize(.mini).tint(DuoTheme.textPrimary)
                        } else {
                            Text("切换")
                        }
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accent, compact: true))
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isMutatingCompanion)
                } else if showRePair {
                    Button {
                        beginPairing(
                            with: CompanionPeer(
                                id: item.peerId,
                                name: name,
                                host: item.host,
                                port: item.port,
                                version: item.version
                            )
                        )
                    } label: {
                        Text("重配对")
                    }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: accent, compact: true))
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isMutatingCompanion)
                }

                Button {
                    pendingRemoveCompanion = item
                } label: {
                    if removingPeerId == item.peerId {
                        ProgressView().controlSize(.mini).tint(DuoTheme.danger)
                    } else {
                        Text("移除")
                    }
                }
                .buttonStyle(DuoPillButtonStyle(active: false, accent: DuoTheme.danger, compact: true, destructive: true))
                .fixedSize(horizontal: true, vertical: false)
                .disabled(isMutatingCompanion)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DuoTheme.surface))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(item.active ? accent.opacity(0.45) : DuoTheme.stroke, lineWidth: 1)
        )
    }

    private var statusHeadline: String {
        if status.online {
            return "已连接 \(status.peerName.isEmpty ? "客厅伴侣" : status.peerName)"
        }
        if status.paired {
            return "已配对 \(status.peerName.isEmpty ? "客厅伴侣" : status.peerName)"
        }
        if !status.saved.isEmpty {
            return "当前未连接伴侣（已保存 \(status.saved.count) 台）"
        }
        return "未配对伴侣设备"
    }

    private var discoveryControls: some View {
        HStack(spacing: 10) {
            Button {
                showManualEntry = false
                startCombinedDiscovery(clearFeedback: true)
            } label: {
                HStack(spacing: 6) {
                    if isGoDiscovering {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "dot.radiowaves.left.and.right")
                    }
                    Text(isGoDiscovering ? "搜索中…" : "扫描伴侣")
                }
            }
            .buttonStyle(DuoPillButtonStyle(active: !showManualEntry, accent: accent, compact: true))
            .fixedSize(horizontal: true, vertical: false)
            .disabled(isGoDiscovering)

            Button {
                manualError = ""
                showManualEntry.toggle()
            } label: {
                Label("手动输入", systemImage: "keyboard")
            }
            .buttonStyle(DuoPillButtonStyle(active: showManualEntry, accent: accent, compact: true))
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var manualAddressCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("输入桌面端显示的 IP:端口（如 192.168.1.10:43220，留空端口则自动探测）")
                .font(.caption)
                .foregroundStyle(DuoTheme.textSecondary)

            HStack(spacing: 8) {
                TextField("192.168.1.10:43220", text: $manualInput)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    .submitLabel(.next)
                    .onSubmit {
                        beginManualPairing()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DuoTheme.surfaceElevated))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))

                Button("下一步") {
                    beginManualPairing()
                }
                .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                .fixedSize(horizontal: true, vertical: false)
            }

            if !manualError.isEmpty {
                Text(manualError)
                    .font(.caption)
                    .foregroundStyle(DuoTheme.danger)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
    }

    @ViewBuilder
    private var discoveredPeersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !bonjourScanner.notice.isEmpty {
                Text(bonjourScanner.notice)
                    .font(.caption2)
                    .foregroundStyle(DuoTheme.textTertiary)
            }

            if !discoveryError.isEmpty {
                Text(discoveryError)
                    .font(.caption)
                    .foregroundStyle(DuoTheme.warning)
            }

            if !mergedPeers.isEmpty {
                Text("发现的伴侣设备（已保存可一键重连，新设备轻点配对）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DuoTheme.textSecondary)

                VStack(spacing: 8) {
                    ForEach(mergedPeers) { peer in
                        let savedMatch = status.saved.first(where: { !$0.peerId.isEmpty && $0.peerId == peer.id })
                        let needsRePair = savedMatch.map { saved in
                            (saved.host != peer.host || saved.port != peer.port) || (saved.active && !saved.online)
                        } ?? false
                        let isAlreadyActive = (savedMatch?.active == true) && !needsRePair
                        let actionLabel: String = {
                            if isAlreadyActive { return "当前" }
                            if needsRePair { return "重配对" }
                            return savedMatch != nil ? "重连" : "配对"
                        }()
                        Button {
                            if needsRePair {
                                beginPairing(with: peer)
                            } else if let saved = savedMatch, !saved.active {
                                let name = !saved.peerName.isEmpty
                                    ? saved.peerName
                                    : (!peer.name.isEmpty ? peer.name : displayName(for: saved))
                                Task { await performActivateSaved(peerId: saved.peerId, fallbackName: name) }
                            } else if !isAlreadyActive {
                                beginPairing(with: peer)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "desktopcomputer")
                                    .font(.title3)
                                    .foregroundStyle(accent)
                                    .frame(width: 36, height: 36)
                                    .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.name.isEmpty ? peer.host : peer.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(DuoTheme.textPrimary)
                                        .lineLimit(1)
                                    Text(Self.formatHostPort(host: peer.host, port: peer.port) + (peer.version.isEmpty ? "" : " · \(peer.version)"))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(DuoTheme.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer(minLength: 0)

                                if activatingPeerId == peer.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text(actionLabel)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isAlreadyActive ? DuoTheme.ok : accent)
                                        .fixedSize()
                                }
                                if !isAlreadyActive {
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(DuoTheme.textTertiary)
                                }
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DuoTheme.surface))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(isAlreadyActive || isMutatingCompanion)
                    }
                }
            } else if hasSearchedOnce && !isGoDiscovering {
                Text("暂未发现局域网伴侣。请确认电脑/NAS 与 iPhone 在同一 Wi-Fi 并开启「客厅伴侣服务」，或点「手动输入」输入 IP:端口。")
                    .font(.caption)
                    .foregroundStyle(DuoTheme.textSecondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DuoTheme.surface))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
            }
        }
    }

    private func pinEntryCard(for peer: CompanionPeer) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("与「\(peer.name.isEmpty ? peer.host : peer.name)」配对")
                        .font(.headline)
                        .foregroundStyle(DuoTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(peer.port > 0 ? Self.formatHostPort(host: peer.host, port: peer.port) : "\(peer.host)（自动探测端口）")
                        .font(.caption.monospaced())
                        .foregroundStyle(DuoTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Button("取消") {
                    pairingTarget = nil
                    pinCode = ""
                    pairingError = ""
                    pinFieldFocused = false
                }
                .buttonStyle(.borderless)
                .foregroundStyle(DuoTheme.textSecondary)
                .fixedSize(horizontal: true, vertical: false)
            }

            Text("请输入电脑/NAS 上显示的 6 位配对码：")
                .font(.footnote)
                .foregroundStyle(DuoTheme.textSecondary)

            ZStack {
                // Visual 6-digit PIN boxes
                HStack(spacing: 8) {
                    ForEach(0..<6, id: \.self) { index in
                        let digit = digitAt(index)
                        Text(digit)
                            .font(.system(size: 24, weight: .bold, design: .monospaced))
                            .foregroundStyle(DuoTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DuoTheme.surfaceElevated))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(
                                        index == pinCode.count && pinFieldFocused ? accent : DuoTheme.stroke,
                                        lineWidth: index == pinCode.count && pinFieldFocused ? 1.5 : 1
                                    )
                            )
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    pinFieldFocused = true
                }

                // Transparent native numeric TextField for system keyboard / paste support
                TextField("", text: $pinCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused($pinFieldFocused)
                    .opacity(0.01)
                    .frame(height: 52)
                    .onChange(of: pinCode) { _, newValue in
                        let digitsOnly = newValue.filter { $0.isASCII && $0.isNumber }
                        let clipped = String(digitsOnly.prefix(6))
                        if clipped != pinCode {
                            pinCode = clipped
                        }
                    }
            }

            if !pairingError.isEmpty {
                Label(pairingError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DuoTheme.danger)
            }

            let confirmDisabled = isMutatingCompanion || pinCode.count != 6
            HStack(spacing: 10) {
                Button {
                    Task { await submitPairing(peer: peer) }
                } label: {
                    HStack(spacing: 6) {
                        if isPairing {
                            ProgressView().controlSize(.small).tint(onAccent)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                        }
                        Text(isPairing ? "正在配对…" : "确认配对")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DuoSolidButtonStyle(accent: accent, onAccent: onAccent))
                .disabled(confirmDisabled)
                .opacity(confirmDisabled ? 0.5 : 1.0)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(accent.opacity(0.45), lineWidth: 1))
        .toolbar {
            if isActive {
                ToolbarItemGroup(placement: .keyboard) {
                    Button("完成") {
                        pinFieldFocused = false
                    }
                    Spacer()
                    Button("确认配对") {
                        Task { await submitPairing(peer: peer) }
                    }
                    .fontWeight(.semibold)
                    .disabled(isMutatingCompanion || pinCode.count != 6)
                }
            }
        }
        .onAppear {
            if isActive {
                pinFieldFocused = true
            }
        }
    }

    private func digitAt(_ index: Int) -> String {
        guard index < pinCode.count else { return "" }
        let idx = pinCode.index(pinCode.startIndex, offsetBy: index)
        return String(pinCode[idx])
    }

    // MARK: - Actions

    private func syncDiscoveryLifecycle() {
        if isActive && scenePhase == .active && !status.paired {
            if !bonjourScanner.isScanning && !isGoDiscovering {
                startCombinedDiscovery()
            }
        } else {
            stopDiscovery()
        }
    }

    private func startCombinedDiscovery(clearFeedback: Bool = false) {
        guard scenePhase == .active else {
            stopDiscovery()
            return
        }
        discoveryTask?.cancel()
        discoveryGeneration += 1
        let generation = discoveryGeneration
        discoveryError = ""
        if clearFeedback {
            feedbackMessage = ""
        }
        isGoDiscovering = true
        bonjourScanner.start()

        discoveryTask = Task {
            await runCoreDiscovery(generation: generation)
        }
    }

    private func stopDiscovery() {
        discoveryTask?.cancel()
        discoveryTask = nil
        discoveryGeneration += 1
        isGoDiscovering = false
        bonjourScanner.stop()
    }

    @MainActor
    private func runCoreDiscovery(generation: Int) async {
        do {
            let peers = try await client.discoverCompanions()
            guard !Task.isCancelled, discoveryGeneration == generation else { return }
            goDiscoveredPeers = peers
        } catch {
            guard !Task.isCancelled, discoveryGeneration == generation else { return }
            if !(error is CancellationError), bonjourScanner.peers.isEmpty {
                discoveryError = "Core 局域网探测未返回结果：\(error.localizedDescription)"
            }
        }
        if discoveryGeneration == generation {
            isGoDiscovering = false
            hasSearchedOnce = true
        }
    }

    private func beginManualPairing() {
        manualError = ""
        guard let parsed = Self.parseManualAddress(manualInput) else {
            manualError = "地址格式无效，请输入如 192.168.1.10:43220 或 192.168.1.10"
            return
        }
        let peer = CompanionPeer(
            id: "\(parsed.host):\(parsed.port)",
            name: parsed.host,
            host: parsed.host,
            port: parsed.port,
            version: ""
        )
        showManualEntry = false
        beginPairing(with: peer)
    }

    private func beginPairing(with peer: CompanionPeer) {
        showManualEntry = false
        pairingTarget = peer
        pinCode = ""
        pairingError = ""
        feedbackMessage = ""
    }

    @MainActor
    private func submitPairing(peer: CompanionPeer) async {
        guard !isMutatingCompanion, pinCode.count == 6 else { return }
        isPairing = true
        pairingError = ""
        defer { isPairing = false }

        do {
            let result = try await client.pair(PairRequest(host: peer.host, port: peer.port, code: pinCode))
            if result.paired {
                stopDiscovery()
                pairingTarget = nil
                pinCode = ""
                pinFieldFocused = false
                onCompanionChanged()
                let name = result.peerName.isEmpty ? peer.name : result.peerName
                reportFeedback("已成功配对「\(name)」，正在同步配置…", isError: false)
                let synced: Bool
                do {
                    try await client.companionSync()
                    synced = true
                } catch {
                    synced = false
                }
                reportFeedback(
                    synced ? "已配对「\(name)」并完成同步。" : "已成功配对「\(name)」，可稍后点击立即同步。",
                    isError: false
                )
                onCompanionChanged()
            } else {
                pairingError = "配对未完成，请核对 6 位配对码后重试。"
            }
        } catch {
            pairingError = error.localizedDescription
        }
    }

    @MainActor
    private func performSync() async {
        guard !isMutatingCompanion else { return }
        isSyncing = true
        feedbackMessage = ""
        defer { isSyncing = false }

        do {
            try await client.companionSync()
            reportFeedback("已与客厅伴侣完成同步。", isError: false)
            onCompanionChanged()
        } catch {
            reportFeedback("同步失败：\(error.localizedDescription)", isError: true)
        }
    }

    @MainActor
    private func performUnpair() async {
        guard !isMutatingCompanion else { return }
        isUnpairing = true
        feedbackMessage = ""
        defer { isUnpairing = false }

        do {
            try await client.unpair()
            reportFeedback("已断开当前客厅伴侣连接。", isError: false)
            onCompanionChanged()
        } catch {
            reportFeedback("断开连接失败：\(error.localizedDescription)", isError: true)
        }
    }

    @MainActor
    private func performActivateSaved(peerId: String, fallbackName: String) async {
        guard !isMutatingCompanion else { return }
        activatingPeerId = peerId
        feedbackMessage = ""
        defer { activatingPeerId = nil }

        do {
            let result = try await client.activateCompanion(peerId: peerId)
            stopDiscovery()
            pairingTarget = nil
            pinCode = ""
            pairingError = ""
            pinFieldFocused = false
            let name = result.peerName.isEmpty ? fallbackName : result.peerName
            if result.online {
                reportFeedback("已切换至「\(name)」，正在同步…", isError: false)
            } else if result.appliedSnapshot {
                reportFeedback("已切换至「\(name)」并恢复离线配置快照。", isError: false)
            } else {
                reportFeedback("已切换至「\(name)」，正在重连…", isError: false)
            }
            onCompanionChanged()
        } catch {
            reportFeedback("切换伴侣失败：\(error.localizedDescription)", isError: true)
        }
    }

    @MainActor
    private func performRemoveSaved(_ item: SavedCompanion) async {
        guard !isMutatingCompanion else { return }
        removingPeerId = item.peerId
        feedbackMessage = ""
        defer { removingPeerId = nil }

        do {
            try await client.removeSavedCompanion(peerId: item.peerId)
            let label = displayName(for: item)
            reportFeedback("已移除伴侣「\(label)」。", isError: false)
            onCompanionChanged()
        } catch {
            reportFeedback("移除伴侣失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func reportFeedback(_ message: String, isError: Bool) {
        if let onToast {
            onToast(message)
            if isError {
                feedbackIsError = true
                feedbackMessage = message
            } else {
                feedbackMessage = ""
            }
        } else {
            feedbackIsError = isError
            feedbackMessage = message
        }
    }

    // MARK: - Pure Helpers

    /// Parses `"host:port"`, `"host"`, `"[ipv6]:port"`, unbracketed IPv6 (`"::1"` / `"fe80::1%en0"`),
    /// or `"http://host:port"`, normalizing fullwidth Chinese punctuation (`：` / `。`).
    public static func parseManualAddress(_ raw: String) -> (host: String, port: Int)? {
        var text = raw
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "［", with: "[")
            .replacingOccurrences(of: "］", with: "]")
            .replacingOccurrences(of: "【", with: "[")
            .replacingOccurrences(of: "】", with: "]")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.lowercased().hasPrefix("http://") {
            text = String(text.dropFirst("http://".count))
        } else if text.lowercased().hasPrefix("https://") {
            text = String(text.dropFirst("https://".count))
        }
        if let slashIdx = text.firstIndex(of: "/") {
            text = String(text[..<slashIdx])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // Bracketed IPv6: [::1]:43220 or [fe80::1%en0]
        if text.hasPrefix("[") {
            guard let closeIdx = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex)..<closeIdx])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { return nil }
            let rest = String(text[text.index(after: closeIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.isEmpty { return (host, 0) }
            guard rest.hasPrefix(":"),
                  let port = Int(rest.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)),
                  (1...65535).contains(port) else {
                return nil
            }
            return (host, port)
        }

        // Standard host, host:port, or unbracketed IPv6 literal
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 1 {
            let host = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty, host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
                return nil
            }
            return (host, 0)
        }
        if parts.count == 2 {
            let host = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let portStr = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty,
                  host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  let port = Int(portStr),
                  (1...65535).contains(port) else {
                return nil
            }
            return (host, port)
        }
        // Unbracketed IPv6 address (e.g. "::1", "fe80::1%en0", "2001:db8::1")
        if isValidIPv6Literal(text) {
            return (text, 0)
        }
        return nil
    }

    private static func isValidIPv6Literal(_ raw: String) -> Bool {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let zoneIndex = candidate.firstIndex(of: "%") {
            candidate = String(candidate[..<zoneIndex])
        }
        guard !candidate.isEmpty else { return false }
        var addr6 = in6_addr()
        return inet_pton(AF_INET6, candidate, &addr6) == 1
    }

    private static func formatHostPort(host: String, port: Int) -> String {
        guard port > 0 else { return host }
        if host.contains(":") && !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }

    @MainActor
    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    @MainActor
    private static let isoPlainFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    @MainActor
    private static let syncDisplayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    @MainActor
    private static func formatSyncTimestamp(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let date = isoFractionalFormatter.date(from: trimmed)
            ?? isoPlainFormatter.date(from: trimmed)
        guard let date else { return trimmed }
        return syncDisplayFormatter.string(from: date)
    }

    /// Deduplicates Bonjour peers and Go core probe peers by peer ID or `host:port`.
    public static func mergePeers(bonjour: [CompanionPeer], corePeers: [CompanionPeer]) -> [CompanionPeer] {
        var byKey: [String: CompanionPeer] = [:]
        var order: [String] = []

        func upsert(_ peer: CompanionPeer) {
            let key = peer.id.isEmpty ? "\(peer.host):\(peer.port)" : peer.id
            if var existing = byKey[key] {
                if existing.name.isEmpty || existing.name == existing.host, !peer.name.isEmpty {
                    existing.name = peer.name
                }
                if existing.version.isEmpty && !peer.version.isEmpty {
                    existing.version = peer.version
                }
                if existing.host.contains(":") && !peer.host.contains(":") {
                    existing.host = peer.host
                    existing.port = peer.port
                }
                byKey[key] = existing
            } else {
                byKey[key] = peer
                order.append(key)
            }
        }

        for peer in corePeers { upsert(peer) }
        for peer in bonjour { upsert(peer) }

        return order.compactMap { byKey[$0] }
    }
}
