import AVFoundation
import Foundation
import SwiftUI
import UIKit

/// Danmaku placement kind matching Bilibili modes (1 = scroll, 4 = bottom, 5 = top).
public enum DanmakuKind: Int, Equatable, Sendable {
    case scroll = 1
    case bottom = 4
    case top = 5

    public static func from(mode: Int) -> DanmakuKind {
        switch mode {
        case 4: return .bottom
        case 5: return .top
        default: return .scroll
        }
    }
}

/// Active on-screen danmaku bullet managed by `DanmakuEngine`.
public struct DanmakuBullet: Identifiable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let colorRGB: UInt32
    public let kind: DanmakuKind
    public let lane: Int
    public let renderStartSec: Double
    public let durationSec: Double
    public let size: Int
    public let widthPx: CGFloat

    public init(
        id: String = UUID().uuidString,
        text: String,
        colorRGB: UInt32,
        kind: DanmakuKind,
        lane: Int,
        renderStartSec: Double,
        durationSec: Double,
        size: Int,
        widthPx: CGFloat = 0
    ) {
        self.id = id
        self.text = text
        self.colorRGB = colorRGB
        self.kind = kind
        self.lane = lane
        self.renderStartSec = renderStartSec
        self.durationSec = durationSec
        self.size = size
        self.widthPx = widthPx
    }
}

/// Manages VOD 6-minute segment loading with sliding-window eviction & exponential retry backoff,
/// live WebSocket streams with throttled UI publishing, blocklist & spoiler-free filtering,
/// wall-clock bullet velocity, and strictly non-overlapping scroll/top/bottom lane scheduling.
@MainActor
public final class DanmakuEngine: ObservableObject {
    public static let segmentDurationSec: Double = 360.0
    public static let scrollDurationSec: Double = 8.0
    public static let fixedDurationSec: Double = 4.0
    public static let catchUpWindowSec: Double = 1.0
    private static let maxRecentItems: Int = 200
    private static let maxItemsPerSegment: Int = 3_000
    private static let maxSegmentRetries: Int = 3
    private static let segmentRetryBackoffs: [CFTimeInterval] = [2.0, 6.0, 15.0]
    private static let recentPublishIntervalSec: CFTimeInterval = 1.0
    private static let horizontalGapPx: CGFloat = 24.0
    private static let centerClearancePx: CGFloat = 12.0

    // Configuration published for UI panels and Canvas renderers.
    @Published public var isEnabled: Bool = true
    @Published public var density: Double = 1.0
    @Published public var opacity: Double = 0.85
    @Published public var fontScale: Double = 1.0
    @Published public var areaFraction: Double = 0.35
    @Published public var blockKeywords: [String] = [] {
        didSet {
            normalizedBlockKeywords = blockKeywords
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        }
    }

    @Published public private(set) var loadedCount: Int = 0
    /// Incremented on seek/clear/settings changes so paused `Canvas` views repaint immediately.
    @Published public private(set) var renderRevision: Int = 0
    /// Recent non-blocked, spoiler-free danmaku entries exposed for side panels (throttled to <=1Hz).
    @Published public private(set) var recentItems: [DanmakuItem] = []

    /// Set to `true` while a danmaku history/live list panel is visible on screen so periodic ticks
    /// only rebuild `recentItems` when the user can actually see it.
    public var isRecentPanelVisible: Bool = false

    public private(set) var isLiveMode: Bool = false

    /// True when a VOD danmaku endpoint is configured (even while segment 0 is still loading or empty).
    public var hasActiveVODEndpoint: Bool {
        !isLiveMode && !vodEndpoint.isEmpty
    }

    // High-frequency scheduling state kept non-@Published to prevent 60fps SwiftUI re-diffing.
    private var normalizedBlockKeywords: [String] = []
    private var entries: [DanmakuItem] = []
    private var vodSegments: [Int: [DanmakuItem]] = [:]
    private var manualEntries: [DanmakuItem] = []
    private var cursor: Int = 0
    private var lastTickSec: Double = -.infinity
    private var lastSyncTimeSec: Double = 0
    private var internalLoadedCount: Int = 0
    private var lastRecentPublishClock: CFTimeInterval = -.infinity

    private var activeBullets: [DanmakuBullet] = []
    private var totalRows: Int = 8
    private var laneCount: Int = 8
    private var bottomLaneCount: Int = 2
    private var scrollLaneStart: [Double] = Array(repeating: -.infinity, count: 8)
    private var scrollLaneWidthPx: [CGFloat] = Array(repeating: 0, count: 8)
    private var topLaneFreeAt: [Double] = Array(repeating: -.infinity, count: 8)
    private var bottomLaneFreeAt: [Double] = Array(repeating: -.infinity, count: 2)

    private var textWidthCache: [String: CGFloat] = [:]
    private var cachedWidthFontScale: Double = 1.0
    private var uiFontCache: [Int: UIFont] = [:]
    private var swiftUIFontCache: [Int: Font] = [:]

    // Smooth media clock anchor + wall-clock bullet travel clock (freezes during pause/buffering).
    private var clockWallAnchor: CFTimeInterval = 0
    private var clockMediaAnchor: Double = 0
    private var clockAnchored: Bool = false
    private var renderClockValue: Double = 0
    private var lastRenderWallTime: CFTimeInterval?

    private var vodEndpoint: String = ""
    private var loadedSegments: Set<Int> = []
    private var segmentRetryCounts: [Int: Int] = [:]
    private var segmentNextRetryAt: [Int: CFTimeInterval] = [:]
    private var sessionToken = UUID()
    private let tasks = TaskRegistry()
    private weak var activeClient: (any CoreClientProtocol)?

    public init() {}

    /// Computes rendered font size in points for a danmaku bullet size (`18...32`) at `fontScale`.
    public static func bulletFontPointSize(rawSize: Int, fontScale: Double) -> CGFloat {
        let clampedSize = min(max(rawSize, 18), 32)
        return CGFloat(clampedSize) * 0.68 * CGFloat(fontScale)
    }

    /// Computes vertical row height sized for the maximum rendered bullet font (`size = 32`)
    /// so large bullets never overlap adjacent rows vertically.
    public static func rowHeight(for fontScale: Double) -> CGFloat {
        let maxFontPt = bulletFontPointSize(rawSize: 32, fontScale: fontScale)
        return max(24.0, ceil(maxFontPt * 1.28) + 4.0)
    }

    /// Synchronizes engine styling & filtering rules from `CoreSettings`.
    public func apply(settings: CoreSettings) {
        isEnabled = settings.danmaku
        density = DuoPlaybackLimits.clamp(settings.danmakuDensity, to: DuoPlaybackLimits.danmakuDensity)
        opacity = DuoPlaybackLimits.clamp(settings.danmakuOpacity, to: DuoPlaybackLimits.danmakuOpacity)
        fontScale = DuoPlaybackLimits.clamp(settings.danmakuSize, to: DuoPlaybackLimits.danmakuSize)
        areaFraction = DuoPlaybackLimits.clamp(settings.danmakuArea, to: DuoPlaybackLimits.danmakuArea)
        blockKeywords = settings.danmakuBlock
        if !isEnabled {
            activeBullets.removeAll()
        } else if !normalizedBlockKeywords.isEmpty {
            activeBullets.removeAll { isBlocked($0.text) }
        }
        if cachedWidthFontScale != fontScale {
            invalidateFontCachesForScaleChange()
            if !activeBullets.isEmpty {
                activeBullets = activeBullets.map { bullet in
                    let refreshedWidth = measureBulletWidth(text: bullet.text, rawSize: bullet.size)
                    return DanmakuBullet(
                        id: bullet.id,
                        text: bullet.text,
                        colorRGB: bullet.colorRGB,
                        kind: bullet.kind,
                        lane: bullet.lane,
                        renderStartSec: bullet.renderStartSec,
                        durationSec: bullet.durationSec,
                        size: bullet.size,
                        widthPx: refreshedWidth
                    )
                }
            }
        }
        syncRecentItems(currentTimeSec: lastSyncTimeSec, force: true)
        renderRevision &+= 1
    }

    /// Returns true if `text` matches any configured blocklist keyword.
    public func isBlocked(_ text: String) -> Bool {
        guard !normalizedBlockKeywords.isEmpty else { return false }
        let lowered = text.lowercased()
        for keyword in normalizedBlockKeywords where lowered.contains(keyword) {
            return true
        }
        return false
    }

    /// Starts VOD danmaku loading for `endpoint` in 6-minute segments around `initialTimeSec`.
    public func startVOD(endpoint: String, client: any CoreClientProtocol, initialTimeSec: Double = 0) {
        clear()
        guard !endpoint.isEmpty else { return }
        isLiveMode = false
        vodEndpoint = endpoint
        activeClient = client
        lastSyncTimeSec = max(0, initialTimeSec)
        ensureSegmentsLoaded(around: lastSyncTimeSec)
    }

    /// Starts consuming a live WebSocket danmaku stream from `wsEndpoint`.
    public func startLive(wsEndpoint: String, client: any CoreClientProtocol) {
        clear()
        guard !wsEndpoint.isEmpty else { return }
        isLiveMode = true
        activeClient = client
        let token = sessionToken
        let stream = client.openDanmakuStream(wsEndpoint: wsEndpoint)
        tasks.setLiveTask(Task { [weak self] in
            for await item in stream {
                if Task.isCancelled { break }
                guard let self, self.sessionToken == token else { break }
                self.pushLive(item)
            }
        })
    }

    public func stopLive() {
        tasks.cancelLiveTask()
    }

    /// Prefetches the current and next 6-minute VOD danmaku segments for `timeSec`
    /// with exponential backoff on failures (2s -> 6s -> 15s, max 3 retries per segment)
    /// and evicts segments outside `[baseSegment - 1, baseSegment + 2]` to bound memory.
    public func ensureSegmentsLoaded(around timeSec: Double) {
        guard !isLiveMode, isEnabled, !vodEndpoint.isEmpty, let client = activeClient else { return }
        let safeTime = max(0, timeSec)
        let baseSeg = max(0, Int(safeTime / Self.segmentDurationSec))
        let minKeep = max(0, baseSeg - 1)
        let maxKeep = baseSeg + 2

        evictSegments(outside: minKeep...maxKeep)

        let endpoint = vodEndpoint
        let token = sessionToken
        let nowUptime = ProcessInfo.processInfo.systemUptime

        for seg in baseSeg...(baseSeg + 1) {
            guard !loadedSegments.contains(seg), !tasks.hasSegmentTask(seg) else { continue }
            let retries = segmentRetryCounts[seg] ?? 0
            guard retries < Self.maxSegmentRetries else { continue }
            if let nextAllowed = segmentNextRetryAt[seg], nowUptime < nextAllowed {
                continue
            }

            let task = Task { [weak self] in
                defer {
                    // 移出窗口时已取消并移除，拖回同一段后不能再移除新任务。
                    if !Task.isCancelled, let self, self.sessionToken == token {
                        self.tasks.removeSegmentTask(seg)
                    }
                }
                do {
                    try Task.checkCancellation()
                    let items = try await client.danmaku(endpoint: endpoint, segment: seg)
                    guard !Task.isCancelled, let self, self.sessionToken == token else { return }
                    self.loadedSegments.insert(seg)
                    self.segmentRetryCounts.removeValue(forKey: seg)
                    self.segmentNextRetryAt.removeValue(forKey: seg)
                    self.ingest(items, segment: seg)
                } catch {
                    guard !Task.isCancelled, let self, self.sessionToken == token else { return }
                    let nextCount = (self.segmentRetryCounts[seg] ?? 0) + 1
                    self.segmentRetryCounts[seg] = nextCount
                    let backoffIdx = min(nextCount - 1, Self.segmentRetryBackoffs.count - 1)
                    self.segmentNextRetryAt[seg] = ProcessInfo.processInfo.systemUptime + Self.segmentRetryBackoffs[backoffIdx]
                }
            }
            tasks.setSegmentTask(task, for: seg)
        }
    }

    /// Adds VOD danmaku items with deduplication and time sorting.
    public func ingest(_ items: [DanmakuItem], segment: Int? = nil) {
        var cleaned: [DanmakuItem] = []
        cleaned.reserveCapacity(items.count)
        for item in items {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var copy = item
            copy.text = trimmed
            cleaned.append(copy)
        }

        if let segment {
            if cleaned.count > Self.maxItemsPerSegment {
                cleaned.sort { $0.timeSec < $1.timeSec }
                var sampled: [DanmakuItem] = []
                sampled.reserveCapacity(Self.maxItemsPerSegment)
                let step = Double(cleaned.count) / Double(Self.maxItemsPerSegment)
                for i in 0..<Self.maxItemsPerSegment {
                    let idx = min(cleaned.count - 1, Int(Double(i) * step))
                    sampled.append(cleaned[idx])
                }
                cleaned = sampled
            }
            vodSegments[segment] = cleaned
            rebuildVODEntries()
        } else {
            var existingKeys = Set<String>()
            existingKeys.reserveCapacity(entries.count + cleaned.count)
            for item in entries {
                existingKeys.insert(dedupeKey(for: item))
            }
            var added: [DanmakuItem] = []
            added.reserveCapacity(cleaned.count)
            for item in cleaned {
                let key = dedupeKey(for: item)
                if existingKeys.insert(key).inserted {
                    added.append(item)
                }
            }
            guard !added.isEmpty else { return }
            manualEntries.append(contentsOf: added)
            entries.append(contentsOf: added)
            entries.sort { $0.timeSec < $1.timeSec }
            internalLoadedCount = entries.count
            loadedCount = internalLoadedCount
            if lastTickSec.isFinite {
                cursor = firstIndex(atOrAfter: lastTickSec + 0.001)
            }
        }

        if cachedWidthFontScale != fontScale {
            invalidateFontCachesForScaleChange()
        }
        syncRecentItems(currentTimeSec: lastSyncTimeSec, force: true)
        renderRevision &+= 1
    }

    /// Injects a live danmaku item anchored to the monotonic wall clock (or explicit `nowSec`).
    /// Throttles `@Published` `loadedCount` & `recentItems` updates to at most 1Hz to prevent SwiftUI re-render storms.
    public func pushLive(_ item: DanmakuItem, nowSec: Double? = nil) {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBlocked(trimmed) else { return }
        let clock = nowSec ?? ProcessInfo.processInfo.systemUptime
        var stamped = item
        stamped.text = trimmed
        stamped.timeSec = clock

        entries.append(stamped)
        if entries.count > 600 {
            let dropCount = entries.count - 400
            entries.removeFirst(dropCount)
            cursor = max(0, cursor - dropCount)
        }
        internalLoadedCount += 1

        let nowUptime = ProcessInfo.processInfo.systemUptime
        if isRecentPanelVisible || loadedCount == 0 {
            if nowUptime - lastRecentPublishClock >= Self.recentPublishIntervalSec {
                flushLivePublishedState(at: nowUptime)
            } else {
                scheduleThrottledLivePublish()
            }
        }
    }

    /// Updates whether a danmaku list panel is currently visible; when becoming visible,
    /// immediately flushes `loadedCount` and `recentItems` once.
    public func setRecentPanelVisible(_ visible: Bool, currentTimeSec: Double? = nil) {
        isRecentPanelVisible = visible
        if visible {
            syncRecentItems(currentTimeSec: currentTimeSec ?? lastSyncTimeSec, force: true)
        }
    }

    /// Synchronizes `recentItems` for side panels, filtering by blocklist and (in VOD mode)
    /// hiding future bullets (`timeSec <= currentTimeSec + 1`) to prevent spoilers.
    /// Throttled to <=1Hz unless `force == true`.
    public func syncRecentItems(currentTimeSec: Double, force: Bool = false) {
        if currentTimeSec.isFinite && currentTimeSec >= 0 {
            lastSyncTimeSec = currentTimeSec
        }

        guard isRecentPanelVisible else { return }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        if !force {
            guard nowUptime - lastRecentPublishClock >= Self.recentPublishIntervalSec else { return }
        }
        lastRecentPublishClock = nowUptime

        if loadedCount != internalLoadedCount {
            loadedCount = internalLoadedCount
        }

        let next = computeRecentItems()
        if next.count != recentItems.count
            || next.last?.id != recentItems.last?.id
            || next.first?.id != recentItems.first?.id
            || next != recentItems
        {
            recentItems = next
        }
    }

    /// Resets active bullets and repositions the VOD cursor after a scrub/seek so bullets never flood.
    public func handleSeek(to timeSec: Double) {
        guard !isLiveMode else { return }
        let clamped = max(0, timeSec)
        clockAnchored = false
        lastRenderWallTime = nil
        resetLanes(for: clamped)
        syncRecentItems(currentTimeSec: clamped, force: true)
        renderRevision &+= 1
    }

    /// Advances the wall-clock bullet travel timer only while playback is actively advancing
    /// (`isPlaying && !isBuffering`). Travel duration stays a steady 8.0s even at 2× playback speed,
    /// and freezes completely during buffering or pause.
    public func advanceRenderClock(wallTime: CFTimeInterval, isAdvancing: Bool) -> Double {
        guard isAdvancing else {
            lastRenderWallTime = nil
            return renderClockValue
        }
        if let prev = lastRenderWallTime {
            let dt = max(0, min(0.1, wallTime - prev))
            renderClockValue += dt
        }
        lastRenderWallTime = wallTime
        return renderClockValue
    }

    /// Returns a silky-smooth interpolated playback timestamp anchored to the display vsync clock.
    /// Freezes cleanly whenever `!isPlaying || isBuffering` so buffering stalls never extrapolate
    /// forward and snap back to wipe active bullets.
    public func smoothedTime(
        rawMediaTime: Double,
        wallTime: CFTimeInterval,
        isPlaying: Bool,
        playbackRate: Double,
        isBuffering: Bool = false
    ) -> Double {
        let safeRaw = rawMediaTime.isFinite ? max(0, rawMediaTime) : 0
        guard isPlaying, !isBuffering, playbackRate > 0 else {
            if !clockAnchored {
                clockMediaAnchor = safeRaw
                clockAnchored = true
            }
            clockWallAnchor = wallTime
            return clockMediaAnchor
        }
        if !clockAnchored {
            clockMediaAnchor = safeRaw
            clockWallAnchor = wallTime
            clockAnchored = true
            return safeRaw
        }
        let dt = max(0, min(0.25, wallTime - clockWallAnchor))
        let predicted = clockMediaAnchor + dt * playbackRate
        let drift = safeRaw - predicted

        // Small backward drift (e.g. HLS timestamp jitter or stall boundary) must never jump
        // backwards and trigger `resetLanes()` — hold steady until raw media clock catches up.
        if drift < -0.20 && drift > -0.70 {
            clockWallAnchor = wallTime
            return clockMediaAnchor
        }
        if abs(drift) > 0.35 {
            clockMediaAnchor = safeRaw
            clockWallAnchor = wallTime
            return safeRaw
        }
        let adjusted = max(clockMediaAnchor, predicted + drift * 0.08)
        clockMediaAnchor = adjusted
        clockWallAnchor = wallTime
        return adjusted
    }

    private func invalidateFontCachesForScaleChange() {
        textWidthCache.removeAll(keepingCapacity: true)
        uiFontCache.removeAll(keepingCapacity: true)
        swiftUIFontCache.removeAll(keepingCapacity: true)
        cachedWidthFontScale = fontScale
    }

    /// Returns a cached SwiftUI `Font` for a bullet size at the active `fontScale`, avoiding per-frame allocations in `Canvas`.
    func swiftUIFont(for rawSize: Int) -> Font {
        let clampedSize = min(max(rawSize, 18), 32)
        if cachedWidthFontScale != fontScale {
            invalidateFontCachesForScaleChange()
        }
        if let cached = swiftUIFontCache[clampedSize] {
            return cached
        }
        let pt = Self.bulletFontPointSize(rawSize: clampedSize, fontScale: fontScale)
        let created = Font.system(size: pt, weight: .semibold)
        swiftUIFontCache[clampedSize] = created
        return created
    }

    /// Measures and caches exact pixel width for a bullet's actual font size & `fontScale`.
    func measureBulletWidth(text: String, rawSize: Int) -> CGFloat {
        let clampedSize = min(max(rawSize, 18), 32)
        if cachedWidthFontScale != fontScale {
            invalidateFontCachesForScaleChange()
        }
        let key = "\(clampedSize)|\(text)"
        if let cached = textWidthCache[key] {
            return cached
        }
        if textWidthCache.count > 512 {
            textWidthCache.removeAll(keepingCapacity: true)
        }
        let font: UIFont
        if let cachedFont = uiFontCache[clampedSize] {
            font = cachedFont
        } else {
            let pt = Self.bulletFontPointSize(rawSize: clampedSize, fontScale: fontScale)
            let created = UIFont.systemFont(ofSize: pt, weight: .semibold)
            uiFontCache[clampedSize] = created
            font = created
        }
        let measured = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 4.0
        textWidthCache[key] = measured
        return measured
    }

    /// Cancels all network tasks and clears all queued and active danmaku.
    public func clear() {
        sessionToken = UUID()
        tasks.cancelAll()
        loadedSegments.removeAll()
        segmentRetryCounts.removeAll()
        segmentNextRetryAt.removeAll()
        vodSegments.removeAll()
        manualEntries.removeAll()
        vodEndpoint = ""
        activeClient = nil
        isLiveMode = false
        entries.removeAll()
        recentItems.removeAll()
        internalLoadedCount = 0
        loadedCount = 0
        lastSyncTimeSec = 0
        lastRecentPublishClock = -.infinity
        clockAnchored = false
        renderClockValue = 0
        lastRenderWallTime = nil
        textWidthCache.removeAll(keepingCapacity: false)
        uiFontCache.removeAll(keepingCapacity: false)
        swiftUIFontCache.removeAll(keepingCapacity: false)
        resetLanes(for: -.infinity)
        renderRevision &+= 1
    }

    /// Advances the lane scheduler to `timeSec` and returns the active on-screen bullets.
    /// - Parameters:
    ///   - timeSec: Current media timestamp (VOD) or monotonic wall uptime (Live).
    ///   - canvasSize: Dimensions of the active video rectangle (NOT including black letterbox bars).
    ///   - topInset: Stable top margin inside `canvasSize` subtracted before computing lanes.
    ///   - bottomMargin: Bottom margin inside `canvasSize` reserved for bottom-anchored danmaku.
    ///   - playbackRate: Current media playback rate used only to map VOD catch-up offset to wall time.
    ///   - renderClockSec: Wall-clock travel clock (independent of playback rate, frozen when paused/buffering).
    public func tick(
        at timeSec: Double,
        canvasSize: CGSize,
        topInset: CGFloat = 0,
        bottomMargin: CGFloat = 8,
        playbackRate: Double = 1.0,
        renderClockSec: Double? = nil
    ) -> [DanmakuBullet] {
        guard isEnabled, timeSec.isFinite else {
            activeBullets.removeAll()
            return []
        }

        updateLaneCount(for: canvasSize, topInset: topInset, bottomMargin: bottomMargin)
        let renderNow = renderClockSec ?? timeSec

        if !lastTickSec.isFinite || timeSec < lastTickSec - 0.75 || (!isLiveMode && timeSec - lastTickSec > 3.0) {
            resetLanes(for: timeSec)
        }

        let safeRate = max(0.5, playbackRate)
        while cursor < entries.count && entries[cursor].timeSec <= timeSec {
            let entry = entries[cursor]
            cursor += 1
            if timeSec - entry.timeSec >= Self.catchUpWindowSec {
                continue
            }
            if isBlocked(entry.text) {
                continue
            }
            let mediaLag = max(0, min(Self.catchUpWindowSec, timeSec - entry.timeSec))
            let spawnRenderSec = (renderClockSec != nil) ? (renderNow - mediaLag / safeRate) : entry.timeSec
            place(entry, canvasWidth: canvasSize.width, renderNow: renderNow, spawnRenderSec: spawnRenderSec)
        }

        activeBullets.removeAll { bullet in
            (renderNow - bullet.renderStartSec) > bullet.durationSec
        }
        lastTickSec = timeSec
        return activeBullets
    }

    /// Parses `#RRGGBB`, `RRGGBB`, or decimal integer color strings into 24-bit RGB.
    public static func parseColorRGB(_ raw: String) -> UInt32 {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0xFFFFFF }
        if trimmed.hasPrefix("#") {
            let hex = String(trimmed.dropFirst())
            if let value = UInt32(hex, radix: 16) {
                return value & 0xFFFFFF
            }
            return 0xFFFFFF
        }
        if trimmed.allSatisfy(\.isNumber), let dec = UInt32(trimmed) {
            return dec & 0xFFFFFF
        }
        if let hex = UInt32(trimmed, radix: 16) {
            return hex & 0xFFFFFF
        }
        return 0xFFFFFF
    }

    // MARK: - Private Recent Publishing

    private func flushLivePublishedState(at nowUptime: CFTimeInterval) {
        lastRecentPublishClock = nowUptime
        if isRecentPanelVisible || loadedCount == 0 {
            if loadedCount != internalLoadedCount {
                loadedCount = internalLoadedCount
            }
        }
        if isRecentPanelVisible {
            let next = computeRecentItems()
            if next != recentItems {
                recentItems = next
            }
        }
    }

    private func scheduleThrottledLivePublish() {
        guard !tasks.hasRecentFlushTask else { return }
        let token = sessionToken
        let delay = max(0.15, Self.recentPublishIntervalSec - (ProcessInfo.processInfo.systemUptime - lastRecentPublishClock))
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.sessionToken == token else { return }
            self.tasks.clearRecentFlushTask()
            self.flushLivePublishedState(at: ProcessInfo.processInfo.systemUptime)
        }
        tasks.setRecentFlushTask(task)
    }

    private func computeRecentItems() -> [DanmakuItem] {
        if isLiveMode {
            if normalizedBlockKeywords.isEmpty {
                return Array(entries.suffix(Self.maxRecentItems))
            }
            var collected: [DanmakuItem] = []
            collected.reserveCapacity(min(entries.count, Self.maxRecentItems))
            for item in entries.reversed() {
                if !isBlocked(item.text) {
                    collected.append(item)
                    if collected.count >= Self.maxRecentItems { break }
                }
            }
            return collected.reversed()
        } else {
            let cutoff = lastSyncTimeSec + 1.0
            let upperIndex = firstIndex(strictlyAfter: cutoff)
            if upperIndex == 0 {
                return []
            }
            var collected: [DanmakuItem] = []
            collected.reserveCapacity(min(upperIndex, Self.maxRecentItems))
            var idx = upperIndex - 1
            while idx >= 0 {
                let item = entries[idx]
                if !isBlocked(item.text) {
                    collected.append(item)
                    if collected.count >= Self.maxRecentItems { break }
                }
                idx -= 1
            }
            return collected.reversed()
        }
    }

    // MARK: - Private Segment Management

    private func evictSegments(outside window: ClosedRange<Int>) {
        tasks.cancelSegmentTasks(outside: window)

        let staleSegments = vodSegments.keys.filter { !window.contains($0) }
        let staleLoaded = loadedSegments.filter { !window.contains($0) }
        let staleRetries = segmentRetryCounts.keys.filter { !window.contains($0) }
        guard !staleSegments.isEmpty || !staleLoaded.isEmpty || !staleRetries.isEmpty else { return }

        for seg in staleSegments {
            vodSegments.removeValue(forKey: seg)
        }
        for seg in staleLoaded {
            loadedSegments.remove(seg)
        }
        for seg in staleRetries {
            segmentRetryCounts.removeValue(forKey: seg)
            segmentNextRetryAt.removeValue(forKey: seg)
        }
        if !staleSegments.isEmpty {
            rebuildVODEntries()
            syncRecentItems(currentTimeSec: lastSyncTimeSec, force: true)
        }
    }

    private func rebuildVODEntries() {
        let estimated = manualEntries.count + vodSegments.values.reduce(0) { $0 + $1.count }
        var seen = Set<String>()
        seen.reserveCapacity(estimated)
        var merged: [DanmakuItem] = []
        merged.reserveCapacity(estimated)

        for seg in vodSegments.keys.sorted() {
            if let items = vodSegments[seg] {
                for item in items {
                    if seen.insert(dedupeKey(for: item)).inserted {
                        merged.append(item)
                    }
                }
            }
        }
        for item in manualEntries {
            if seen.insert(dedupeKey(for: item)).inserted {
                merged.append(item)
            }
        }

        merged.sort { $0.timeSec < $1.timeSec }
        entries = merged
        internalLoadedCount = entries.count
        loadedCount = internalLoadedCount

        if lastTickSec.isFinite {
            cursor = firstIndex(atOrAfter: lastTickSec + 0.001)
        } else {
            cursor = 0
        }
    }

    private func dedupeKey(for item: DanmakuItem) -> String {
        let bucketMs = Int((item.timeSec * 1000.0).rounded())
        return "\(bucketMs)|\(item.text)"
    }

    // MARK: - Private Scheduling (Zero-Overlap Across Scroll / Top / Bottom)

    private var maxOnScreen: Int {
        max(1, Int((Double(laneCount + bottomLaneCount) * 3.5 * density).rounded(.down)))
    }

    private func updateLaneCount(for size: CGSize, topInset: CGFloat, bottomMargin: CGFloat) {
        guard size.height > 0 else { return }
        let rowH = Self.rowHeight(for: fontScale)
        let availableHeight = max(rowH, size.height - max(0, topInset) - max(0, bottomMargin))
        let nextTotalRows = min(max(Int(floor(availableHeight / rowH)), 1), 24)
        let usableScrollHeight = availableHeight * CGFloat(areaFraction)
        let desiredScroll = min(nextTotalRows, min(max(Int(floor(usableScrollHeight / rowH)), 1), 18))
        let desiredBottom = min(nextTotalRows, max(1, min(6, nextTotalRows / 3)))

        totalRows = nextTotalRows

        if desiredScroll != laneCount {
            let oldCount = laneCount
            let keepCount = min(oldCount, desiredScroll)
            var nextScrollStart = Array(repeating: -Double.infinity, count: desiredScroll)
            var nextScrollWidth = Array(repeating: CGFloat(0), count: desiredScroll)
            var nextTopFree = Array(repeating: -Double.infinity, count: desiredScroll)
            if keepCount > 0 {
                for i in 0..<keepCount {
                    nextScrollStart[i] = scrollLaneStart[i]
                    nextScrollWidth[i] = scrollLaneWidthPx[i]
                    nextTopFree[i] = topLaneFreeAt[i]
                }
            }
            laneCount = desiredScroll
            scrollLaneStart = nextScrollStart
            scrollLaneWidthPx = nextScrollWidth
            topLaneFreeAt = nextTopFree
        }

        if desiredBottom != bottomLaneCount {
            let oldBottom = bottomLaneCount
            let keepBottom = min(oldBottom, desiredBottom)
            var nextBottomFree = Array(repeating: -Double.infinity, count: desiredBottom)
            if keepBottom > 0 {
                for i in 0..<keepBottom {
                    nextBottomFree[i] = bottomLaneFreeAt[i]
                }
            }
            bottomLaneCount = desiredBottom
            bottomLaneFreeAt = nextBottomFree
        }

        activeBullets.removeAll { bullet in
            switch bullet.kind {
            case .scroll, .top:
                return bullet.lane >= laneCount
            case .bottom:
                return bullet.lane >= bottomLaneCount
            }
        }
    }

    private func place(_ item: DanmakuItem, canvasWidth: CGFloat, renderNow: Double, spawnRenderSec: Double) {
        guard activeBullets.count < maxOnScreen else { return }
        let kind = DanmakuKind.from(mode: item.mode)
        let effectiveCanvasWidth = max(180.0, canvasWidth)
        let bulletWidth = measureBulletWidth(text: item.text, rawSize: item.size)
        let assignedLane: Int?

        switch kind {
        case .scroll:
            assignedLane = (0..<laneCount).first { lane in
                guard topLaneFreeAt[lane] <= renderNow else { return false }
                let mappedBottom = totalRows - 1 - lane
                if mappedBottom >= 0 && mappedBottom < bottomLaneCount && bottomLaneFreeAt[mappedBottom] > renderNow {
                    return false
                }
                return isScrollLaneFree(
                    lane: lane,
                    at: spawnRenderSec,
                    bulletWidthPx: bulletWidth,
                    canvasWidth: effectiveCanvasWidth
                )
            }
            if let lane = assignedLane {
                scrollLaneStart[lane] = spawnRenderSec
                scrollLaneWidthPx[lane] = bulletWidth
            }

        case .top:
            assignedLane = (0..<laneCount).first { lane in
                guard topLaneFreeAt[lane] <= renderNow else { return false }
                let mappedBottom = totalRows - 1 - lane
                if mappedBottom >= 0 && mappedBottom < bottomLaneCount && bottomLaneFreeAt[mappedBottom] > renderNow {
                    return false
                }
                return isScrollClearedForCentered(
                    lane: lane,
                    at: renderNow,
                    centeredWidth: bulletWidth,
                    canvasWidth: effectiveCanvasWidth
                )
            }
            if let lane = assignedLane {
                topLaneFreeAt[lane] = spawnRenderSec + Self.fixedDurationSec
            }

        case .bottom:
            assignedLane = (0..<bottomLaneCount).first { bottomLane in
                guard bottomLaneFreeAt[bottomLane] <= renderNow else { return false }
                let mappedTopRow = totalRows - 1 - bottomLane
                if mappedTopRow >= 0 && mappedTopRow < laneCount {
                    if topLaneFreeAt[mappedTopRow] > renderNow {
                        return false
                    }
                    if !isScrollClearedForCentered(
                        lane: mappedTopRow,
                        at: renderNow,
                        centeredWidth: bulletWidth,
                        canvasWidth: effectiveCanvasWidth
                    ) {
                        return false
                    }
                }
                return true
            }
            if let lane = assignedLane {
                bottomLaneFreeAt[lane] = spawnRenderSec + Self.fixedDurationSec
            }
        }

        guard let lane = assignedLane else { return }
        let duration = (kind == .scroll) ? Self.scrollDurationSec : Self.fixedDurationSec
        let bullet = DanmakuBullet(
            id: "\(item.id)-\(item.timeSec)-\(kind.rawValue)-\(lane)",
            text: item.text,
            colorRGB: Self.parseColorRGB(item.color),
            kind: kind,
            lane: lane,
            renderStartSec: spawnRenderSec,
            durationSec: duration,
            size: item.size,
            widthPx: bulletWidth
        )
        activeBullets.append(bullet)
    }

    /// Two-condition exact horizontal collision avoidance:
    /// 1. Previous bullet's tail has cleared the right edge by `horizontalGapPx`.
    /// 2. If the incoming bullet is wider (and thus faster across fixed duration), it cannot
    ///    overtake the previous bullet before the previous bullet exits the left edge.
    private func isScrollLaneFree(
        lane: Int,
        at spawnTime: Double,
        bulletWidthPx: CGFloat,
        canvasWidth: CGFloat
    ) -> Bool {
        let prevStart = scrollLaneStart[lane]
        if !prevStart.isFinite { return true }
        let elapsed = spawnTime - prevStart
        if elapsed < 0 { return false }
        if elapsed >= Self.scrollDurationSec { return true }

        let W = Double(canvasWidth)
        let prevW = Double(max(1, scrollLaneWidthPx[lane]))
        let newW = Double(max(1, bulletWidthPx))
        let gap = Double(Self.horizontalGapPx)
        let D = Self.scrollDurationSec

        let tailClearGap = D * (prevW + gap) / (W + prevW)
        let catchUpGuardGap = D * (newW + gap) / (W + newW)
        return elapsed >= max(tailClearGap, catchUpGuardGap)
    }

    /// True if any scroll bullet currently traversing `lane` has already cleared the centered
    /// zone `[ (W - centeredWidth)/2, (W + centeredWidth)/2 ]` to the left.
    private func isScrollClearedForCentered(
        lane: Int,
        at now: Double,
        centeredWidth: CGFloat,
        canvasWidth: CGFloat
    ) -> Bool {
        let prevStart = scrollLaneStart[lane]
        if !prevStart.isFinite { return true }
        let elapsed = now - prevStart
        if elapsed >= Self.scrollDurationSec { return true }
        if elapsed < 0 { return false }

        let W = canvasWidth
        let prevW = scrollLaneWidthPx[lane]
        let progress = CGFloat(elapsed / Self.scrollDurationSec)
        let prevTailX = W - progress * (W + prevW) + prevW
        let centeredLeftX = (W - centeredWidth) * 0.5
        return prevTailX <= centeredLeftX - Self.centerClearancePx
    }

    private func resetLanes(for timeSec: Double) {
        activeBullets.removeAll()
        scrollLaneStart = Array(repeating: -.infinity, count: laneCount)
        scrollLaneWidthPx = Array(repeating: 0, count: laneCount)
        topLaneFreeAt = Array(repeating: -.infinity, count: laneCount)
        bottomLaneFreeAt = Array(repeating: -.infinity, count: bottomLaneCount)
        if !timeSec.isFinite {
            cursor = 0
        } else {
            cursor = firstIndex(atOrAfter: timeSec - Self.catchUpWindowSec + 0.001)
        }
        lastTickSec = timeSec
    }

    private func firstIndex(atOrAfter timeSec: Double) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].timeSec < timeSec {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func firstIndex(strictlyAfter timeSec: Double) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].timeSec <= timeSec {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    // MARK: - Non-isolated Task Cleanup Registry

    private final class TaskRegistry {
        private var segmentTasks: [Int: Task<Void, Never>] = [:]
        private var liveTask: Task<Void, Never>?
        private var recentFlushTask: Task<Void, Never>?

        var hasRecentFlushTask: Bool {
            recentFlushTask != nil
        }

        func cancelLiveTask() {
            liveTask?.cancel()
            liveTask = nil
        }

        func setRecentFlushTask(_ task: Task<Void, Never>) {
            recentFlushTask?.cancel()
            recentFlushTask = task
        }

        func clearRecentFlushTask() {
            recentFlushTask = nil
        }

        func hasSegmentTask(_ segment: Int) -> Bool {
            segmentTasks[segment] != nil
        }

        func setSegmentTask(_ task: Task<Void, Never>, for segment: Int) {
            segmentTasks[segment]?.cancel()
            segmentTasks[segment] = task
        }

        func removeSegmentTask(_ segment: Int) {
            segmentTasks.removeValue(forKey: segment)
        }

        func cancelSegmentTasks(outside window: ClosedRange<Int>) {
            let staleKeys = segmentTasks.keys.filter { !window.contains($0) }
            for key in staleKeys {
                segmentTasks[key]?.cancel()
                segmentTasks.removeValue(forKey: key)
            }
        }

        func setLiveTask(_ task: Task<Void, Never>) {
            liveTask?.cancel()
            liveTask = task
        }

        func cancelAll() {
            liveTask?.cancel()
            liveTask = nil
            recentFlushTask?.cancel()
            recentFlushTask = nil
            for task in segmentTasks.values {
                task.cancel()
            }
            segmentTasks.removeAll()
        }

        deinit {
            cancelAll()
        }
    }
}

/// Lightweight 60/120fps `TimelineView` + `Canvas` danmaku renderer with buffering-safe clock freeze,
/// wall-clock velocity, video-rect bounding, zero-overlap lane placement, and cached text widths.
public struct DanmakuOverlay: View {
    @ObservedObject public var engine: DanmakuEngine
    public let isPlaying: Bool
    public let isBuffering: Bool
    public let isLive: Bool
    public let isSupported: Bool
    public let playbackRate: Double
    public let topInset: CGFloat
    public let videoAspectRatio: CGFloat?
    public let videoGravity: AVLayerVideoGravity
    public var customVideoRect: CGRect?
    public var safeAreaInsets: EdgeInsets
    public let timeProvider: () -> Double

    public init(
        engine: DanmakuEngine,
        isPlaying: Bool,
        isBuffering: Bool = false,
        isLive: Bool = false,
        isSupported: Bool = true,
        playbackRate: Double = 1.0,
        topInset: CGFloat = 12,
        videoAspectRatio: CGFloat? = nil,
        videoGravity: AVLayerVideoGravity = .resizeAspect,
        customVideoRect: CGRect? = nil,
        safeAreaInsets: EdgeInsets = EdgeInsets(),
        timeProvider: @escaping () -> Double
    ) {
        self.engine = engine
        self.isPlaying = isPlaying
        self.isBuffering = isBuffering
        self.isLive = isLive
        self.isSupported = isSupported
        self.playbackRate = playbackRate
        self.topInset = topInset
        self.videoAspectRatio = videoAspectRatio
        self.videoGravity = videoGravity
        self.customVideoRect = customVideoRect
        self.safeAreaInsets = safeAreaInsets
        self.timeProvider = timeProvider
    }

    public var body: some View {
        let shouldRender = engine.isEnabled && isSupported && (engine.loadedCount > 0 || isLive)
        let isAdvancing = isPlaying && !isBuffering
        let revision = engine.renderRevision

        if shouldRender {
            TimelineView(.animation(paused: !isAdvancing)) { timeline in
                let wallTime = timeline.date.timeIntervalSinceReferenceDate
                Canvas { context, size in
                    _ = revision
                    guard size.width > 0, size.height > 0 else { return }

                    let videoRect = customVideoRect ?? Self.fittedVideoRect(
                        in: size,
                        videoAspectRatio: videoAspectRatio,
                        videoGravity: videoGravity
                    )
                    guard videoRect.width > 0, videoRect.height > 0 else { return }

                    let baseTopInset = max(6.0, min(topInset, videoRect.height * 0.25))
                    let baseBottomMargin: CGFloat = 10.0
                    let verticalMargins = Self.effectiveVerticalMargins(
                        topInset: baseTopInset,
                        bottomMargin: baseBottomMargin,
                        videoRect: videoRect,
                        containerSize: size,
                        safeAreaInsets: safeAreaInsets
                    )
                    let effectiveTop = verticalMargins.top
                    let effectiveBottom = verticalMargins.bottom

                    let renderNow = engine.advanceRenderClock(wallTime: wallTime, isAdvancing: isAdvancing)
                    let mediaNow: Double = isLive
                        ? ProcessInfo.processInfo.systemUptime
                        : engine.smoothedTime(
                            rawMediaTime: timeProvider(),
                            wallTime: wallTime,
                            isPlaying: isPlaying,
                            playbackRate: playbackRate,
                            isBuffering: isBuffering
                        )

                    let bullets = engine.tick(
                        at: mediaNow,
                        canvasSize: videoRect.size,
                        topInset: effectiveTop,
                        bottomMargin: effectiveBottom,
                        playbackRate: playbackRate,
                        renderClockSec: renderNow
                    )
                    guard !bullets.isEmpty else { return }

                    let rowHeight = DanmakuEngine.rowHeight(for: engine.fontScale)
                    let opacity = engine.opacity
                    let shadowColor = Color.black.opacity(min(0.88, opacity * 0.9))

                    var clippedContext = context
                    clippedContext.clip(to: Path(videoRect))

                    for bullet in bullets {
                        let measuredWidth = bullet.widthPx > 0
                            ? bullet.widthPx
                            : engine.measureBulletWidth(text: bullet.text, rawSize: bullet.size)

                        let x: CGFloat
                        switch bullet.kind {
                        case .scroll:
                            let elapsed = renderNow - bullet.renderStartSec
                            let progress = CGFloat(elapsed / max(0.1, bullet.durationSec))
                            x = videoRect.maxX - progress * (videoRect.width + measuredWidth)
                            if x + measuredWidth < videoRect.minX || x > videoRect.maxX {
                                continue
                            }
                        case .top, .bottom:
                            x = videoRect.minX + (videoRect.width - measuredWidth) * 0.5
                        }

                        let y: CGFloat
                        switch bullet.kind {
                        case .scroll, .top:
                            y = videoRect.minY + effectiveTop + (CGFloat(bullet.lane) + 0.5) * rowHeight
                        case .bottom:
                            y = videoRect.maxY - effectiveBottom - (CGFloat(bullet.lane) + 0.5) * rowHeight
                        }

                        let font = engine.swiftUIFont(for: bullet.size)
                        let rgb = bullet.colorRGB
                        let mainColor = Color(
                            .sRGB,
                            red: Double((rgb >> 16) & 0xFF) / 255.0,
                            green: Double((rgb >> 8) & 0xFF) / 255.0,
                            blue: Double(rgb & 0xFF) / 255.0,
                            opacity: opacity
                        )

                        // Zero-blur 1pt offset drop shadow avoids full-canvas offscreen Gaussian blur passes at 60/120fps.
                        let shadowResolved = clippedContext.resolve(Text(bullet.text).font(font).foregroundStyle(shadowColor))
                        clippedContext.draw(shadowResolved, at: CGPoint(x: x + 1, y: y + 1), anchor: .leading)
                        let mainResolved = clippedContext.resolve(Text(bullet.text).font(font).foregroundStyle(mainColor))
                        clippedContext.draw(mainResolved, at: CGPoint(x: x, y: y), anchor: .leading)
                    }
                }
            }
            .clipped()
            .allowsHitTesting(false)
        }
    }

    /// Computes effective top/bottom vertical lane margins inside `videoRect`, offsetting lanes only
    /// by the amount `videoRect` actually overlaps hardware top/bottom safe-area insets (e.g. Dynamic Island
    /// and Home Indicator on full-bleed 9:16 clips) while leaving letterboxed 16:9 clips untouched.
    public static func effectiveVerticalMargins(
        topInset: CGFloat,
        bottomMargin: CGFloat,
        videoRect: CGRect,
        containerSize: CGSize,
        safeAreaInsets: EdgeInsets
    ) -> (top: CGFloat, bottom: CGFloat) {
        let topOverlap = max(0, safeAreaInsets.top - videoRect.minY)
        let bottomOverlap = max(0, safeAreaInsets.bottom - max(0, containerSize.height - videoRect.maxY))
        let effectiveTop = topOverlap > 0 ? max(topInset, topOverlap + 6) : topInset
        let effectiveBottom = bottomOverlap > 0 ? max(bottomMargin, bottomOverlap + 6) : bottomMargin
        return (effectiveTop, effectiveBottom)
    }

    /// Computes the active video rectangle inside `stageSize`, matching `AVPlayerLayer` geometry so
    /// danmaku renders within the actual video frame instead of floating in black letterbox bars.
    public static func fittedVideoRect(
        in stageSize: CGSize,
        videoAspectRatio: CGFloat?,
        videoGravity: AVLayerVideoGravity
    ) -> CGRect {
        guard stageSize.width > 0, stageSize.height > 0 else { return .zero }
        guard videoGravity == .resizeAspect,
              let aspect = videoAspectRatio,
              aspect.isFinite,
              aspect > 0.1
        else {
            return CGRect(origin: .zero, size: stageSize)
        }
        let stageAspect = stageSize.width / stageSize.height
        if abs(stageAspect - aspect) < 0.01 {
            return CGRect(origin: .zero, size: stageSize)
        }
        if aspect > stageAspect {
            let fittedHeight = stageSize.width / aspect
            let originY = (stageSize.height - fittedHeight) * 0.5
            return CGRect(x: 0, y: originY, width: stageSize.width, height: fittedHeight)
        } else {
            let fittedWidth = stageSize.height * aspect
            let originX = (stageSize.width - fittedWidth) * 0.5
            return CGRect(x: originX, y: 0, width: fittedWidth, height: stageSize.height)
        }
    }
}
