import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

// MARK: - Scene Active Gate for Background-Safe Polling

/// Coordinates `QRLoginSheet` polling with iOS `scenePhase` transitions so backgrounding
/// (e.g. switching to Safari for YouTube OAuth Device Code verification while `Core.Suspend()`
/// tears down local sockets) pauses polling cleanly and triggers an immediate post-resume poll
/// once `CoreRuntime.resume()` finishes rebinding.
@MainActor
private final class QRSceneActiveGate: ObservableObject {
    private(set) var isActive: Bool = true
    private(set) var resumedAfterInactive: Bool = false

    private var activeWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    private var sleepWaiters: [(id: UUID, timerTask: Task<Void, Never>, continuation: CheckedContinuation<Bool, Never>)] = []

    func update(scenePhase: ScenePhase) {
        let nextActive = (scenePhase == .active)
        guard nextActive != isActive else { return }
        isActive = nextActive
        if nextActive {
            resumedAfterInactive = true
            let pendingActive = activeWaiters
            activeWaiters.removeAll()
            for item in pendingActive {
                item.continuation.resume()
            }
            let pendingSleep = sleepWaiters
            sleepWaiters.removeAll()
            for item in pendingSleep {
                item.timerTask.cancel()
                item.continuation.resume(returning: true)
            }
        }
    }

    func consumeResumedFlag() -> Bool {
        let flag = resumedAfterInactive
        resumedAfterInactive = false
        return flag
    }

    func waitUntilActive() async {
        if isActive || Task.isCancelled { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if isActive || Task.isCancelled {
                    continuation.resume()
                    return
                }
                activeWaiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelActiveWaiter(id: waiterID)
            }
        }
    }

    /// Sleeps for `seconds`, waking early with `true` if the scene returns to `.active` after backgrounding.
    func sleepOrWakeOnResume(seconds: Double) async -> Bool {
        if Task.isCancelled { return false }
        if resumedAfterInactive && isActive { return true }
        let waiterID = UUID()
        let nanos = UInt64(max(0.05, seconds) * 1_000_000_000)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                let timerTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: nanos)
                    self?.completeSleepWaiter(id: waiterID, wokeForResume: false)
                }
                sleepWaiters.append((id: waiterID, timerTask: timerTask, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.completeSleepWaiter(id: waiterID, wokeForResume: false)
            }
        }
    }

    func cancelAll() {
        let pendingActive = activeWaiters
        activeWaiters.removeAll()
        for item in pendingActive {
            item.continuation.resume()
        }
        let pendingSleep = sleepWaiters
        sleepWaiters.removeAll()
        for item in pendingSleep {
            item.timerTask.cancel()
            item.continuation.resume(returning: false)
        }
    }

    private func cancelActiveWaiter(id: UUID) {
        guard let idx = activeWaiters.firstIndex(where: { $0.id == id }) else { return }
        let item = activeWaiters.remove(at: idx)
        item.continuation.resume()
    }

    private func completeSleepWaiter(id: UUID, wokeForResume: Bool) {
        guard let idx = sleepWaiters.firstIndex(where: { $0.id == id }) else { return }
        let item = sleepWaiters.remove(at: idx)
        item.timerTask.cancel()
        item.continuation.resume(returning: wokeForResume)
    }
}

// MARK: - QR / OAuth Device Code Login Sheet

/// Modal sheet for QR code login (Bilibili, Douyin, Hongguo, Renren, Ximalaya, plugins)
/// and OAuth Device Code login (YouTube).
///
/// Renders either `data:image/*;base64,...` bitmaps returned by Douyin / Hongguo / Ximalaya
/// or generates a sharp QR bitmap locally via `CIFilter.qrCodeGenerator()`.
public struct QRLoginSheet: View {
    private enum LoginPhase: Equatable {
        case starting
        case waiting
        case scanned
        case confirmed(account: String)
        case expired(message: String)
        case failed(message: String)
    }

    public let mode: CoreMode
    public let modeLabel: String
    public let client: any CoreClientProtocol
    public let modeInfos: [ModeInfo]
    public let oledBlack: Bool
    public let onSuccess: () -> Void
    public let onDismiss: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @StateObject private var sceneGate = QRSceneActiveGate()

    @State private var session: QRStart?
    @State private var currentQRPayload: String = ""
    @State private var qrImage: UIImage?
    @State private var phase: LoginPhase = .starting
    @State private var statusMessage: String = ""
    @State private var restartToken: Int = 0
    @State private var copiedCode: Bool = false
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var loginTask: Task<Void, Never>?
    @State private var expiresAt: Date?
    @State private var remainingSec: Int = 0

    private static let ciContext = CIContext()
    private static let resumeRebindDelayNanoseconds: UInt64 = 600_000_000

    public init(
        mode: CoreMode,
        modeLabel: String = "",
        client: any CoreClientProtocol,
        modeInfos: [ModeInfo] = [],
        oledBlack: Bool = false,
        onSuccess: @escaping () -> Void,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.mode = mode
        self.modeLabel = modeLabel.isEmpty ? mode.fallbackLabel : modeLabel
        self.client = client
        self.modeInfos = modeInfos
        self.oledBlack = oledBlack
        self.onSuccess = onSuccess
        self.onDismiss = onDismiss
    }

    private var accentColor: Color {
        DuoTheme.accentColor(for: mode, modeInfos: modeInfos)
    }

    private var canvasBackground: Color {
        DuoTheme.canvasBackground(oledBlack: oledBlack)
    }

    private var isCountdownActive: Bool {
        expiresAt != nil && (phase == .waiting || phase == .scanned)
    }

    private var isCompactHeight: Bool {
        verticalSizeClass == .compact
    }

    private var hasDeviceCodeCard: Bool {
        guard let session else { return false }
        return !session.userCode.isEmpty || !session.verificationUrl.isEmpty
    }

    private var qrCardSize: CGFloat {
        if isCompactHeight {
            return 168
        }
        return hasDeviceCodeCard ? 196 : 232
    }

    private var qrImageSize: CGFloat {
        qrCardSize - (isCompactHeight ? 20 : 28)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                if isCompactHeight {
                    HStack(alignment: .center, spacing: 20) {
                        qrContentCard
                        VStack(alignment: .leading, spacing: 12) {
                            headerBadge
                            if let session, hasDeviceCodeCard {
                                deviceCodeCard(session)
                            }
                            statusSection
                            actionButtons
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity)
                } else {
                    VStack(spacing: hasDeviceCodeCard ? 14 : 20) {
                        headerBadge
                        qrContentCard
                        if let session, hasDeviceCodeCard {
                            deviceCodeCard(session)
                        }
                        statusSection
                        actionButtons
                    }
                    .padding(hasDeviceCodeCard ? 16 : 20)
                    .frame(maxWidth: 460)
                    .frame(maxWidth: .infinity)
                }
            }
            .background(canvasBackground)
            .navigationTitle("\(modeLabel) 登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        closeSheet()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        restartFlow()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新二维码")
                }
            }
        }
        .tint(accentColor)
        .preferredColorScheme(.dark)
        .onAppear {
            sceneGate.update(scenePhase: scenePhase)
            if loginTask == nil && session == nil && phase == .starting {
                startLoginLoop()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            sceneGate.update(scenePhase: newPhase)
            if newPhase == .active {
                refreshCountdownFromDeadline()
            }
        }
        .task(id: "\(restartToken)|\(isCountdownActive)") {
            await runCountdownTimer()
        }
        .onDisappear {
            loginTask?.cancel()
            loginTask = nil
            sceneGate.cancelAll()
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
    }

    private var headerBadge: some View {
        HStack(spacing: 10) {
            Image(systemName: ModeGroup.symbolName(for: mode))
                .font(.title3)
                .foregroundStyle(accentColor)
                .frame(width: 38, height: 38)
                .background(accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(modeLabel)
                    .font(.headline)
                    .foregroundStyle(DuoTheme.textPrimary)
                if let hint = session?.hint, !hint.isEmpty {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)
                } else {
                    Text(isCompactHeight ? "请使用对应 App 扫描左侧二维码完成授权" : "请使用对应 App 扫描下方二维码完成授权")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(isCompactHeight ? 10 : 14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
    }

    @ViewBuilder
    private var qrContentCard: some View {
        VStack(spacing: isCompactHeight ? 8 : 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.white)
                    .frame(width: qrCardSize, height: qrCardSize)

                if let qrImage {
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: qrImageSize, height: qrImageSize)
                        .opacity(isTerminalFailure ? 0.25 : 1.0)
                } else if case .starting = phase {
                    ProgressView()
                        .tint(DuoTheme.qrPlaceholderInk)
                } else if case .waiting = phase, currentQRPayload.isEmpty {
                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(DuoTheme.qrPlaceholderInk)
                        Text("正在获取二维码…")
                            .font(.caption)
                            .foregroundStyle(DuoTheme.qrPlaceholderInk)
                    }
                } else {
                    Image(systemName: "qrcode")
                        .font(.system(size: isCompactHeight ? 42 : 54))
                        .foregroundStyle(DuoTheme.qrPlaceholderInk)
                }

                if case .scanned = phase {
                    overlayMask(icon: "checkmark.circle.fill", color: DuoTheme.ok, text: "已扫码\n请在手机上确认")
                } else if case .confirmed = phase {
                    overlayMask(icon: "checkmark.seal.fill", color: DuoTheme.ok, text: "登录成功")
                } else if case .expired = phase {
                    overlayMask(icon: "clock.badge.exclamationmark.fill", color: DuoTheme.warning, text: "二维码已过期")
                } else if case .failed = phase {
                    overlayMask(icon: "exclamationmark.triangle.fill", color: DuoTheme.danger, text: "登录未完成")
                }
            }

            if remainingSec > 0 && (phase == .waiting || phase == .scanned) {
                Text("有效期剩余 \(remainingSec) 秒")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(DuoTheme.textTertiary)
            }
        }
        .padding(.vertical, (isCompactHeight || hasDeviceCodeCard) ? 2 : 8)
    }

    private func overlayMask(icon: String, color: Color, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: isCompactHeight ? 30 : 38))
                .foregroundStyle(color)
            Text(text)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DuoTheme.textPrimary)
                .multilineTextAlignment(.center)
        }
        .padding(8)
        .frame(width: qrCardSize, height: qrCardSize)
        .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func deviceCodeCard(_ start: QRStart) -> some View {
        VStack(spacing: isCompactHeight ? 10 : 14) {
            if !start.userCode.isEmpty {
                VStack(spacing: 6) {
                    Text("设备验证码")
                        .font(.caption)
                        .foregroundStyle(DuoTheme.textSecondary)

                    Button {
                        UIPasteboard.general.string = start.userCode
                        copiedCode = true
                        copiedResetTask?.cancel()
                        copiedResetTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            if !Task.isCancelled {
                                copiedCode = false
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Text(start.userCode)
                                .font(.system(size: isCompactHeight ? 24 : 30, weight: .bold, design: .monospaced))
                                .tracking(isCompactHeight ? 2 : 3)
                                .lineLimit(1)
                                .minimumScaleFactor(0.65)
                                .foregroundStyle(DuoTheme.textPrimary)
                            Image(systemName: copiedCode ? "checkmark.circle.fill" : "doc.on.doc")
                                .font(.callout)
                                .foregroundStyle(copiedCode ? DuoTheme.ok : accentColor)
                                .fixedSize()
                        }
                        .padding(.horizontal, isCompactHeight ? 14 : 18)
                        .padding(.vertical, isCompactHeight ? 8 : 12)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(DuoTheme.surfaceElevated))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Text(copiedCode ? "已复制验证码到剪贴板" : "轻点验证码即可复制")
                        .font(.caption2)
                        .foregroundStyle(copiedCode ? DuoTheme.ok : DuoTheme.textTertiary)
                }
            }

            if !start.verificationUrl.isEmpty,
               let verifyURL = URL(string: start.verificationUrl),
               ["http", "https"].contains(verifyURL.scheme?.lowercased() ?? "") {
                VStack(spacing: 8) {
                    Text(start.verificationUrl)
                        .font(.caption.monospaced())
                        .foregroundStyle(DuoTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Button {
                        if !start.userCode.isEmpty {
                            UIPasteboard.general.string = start.userCode
                        }
                        UIApplication.shared.open(verifyURL)
                    } label: {
                        Label("在 Safari 中打开验证页", systemImage: "safari.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DuoPillButtonStyle(active: true, accent: accentColor))
                }
            }
        }
        .padding(isCompactHeight ? 12 : 16)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DuoTheme.stroke, lineWidth: 1))
    }

    private var statusSection: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 8, height: 8)
            Text(statusSummaryText)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(DuoTheme.textPrimary)
                .multilineTextAlignment(isCompactHeight ? .leading : .center)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Capsule().fill(DuoTheme.surface))
        .overlay(Capsule().stroke(DuoTheme.stroke, lineWidth: 1))
    }

    @ViewBuilder
    private var actionButtons: some View {
        if isTerminalFailure {
            Button {
                restartFlow()
            } label: {
                Label("重新获取二维码", systemImage: "arrow.clockwise")
            }
            .buttonStyle(DuoPillButtonStyle(active: true, accent: accentColor))
        }
    }

    private var isTerminalFailure: Bool {
        switch phase {
        case .expired, .failed: return true
        default: return false
        }
    }

    private var statusDotColor: Color {
        switch phase {
        case .starting, .waiting: return accentColor
        case .scanned: return DuoTheme.ok
        case .confirmed: return DuoTheme.ok
        case .expired: return DuoTheme.warning
        case .failed: return DuoTheme.danger
        }
    }

    private var statusSummaryText: String {
        switch phase {
        case .starting:
            return "正在初始化登录会话…"
        case .waiting:
            return statusMessage.isEmpty ? "等待扫码" : statusMessage
        case .scanned:
            return statusMessage.isEmpty ? "已扫码请确认" : statusMessage
        case .confirmed(let account):
            if account.isEmpty { return "登录成功" }
            return "登录成功：\(account)"
        case .expired(let msg):
            return msg.isEmpty ? "已过期，请刷新重试" : msg
        case .failed(let msg):
            return msg.isEmpty ? "登录失败，请重试" : msg
        }
    }

    private func startLoginLoop() {
        loginTask?.cancel()
        loginTask = Task { @MainActor in
            await runLoginLoop()
        }
    }

    private func restartFlow() {
        loginTask?.cancel()
        loginTask = nil
        session = nil
        currentQRPayload = ""
        qrImage = nil
        statusMessage = ""
        expiresAt = nil
        remainingSec = 0
        phase = .starting
        restartToken += 1
        startLoginLoop()
    }

    private func closeSheet() {
        loginTask?.cancel()
        loginTask = nil
        onDismiss()
        dismiss()
    }

    @MainActor
    private func expireSession() {
        guard phase == .waiting || phase == .scanned else { return }
        remainingSec = 0
        phase = .expired(message: "二维码已过期，请刷新重试")
        loginTask?.cancel()
        loginTask = nil
    }

    @MainActor
    private func refreshCountdownFromDeadline() {
        guard isCountdownActive, let deadline = expiresAt else { return }
        let remaining = deadline.timeIntervalSinceNow
        let left = max(0, Int(remaining.rounded(.up)))
        remainingSec = left
        if remaining <= 0 || left <= 0 {
            expireSession()
        }
    }

    @MainActor
    private func runCountdownTimer() async {
        guard isCountdownActive, let deadline = expiresAt else { return }
        while !Task.isCancelled && isCountdownActive {
            let remaining = deadline.timeIntervalSinceNow
            let left = max(0, Int(remaining.rounded(.up)))
            remainingSec = left
            if remaining <= 0 || left <= 0 {
                expireSession()
                return
            }
            let sleepDuration = min(1.0, max(0.05, remaining))
            do {
                try await Task.sleep(nanoseconds: UInt64(sleepDuration * 1_000_000_000))
            } catch {
                return
            }
        }
    }

    @MainActor
    private func runLoginLoop() async {
        phase = .starting
        statusMessage = ""
        expiresAt = nil
        remainingSec = 0

        if !sceneGate.isActive {
            await sceneGate.waitUntilActive()
            if Task.isCancelled { return }
            if sceneGate.consumeResumedFlag() {
                try? await Task.sleep(nanoseconds: Self.resumeRebindDelayNanoseconds)
                if Task.isCancelled { return }
            }
        } else {
            _ = sceneGate.consumeResumedFlag()
        }

        let started: QRStart
        do {
            started = try await client.qrStart(mode: mode)
        } catch {
            if Task.isCancelled { return }
            phase = .failed(message: error.localizedDescription)
            return
        }

        if Task.isCancelled { return }
        session = started
        if started.expiresInSec > 0 {
            let ttl = started.expiresInSec
            expiresAt = Date().addingTimeInterval(TimeInterval(ttl))
            remainingSec = ttl
        } else {
            expiresAt = nil
            remainingSec = 0
        }

        let initialPayload = started.qrUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? started.verificationUrl
            : started.qrUrl
        updateQRPayload(initialPayload)
        phase = .waiting

        var pollInterval = max(1, started.pollIntervalSec)
        var consecutiveTransientErrors = 0

        while !Task.isCancelled {
            guard phase == .waiting || phase == .scanned else { return }

            if let deadline = expiresAt, deadline <= Date() {
                expireSession()
                return
            }

            // Throttle Douyin while waiting for bridge-fetched QR so 20s bridgeEval calls never pile up.
            let sleepSec: Double
            if currentQRPayload.isEmpty && started.userCode.isEmpty {
                sleepSec = mode == .douyin ? max(2.0, Double(pollInterval)) : max(1.5, Double(pollInterval))
            } else {
                sleepSec = Double(pollInterval)
            }

            let wokeForResume = await sceneGate.sleepOrWakeOnResume(seconds: sleepSec)
            if Task.isCancelled { return }

            // Pause completely while app is inactive/background (e.g. Safari YouTube OAuth while Core is suspended).
            if !sceneGate.isActive {
                await sceneGate.waitUntilActive()
                if Task.isCancelled { return }
            }

            if wokeForResume || sceneGate.consumeResumedFlag() {
                // Allow CoreRuntime.resume() to finish rebinding loopback listeners before polling immediately.
                try? await Task.sleep(nanoseconds: Self.resumeRebindDelayNanoseconds)
                if Task.isCancelled { return }
                guard sceneGate.isActive else { continue }
                consecutiveTransientErrors = 0
            }

            if let deadline = expiresAt, deadline <= Date() {
                expireSession()
                return
            }
            guard phase == .waiting || phase == .scanned else { return }

            do {
                let poll = try await client.qrPoll(mode: mode, sessionId: started.sessionId)
                consecutiveTransientErrors = 0

                if !poll.qrUrl.isEmpty && poll.qrUrl != currentQRPayload {
                    updateQRPayload(poll.qrUrl)
                }
                if poll.slowDown {
                    pollInterval = min(pollInterval + 5, 30)
                }

                if poll.isDone {
                    phase = .confirmed(account: poll.account)
                    statusMessage = poll.message
                    try? await Task.sleep(nanoseconds: 550_000_000)
                    if !Task.isCancelled {
                        onSuccess()
                        closeSheet()
                    }
                    return
                }

                if poll.isDead {
                    if poll.status == "expired" {
                        phase = .expired(message: poll.message.isEmpty ? "已过期" : poll.message)
                    } else {
                        phase = .failed(message: poll.message.isEmpty ? "登录已取消或失败" : poll.message)
                    }
                    return
                }

                if poll.status == "scanned" {
                    phase = .scanned
                    statusMessage = poll.message.isEmpty ? "已扫码请确认" : poll.message
                } else {
                    phase = .waiting
                    statusMessage = poll.message.isEmpty ? "等待扫码" : poll.message
                }
            } catch {
                if Task.isCancelled { return }
                // If an in-flight poll failed because iOS suspended the app mid-request, pause cleanly and retry on resume.
                if !sceneGate.isActive || sceneGate.resumedAfterInactive {
                    await sceneGate.waitUntilActive()
                    if Task.isCancelled { return }
                    _ = sceneGate.consumeResumedFlag()
                    try? await Task.sleep(nanoseconds: Self.resumeRebindDelayNanoseconds)
                    if Task.isCancelled { return }
                    consecutiveTransientErrors = 0
                    continue
                }
                if let apiErr = error as? CoreAPIError, (400..<500).contains(apiErr.status) {
                    phase = .failed(message: apiErr.localizedDescription)
                    return
                }
                consecutiveTransientErrors += 1
                if consecutiveTransientErrors >= 5 {
                    phase = .failed(message: error.localizedDescription)
                    return
                }
                statusMessage = "网络波动，正在重试…"
            }
        }
    }

    private func updateQRPayload(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        currentQRPayload = trimmed
        qrImage = Self.renderQRImage(from: trimmed)
    }

    /// Renders either a `data:image/*;base64,...` bitmap or generates a QR bitmap via `CIFilter.qrCodeGenerator()`.
    public static func renderQRImage(from raw: String) -> UIImage? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Decode inline base64 data URI returned by Douyin / Hongguo / Ximalaya.
        // Never fall through to CIFilter for a malformed data:image/ payload.
        if trimmed.lowercased().hasPrefix("data:image/") {
            guard let commaIndex = trimmed.firstIndex(of: ",") else { return nil }
            var base64Part = String(trimmed[trimmed.index(after: commaIndex)...])
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            if base64Part.contains("%"), let unescaped = base64Part.removingPercentEncoding {
                base64Part = unescaped
                    .components(separatedBy: .whitespacesAndNewlines)
                    .joined()
            }
            // Normalize URL-safe Base64 and restore missing '=' padding.
            base64Part = base64Part
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let remainder = base64Part.count % 4
            if remainder == 1 {
                return nil
            } else if remainder > 0 {
                base64Part.append(String(repeating: "=", count: 4 - remainder))
            }
            guard let data = Data(base64Encoded: base64Part, options: .ignoreUnknownCharacters),
                  let decoded = UIImage(data: data) else {
                return nil
            }
            return decoded
        }

        // 2. Generate crisp QR code via CoreImage
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(trimmed.utf8)
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
