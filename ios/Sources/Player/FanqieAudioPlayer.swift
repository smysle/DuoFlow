// 源自 MyDouyin mobile-v0.4.0（Apache-2.0），已适配 DuoFlow 的接口、音频会话和设置。
import AVFoundation
import Foundation
import Combine

// 整章音频按段落长度估算时间轴，流式音频优先使用服务端提供的段落索引。
struct FanqieAudioTimeline: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        let paragraphIndex: Int
        let startMs: Int64
    }

    private static let scalarWeightBias = 4

    let entries: [Entry]
    let durationMs: Int64

    var isEmpty: Bool { entries.isEmpty }

    init(paragraphs: [String], durationMs: Int64) {
        let clampedDuration = max(0, durationMs)
        self.durationMs = clampedDuration

        var speakable: [(index: Int, weight: Double)] = []
        speakable.reserveCapacity(paragraphs.count)
        for (idx, raw) in paragraphs.enumerated() {
            let normalized = Self.normalizeText(raw)
            guard !normalized.isEmpty else { continue }
            let weight = Double(normalized.unicodeScalars.count + Self.scalarWeightBias)
            speakable.append((index: idx, weight: weight))
        }
        guard !speakable.isEmpty else {
            self.entries = []
            return
        }

        let totalWeight = speakable.reduce(0.0) { $0 + $1.weight }
        var cumulative = 0.0
        var built: [Entry] = []
        built.reserveCapacity(speakable.count)
        for (k, item) in speakable.enumerated() {
            var startMs: Int64 = 0
            if k > 0, clampedDuration > 0, totalWeight > 0 {
                let raw = Int64((Double(clampedDuration) * cumulative / totalWeight).rounded())
                startMs = min(clampedDuration, max(0, raw))
            }
            built.append(Entry(paragraphIndex: item.index, startMs: startMs))
            cumulative += item.weight
        }
        self.entries = built
    }

    func startMs(forParagraph paragraphIndex: Int) -> Int64 {
        guard !entries.isEmpty else { return 0 }
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].paragraphIndex < paragraphIndex {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if low == 0 { return entries[0].startMs }
        if low >= entries.count { return entries[entries.count - 1].startMs }
        if entries[low].paragraphIndex == paragraphIndex { return entries[low].startMs }
        let prev = entries[low - 1]
        let next = entries[low]
        if next.paragraphIndex - paragraphIndex <= paragraphIndex - prev.paragraphIndex {
            return next.startMs
        }
        return prev.startMs
    }

    func paragraph(atMs positionMs: Int64) -> Int {
        guard !entries.isEmpty else { return 0 }
        if positionMs <= entries[0].startMs { return entries[0].paragraphIndex }
        var low = 0
        var high = entries.count
        while low < high {
            let mid = low + (high - low) / 2
            if entries[mid].startMs <= positionMs {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let idx = min(max(0, low - 1), entries.count - 1)
        return entries[idx].paragraphIndex
    }

    static func normalizeText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{3000}", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

enum FanqieTTSProvider: String, Sendable, CaseIterable {
    case official
    case system
}

protocol FanqieAudioBackend: Sendable {
    func fanqieAudioTones(book: String) async throws -> CoreFanqieAudioTones
    func fanqieAudioPlay(book: String, item: String, tone: Int64) async throws -> CoreFanqieAudioPlay
    func fanqieAudioStream(_ request: CoreFanqieAudioStreamRequest) async throws -> CoreFanqieAudioStream
    func closePlay(sessionId: String) async throws
}

extension CoreClient: FanqieAudioBackend {}

@MainActor
protocol FanqieAudioStreamPlayback: AnyObject {
    var onTimeUpdate: ((Int64, Int64) -> Void)? { get set }
    var onEnded: (() -> Void)? { get set }
    var onFailed: ((Error?) -> Void)? { get set }

    func play(url: URL, rate: Float, startAtMs: Int64)
    func pause()
    func resume(rate: Float)
    func seek(toMs: Int64)
    func setRate(_ rate: Float, isPlaying: Bool)
    func stop()
}

@MainActor
final class AVFanqieAudioStreamPlayback: FanqieAudioStreamPlayback {
    var onTimeUpdate: ((Int64, Int64) -> Void)?
    var onEnded: (() -> Void)?
    var onFailed: ((Error?) -> Void)?

    private let player = AVPlayer()
    private var statusObservation: NSKeyValueObservation?
    private var timeObservation: AnyCancellable?
    private nonisolated(unsafe) var endToken: NSObjectProtocol?
    private nonisolated(unsafe) var failToken: NSObjectProtocol?
    private var itemToken = 0
    private var pendingSeekMs: Int64?
    private var isSeekingInitialPosition = false
    private var pendingRate: Float = 1.0
    private var isPlayingIntent = false

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        let timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 4),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.emitTime() }
        }
        timeObservation = AnyCancellable { [player] in player.removeTimeObserver(timeObserver) }
    }

    deinit {
        if let endToken { NotificationCenter.default.removeObserver(endToken) }
        if let failToken { NotificationCenter.default.removeObserver(failToken) }
    }

    func play(url: URL, rate: Float, startAtMs: Int64) {
        clearItemObservers()
        itemToken += 1
        let token = itemToken
        pendingRate = NarrationAudio.clampedRate(rate)
        pendingSeekMs = startAtMs > 0 ? startAtMs : nil
        isSeekingInitialPosition = false
        isPlayingIntent = true

        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleStatusChange(token: token)
            }
        }
        endToken = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, token == self.itemToken else { return }
                self.isPlayingIntent = false
                self.onEnded?()
            }
        }
        failToken = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            MainActor.assumeIsolated {
                guard let self, token == self.itemToken else { return }
                self.isPlayingIntent = false
                self.onFailed?(err)
            }
        }

        player.replaceCurrentItem(with: item)
        if pendingSeekMs == nil {
            player.playImmediately(atRate: pendingRate)
        }
    }

    func pause() {
        isPlayingIntent = false
        player.pause()
    }

    func resume(rate: Float) {
        pendingRate = NarrationAudio.clampedRate(rate)
        isPlayingIntent = true
        guard pendingSeekMs == nil else { return }
        player.playImmediately(atRate: pendingRate)
    }

    func seek(toMs: Int64) {
        pendingSeekMs = nil
        isSeekingInitialPosition = false
        let target = CMTime(value: max(0, toMs), timescale: 1000)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setRate(_ rate: Float, isPlaying: Bool) {
        pendingRate = NarrationAudio.clampedRate(rate)
        if isPlaying, isPlayingIntent, pendingSeekMs == nil, player.currentItem != nil {
            player.rate = pendingRate
        }
    }

    func stop() {
        itemToken += 1
        isPlayingIntent = false
        pendingSeekMs = nil
        isSeekingInitialPosition = false
        clearItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func handleStatusChange(token: Int) {
        guard token == itemToken, let item = player.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            if let seekMs = pendingSeekMs {
                guard !isSeekingInitialPosition else { return }
                isSeekingInitialPosition = true
                let target = CMTime(value: seekMs, timescale: 1000)
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, token == self.itemToken else { return }
                        self.pendingSeekMs = nil
                        self.isSeekingInitialPosition = false
                        if self.isPlayingIntent {
                            self.player.playImmediately(atRate: self.pendingRate)
                        }
                        self.emitTime()
                    }
                }
            } else if isPlayingIntent, player.rate == 0 {
                player.playImmediately(atRate: pendingRate)
                emitTime()
            } else {
                emitTime()
            }
        case .failed:
            isPlayingIntent = false
            pendingSeekMs = nil
            isSeekingInitialPosition = false
            onFailed?(item.error)
        default:
            break
        }
    }

    private func emitTime() {
        guard pendingSeekMs == nil, !isSeekingInitialPosition, let item = player.currentItem else { return }
        let posSec = player.currentTime().seconds
        let durSec = item.duration.seconds
        let posMs = posSec.isFinite && posSec > 0 ? Int64((posSec * 1000).rounded()) : 0
        let durMs = durSec.isFinite && durSec > 0 ? Int64((durSec * 1000).rounded()) : 0
        onTimeUpdate?(posMs, durMs)
    }

    private func clearItemObservers() {
        statusObservation = nil
        if let endToken { NotificationCenter.default.removeObserver(endToken) }
        endToken = nil
        if let failToken { NotificationCenter.default.removeObserver(failToken) }
        failToken = nil
    }
}

@MainActor
protocol FanqieSystemSpeechPlaying: AnyObject {
    var onParagraphChanged: ((Int) -> Void)? { get set }
    var onChapterFinished: (() -> Void)? { get set }
    var isSpeaking: Bool { get }
    var isPaused: Bool { get }
    var currentParagraphIndex: Int { get }

    func speak(_ paragraphs: [String], from index: Int)
    func pause()
    func resume()
    func stop()
    func setRate(_ newRate: Float)
}

extension NativeTTSPlayer: FanqieSystemSpeechPlaying {}

@MainActor
final class FanqieAudioPlayer: ObservableObject {
    enum ActiveMode: Equatable, Sendable {
        case idle
        case loading(streamPreferred: Bool)
        case officialChapter(toneTitle: String)
        case officialStream(toneTitle: String)
        case system
    }

    private struct ChapterContext {
        let bookId: String
        let itemId: String
        let paragraphs: [String]
    }

    private enum StreamPollState {
        case polling, ended, interrupted
    }

    private enum DefaultsKey {
        static let provider = "duoflow.fanqie.audio.provider"
        static let toneId = "duoflow.fanqie.audio.toneId"
        static let preferStreamTTS = "duoflow.fanqie.audio.preferStreamTTS"
        static let speed = "duoflow.fanqie.audio.speed"
    }

    static let defaultToneId: Int64 = 80
    static let speedPresets: [Float] = [0.8, 1.0, 1.25, 1.5, 2.0]
    static let fallbackTones: [CoreFanqieAudioTone] = [
        CoreFanqieAudioTone(id: 80, title: "多角色升级版", displayName: "多角色升级版", multiTone: true),
        CoreFanqieAudioTone(id: 51, title: "经典多角色", displayName: "经典多角色", multiTone: true),
    ]

    var onParagraphChanged: ((Int) -> Void)?
    var onChapterFinished: (() -> Void)?
    private func notifyChange() { objectWillChange.send() }
    var onNotice: ((String) -> Void)?

    private(set) var provider: FanqieTTSProvider
    private(set) var toneId: Int64
    private(set) var preferStreamTTS: Bool
    private(set) var speed: Float

    private(set) var activeMode: ActiveMode = .idle
    private(set) var isPaused = false
    private(set) var tones: [CoreFanqieAudioTone] = []
    private(set) var tonesBookId = ""
    private(set) var currentToneTitle = ""
    private(set) var positionMs: Int64 = 0
    private(set) var durationMs: Int64 = 0
    private(set) var spokenParagraph = 0

    var isActive: Bool { activeMode != .idle }
    var isLoading: Bool {
        if case .loading = activeMode { return true }
        return false
    }
    var isPlaying: Bool { isActive && !isPaused && !isLoading }

    var availableTones: [CoreFanqieAudioTone] {
        tones.isEmpty ? Self.fallbackTones : tones
    }

    var activeToneLabel: String {
        resolvedToneTitle(toneId: toneId, fallback: currentToneTitle)
    }

    var bannerText: String {
        switch activeMode {
        case .idle:
            return ""
        case .loading:
            return "♪ 正在加载官方朗读…"
        case .officialChapter(let title):
            let label = title.isEmpty ? "官方朗读" : title
            if isPaused { return "‖ 已暂停 · \(label)" }
            if durationMs > 0 {
                return "♪ \(label) · \(Self.formatDuration(ms: positionMs))/\(Self.formatDuration(ms: durationMs)) · \(Self.formatSpeed(speed))"
            }
            return "♪ \(label) · \(Self.formatSpeed(speed))"
        case .officialStream(let title):
            let label = title.isEmpty ? "官方朗读" : title
            if isPaused { return "‖ 已暂停 · \(label)" }
            return "♪ 流式 · \(label) · \(Self.formatSpeed(speed))"
        case .system:
            if isPaused { return "‖ 已暂停 · 系统语音" }
            return "♪ 系统语音 · \(Self.formatSpeed(speed))"
        }
    }

    private let backend: (any FanqieAudioBackend)?
    private let streamPlayer: any FanqieAudioStreamPlayback
    private let systemPlayer: any FanqieSystemSpeechPlaying
    private let defaults: UserDefaults
    private let pollSleep: @Sendable (Int) async throws -> Void

    private var chapter: ChapterContext?
    private var timeline = FanqieAudioTimeline(paragraphs: [], durationMs: 0)
    private var activeSessionId: String?
    private var generation = 0
    private var playTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var tonesTask: Task<Void, Never>?
    private var tonesLoadingBookId = ""

    private struct StreamSegment {
        let url: URL
        let paragraph: Int?
        var durationMs: Int64
    }

    private var streamSegments: [StreamSegment] = []
    private var streamSeenKeys: Set<String> = []
    private var streamIndex = 0
    private var streamPollState: StreamPollState = .polling
    private var streamToneTitle = ""
    private var streamDurationMs: Int64 = 0
    private var streamPrefixMs: Int64 = 0
    private var streamStartParagraph = 0
    private var waitingForNextSegment = false
    private var hasEmittedParagraph = false

    private nonisolated(unsafe) var exclusivityToken: NSObjectProtocol?

    convenience init(client: CoreClient?, defaults: UserDefaults = .standard) {
        self.init(backend: client, streamPlayer: nil, systemPlayer: nil, defaults: defaults)
    }

    init(
        backend: (any FanqieAudioBackend)?,
        streamPlayer: (any FanqieAudioStreamPlayback)? = nil,
        systemPlayer: (any FanqieSystemSpeechPlaying)? = nil,
        defaults: UserDefaults = .standard,
        pollSleep: @escaping @Sendable (Int) async throws -> Void = { ms in
            try await Task.sleep(for: .milliseconds(ms))
        }
    ) {
        self.backend = backend
        self.streamPlayer = streamPlayer ?? AVFanqieAudioStreamPlayback()
        self.systemPlayer = systemPlayer ?? NativeTTSPlayer()
        self.defaults = defaults
        self.pollSleep = pollSleep

        let rawProvider = defaults.string(forKey: DefaultsKey.provider) ?? ""
        self.provider = FanqieTTSProvider(rawValue: rawProvider) ?? .official
        let storedTone = Int64(defaults.integer(forKey: DefaultsKey.toneId))
        self.toneId = storedTone > 0 ? storedTone : Self.defaultToneId
        self.preferStreamTTS = defaults.bool(forKey: DefaultsKey.preferStreamTTS)
        let storedSpeed = defaults.float(forKey: DefaultsKey.speed)
        self.speed = storedSpeed > 0 ? NarrationAudio.clampedRate(storedSpeed) : 1.0
        self.currentToneTitle = Self.fallbackTones.first(where: { $0.id == self.toneId })?.displayLabel ?? ""

        self.systemPlayer.setRate(AVSpeechUtteranceDefaultSpeechRate * self.speed)
        wireCallbacks()
    }

    deinit {
        if let exclusivityToken { NotificationCenter.default.removeObserver(exclusivityToken) }
        playTask?.cancel()
        pollTask?.cancel()
        tonesTask?.cancel()
        if let backend, let sessionId = activeSessionId {
            Task { try? await backend.closePlay(sessionId: sessionId) }
        }
    }

    @discardableResult
    func loadTones(bookId: String) -> Task<Void, Never> {
        let trimmed = bookId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let backend else { return Task {} }
        if tonesBookId == trimmed, !tones.isEmpty { return Task {} }
        if tonesLoadingBookId == trimmed, let existing = tonesTask { return existing }

        tonesTask?.cancel()
        tonesLoadingBookId = trimmed
        let task = Task { [weak self] in
            defer {
                if let self, self.tonesLoadingBookId == trimmed {
                    self.tonesLoadingBookId = ""
                }
            }
            guard let response = try? await backend.fanqieAudioTones(book: trimmed),
                  let self, !Task.isCancelled else { return }
            self.tonesBookId = trimmed
            self.tones = response.tones
            if self.currentToneTitle.isEmpty {
                self.currentToneTitle = self.resolvedToneTitle(toneId: self.toneId, fallback: "")
            }
            self.notifyChange()
        }
        tonesTask = task
        return task
    }

    func start(bookId: String, itemId: String, paragraphs: [String], fromParagraph: Int = 0) {
        tearDownPlayback(keepChapter: false)

        guard !paragraphs.isEmpty else {
            notifyChange()
            return
        }

        let trimmedBook = bookId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedItem = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        let startPara = min(max(0, fromParagraph), paragraphs.count - 1)
        chapter = ChapterContext(bookId: trimmedBook, itemId: trimmedItem, paragraphs: paragraphs)
        spokenParagraph = startPara
        positionMs = 0
        durationMs = 0
        isPaused = false
        hasEmittedParagraph = false

        if provider == .system || backend == nil || trimmedBook.isEmpty || trimmedItem.isEmpty {
            startSystemPlayback(paragraphs: paragraphs, from: startPara)
            return
        }

        generation += 1
        let token = generation
        activeMode = .loading(streamPreferred: preferStreamTTS)
        currentToneTitle = resolvedToneTitle(toneId: toneId, fallback: "")
        notifyChange()

        playTask = Task { [weak self] in
            await self?.loadOfficialAudio(
                token: token,
                bookId: trimmedBook,
                itemId: trimmedItem,
                paragraphs: paragraphs,
                fromParagraph: startPara
            )
        }
    }

    func pause() {
        guard isActive, !isPaused else { return }
        isPaused = true
        switch activeMode {
        case .system:
            systemPlayer.pause()
        case .officialChapter, .officialStream:
            streamPlayer.pause()
        case .loading, .idle:
            break
        }
        notifyChange()
    }

    func resume() {
        guard isActive, isPaused else { return }
        isPaused = false
        switch activeMode {
        case .system:
            if systemPlayer.isSpeaking {
                systemPlayer.resume()
            } else if let chapter {
                systemPlayer.speak(chapter.paragraphs, from: spokenParagraph)
            }
        case .officialChapter:
            claimOfficialAudioSession()
            streamPlayer.resume(rate: speed)
        case .officialStream:
            if waitingForNextSegment {
                continueStreamIfReady()
            } else {
                claimOfficialAudioSession()
                streamPlayer.resume(rate: speed)
            }
        case .loading, .idle:
            break
        }
        notifyChange()
    }

    func stop() {
        tearDownPlayback(keepChapter: false)
        notifyChange()
    }

    func setSpeed(_ newSpeed: Float) {
        let clamped = NarrationAudio.clampedRate(newSpeed)
        speed = clamped
        defaults.set(clamped, forKey: DefaultsKey.speed)
        systemPlayer.setRate(AVSpeechUtteranceDefaultSpeechRate * clamped)
        switch activeMode {
        case .officialChapter, .officialStream:
            streamPlayer.setRate(clamped, isPlaying: !isPaused)
        case .system, .loading, .idle:
            break
        }
        notifyChange()
    }

    func stepParagraph(_ delta: Int) {
        guard delta != 0, isActive, let chapter, !chapter.paragraphs.isEmpty else { return }
        let target = min(max(0, spokenParagraph + delta), chapter.paragraphs.count - 1)
        switch activeMode {
        case .officialChapter:
            let targetMs = timeline.startMs(forParagraph: target)
            positionMs = targetMs
            spokenParagraph = target
            streamPlayer.seek(toMs: targetMs)
            onParagraphChanged?(target)
            notifyChange()
        case .officialStream:
            guard let nextIdx = streamSegmentIndexForStep(targetPara: target, delta: delta) else { return }
            waitingForNextSegment = false
            playCurrentStreamSegment(at: nextIdx)
            if isPaused {
                streamPlayer.pause()
            }
            notifyChange()
        case .system:
            spokenParagraph = target
            isPaused = false
            systemPlayer.speak(chapter.paragraphs, from: target)
            notifyChange()
        case .loading, .idle:
            break
        }
    }

    func selectTone(_ newToneId: Int64) {
        guard newToneId > 0 else { return }
        toneId = newToneId
        defaults.set(Int(newToneId), forKey: DefaultsKey.toneId)
        if provider == .system {
            provider = .official
            defaults.set(provider.rawValue, forKey: DefaultsKey.provider)
        }
        currentToneTitle = resolvedToneTitle(toneId: newToneId, fallback: "")
        if isActive, let chapter {
            start(bookId: chapter.bookId, itemId: chapter.itemId, paragraphs: chapter.paragraphs, fromParagraph: spokenParagraph)
        } else {
            notifyChange()
        }
    }

    func setPreferStreamTTS(_ enabled: Bool) {
        guard preferStreamTTS != enabled else { return }
        preferStreamTTS = enabled
        defaults.set(enabled, forKey: DefaultsKey.preferStreamTTS)
        if isActive, provider == .official, let chapter {
            start(bookId: chapter.bookId, itemId: chapter.itemId, paragraphs: chapter.paragraphs, fromParagraph: spokenParagraph)
        } else {
            notifyChange()
        }
    }

    func setProvider(_ newProvider: FanqieTTSProvider) {
        guard provider != newProvider else { return }
        provider = newProvider
        defaults.set(newProvider.rawValue, forKey: DefaultsKey.provider)
        if isActive, let chapter {
            start(bookId: chapter.bookId, itemId: chapter.itemId, paragraphs: chapter.paragraphs, fromParagraph: spokenParagraph)
        } else {
            notifyChange()
        }
    }

    static func clampedPollGapMs(_ reqGapMs: Int) -> Int {
        let raw = reqGapMs > 0 ? reqGapMs : 800
        return min(max(raw, 300), 3000)
    }

    static func formatDuration(ms: Int64) -> String {
        let totalSec = max(0, Int(ms / 1000))
        let hours = totalSec / 3600
        let minutes = (totalSec % 3600) / 60
        let seconds = totalSec % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    static func formatSpeed(_ speed: Float) -> String {
        let rounded = (Double(speed) * 100).rounded() / 100
        if abs(rounded * 10 - (rounded * 10).rounded()) < 0.001 {
            return String(format: "%.1fx", rounded)
        }
        return String(format: "%.2fx", rounded)
    }

    private static func audioURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    private static func addingDuration(_ ms: Int64, to elapsed: Int64) -> Int64 {
        elapsed + min(max(0, ms), Int64.max - elapsed)
    }

    private func loadOfficialAudio(
        token: Int,
        bookId: String,
        itemId: String,
        paragraphs: [String],
        fromParagraph: Int
    ) async {
        guard let backend else {
            fallbackToSystem(token: token, paragraphs: paragraphs, fromParagraph: fromParagraph)
            return
        }

        if preferStreamTTS {
            let startedStreamOrOffAudio = await tryStartStreamTTS(
                token: token,
                backend: backend,
                bookId: bookId,
                itemId: itemId,
                paragraphs: paragraphs,
                fromParagraph: fromParagraph
            )
            if startedStreamOrOffAudio || token != generation || Task.isCancelled {
                return
            }
        }

        await loadWholeChapterAudio(
            token: token,
            backend: backend,
            bookId: bookId,
            itemId: itemId,
            paragraphs: paragraphs,
            fromParagraph: fromParagraph
        )
    }

    private func tryStartStreamTTS(
        token: Int,
        backend: any FanqieAudioBackend,
        bookId: String,
        itemId: String,
        paragraphs: [String],
        fromParagraph: Int
    ) async -> Bool {
        let req = CoreFanqieAudioStreamRequest(
            sessionId: "",
            bookId: bookId,
            itemId: itemId,
            toneId: toneId,
            taskId: "",
            isLocalBook: false,
            blockReaderSentencePart: false
        )
        do {
            let first = try await backend.fanqieAudioStream(req)
            guard token == generation, !Task.isCancelled else {
                closeSession(first.sessionId)
                return true
            }
            activeSessionId = first.sessionId.isEmpty ? nil : first.sessionId

            if let off = first.offAudio,
               !off.streamUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if beginOfficialChapterPlayback(
                    play: off,
                    paragraphs: paragraphs,
                    fromParagraph: fromParagraph,
                    fallbackToneTitle: first.toneTitle
                ) {
                    return true
                }
                closeFailedStream(chapterNotice: "逐句流式合成返回地址无效，已切换整章官方朗读")
                return false
            }

            resetStreamQueue()
            let taskId = first.taskId.trimmingCharacters(in: .whitespacesAndNewlines)
            streamToneTitle = resolvedToneTitle(
                toneId: first.toneId > 0 ? first.toneId : toneId,
                fallback: first.toneTitle
            )
            streamStartParagraph = fromParagraph
            appendStreamBatch(first)

            if (first.isEnd && streamSegments.isEmpty) || (!first.isEnd && taskId.isEmpty) {
                closeFailedStream(chapterNotice: "逐句流式合成暂不可用，已切换整章官方朗读")
                return false
            }

            if let startIdx = resolveStreamStartIndex(fromParagraph: fromParagraph) {
                startStreamPlayback(at: startIdx)
            }

            let sessionId = activeSessionId ?? ""
            if !first.isEnd {
                let initialGap = first.reqGapMs
                pollTask = Task { [weak self] in
                    await self?.pollStreamLoop(
                        token: token,
                        backend: backend,
                        sessionId: sessionId,
                        bookId: bookId,
                        itemId: itemId,
                        taskId: taskId,
                        initialGapMs: initialGap,
                        paragraphs: paragraphs
                    )
                }
            }
            return true
        } catch {
            guard token == generation, !Task.isCancelled else { return true }
            closeFailedStream(chapterNotice: streamFallbackNotice(for: error))
            return false
        }
    }

    // 切换偏好会重新开始播放。同一次播放中，只有优先逐句时才有整章可回退。
    private func closeFailedStream(chapterNotice: String) {
        closeActiveSession()
        if preferStreamTTS { onNotice?(chapterNotice) }
    }

    private func pollStreamLoop(
        token: Int,
        backend: any FanqieAudioBackend,
        sessionId: String,
        bookId: String,
        itemId: String,
        taskId: String,
        initialGapMs: Int,
        paragraphs: [String]
    ) async {
        var gapMs = Self.clampedPollGapMs(initialGapMs)
        var currentTaskId = taskId
        var failures = 0
        var idlePolls = 0

        while token == generation, !Task.isCancelled, streamPollState == .polling {
            let previousCount = streamSegments.count
            var fallbackNotice = "逐句流式合成暂不可用，已切换整章官方朗读"
            do {
                try await pollSleep(gapMs)
                guard token == generation, !Task.isCancelled else { return }

                let req = CoreFanqieAudioStreamRequest(
                    sessionId: sessionId,
                    bookId: bookId,
                    itemId: itemId,
                    toneId: toneId,
                    taskId: currentTaskId,
                    isLocalBook: false,
                    blockReaderSentencePart: false
                )
                let batch = try await backend.fanqieAudioStream(req)
                guard token == generation, !Task.isCancelled else {
                    if !batch.sessionId.isEmpty, batch.sessionId != sessionId {
                        closeSession(batch.sessionId)
                    }
                    return
                }
                // 有些音色在预热轮询后才返回整章。已经开播的逐句音频继续按原顺序播放。
                if case .loading = activeMode, let off = batch.offAudio,
                   beginOfficialChapterPlayback(
                       play: off, paragraphs: paragraphs, fromParagraph: streamStartParagraph,
                       fallbackToneTitle: batch.toneTitle
                   ) {
                    return
                }
                if !batch.taskId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    currentTaskId = batch.taskId.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                gapMs = Self.clampedPollGapMs(batch.reqGapMs)
                appendStreamBatch(batch)
            } catch {
                guard token == generation, !Task.isCancelled else { return }
                failures += 1
                fallbackNotice = streamFallbackNotice(for: error)
                if let api = error as? CoreAPIError, api.detail.action != .retry {
                    streamPollState = .interrupted
                }
            }

            // 只在收到新片段时清零，防止空批次、重复片段和超时交替出现时无限轮询。
            if streamSegments.count > previousCount {
                failures = 0
                idlePolls = 0
            } else {
                idlePolls += 1
                if streamPollState == .polling, failures >= 3 || idlePolls >= 20 {
                    streamPollState = .interrupted
                }
            }

            if case .loading = activeMode {
                if let startIdx = resolveStreamStartIndex(fromParagraph: streamStartParagraph, startingAt: previousCount) {
                    startStreamPlayback(at: startIdx)
                } else if streamPollState != .polling {
                    closeFailedStream(chapterNotice: fallbackNotice)
                    guard preferStreamTTS else {
                        fallbackToSystem(token: token, paragraphs: paragraphs, fromParagraph: streamStartParagraph)
                        return
                    }
                    await loadWholeChapterAudio(
                        token: token,
                        backend: backend,
                        bookId: bookId,
                        itemId: itemId,
                        paragraphs: paragraphs,
                        fromParagraph: streamStartParagraph
                    )
                    return
                }
            } else if waitingForNextSegment {
                continueStreamIfReady()
            }
        }
    }

    private func loadWholeChapterAudio(
        token: Int,
        backend: any FanqieAudioBackend,
        bookId: String,
        itemId: String,
        paragraphs: [String],
        fromParagraph: Int
    ) async {
        do {
            let play = try await backend.fanqieAudioPlay(book: bookId, item: itemId, tone: toneId)
            guard token == generation, !Task.isCancelled else {
                closeSession(play.sessionId)
                return
            }
            activeSessionId = play.sessionId.isEmpty ? nil : play.sessionId
            if !beginOfficialChapterPlayback(
                play: play,
                paragraphs: paragraphs,
                fromParagraph: fromParagraph,
                fallbackToneTitle: ""
            ) {
                closeActiveSession()
                fallbackToSystem(token: token, paragraphs: paragraphs, fromParagraph: fromParagraph)
            }
        } catch {
            guard token == generation, !Task.isCancelled else { return }
            closeActiveSession()
            // 仅在当前音色缺少整章音频且尚未尝试逐句时，补试一次流式合成。
            if !preferStreamTTS, let api = error as? CoreAPIError,
               api.status == 404, api.detail.code == "no_chapter_audio" {
                let started = await tryStartStreamTTS(
                    token: token,
                    backend: backend,
                    bookId: bookId,
                    itemId: itemId,
                    paragraphs: paragraphs,
                    fromParagraph: fromParagraph
                )
                if started { return }
            }
            fallbackToSystem(token: token, paragraphs: paragraphs, fromParagraph: fromParagraph)
        }
    }

    @discardableResult
    private func beginOfficialChapterPlayback(
        play: CoreFanqieAudioPlay,
        paragraphs: [String],
        fromParagraph: Int,
        fallbackToneTitle: String
    ) -> Bool {
        guard let url = Self.audioURL(play.streamUrl) else { return false }
        if !play.sessionId.isEmpty, play.sessionId != activeSessionId {
            closeActiveSession()
            activeSessionId = play.sessionId
        }
        resetStreamQueue()
        let totalMs = max(0, play.durationMs)
        timeline = FanqieAudioTimeline(paragraphs: paragraphs, durationMs: totalMs)
        let startMs = fromParagraph > 0 ? timeline.startMs(forParagraph: fromParagraph) : 0
        durationMs = totalMs
        positionMs = startMs
        let label = resolvedToneTitle(
            toneId: play.toneId > 0 ? play.toneId : toneId,
            fallback: play.toneTitle.isEmpty ? fallbackToneTitle : play.toneTitle
        )
        currentToneTitle = label
        activeMode = .officialChapter(toneTitle: label)

        let initialPara = fromParagraph > 0 ? fromParagraph : timeline.paragraph(atMs: 0)
        spokenParagraph = min(max(0, initialPara), max(0, paragraphs.count - 1))
        hasEmittedParagraph = true
        onParagraphChanged?(spokenParagraph)

        if isPaused {
            streamPlayer.play(url: url, rate: speed, startAtMs: startMs)
            streamPlayer.pause()
        } else {
            claimOfficialAudioSession()
            streamPlayer.play(url: url, rate: speed, startAtMs: startMs)
        }
        notifyChange()
        return true
    }

    private func startStreamPlayback(at index: Int) {
        currentToneTitle = streamToneTitle
        activeMode = .officialStream(toneTitle: streamToneTitle)
        playCurrentStreamSegment(at: index)
        if isPaused {
            streamPlayer.pause()
        }
        notifyChange()
    }

    private func playCurrentStreamSegment(at index: Int? = nil) {
        // 仅首次定位或跳段时重算前缀，连续播放在切段时累加。
        if let index {
            streamIndex = index
            streamPrefixMs = streamSegments.prefix(index).reduce(0) { Self.addingDuration($1.durationMs, to: $0) }
        }
        guard streamSegments.indices.contains(streamIndex), let chapter else { return }
        let segment = streamSegments[streamIndex]
        positionMs = streamPrefixMs
        let nextPara = segment.paragraph.map { min(max(0, $0), max(0, chapter.paragraphs.count - 1)) }
            ?? estimatedStreamParagraph()
        if !hasEmittedParagraph || nextPara != spokenParagraph {
            spokenParagraph = nextPara
            hasEmittedParagraph = true
            onParagraphChanged?(nextPara)
        }

        if !isPaused {
            claimOfficialAudioSession()
        }
        streamPlayer.play(url: segment.url, rate: speed, startAtMs: 0)
    }

    private func estimatedStreamParagraph() -> Int {
        guard let chapter else { return spokenParagraph }
        if timeline.durationMs != durationMs || timeline.isEmpty {
            timeline = FanqieAudioTimeline(paragraphs: chapter.paragraphs, durationMs: durationMs)
        }
        return timeline.isEmpty ? spokenParagraph : timeline.paragraph(atMs: positionMs)
    }

    private func appendStreamBatch(_ batch: CoreFanqieAudioStream) {
        let title = batch.toneTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { streamToneTitle = title }
        for seg in batch.segments {
            guard let url = Self.audioURL(seg.streamUrl) else { continue }
            let key = seg.partNo > 0 || seg.sentenceIndex > 0
                ? "p:\(seg.partNo):\(seg.sentenceIndex)" : "u:\(url.absoluteString)"
            guard streamSeenKeys.insert(key).inserted else { continue }
            streamSegments.append(StreamSegment(
                url: url, paragraph: seg.hasParaIndex ? seg.paraIndex : nil, durationMs: seg.durationMs
            ))
            streamDurationMs = Self.addingDuration(seg.durationMs, to: streamDurationMs)
        }
        if batch.isEnd { streamPollState = .ended }
        durationMs = max(durationMs, batch.predictDurationMs, streamDurationMs)
    }

    private func resolveStreamStartIndex(fromParagraph: Int, startingAt start: Int = 0) -> Int? {
        guard !streamSegments.isEmpty else { return nil }
        guard fromParagraph > 0 else { return 0 }
        var hasParagraph = start > 0
        for i in streamSegments.indices.dropFirst(start) {
            guard let paragraph = streamSegments[i].paragraph else { continue }
            hasParagraph = true
            if paragraph >= fromParagraph { return i }
        }
        if !hasParagraph { return 0 }
        return streamPollState == .ended ? streamSegments.count - 1 : nil
    }

    private func streamSegmentIndexForStep(targetPara: Int, delta: Int) -> Int? {
        guard !streamSegments.isEmpty else { return nil }
        var before: Int?
        var previousParagraph: Int?
        var after: Int?
        for (i, segment) in streamSegments.enumerated() {
            guard let paragraph = segment.paragraph else { continue }
            if paragraph == targetPara { return i }
            if paragraph > targetPara {
                if after == nil { after = i }
            } else if previousParagraph != paragraph {
                previousParagraph = paragraph
                before = i
            }
        }
        if before == nil && after == nil {
            return min(max(0, streamIndex + delta), streamSegments.count - 1)
        }
        return delta > 0 ? (after ?? streamSegments.count - 1) : (before ?? 0)
    }

    private func advanceStreamSegment() {
        guard !waitingForNextSegment, streamSegments.indices.contains(streamIndex) else { return }
        streamPrefixMs = Self.addingDuration(streamSegments[streamIndex].durationMs, to: streamPrefixMs)
        streamIndex += 1
        waitingForNextSegment = true
        continueStreamIfReady()
    }

    private func continueStreamIfReady() {
        if streamSegments.indices.contains(streamIndex) {
            guard !isPaused else { return }
            waitingForNextSegment = false
            playCurrentStreamSegment()
            notifyChange()
        } else if streamPollState == .ended, !isPaused {
            finishCurrentChapter()
        } else if streamPollState == .interrupted {
            if !preferStreamTTS {
                handleStreamFailed()
                return
            }
            // 已播过的句子无法精确映射到整章音频，播完缓存后停在当前段落。
            stop()
            onNotice?("逐句朗读中断，请点击「朗读」重试")
        }
    }

    private func fallbackToSystem(token: Int, paragraphs: [String], fromParagraph: Int) {
        guard token == generation, !Task.isCancelled else { return }
        onNotice?("官方朗读暂不可用，已切换系统离线语音")
        startSystemPlayback(paragraphs: paragraphs, from: fromParagraph)
    }

    private func startSystemPlayback(paragraphs: [String], from index: Int) {
        resetStreamQueue()
        activeMode = .system
        currentToneTitle = ""
        positionMs = 0
        durationMs = 0
        spokenParagraph = min(max(0, index), max(0, paragraphs.count - 1))
        systemPlayer.setRate(AVSpeechUtteranceDefaultSpeechRate * speed)
        // 加载期间可能被用户或其他播放器暂停，回退不能抢占音频。
        if !isPaused { systemPlayer.speak(paragraphs, from: spokenParagraph) }
        notifyChange()
    }

    private func finishCurrentChapter() {
        let shouldNotify = isActive
        tearDownPlayback(keepChapter: true)
        notifyChange()
        if shouldNotify {
            onChapterFinished?()
        }
    }

    private func wireCallbacks() {
        streamPlayer.onTimeUpdate = { [weak self] posMs, durMs in
            self?.handleStreamTimeUpdate(posMs: posMs, durMs: durMs)
        }
        streamPlayer.onEnded = { [weak self] in
            self?.handleStreamEnded()
        }
        streamPlayer.onFailed = { [weak self] _ in
            self?.handleStreamFailed()
        }
        systemPlayer.onParagraphChanged = { [weak self] index in
            guard let self, self.activeMode == .system else { return }
            self.spokenParagraph = index
            self.onParagraphChanged?(index)
        }
        systemPlayer.onChapterFinished = { [weak self] in
            guard let self, self.activeMode == .system else { return }
            self.activeMode = .idle
            self.isPaused = false
            self.notifyChange()
            self.onChapterFinished?()
        }
        exclusivityToken = NotificationCenter.default.addObserver(
            forName: .duoPlaybackWillStart,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let poster = note.object.map { ObjectIdentifier($0 as AnyObject) }
            MainActor.assumeIsolated {
                guard let self,
                      poster != ObjectIdentifier(self),
                      poster != ObjectIdentifier(self.systemPlayer) else { return }
                self.pause()
            }
        }
    }

    private func handleStreamTimeUpdate(posMs: Int64, durMs: Int64) {
        switch activeMode {
        case .officialChapter:
            positionMs = max(0, posMs)
            if durMs > 0, (durationMs <= 0 || abs(durMs - durationMs) > 2000), let chapter {
                durationMs = durMs
                timeline = FanqieAudioTimeline(paragraphs: chapter.paragraphs, durationMs: durMs)
            }
            if !timeline.isEmpty {
                let para = timeline.paragraph(atMs: positionMs)
                if para != spokenParagraph {
                    spokenParagraph = para
                    onParagraphChanged?(para)
                }
            }
            notifyChange()
        case .officialStream:
            positionMs = Self.addingDuration(posMs, to: streamPrefixMs)
            if streamSegments.indices.contains(streamIndex) {
                let seg = streamSegments[streamIndex]
                if seg.durationMs <= 0, durMs > 0 {
                    streamSegments[streamIndex].durationMs = durMs
                    streamDurationMs = Self.addingDuration(durMs, to: streamDurationMs)
                    durationMs = max(durationMs, streamDurationMs)
                }
                if seg.paragraph == nil {
                    let para = estimatedStreamParagraph()
                    if para != spokenParagraph {
                        spokenParagraph = para
                        onParagraphChanged?(para)
                    }
                }
            }
            notifyChange()
        default:
            break
        }
    }

    private func handleStreamEnded() {
        switch activeMode {
        case .officialChapter:
            finishCurrentChapter()
        case .officialStream:
            advanceStreamSegment()
        default:
            break
        }
    }

    private func handleStreamFailed() {
        guard let chapter else {
            stop()
            return
        }
        switch activeMode {
        case .officialStream:
            if preferStreamTTS, streamIndex == 0, let backend {
                let resumePara = spokenParagraph
                tearDownPlayback(keepChapter: true, preservePause: true)
                generation += 1
                let token = generation
                activeMode = .loading(streamPreferred: false)
                onNotice?("逐句流式播放失败，已切换整章官方朗读")
                notifyChange()
                playTask = Task { [weak self] in
                    await self?.loadWholeChapterAudio(
                        token: token,
                        backend: backend,
                        bookId: chapter.bookId,
                        itemId: chapter.itemId,
                        paragraphs: chapter.paragraphs,
                        fromParagraph: resumePara
                    )
                }
            } else {
                let resumePara = spokenParagraph
                tearDownPlayback(keepChapter: true, preservePause: true)
                onNotice?("官方朗读播放中断，已切换系统离线语音")
                startSystemPlayback(paragraphs: chapter.paragraphs, from: resumePara)
            }
        case .officialChapter:
            let resumePara = spokenParagraph
            tearDownPlayback(keepChapter: true, preservePause: true)
            onNotice?("官方朗读暂不可用，已切换系统离线语音")
            startSystemPlayback(paragraphs: chapter.paragraphs, from: resumePara)
        default:
            break
        }
    }

    private func claimOfficialAudioSession() {
        NotificationCenter.default.post(name: .duoPlaybackWillStart, object: self)
        PlaybackController.activateAuxiliaryAudio(mode: .spokenAudio)
    }

    private func resolvedToneTitle(toneId: Int64, fallback: String) -> String {
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFallback.isEmpty { return trimmedFallback }
        if let found = availableTones.first(where: { $0.id == toneId }) {
            return found.displayLabel
        }
        return toneId > 0 ? "音色 \(toneId)" : "官方朗读"
    }

    private func streamFallbackNotice(for error: Error) -> String {
        if let api = error as? CoreAPIError {
            let detail = api.detail
            let status = api.status
            let msg = detail.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !msg.isEmpty {
                return msg.contains("整章") ? msg : "\(msg)，已切换整章官方朗读"
            }
            if status == 401 {
                return "逐句流式合成需登录番茄账号，已切换整章官方朗读"
            }
        }
        return "逐句流式合成暂不可用，已切换整章官方朗读"
    }

    // 使旧请求失效后再释放会话，避免跨章播放旧音频。
    private func tearDownPlayback(keepChapter: Bool, preservePause: Bool = false) {
        generation += 1
        playTask?.cancel()
        playTask = nil
        pollTask?.cancel()
        pollTask = nil
        streamPlayer.stop()
        systemPlayer.stop()
        closeActiveSession()
        activeMode = .idle
        if !preservePause { isPaused = false }
        positionMs = 0
        durationMs = 0
        timeline = FanqieAudioTimeline(paragraphs: [], durationMs: 0)
        resetStreamQueue()
        if !keepChapter {
            chapter = nil
        }
    }

    private func resetStreamQueue() {
        streamSegments = []
        streamSeenKeys = []
        streamIndex = 0
        streamPollState = .polling
        streamToneTitle = ""
        streamDurationMs = 0
        streamPrefixMs = 0
        streamStartParagraph = 0
        waitingForNextSegment = false
    }

    private func closeActiveSession() {
        guard let sessionId = activeSessionId, !sessionId.isEmpty else {
            activeSessionId = nil
            return
        }
        activeSessionId = nil
        closeSession(sessionId)
    }

    private func closeSession(_ sessionId: String) {
        let trimmed = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let backend else { return }
        Task { try? await backend.closePlay(sessionId: trimmed) }
    }
}

enum NarrationAudio {
    static func clampedRate(_ value: Float) -> Float { min(2, max(0.5, value)) }
}
