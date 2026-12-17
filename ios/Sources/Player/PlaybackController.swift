import AVFoundation
import AVKit
import Combine
import Foundation
import MediaPlayer
import UIKit

/// Supported iOS external player handoff targets declared in Info.plist (`LSApplicationQueriesSchemes`).
public enum ExternalPlayerApp: String, CaseIterable, Identifiable, Sendable {
    case infuse = "infuse"
    case vlc = "vlc-x-callback"
    case senplayer = "senplayer"
    case nplayer = "nplayer-http"

    /// Strict RFC 3986 unreserved character set for query parameter values
    /// (percent-encodes `&`, `=`, `+`, `#`, `?`, `%`, `/`, `:`, spaces, and UTF-8 bytes).
    private static let rfc3986QueryValueAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .infuse: return "Infuse"
        case .vlc: return "VLC"
        case .senplayer: return "SenPlayer"
        case .nplayer: return "nPlayer"
        }
    }

    public var symbolName: String {
        switch self {
        case .infuse: return "film.circle.fill"
        case .vlc: return "cone.fill"
        case .senplayer: return "play.square.stack.fill"
        case .nplayer: return "play.circle.fill"
        }
    }

    public static func encodeQueryValue(_ value: String) -> String? {
        value.addingPercentEncoding(withAllowedCharacters: rfc3986QueryValueAllowed)
    }

    public func handoffURL(for streamURL: String, title: String = "") -> URL? {
        guard let encoded = Self.encodeQueryValue(streamURL) else {
            return nil
        }
        switch self {
        case .infuse:
            return URL(string: "infuse://x-callback-url/play?url=\(encoded)")
        case .vlc:
            let encodedTitle = Self.encodeQueryValue(title) ?? ""
            if encodedTitle.isEmpty {
                return URL(string: "vlc-x-callback://x-callback-url/stream?url=\(encoded)")
            }
            return URL(string: "vlc-x-callback://x-callback-url/stream?url=\(encoded)&filename=\(encodedTitle)")
        case .senplayer:
            return URL(string: "senplayer://x-callback-url/play?url=\(encoded)")
        case .nplayer:
            if streamURL.hasPrefix("https://") {
                return URL(string: "nplayer-https://" + streamURL.dropFirst("https://".count))
            } else if streamURL.hasPrefix("http://") {
                return URL(string: "nplayer-http://" + streamURL.dropFirst("http://".count))
            }
            return URL(string: "nplayer-http://\(streamURL)")
        }
    }
}

/// Isolated high-frequency playback clock state observed ONLY by live scrub bars and paused subtitle views
/// so 4Hz periodic ticks never invalidate full player/app SwiftUI hierarchies.
@MainActor
public final class PlaybackProgressState: ObservableObject {
    @Published public var currentTimeSec: Double = 0
    @Published public var durationSec: Double = 0

    public init() {}
}

/// Isolated background audio mini-bar snapshot observed ONLY by `GlobalAudioMiniBar`
/// so periodic playback ticks never redraw the global app chrome.
@MainActor
public final class PlaybackMiniBarState: ObservableObject {
    @Published public var isAudioBackgroundActive: Bool = false
    @Published public var miniPlayerCard: MediaCard? = nil
    @Published public var miniPlayerRequest: PlayRequest? = nil
    @Published public var title: String = ""
    @Published public var subtitle: String = ""
    @Published public var showsPauseControl: Bool = false
    @Published public var hasEpisodeQueue: Bool = false

    public init() {}
}

/// Persistent AVPlayer + synchronized split-audio AVPlayer + danmaku + subtitle + Now Playing coordinator
/// shared across all iPhone Duo postures (Folded / Unfolded / Tabletop) so geometry changes never reset playback.
@MainActor
public final class PlaybackController: ObservableObject {
    public static let availableVideoSpeeds = DuoPlaybackLimits.playbackSpeeds.map(Float.init)
    public static let availableAudioSpeeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
    private static let progressReportIntervalSec: Double = 15.0
    private static let maxCommentsCount: Int = 500
    private static let maxTransientRetries: Int = 2
    private static let audioDriftThresholdSec: Double = 0.15
    private static let audioDriftSeekCooldownSec: Double = 1.0
    private static let unsupportedExtensions: Set<String> = ["mkv", "flv", "avi", "rmvb", "wmv", "webm", "ogg"]
    private static let unsupportedSchemes: Set<String> = ["rtmp", "rtmps", "rtsp", "mms"]

    // 预热命中时整体接管播放器，避免同一播放项被两个 AVPlayer 绑定。
    @Published public private(set) var player = AVPlayer()
    public let danmakuEngine = DanmakuEngine()
    public let progressState = PlaybackProgressState()
    public let miniBarState = PlaybackMiniBarState()

    // MARK: - Published State

    @Published public var session: PlaySession? {
        didSet { syncMiniBarMetadata() }
    }
    @Published public var currentCard: MediaCard?
    @Published public var isLoading: Bool = false
    @Published public var isPlaying: Bool = false {
        didSet { syncMiniBarMetadata() }
    }
    @Published public var isBuffering: Bool = false {
        didSet { syncMiniBarMetadata() }
    }
    @Published public var playbackRate: Float = 1.0
    public private(set) var manualSpeedOverride: Float? = nil
    @Published public var errorMessage: String?
    @Published public var errorAction: ErrorAction = .none
    @Published public var needsExternalPlayer: Bool = false
    @Published public var isPiPSupported: Bool = false
    @Published public var isPiPActive: Bool = false
    @Published public private(set) var isExternalPlayerHandoffActive: Bool = false
    @Published public private(set) var videoNaturalSize: CGSize = .zero
    @Published public private(set) var hasRenderedFirstFrame: Bool = false
    @Published public var subtitleCues: [SubtitleCue] = []
    @Published public var selectedSubtitleTrack: SubtitleTrack?
    @Published public private(set) var subtitleErrorMessage: String?
    struct ReplyThread {
        var items: [Comment]
        var nextCursor = ""
        var hasMore = true
        var requestID: UUID?
        var isLoading: Bool { requestID != nil }
        var failed = false
        var expanded = false
    }

    @Published private(set) var replyThreads: [String: ReplyThread] = [:]
    @Published public var comments: [Comment] = []
    @Published private(set) var episodeDiscussion = false
    @Published private(set) var canSubmitComment = false
    @Published private(set) var commentTotal: Int64 = 0
    @Published private(set) var submittingComment = false
    @Published private(set) var pendingLikes: Set<String> = []
    @Published var commentDraft = ""
    @Published var replyRecipient: ReplyRecipient?
    struct ReplyRecipient: Equatable {
        let parent: String
        let child: String?
        let name: String
    }

    var discussionID: String { session?.discussionID(episode: episodeDiscussion) ?? "" }
    private struct Discussion {
        let items: [Comment]
        let replies: [String: ReplyThread]
        let cursor: String
        let hasMore: Bool
        let failed: Bool
        let total: Int64
    }
    private var otherDiscussion: Discussion?
    private var discussionGeneration = UUID()
    @Published public var commentsHasMore: Bool = false
    @Published public var isLoadingComments: Bool = false
    @Published private(set) var commentPageFailed = false
    @Published public var transientToast: String?

    // Supplemental stage state.
    @Published public var isBoosted2x: Bool = false
    @Published public var sleepTimerRemainingSec: Int?
    @Published public var sleepAfterCurrentTrack: Bool = false

    // MARK: - Non-@Published Passthrough Properties (Isolated in `progressState` / `miniBarState`)

    public var currentTimeSec: Double {
        get { progressState.currentTimeSec }
        set {
            if abs(progressState.currentTimeSec - newValue) > 0.0001 || (newValue == 0 && progressState.currentTimeSec != 0) {
                progressState.currentTimeSec = newValue
            }
        }
    }

    public var durationSec: Double {
        get { progressState.durationSec }
        set {
            if abs(progressState.durationSec - newValue) > 0.01 || (newValue == 0 && progressState.durationSec != 0) {
                progressState.durationSec = newValue
            }
        }
    }

    public var isAudioBackgroundActive: Bool {
        get { miniBarState.isAudioBackgroundActive }
        set {
            if miniBarState.isAudioBackgroundActive != newValue {
                miniBarState.isAudioBackgroundActive = newValue
            }
            syncMiniBarMetadata()
        }
    }

    public var miniPlayerCard: MediaCard? {
        miniBarState.miniPlayerCard
    }

    public var miniPlayerRequest: PlayRequest? {
        miniBarState.miniPlayerRequest
    }

    /// Strictly true only when `AVPlayer` is actively advancing frames (never true during stall/buffering).
    public var isActivelyAdvancing: Bool {
        player.timeControlStatus == .playing && !isBuffering
    }

    /// True when transport UI should render a Pause icon (actively playing OR buffering with play intent).
    public var showsPauseControl: Bool {
        autoAdvance.isPending || isPlaying || (shouldAutoPlayWhenReady && (isLoading || isBuffering || pendingSeekSec != nil))
    }

    /// True when iOS Automatic Inline PiP can start on backgrounding, eliminating the Auto-PiP suspend race.
    public var isAutoPiPEligible: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
            && (isPlaying || (shouldAutoPlayWhenReady && isBuffering))
            && !isAudioBackgroundActive
            && session != nil
    }

    /// True when active background audio, active PiP, or an in-flight external player handoff is confirmed running.
    public var hasActiveBackgroundKeepAlive: Bool {
        (isAudioBackgroundActive && (isPlaying || isBuffering))
            || isPiPActive
            || isExternalPlayerHandoffActive
    }

    /// External player apps sorted with installed players first (backed by foreground-cached `canOpenURL` status).
    public var sortedExternalPlayerApps: [ExternalPlayerApp] {
        let installed = ExternalPlayerApp.allCases.filter { isExternalPlayerInstalled($0) }
        let uninstalled = ExternalPlayerApp.allCases.filter { !isExternalPlayerInstalled($0) }
        return installed + uninstalled
    }

    // Background audio chapter queue & stage callbacks (wired by active stage or handled natively in background).
    public var backgroundEpisodeQueue: [Episode] = [] {
        didSet {
            syncMiniBarMetadata()
            refreshRemoteCommandStates()
        }
    }
    public var onPlaybackEnded: (() -> Void)?
    public var canAutoAdvanceNext: (() -> Bool)?
    public var canAutoAdvancePrevious: (() -> Bool)?
    public var onRemoteNextTrack: (() -> Void)?
    public var onRemotePreviousTrack: (() -> Void)?
    public var onDidInteract: ((CoreMode, InteractAction, String, Bool) -> Void)?
    var onHongguoProgressFlushed: (@MainActor () async -> Void)?

    /// True when a real next episode, chapter, `nextCard`, or stage queue item is available for remote Next Track.
    public var canRemoteNextTrack: Bool {
        guard let currentSession = session, !needsExternalPlayer else { return false }
        if currentSession.source == .hongguo, let canAutoAdvanceNext { return canAutoAdvanceNext() }
        return hasNextBuiltInItem(for: currentSession) || (canAutoAdvanceNext?() ?? false)
    }

    /// True when a real previous episode, chapter, or stage queue item is available for remote Previous Track.
    public var canRemotePreviousTrack: Bool {
        guard let currentSession = session, !needsExternalPlayer else { return false }
        if currentSession.source == .hongguo, let canAutoAdvancePrevious { return canAutoAdvancePrevious() }
        return hasPreviousBuiltInItem(for: currentSession) || (canAutoAdvancePrevious?() ?? false)
    }
    public var onToast: ((String) -> Void)?
    /// Invoked when PiP stops or fails to start so `AppStore` can suspend the Go core if the app is still backgrounded.
    public var onPiPStateEndedOrFailedInBackground: (() -> Void)?
    /// Invoked when PiP stops without a restore request so `AppStore` can stop playback if the player stage is already closed.
    public var onPiPStoppedWhileOffStage: (() -> Void)?
    /// Invoked when the user taps Restore on the PiP window so `AppStore` can reopen the active player stage.
    public var onPiPRestoreRequested: (() -> Void)?

    public private(set) var lastRequest: PlayRequest?
    /// Latest settings snapshot exposed for callers; internal `lastAppliedSettings` tracks what was actually applied.
    public var currentSettings: CoreSettings = CoreSettings()
    /// Loaded mode descriptors synced from `AppStore` so dynamic `read_listen` audio/radio plugins resolve audio mode & labels.
    public var modeInfos: [ModeInfo] = []

    // MARK: - Private Internals

    let client: any CoreClientProtocol
    private let imageLoader: (any CoverImageLoaderProtocol)?
    private var lastAppliedSettings: CoreSettings?
    private var playGeneration: UInt64 = 0
    private var seekRequestID: UInt64 = 0
    private var commentsRequestID: UInt64 = 0
    private(set) var endedFired: Bool = false
    private var pendingSeekSec: Double? {
        didSet { syncMiniBarMetadata() }
    }
    private var shouldAutoPlayWhenReady: Bool = true {
        didSet {
            if !shouldAutoPlayWhenReady { autoAdvance.cancel() }
            syncMiniBarMetadata()
        }
    }
    private var autoAdvance = AutomaticEpisodeAdvance() {
        didSet {
            if oldValue.isPending != autoAdvance.isPending { syncMiniBarMetadata() }
        }
    }
    // 后台挂起保留用户的播放意图，但就绪、定位和重试回调不能提前恢复播放。
    private var isBackgroundSuspended = false
    private var canStartPlayback: Bool { shouldAutoPlayWhenReady && !isBackgroundSuspended }
    private var wasPlayingBeforeInterruption: Bool = false
    private var lastProgressReportClock: Double = 0
    private var lastSleepTimerTickClock: Double = 0
    private var playbackHealthySinceClock: Double?
    private var commentsCursor: String = ""
    private var transientRetryCount: Int = 0
    private var attemptedLiveRouteIds: Set<String> = []
    private var liveFailoverRoutes: [RouteRef] = []
    private var needsReloadOnResume: Bool = false
    private var isSurfaceReadyForDisplay: Bool = false

    // Injectable delay hooks for unit testing (production defaults: 1s / 2s retry backoff, 1.5s + 6.5s = 8s live stall).
    var transientRetryBackoffNs: (Int) -> UInt64 = { attempt in
        attempt == 1 ? 1_000_000_000 : 2_000_000_000
    }
    var liveStallInitialDelayNs: UInt64 = 1_500_000_000
    var liveStallReconnectDelayNs: UInt64 = 6_500_000_000
    private var stageCallbacksOwnerID: UUID?
    private var activeSurfaceOwnerID: UUID?
    private var subtitleAutoSelectAttemptedSessionId: String?
    private var lastAudioSessionMode: AVAudioSession.Mode?
    private var hasActivatedAudioSession: Bool = false
    private let audioSessionTokenBox = AudioSessionTokenBox()
    private let activeCoreSessionIdBox = CoreSessionIdBox()
    private let warmSessionIdBox = CoreSessionIdBox()
    private var warmTask: Task<Void, Never>?
    private var warmRequest: PlayRequest?
    private var warmSession: PlaySession?
    private var warmPlayer: AVPlayer?
    // 只在同一部短剧连续播放时保留已确认的追剧操作，避免预热快照覆盖它。
    private var hongguoCollectionOverride: Bool?
    @Published private var externalPlayerInstalledCache: [ExternalPlayerApp: Bool] = [:]
    private var isRestoringFromPiP: Bool = false

    // Synchronized secondary audio player for split video+audio streams (`PlaySession.audioUrl`).
    private var audioPlayer: AVPlayer?
    private var mutedPrimaryForSplitAudio: Bool = false
    private var audioPendingSeekSec: Double?
    private var isAudioSeeking: Bool = false
    private var audioSeekRequestID: UInt64 = 0
    private var lastAudioDriftSeekClock: Double = 0

    /// Internal accessor for unit tests verifying split-audio loudness volume application.
    internal var splitAudioPlayer: AVPlayer? { audioPlayer }

    // Background task keeping `127.0.0.1` alive during Infuse/VLC external player handoff.
    private var externalHandoffBgTask: UIBackgroundTaskIdentifier = .invalid
    private var externalHandoffClearTask: Task<Void, Never>?

    private var activePlayTask: Task<PlaySession, Error>?
    private var retryTask: Task<Void, Never>?
    private var stallRecoveryTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var commentsTask: Task<Void, Never>?
    private var toastClearTask: Task<Void, Never>?
    private var cachedArtwork: MPMediaItemArtwork?

    private var pipController: AVPictureInPictureController?
    private var pipDelegateBridge: PiPDelegateBridge?
    private var retiringPiPController: AVPictureInPictureController?
    private var retiringPiPDelegateBridge: PiPDelegateBridge?
    private var pipPossibleObservation: NSKeyValueObservation?
    private let observerBag = ObserverBag()

    public init(
        client: any CoreClientProtocol,
        imageLoader: (any CoverImageLoaderProtocol)? = nil
    ) {
        self.client = client
        self.imageLoader = imageLoader
        player.automaticallyWaitsToMinimizeStalling = true
        player.allowsExternalPlayback = true
        player.preventsDisplaySleepDuringVideoPlayback = true

        refreshExternalPlayerInstallCache()
        setupPlayerObservers()
        setupAudioSessionNotifications()
        setupForegroundNotifications()
        setupRemoteCommandCenter()
    }

    deinit {
        observerBag.teardown()
        warmTask?.cancel()
        subtitleTask?.cancel()
        if let id = warmSessionIdBox.take() {
            let coreClient = client
            Task { try? await coreClient.closePlay(sessionId: id) }
        }
        if let id = activeCoreSessionIdBox.take() {
            let coreClient = client
            Task.detached {
                try? await coreClient.closePlay(sessionId: id)
            }
        }
    }

    private func setMiniBarSession(isAudioActive: Bool, card: MediaCard?, request: PlayRequest?) {
        if miniBarState.isAudioBackgroundActive != isAudioActive {
            miniBarState.isAudioBackgroundActive = isAudioActive
        }
        if miniBarState.miniPlayerCard != card {
            miniBarState.miniPlayerCard = card
        }
        if miniBarState.miniPlayerRequest != request {
            miniBarState.miniPlayerRequest = request
        }
        syncMiniBarMetadata()
    }

    private func syncMiniBarMetadata() {
        let nextHasQueue = backgroundEpisodeQueue.count > 1
        if miniBarState.hasEpisodeQueue != nextHasQueue {
            miniBarState.hasEpisodeQueue = nextHasQueue
        }
        let nextShowsPause = showsPauseControl
        if miniBarState.showsPauseControl != nextShowsPause {
            miniBarState.showsPauseControl = nextShowsPause
        }

        guard miniBarState.isAudioBackgroundActive, let card = miniBarState.miniPlayerCard else {
            if !miniBarState.title.isEmpty { miniBarState.title = "" }
            if !miniBarState.subtitle.isEmpty { miniBarState.subtitle = "" }
            return
        }

        let nextTitle: String
        if let sTitle = session?.title, !sTitle.isEmpty {
            nextTitle = sTitle
        } else {
            nextTitle = card.title
        }
        if miniBarState.title != nextTitle {
            miniBarState.title = nextTitle
        }

        let nextSubtitle: String
        if session?.isLive == true && !nextShowsPause {
            nextSubtitle = "实时广播 · 已暂停"
        } else if let sub = session?.subtitle, !sub.isEmpty {
            nextSubtitle = sub
        } else if !card.author.isEmpty {
            nextSubtitle = card.author
        } else {
            nextSubtitle = nextShowsPause ? "后台播放中" : "已暂停"
        }
        if miniBarState.subtitle != nextSubtitle {
            miniBarState.subtitle = nextSubtitle
        }
    }

    private func resetFailoverState() {
        transientRetryCount = 0
        attemptedLiveRouteIds.removeAll()
        liveFailoverRoutes = []
    }

    private func uniqueLiveRouteCount(in routes: [RouteRef]) -> Int {
        Set(routes.map(\.id).filter { !$0.isEmpty }).count
    }

    private func liveRetryCap(for routes: [RouteRef]) -> Int {
        let uniqueCount = uniqueLiveRouteCount(in: routes)
        guard uniqueCount > 1 else {
            return Self.maxTransientRetries
        }
        return max(Self.maxTransientRetries, min(uniqueCount, 4))
    }

    private func advanceLiveFailoverRequest(
        from request: PlayRequest,
        routes: [RouteRef],
        toastPrefix: String
    ) -> PlayRequest? {
        guard !routes.isEmpty else { return nil }
        if !request.routeId.isEmpty {
            attemptedLiveRouteIds.insert(request.routeId)
        }
        let cap = liveRetryCap(for: routes)
        guard transientRetryCount < cap,
              let nextRoute = Self.nextFallbackLiveRoute(in: routes, excluding: attemptedLiveRouteIds)
        else {
            return nil
        }
        transientRetryCount += 1
        attemptedLiveRouteIds.insert(nextRoute.id)
        var nextReq = request
        nextReq.routeId = nextRoute.id
        emitToast("\(toastPrefix) \(nextRoute.name)")
        return nextReq
    }

    private func cancelPlaybackTasks() {
        autoAdvance.cancel()
        activePlayTask?.cancel()
        activePlayTask = nil
        retryTask?.cancel()
        retryTask = nil
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        subtitleTask?.cancel()
        subtitleTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        commentsTask?.cancel()
        commentsTask = nil
        commentsRequestID &+= 1
    }

    /// Pure scalar loudness gain resolver matching Go `internal/media/loudness.go` `ScalarLeveler`
    /// (-14 LUFS ceiling model, safe for AVPlayer HLS + progressive + split audio without distortion).
    nonisolated public static func effectiveAudioVolume(session: PlaySession?, loudnessNorm: Bool) -> Float {
        guard let session,
              !session.isLive,
              loudnessNorm,
              session.volumeGain.isFinite,
              session.volumeGain > 0,
              session.volumeGain < 1.0
        else {
            return 1.0
        }
        return min(max(Float(session.volumeGain), 0.08), 1.0)
    }

    /// Resolves the target ID sent to `/api/v1/interact`: collection sessions target the active episode video ID
    /// while history/detail stay keyed on the collection series ID.
    nonisolated public static func interactionTargetId(for session: PlaySession) -> String {
        session.isCollectionSession ? session.commentTargetId : session.id
    }

    /// Resolves the author ID sent to `/api/v1/interact` and emitted to `onDidInteract`:
    /// prefers `session.authorId` first so multi-creator collections / subscribed folders target
    /// the active episode's creator instead of the folder owner, falling back to `currentCard?.authorId`
    /// only for non-collection sessions whose card matches the active session.
    nonisolated public static func interactionAuthorId(
        for session: PlaySession,
        currentCard: MediaCard?
    ) -> String {
        let fromSession = session.authorId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fromSession.isEmpty {
            return fromSession
        }
        guard !session.isCollectionSession,
              let card = currentCard,
              card.source == session.source,
              card.id == session.id
        else {
            return ""
        }
        return card.authorId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the next episode's `index` in `session.episodes` after `session.currentEpisodeIndex`, if any.
    nonisolated public static func nextEpisodeIndex(in session: PlaySession) -> Int? {
        guard !session.episodes.isEmpty,
              let pos = session.episodes.firstIndex(where: { $0.index == session.currentEpisodeIndex }),
              pos + 1 < session.episodes.count
        else {
            return nil
        }
        return session.episodes[pos + 1].index
    }

    /// Returns whether end-of-playback should auto-advance to the next episode.
    /// Collection sessions (`routes` has active `"collection"`) advance automatically even when `autoNext` is off.
    nonisolated public static func shouldAutoAdvanceEpisodeAfterEnd(
        session: PlaySession?,
        autoNext: Bool
    ) -> Bool {
        guard let session, !session.isLive else { return false }
        guard nextEpisodeIndex(in: session) != nil else { return false }
        return autoNext || session.isCollectionSession
    }

    private func resolvedDefaultSpeed(for settings: CoreSettings) -> Float {
        Float(DuoPlaybackLimits.normalizeDefaultSpeed(settings.defaultSpeed))
    }

    private var isLiveSession: Bool {
        session?.isLive ?? currentCard?.isLive ?? false
    }

    private func syncPlaybackRate(isLive liveOverride: Bool? = nil) {
        let live = liveOverride ?? isLiveSession
        let target: Float
        if live {
            target = 1.0
            if isBoosted2x {
                isBoosted2x = false
            }
        } else if let manual = manualSpeedOverride {
            let clamped = min(max(manual, 0.5), 3.0)
            if abs(clamped - manual) > 0.001 {
                manualSpeedOverride = clamped
            }
            target = clamped
        } else {
            target = resolvedDefaultSpeed(for: currentSettings)
        }
        if abs(playbackRate - target) > 0.001 {
            playbackRate = target
        }
        let rate = effectiveRate
        if abs(player.defaultRate - rate) > 0.001 {
            player.defaultRate = rate
        }
        if let audioPlayer, abs(audioPlayer.defaultRate - rate) > 0.001 {
            audioPlayer.defaultRate = rate
        }
    }

    private func applyAudioVolume() {
        let volume = Self.effectiveAudioVolume(session: session, loudnessNorm: currentSettings.loudnessNorm)
        if let secondary = audioPlayer {
            if !player.isMuted {
                player.isMuted = true
                mutedPrimaryForSplitAudio = true
            }
            if abs(secondary.volume - volume) > 0.0001 {
                secondary.volume = volume
            }
        } else {
            if mutedPrimaryForSplitAudio {
                player.isMuted = false
                mutedPrimaryForSplitAudio = false
            }
            if abs(player.volume - volume) > 0.0001 {
                player.volume = volume
            }
        }
    }

    private func applyEffectiveRate(startPlaying: Bool) {
        guard !isBackgroundSuspended else { return }
        let rate = effectiveRate
        if abs(player.defaultRate - rate) > 0.001 {
            player.defaultRate = rate
        }
        if let audioPlayer, abs(audioPlayer.defaultRate - rate) > 0.001 {
            audioPlayer.defaultRate = rate
        }
        if startPlaying {
            player.play()
            if abs(player.rate - rate) > 0.001 {
                player.rate = rate
            }
            isPlaying = (player.timeControlStatus == .playing)
            isBuffering = (player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        } else {
            if player.timeControlStatus != .paused && abs(player.rate - rate) > 0.001 {
                player.rate = rate
            }
            if let audioPlayer,
               audioPlayer.timeControlStatus != .paused,
               abs(audioPlayer.rate - rate) > 0.001
            {
                audioPlayer.rate = rate
            }
        }
    }

    // MARK: - Stage Ownership, Surface Readiness & Session Matching

    /// Registers stage-owned playback callbacks bound to `ownerID` so a fading-out stage's `.onDisappear`
    /// can never clobber an incoming stage's callbacks during `.transition(.opacity)` swaps.
    public func registerStageCallbacks(
        ownerID: UUID,
        onPlaybackEnded: (() -> Void)? = nil,
        canAutoAdvanceNext: (() -> Bool)? = nil,
        canAutoAdvancePrevious: (() -> Bool)? = nil,
        onRemoteNextTrack: (() -> Void)? = nil,
        onRemotePreviousTrack: (() -> Void)? = nil
    ) {
        stageCallbacksOwnerID = ownerID
        self.onPlaybackEnded = onPlaybackEnded
        self.canAutoAdvanceNext = canAutoAdvanceNext
        self.canAutoAdvancePrevious = canAutoAdvancePrevious
        self.onRemoteNextTrack = onRemoteNextTrack
        self.onRemotePreviousTrack = onRemotePreviousTrack
        refreshRemoteCommandStates()
    }

    /// Clears stage-owned callbacks ONLY if `ownerID` is still the active stage owner.
    @discardableResult
    public func clearStageCallbacks(ownerID: UUID) -> Bool {
        guard stageCallbacksOwnerID == ownerID else { return false }
        stageCallbacksOwnerID = nil
        onPlaybackEnded = nil
        canAutoAdvanceNext = nil
        canAutoAdvancePrevious = nil
        onRemoteNextTrack = nil
        onRemotePreviousTrack = nil
        refreshRemoteCommandStates()
        return true
    }

    /// Claims `AVPlayerSurface` readiness ownership for a newly mounted `AVPlayerSurface` instance.
    public func attachSurface(ownerID: UUID) {
        activeSurfaceOwnerID = ownerID
        isSurfaceReadyForDisplay = false
    }

    /// Releases `AVPlayerSurface` readiness ownership ONLY if `ownerID` still owns the active surface.
    public func detachSurface(ownerID: UUID) {
        guard activeSurfaceOwnerID == ownerID else { return }
        activeSurfaceOwnerID = nil
        isSurfaceReadyForDisplay = false
    }

    /// Called by `AVPlayerSurface` when `AVPlayerLayer.isReadyForDisplay` changes for an owned surface.
    public func setSurfaceReadyForDisplay(_ ready: Bool, ownerID: UUID) {
        if activeSurfaceOwnerID == nil {
            activeSurfaceOwnerID = ownerID
        }
        guard activeSurfaceOwnerID == ownerID else { return }
        isSurfaceReadyForDisplay = ready
        if ready && session != nil && player.currentItem != nil && !isLoading {
            hasRenderedFirstFrame = true
        }
    }

    /// Called by `AVPlayerSurface` when `AVPlayerLayer.isReadyForDisplay` changes (legacy unowned overload).
    public func setSurfaceReadyForDisplay(_ ready: Bool) {
        isSurfaceReadyForDisplay = ready
        if ready && session != nil && player.currentItem != nil && !isLoading {
            hasRenderedFirstFrame = true
        }
    }

    /// Returns true when the controller is already playing the exact same active session without error,
    /// allowing stage remounts (PiP restore, audio mini-bar reopen) to reattach seamlessly without restarting.
    public func isSameActiveSession(
        card: MediaCard,
        request: PlayRequest,
        requireAudioBackground: Bool = false
    ) -> Bool {
        if requireAudioBackground && !isAudioBackgroundActive {
            return false
        }
        let qualityMatches = requireAudioBackground
            ? (request.quality.isEmpty || lastRequest?.quality == request.quality)
            : (lastRequest?.quality == request.quality)
        return session != nil
            && player.currentItem != nil
            && errorMessage == nil
            && currentCard?.source == card.source
            && currentCard?.id == card.id
            && lastRequest?.routeId == request.routeId
            && lastRequest?.episodeIndex == request.episodeIndex
            && lastRequest?.episodeId == request.episodeId
            && qualityMatches
    }

    // MARK: - Playback Lifecycle

    /// Resolves a `PlaySession` from Go core and begins playback on the persistent `AVPlayer`.
    // 预热只占用一个额外的点播会话。播放前不注册音频、进度、画中画或远程控制。
    func prepareNext(_ request: PlayRequest?) {
        guard let request, let current = session, !current.isLive, !current.isCollectionSession,
              request != lastRequest, request.source == current.source,
              [.douyin, .tiktok, .hongguo].contains(request.source),
              !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            discardPrepared()
            return
        }
        guard request != warmRequest else { return }
        discardPrepared()
        warmRequest = request
        let generation = playGeneration
        warmTask = Task { [weak self, client] in
            do {
                // 连划期间不为掠过的卡片发起请求。
                try await Task.sleep(for: .milliseconds(320))
                try Task.checkCancellation()
                let next = try await client.play(request: request)
                guard let self, !Task.isCancelled, generation == self.playGeneration,
                      self.warmRequest == request, !next.isLive,
                      !next.streamUrl.isEmpty, let url = URL(string: next.streamUrl),
                      !self.requiresExternalPlayer(session: next, url: url) else {
                    Task { try? await client.closePlay(sessionId: next.sessionId) }
                    return
                }
                let asset = AVURLAsset(url: url, options: self.buildAssetOptions(for: url, headers: next.headers))
                let item = AVPlayerItem(asset: asset)
                item.preferredForwardBufferDuration = 1.5
                let standby = AVPlayer()
                standby.isMuted = true
                standby.allowsExternalPlayback = false
                standby.preventsDisplaySleepDuringVideoPlayback = false
                standby.replaceCurrentItem(with: item)
                self.warmSessionIdBox.set(next.sessionId)
                self.warmSession = next
                self.warmPlayer = standby
            } catch {
                if !Task.isCancelled, self?.warmRequest == request { self?.discardPrepared() }
            }
        }
    }

    func discardPrepared() {
        warmTask?.cancel()
        warmTask = nil
        warmPlayer?.replaceCurrentItem(with: nil)
        warmPlayer = nil
        warmRequest = nil
        warmSession = nil
        closeCoreSession(warmSessionIdBox.take())
    }

    private func takePrepared(_ request: PlayRequest) -> PlaySession? {
        defer { discardPrepared() }
        guard request == warmRequest, let resolved = warmSession, let standby = warmPlayer,
              let item = standby.currentItem, item.status != .failed else { return nil }
        _ = warmSessionIdBox.take()
        warmPlayer = nil
        item.preferredForwardBufferDuration = 0
        standby.allowsExternalPlayback = true
        standby.isMuted = false
        observerBag.clearPlayerObservers()
        player = standby
        setupPlayerObservers()
        return resolved
    }

    public func play(
        card: MediaCard,
        request: PlayRequest,
        settings: CoreSettings,
        startAtSec: Double? = nil,
        autoPlay: Bool = true
    ) async {
        await startPlayInternal(
            card: card,
            request: request,
            settings: settings,
            startAtSec: startAtSec,
            autoPlay: autoPlay,
            resetRetryCount: true
        )
    }

    private func startPlayInternal(
        card: MediaCard,
        request: PlayRequest,
        settings: CoreSettings,
        startAtSec: Double?,
        autoPlay: Bool,
        resetRetryCount: Bool
    ) async {
        guard !Task.isCancelled else { return }
        // Persist progress & release server-side PlayScope of the outgoing stream before clearing state (#468).
        if session != nil && !endedFired {
            reportProgress(finished: false, flush: true)
        }
        closeCoreSession(activeCoreSessionIdBox.take())

        playGeneration &+= 1
        let generation = playGeneration
        if resetRetryCount {
            resetFailoverState()
        }

        // Cancel in-flight tasks from previous playback immediately.
        cancelPlaybackTasks()
        needsReloadOnResume = false

        // Immediately clear stale state & detach previous AVPlayerItem + secondary audio BEFORE awaiting network I/O
        // so old video/audio/subtitles/comments never bleed into the incoming item.
        let isSwitchingItem = currentCard?.source != card.source || currentCard?.id != card.id
        if isSwitchingItem || card.isLive {
            manualSpeedOverride = nil
        }
        let targetIsAudio = card.isRadioCard
            || request.source.isAudioMode(modeInfos: modeInfos)
            || (request.id.hasPrefix("remote:") && card.isAudioFile)
        if !targetIsAudio {
            setMiniBarSession(isAudioActive: false, card: nil, request: nil)
            backgroundEpisodeQueue = []
        } else if isSwitchingItem {
            backgroundEpisodeQueue = []
        }
        player.pause()
        teardownAudioPlayer()
        clearCurrentItemObservers()
        observerBag.clearPeriodicObserver(on: player)
        player.replaceCurrentItem(with: nil)

        session = nil
        resetDiscussion()
        if request.source != .hongguo || lastRequest?.source != .hongguo || lastRequest?.id != request.id {
            hongguoCollectionOverride = nil
        }
        currentCard = card
        lastRequest = request
        currentSettings = settings
        lastAppliedSettings = settings
        currentTimeSec = 0
        durationSec = 0
        videoNaturalSize = .zero
        hasRenderedFirstFrame = false
        playbackHealthySinceClock = nil
        subtitleCues = []
        selectedSubtitleTrack = nil
        subtitleErrorMessage = nil
        subtitleAutoSelectAttemptedSessionId = nil
        replyThreads = [:]
        comments = []
        commentsCursor = ""
        commentsHasMore = true
        isLoadingComments = false
        cachedArtwork = nil
        pendingSeekSec = nil
        shouldAutoPlayWhenReady = autoPlay
        wasPlayingBeforeInterruption = false
        isPlaying = false
        isLoading = true
        isBuffering = true
        errorMessage = nil
        errorAction = .none
        needsExternalPlayer = false
        endedFired = false
        isBoosted2x = false
        syncPlaybackRate(isLive: card.isLive)
        applyAudioVolume()

        danmakuEngine.clear()
        danmakuEngine.apply(settings: settings)

        let prepared = takePrepared(request)
        let fetchTask = Task { [client] in
            if let prepared { return prepared }
            return try await client.play(request: request)
        }
        activePlayTask = fetchTask
        defer {
            if playGeneration == generation {
                activePlayTask = nil
            }
        }

        do {
            let resolved = try await withTaskCancellationHandler {
                try await fetchTask.value
            } onCancel: {
                fetchTask.cancel()
            }
            guard !Task.isCancelled, generation == playGeneration else {
                closeCoreSession(resolved.sessionId)
                if generation == playGeneration && session == nil {
                    // 预热命中时已接管播放项，取消后不能继续持有它的缓冲。
                    if prepared != nil { player.replaceCurrentItem(with: nil) }
                    isLoading = false
                    isBuffering = false
                    isPlaying = false
                    shouldAutoPlayWhenReady = false
                    setMiniBarSession(isAudioActive: false, card: nil, request: nil)
                    backgroundEpisodeQueue = []
                    clearNowPlayingAndDeactivateAudioSession()
                }
                return
            }

            if let nextFallbackReq = applyResolvedSession(
                resolved,
                card: card,
                request: request,
                settings: currentSettings,
                startAtSec: startAtSec,
                generation: generation,
                isFailoverAttempt: !resetRetryCount,
                preparedItem: prepared == nil ? nil : player.currentItem
            ) {
                guard !Task.isCancelled, generation == playGeneration else { return }
                await startPlayInternal(
                    card: card,
                    request: nextFallbackReq,
                    settings: currentSettings,
                    startAtSec: nil,
                    autoPlay: shouldAutoPlayWhenReady,
                    resetRetryCount: false
                )
            }
        } catch {
            guard generation == playGeneration else { return }
            let isCancellation = Task.isCancelled || (error is CancellationError)
            if !isCancellation,
               !resetRetryCount,
               let nextFallbackReq = advanceLiveFailoverRequest(
                   from: request,
                   routes: liveFailoverRoutes,
                   toastPrefix: "线路中断，正在切换至"
               )
            {
                await startPlayInternal(
                    card: card,
                    request: nextFallbackReq,
                    settings: currentSettings,
                    startAtSec: nil,
                    autoPlay: shouldAutoPlayWhenReady,
                    resetRetryCount: false
                )
                return
            }
            isLoading = false
            isBuffering = false
            isPlaying = false
            shouldAutoPlayWhenReady = false
            if !isCancellation, !resetRetryCount, !liveFailoverRoutes.isEmpty {
                // Live failover exhausted with `session == nil`: clear dead fallback route so manual Retry
                // lets Go auto-fallback from line 0 instead of staying pinned to a dead fallback line.
                lastRequest?.routeId = ""
                liveFailoverRoutes = []
            }
            if session == nil {
                setMiniBarSession(isAudioActive: false, card: nil, request: nil)
                backgroundEpisodeQueue = []
            }
            if !isCancellation {
                if let apiError = error as? CoreAPIError {
                    errorMessage = apiError.errorDescription ?? "加载播放地址失败"
                    errorAction = apiError.detail.action
                } else {
                    errorMessage = error.localizedDescription
                    errorAction = .retry
                }
            }
            clearNowPlayingAndDeactivateAudioSession()
        }
    }

    /// Pauses active AVPlayer/audioPlayer right before Go core loopback suspension without clearing `shouldAutoPlayWhenReady`.
    /// Returns any in-flight progress flush task so callers can await it before tearing down loopback listeners.
    @discardableResult
    public func pauseForBackgroundSuspend() -> Task<Void, Never>? {
        isBackgroundSuspended = true
        discardPrepared()
        let flushTask: Task<Void, Never>?
        if session != nil && !endedFired {
            flushTask = reportProgress(finished: false, flush: true)
        } else {
            flushTask = nil
        }
        if retryTask != nil {
            needsReloadOnResume = true
        }
        retryTask?.cancel()
        retryTask = nil
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        playbackHealthySinceClock = nil
        if player.timeControlStatus != .paused {
            player.pause()
        }
        audioPlayer?.pause()
        isPlaying = false
        isBuffering = false
        danmakuEngine.stopLive()
        return flushTask
    }

    /// Recovers active playback after the app returns from background suspension.
    /// Always reloads live streams, invalidated sessions, port changes, or failed items while preserving play/pause intent.
    public func handleCoreResumed(
        portsChanged: Bool,
        sessionsInvalidated: Bool = false,
        settings: CoreSettings? = nil
    ) async {
        isBackgroundSuspended = false
        clearExternalPlayerHandoff()
        let effectiveSettings = settings ?? currentSettings
        applySettings(effectiveSettings)

        // 跳过片尾时旧集已经暂停。先消费待切目标，避免端口变化时重载旧集。
        if let index = takeAutomaticEpisode() {
            await selectEpisode(index)
            return
        }

        if activePlayTask != nil {
            if (portsChanged || sessionsInvalidated), let card = currentCard, let req = lastRequest {
                await play(
                    card: card,
                    request: req,
                    settings: effectiveSettings,
                    startAtSec: nil,
                    autoPlay: shouldAutoPlayWhenReady
                )
            }
            return
        }

        guard let currentSession = session,
              let card = currentCard,
              let req = lastRequest
        else {
            return
        }

        let shouldAutoPlay = isPlaying || shouldAutoPlayWhenReady
        let itemFailed = needsReloadOnResume
            || player.currentItem == nil
            || player.currentItem?.status == .failed
            || player.currentItem?.error != nil
        if portsChanged || sessionsInvalidated || currentSession.isLive || itemFailed || errorMessage != nil {
            let savedPos = currentSession.isLive ? nil : max(0, currentTimeSec)
            await play(
                card: card,
                request: req,
                settings: effectiveSettings,
                startAtSec: savedPos,
                autoPlay: shouldAutoPlay
            )
        } else {
            if shouldAutoPlay && player.timeControlStatus == .paused {
                configureAudioSession(isAudioMode: isAudioBackgroundActive)
                applyEffectiveRate(startPlaying: true)
                syncAudioPlayerPlayState()
                updateNowPlayingInfo()
            }
            if currentSession.danmaku.supported,
               currentSession.danmaku.mode.lowercased() == "live",
               effectiveSettings.danmaku
            {
                danmakuEngine.startLive(wsEndpoint: currentSession.danmaku.wsEndpoint, client: client)
            }
        }
    }

    /// Stops playback, reports final progress, closes server-side PlayScope, clears overlays, resets speed & mini-player, and clears Now Playing.
    public func stop() {
        isBackgroundSuspended = false
        discardPrepared()
        if session != nil && !endedFired {
            reportProgress(finished: false, flush: true)
        }
        closeCoreSession(activeCoreSessionIdBox.take())
        playGeneration &+= 1
        cancelPlaybackTasks()
        clearExternalPlayerHandoff()

        clearCurrentItemObservers()
        observerBag.clearPeriodicObserver(on: player)
        teardownAudioPlayer()

        player.pause()
        player.replaceCurrentItem(with: nil)
        manualSpeedOverride = nil
        isBoosted2x = false
        danmakuEngine.clear()

        session = nil
        resetDiscussion()
        currentCard = nil
        lastRequest = nil
        hongguoCollectionOverride = nil
        syncPlaybackRate(isLive: false)
        applyAudioVolume()
        setMiniBarSession(isAudioActive: false, card: nil, request: nil)
        backgroundEpisodeQueue = []
        cachedArtwork = nil
        pendingSeekSec = nil
        shouldAutoPlayWhenReady = true
        wasPlayingBeforeInterruption = false
        playbackHealthySinceClock = nil
        needsReloadOnResume = false
        resetFailoverState()
        isLoading = false
        isPlaying = false
        isBuffering = false
        currentTimeSec = 0
        durationSec = 0
        videoNaturalSize = .zero
        hasRenderedFirstFrame = false
        errorMessage = nil
        errorAction = .none
        needsExternalPlayer = false
        subtitleCues = []
        selectedSubtitleTrack = nil
        subtitleErrorMessage = nil
        subtitleAutoSelectAttemptedSessionId = nil
        replyThreads = [:]
        comments = []
        commentsCursor = ""
        commentsHasMore = false
        isLoadingComments = false
        sleepTimerRemainingSec = nil
        sleepAfterCurrentTrack = false
        endedFired = false

        // Clean up any retiring PiP controller and any orphaned off-stage PiP layer left alive after `dismantleUIView`.
        cleanupRetiringPiPController()
        if let pip = pipController,
           !isPiPActive,
           (activeSurfaceOwnerID == nil || pip.playerLayer.superlayer == nil)
        {
            cleanupDetachedPiPController(pip)
        }

        clearNowPlayingAndDeactivateAudioSession()
    }

    // MARK: - Transport & Controls

    // 朗读与离线播放共用已有的串行音频队列，避免在主线程等待系统切换音频路由。
    static func activateAuxiliaryAudio(mode: AVAudioSession.Mode) {
        audioSessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: mode)
            try? session.setActive(true)
        }
    }

    func yieldToOtherPlayback() {
        autoAdvance.cancel()
        wasPlayingBeforeInterruption = false
        audioSessionTokenBox.advance()
        lastAudioSessionMode = nil
        hasActivatedAudioSession = false
        if isLoading && session == nil { stop(); return }
        guard isPlaying || player.timeControlStatus != .paused || shouldAutoPlayWhenReady else { return }
        shouldAutoPlayWhenReady = false
        stallRecoveryTask?.cancel()
        retryTask?.cancel()
        retryTask = nil
        player.pause()
        audioPlayer?.pause()
        isPlaying = false
        isBuffering = false
        if !endedFired { reportProgress(finished: false, flush: true) }
    }

    public func togglePlayPause() {
        // 解析期间没有可暂停的播放项，仍须保留最后一次操作。
        wasPlayingBeforeInterruption = false
        if isLoading && session == nil {
            shouldAutoPlayWhenReady.toggle()
            isBuffering = shouldAutoPlayWhenReady
            updateNowPlayingInfo()
            return
        }
        let wantsToPause = autoAdvance.isPending || isPlaying
            || player.timeControlStatus == .playing
            || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            || ((pendingSeekSec != nil || isBuffering || retryTask != nil) && shouldAutoPlayWhenReady)

        if wantsToPause {
            shouldAutoPlayWhenReady = false
            if retryTask != nil {
                needsReloadOnResume = true
            }
            retryTask?.cancel()
            retryTask = nil
            stallRecoveryTask?.cancel()
            stallRecoveryTask = nil
            playbackHealthySinceClock = nil
            player.pause()
            audioPlayer?.pause()
            isPlaying = false
            isBuffering = false
            if !endedFired {
                reportProgress(finished: false, flush: true)
            }
            updateNowPlayingInfo()
        } else {
            if let currentSession = session,
               let card = currentCard,
               let req = lastRequest,
               needsReloadOnResume
                || player.currentItem == nil
                || player.currentItem?.status == .failed
                || player.currentItem?.error != nil
                || (currentSession.isLive && endedFired)
            {
                let settings = currentSettings
                let savedPos: Double? = currentSession.isLive ? nil : max(0, currentTimeSec)
                shouldAutoPlayWhenReady = true
                isBuffering = true
                let generation = playGeneration
                Task { [weak self] in
                    guard let self, self.playGeneration == generation, self.shouldAutoPlayWhenReady else { return }
                    await self.play(
                        card: card,
                        request: req,
                        settings: settings,
                        startAtSec: savedPos,
                        autoPlay: true
                    )
                }
                return
            }
            guard let item = player.currentItem else { return }
            configureAudioSession(isAudioMode: isAudioBackgroundActive)
            shouldAutoPlayWhenReady = true
            if item.status != .readyToPlay && pendingSeekSec != nil {
                // Seek will apply automatically on `.readyToPlay` and resume playback.
                isBuffering = true
                updateNowPlayingInfo()
                return
            }
            if let currentSession = session,
               !currentSession.isLive,
               (endedFired || (durationSec > 0 && currentTimeSec >= durationSec - 0.5))
            {
                replayFromStart()
                return
            }
            endedFired = false
            // Do not falsely claim playback is advancing before AVPlayer reaches `.playing`.
            applyEffectiveRate(startPlaying: true)
            syncAudioPlayerPlayState()
            updateNowPlayingInfo()
        }
    }

    /// Explicitly restarts the current VOD stream from 0:00 and begins playback without racing `isPlaying`.
    public func replayFromStart() {
        guard let currentSession = session, !currentSession.isLive else { return }
        autoAdvance.cancel()
        configureAudioSession(isAudioMode: isAudioBackgroundActive)
        endedFired = false
        shouldAutoPlayWhenReady = true
        seekRequestID &+= 1
        let reqID = seekRequestID
        let generation = playGeneration
        pendingSeekSec = 0
        currentTimeSec = 0
        danmakuEngine.handleSeek(to: 0)
        danmakuEngine.ensureSegmentsLoaded(around: 0)

        let target = CMTime.zero
        audioPlayer?.pause()
        seekSecondaryAudio(to: 0, generation: generation, resumeAfter: false)

        let sessionId = currentSession.sessionId
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playGeneration == generation,
                      self.session?.sessionId == sessionId,
                      self.seekRequestID == reqID
                else {
                    return
                }
                self.pendingSeekSec = nil
                if !finished {
                    let actual = self.player.currentTime().seconds
                    if actual.isFinite && actual >= 0 {
                        self.currentTimeSec = actual
                    }
                }
                guard self.shouldAutoPlayWhenReady else { return }
                self.applyEffectiveRate(startPlaying: true)
                self.syncAudioPlayerPlayState()
                self.updateNowPlayingInfo()
            }
        }
    }

    public func seek(to seconds: Double) {
        guard session?.isLive != true, seconds.isFinite else { return }
        autoAdvance.cancel()
        let upper = durationSec > 0 ? durationSec : max(0, seconds)
        let clamped = min(max(0, seconds), upper)
        endedFired = false
        currentTimeSec = clamped

        if player.currentItem?.status != .readyToPlay {
            pendingSeekSec = clamped
            audioPendingSeekSec = clamped
            danmakuEngine.handleSeek(to: clamped)
            updateNowPlayingInfo()
            return
        }

        seekRequestID &+= 1
        let reqID = seekRequestID
        let generation = playGeneration
        pendingSeekSec = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        seekSecondaryAudio(to: clamped, generation: generation, resumeAfter: true)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playGeneration == generation,
                      self.seekRequestID == reqID
                else {
                    return
                }
                self.pendingSeekSec = nil
                if !finished {
                    let actual = self.player.currentTime().seconds
                    if actual.isFinite && actual >= 0 {
                        self.currentTimeSec = actual
                    }
                }
                self.syncAudioPlayerPlayState()
                self.updateNowPlayingInfo()
            }
        }
        danmakuEngine.handleSeek(to: clamped)
        danmakuEngine.ensureSegmentsLoaded(around: clamped)
        updateNowPlayingInfo()
    }

    public func seekBy(_ deltaSeconds: Double) {
        seek(to: currentTimeSec + deltaSeconds)
    }

    public func setRate(_ rate: Float) {
        guard !isLiveSession, rate.isFinite else { return }
        let clamped = min(max(rate, 0.5), 3.0)
        manualSpeedOverride = clamped
        playbackRate = clamped
        applyEffectiveRate(startPlaying: false)
        updateNowPlayingInfo()
    }

    public func setBoost2x(_ active: Bool) {
        if active && isLiveSession {
            return
        }
        guard isBoosted2x != active else { return }
        isBoosted2x = active
        applyEffectiveRate(startPlaying: false)
        updateNowPlayingInfo()
    }

    public func selectQuality(_ qualityId: String) async {
        guard var req = lastRequest, let card = currentCard else { return }
        req.quality = qualityId
        let resumePos = isLiveSession ? nil : currentTimeSec
        await play(card: card, request: req, settings: currentSettings, startAtSec: resumePos,
                   autoPlay: shouldAutoPlayWhenReady || isPlaying || errorMessage != nil)
    }

    public func selectRoute(_ routeId: String) async {
        guard var req = lastRequest, let card = currentCard else { return }
        req.routeId = routeId
        // Clear episodeId/quality when switching routes so Bili 选集->合集
        // or plugin route tokens never leak across mismatched routes.
        // For Douyin opt-in mix binge (`mix:...`), resume smoothly from the current video position.
        req.episodeId = ""
        req.quality = ""
        let startSec: Double?
        if isLiveSession {
            startSec = nil
        } else if routeId.hasPrefix("mix:") && currentTimeSec > 0 {
            startSec = currentTimeSec
        } else {
            startSec = 0
        }
        await play(card: card, request: req, settings: currentSettings, startAtSec: startSec)
    }

    func episodeRequest(_ index: Int) -> PlayRequest? {
        guard var req = lastRequest, let card = currentCard else { return nil }
        let episodes = (session?.episodes.isEmpty == false ? session?.episodes : nil) ?? backgroundEpisodeQueue
        let matched = episodes.first(where: { $0.index == index })
            ?? (episodes.indices.contains(index) ? episodes[index] : nil)
        req.episodeIndex = matched?.index ?? index
        req.episodeId = matched?.id ?? ""
        if let epExtra = matched?.extra, !epExtra.isEmpty {
            var merged = card.extra
            for (key, value) in epExtra {
                merged[key] = value
            }
            req.extra = merged
        } else {
            req.extra = card.extra
        }
        return req
    }

    public func selectEpisode(_ index: Int) async {
        guard let req = episodeRequest(index), let card = currentCard else { return }
        // 红果内核按分集返回可续播秒数，已看完的集数会自行归零。
        await play(card: card, request: req, settings: currentSettings, startAtSec: req.source == .hongguo ? nil : 0)
    }

    /// Advances to the next (`delta = +1`) or previous (`delta = -1`) episode using active session or
    /// stored `backgroundEpisodeQueue`, enabling background audio auto-next even after `AudioPlayerStage` closes.
    @discardableResult
    public func advanceBackgroundEpisode(delta: Int) -> Bool {
        advanceBackgroundEpisode(delta: delta, automatic: false)
    }

    @discardableResult
    func advanceBackgroundEpisode(delta: Int, automatic: Bool) -> Bool {
        let episodes = (session?.episodes.isEmpty == false ? session?.episodes : nil) ?? backgroundEpisodeQueue
        guard !episodes.isEmpty else { return false }
        let currentIdx = session?.currentEpisodeIndex ?? lastRequest?.episodeIndex ?? 0
        guard let pos = episodes.firstIndex(where: { $0.index == currentIdx }),
              episodes.indices.contains(pos + delta)
        else {
            return false
        }
        let targetEp = episodes[pos + delta]
        scheduleEpisode(targetEp.index, automatic: automatic)
        return true
    }

    // 排队时就记录目标，挂起和恢复可能都发生在主线程任务首次执行之前。
    struct AutomaticEpisodeAdvance {
        private var target: (index: Int, generation: UInt64, sessionId: String)?
        var isPending: Bool { target != nil }

        mutating func schedule(_ index: Int, generation: UInt64, sessionId: String) {
            target = (index, generation, sessionId)
        }

        mutating func cancel() { target = nil }

        mutating func take(generation: UInt64, sessionId: String?, suspended: Bool) -> Int? {
            guard let target else { return nil }
            guard target.generation == generation, target.sessionId == sessionId else {
                cancel()
                return nil
            }
            guard !suspended else { return nil }
            cancel()
            return target.index
        }
    }

    private func takeAutomaticEpisode() -> Int? {
        autoAdvance.take(generation: playGeneration, sessionId: session?.sessionId, suspended: isBackgroundSuspended)
    }

    func scheduleEpisode(_ index: Int, automatic: Bool = false) {
        let generation = playGeneration
        if automatic, let session {
            autoAdvance.schedule(index, generation: generation, sessionId: session.sessionId)
        } else {
            autoAdvance.cancel()
        }
        Task { [weak self] in
            guard let self, self.playGeneration == generation else { return }
            if automatic {
                guard let next = self.takeAutomaticEpisode() else { return }
                await self.selectEpisode(next)
            } else if !self.isBackgroundSuspended {
                await self.selectEpisode(index)
            }
        }
    }

    public func selectSubtitleTrack(_ track: SubtitleTrack?) async {
        await beginSubtitleSelection(track)?.value
    }

    // 同步登记选轨和取消旧任务，避免排队的自动选轨覆盖手动选择或新节目。
    @discardableResult
    func beginSubtitleSelection(_ track: SubtitleTrack?) -> Task<Void, Never>? {
        subtitleTask?.cancel()
        subtitleTask = nil
        selectedSubtitleTrack = track
        subtitleCues = []
        subtitleErrorMessage = nil
        if track != nil {
            subtitleAutoSelectAttemptedSessionId = session?.sessionId
        }

        guard let track, !track.url.isEmpty else { return nil }
        let trackId = track.id
        let url = track.url
        let isBilingualTrack = track.bilingual
        let generation = playGeneration

        let task = Task { [weak self, client] in
            guard !Task.isCancelled else { return }
            do {
                let raw = try await client.subtitleText(url: url)
                guard !Task.isCancelled else { return }
                let parsing = Task.detached(priority: .userInitiated) {
                    SubtitleParser.parse(raw, isBilingualTrack: isBilingualTrack)
                }
                let parsed = await withTaskCancellationHandler {
                    await parsing.value
                } onCancel: {
                    parsing.cancel()
                }
                guard let self, !Task.isCancelled,
                      self.playGeneration == generation,
                      self.selectedSubtitleTrack?.id == trackId
                else {
                    return
                }
                self.subtitleCues = parsed
                self.subtitleErrorMessage = nil
            } catch {
                guard let self, !Task.isCancelled,
                      self.playGeneration == generation,
                      self.selectedSubtitleTrack?.id == trackId
                else {
                    return
                }
                self.selectedSubtitleTrack = nil
                self.subtitleCues = []
                let detail = (error as? CoreAPIError)?.errorDescription ?? error.localizedDescription
                self.subtitleErrorMessage = "字幕加载失败：\(detail)"
                self.emitToast("字幕加载失败")
            }
        }
        subtitleTask = task
        return task
    }

    public func toggleInteraction(_ action: InteractAction) async {
        guard let currentSession = session else { return }
        let desiredOn: Bool
        switch action {
        case .like: desiredOn = !currentSession.actions.liked
        case .collect: desiredOn = !currentSession.actions.collected
        case .follow: desiredOn = !currentSession.actions.followed
        case .coin, .triple, .dislike: desiredOn = true
        }

        let resolvedAuthorId = Self.interactionAuthorId(for: currentSession, currentCard: currentCard)
        let targetId = Self.interactionTargetId(for: currentSession)
        let request = InteractRequest(
            source: currentSession.source,
            id: targetId,
            action: action,
            on: desiredOn,
            authorId: resolvedAuthorId
        )

        do {
            let updated = try await client.interact(request)
            if currentSession.source == .hongguo, action == .collect,
               lastRequest?.source == .hongguo, lastRequest?.id == currentSession.id {
                hongguoCollectionOverride = updated.collected
                if session?.source == .hongguo, session?.id == currentSession.id {
                    session?.actions.collected = updated.collected
                }
            } else if session?.sessionId == currentSession.sessionId {
                session?.actions = updated
            }
            onDidInteract?(currentSession.source, action, resolvedAuthorId, updated.followed)
            switch action {
            case .coin:
                emitToast("投币成功")
            case .triple:
                emitToast("一键三连成功")
            case .dislike:
                emitToast("已标记不感兴趣")
            default:
                break
            }
        } catch {
            let detail = (error as? CoreAPIError)?.errorDescription ?? error.localizedDescription
            emitToast("操作失败：\(detail)")
        }
    }

    private func resetDiscussion() {
        episodeDiscussion = false
        otherDiscussion = nil
        commentPageFailed = false
        discussionGeneration = UUID()
        pendingLikes = []
        submittingComment = false
        canSubmitComment = false
        commentTotal = 0
        commentDraft = ""
        replyRecipient = nil
    }

    func switchDiscussion(episode: Bool) async {
        guard session?.hongguoEpisode != nil, episode != episodeDiscussion else { return }
        commentsRequestID &+= 1
        commentsTask?.cancel()
        commentsTask = nil
        let saved = otherDiscussion
        otherDiscussion = comments.isEmpty ? nil : Discussion(
            items: comments, replies: replyThreads.mapValues { value in
                var thread = value
                thread.requestID = nil
                return thread
            }, cursor: commentsCursor, hasMore: commentsHasMore, failed: commentPageFailed, total: commentTotal
        )
        episodeDiscussion = episode
        isLoadingComments = false
        comments = saved?.items ?? []
        replyThreads = saved?.replies ?? [:]
        commentsCursor = saved?.cursor ?? ""
        commentsHasMore = saved?.hasMore ?? true
        commentPageFailed = saved?.failed ?? false
        commentTotal = saved?.total ?? 0
        if saved == nil { await loadComments(reset: true) }
    }

    func emotePackages() async throws -> [EmotePackage] {
        guard let mode = session?.source, canSubmitComment else { return [] }
        return try await client.emotePackages(mode: mode)
    }

    @discardableResult
    func sendDraft() async -> Bool {
        let text = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mode = session?.source, canSubmitComment, !submittingComment, !text.isEmpty else { return false }
        let token = discussionGeneration
        let recipient = replyRecipient
        let submission = CommentSubmission(id: discussionID, text: text, replyId: recipient?.parent, replyToReplyId: recipient?.child)
        submittingComment = true
        defer { if token == discussionGeneration { submittingComment = false } }
        do {
            var posted = try await client.submitComment(mode: mode, submission: submission)
            guard token == discussionGeneration, discussionID == submission.id else { return false }
            if let recipient, let i = comments.firstIndex(where: { $0.id == recipient.parent }) {
                var thread = replyThreads[recipient.parent] ?? ReplyThread(
                    items: comments[i].replies, hasMore: canFetchReplies(for: comments[i]) &&
                        comments[i].replyCount > Int64(comments[i].replies.count)
                )
                if posted.replyTo.isEmpty { posted.replyTo = recipient.name }
                if !thread.items.contains(where: { $0.id == posted.id }) {
                    thread.items.insert(posted, at: 0)
                    comments[i].replyCount += 1
                }
                thread.expanded = true
                replyThreads[recipient.parent] = thread
            } else if recipient == nil && !comments.contains(where: { $0.id == posted.id }) {
                comments.insert(posted, at: 0)
                commentTotal = max(commentTotal + 1, Int64(comments.count))
            }
            commentDraft = ""
            replyRecipient = nil
            showToast("已发送")
            return true
        } catch {
            if token == discussionGeneration { showToast(browseErrorDetail(from: error).message) }
            return false
        }
    }

    func toggleCommentLike(_ item: Comment, parent: String?) async {
        guard session?.source == .bili, pendingLikes.insert(item.id).inserted else { return }
        let token = discussionGeneration
        defer { if token == discussionGeneration { pendingLikes.remove(item.id) } }
        do {
            let liked = try await client.likeComment(mode: .bili, id: discussionID, commentId: item.id, like: !item.liked)
            guard token == discussionGeneration, liked != item.liked else { return }
            var updated = item
            updated.liked = liked
            updated.likeCount = max(0, item.likeCount + (liked ? 1 : -1))
            if let parent, let i = comments.firstIndex(where: { $0.id == parent }) {
                if let j = replyThreads[parent]?.items.firstIndex(where: { $0.id == item.id }) {
                    replyThreads[parent]?.items[j] = updated
                }
                if let j = comments[i].replies.firstIndex(where: { $0.id == item.id }) {
                    comments[i].replies[j] = updated
                }
            } else if let i = comments.firstIndex(where: { $0.id == item.id }) {
                comments[i].liked = liked
                comments[i].likeCount = updated.likeCount
            }
        } catch {
            if token == discussionGeneration { showToast(browseErrorDetail(from: error).message) }
        }
    }

    func commentMatches(_ comment: Comment, query: String) -> Bool {
        if comment.matches(query) { return true }
        let replies = replyThreads[comment.id]?.items ?? comment.replies
        return replies.contains { $0.matches(query) }
    }

    func canFetchReplies(for comment: Comment) -> Bool {
        guard let source = session?.source, !comment.id.isEmpty else { return false }
        return [CoreMode.douyin, .bili, .hongguo, .renren, .youtube].contains(source)
    }

    func toggleReplies(for comment: Comment) async {
        guard comments.contains(where: { $0.id == comment.id }) else { return }
        var thread = replyThreads[comment.id] ?? ReplyThread(
            items: comment.replies,
            hasMore: canFetchReplies(for: comment) && comment.replyCount > Int64(comment.replies.count)
        )
        thread.expanded.toggle()
        replyThreads[comment.id] = thread
        if thread.expanded && thread.items.isEmpty {
            await loadMoreReplies(for: comment)
        }
    }

    func loadMoreReplies(for comment: Comment) async {
        guard let current = session, var thread = replyThreads[comment.id],
              thread.hasMore, !thread.isLoading else { return }
        let generation = playGeneration
        let target = discussionID
        let cursor = thread.nextCursor
        let requestID = UUID()
        thread.requestID = requestID
        thread.failed = false
        replyThreads[comment.id] = thread
        let result: CommentPage?
        do {
            result = try await client.commentReplies(
                mode: current.source, id: target, replyId: comment.id, cursor: cursor
            )
        } catch {
            result = nil
        }
        guard generation == playGeneration, session?.sessionId == current.sessionId,
              discussionID == target,
              var updated = replyThreads[comment.id], updated.requestID == requestID else { return }
        updated.requestID = nil
        if let page = result {
            var ids = Set(updated.items.map(\.id))
            let remaining = max(0, Self.maxCommentsCount - updated.items.count)
            updated.items += page.items.filter { ids.insert($0.id).inserted }.prefix(remaining)
            updated.nextCursor = page.nextCursor
            updated.hasMore = page.hasMore && !page.nextCursor.isEmpty && page.nextCursor != cursor
                && updated.items.count < Self.maxCommentsCount
        } else {
            updated.failed = true
        }
        replyThreads[comment.id] = updated
    }

    public func loadComments(reset: Bool = false) async {
        guard let currentSession = session else { return }
        if !reset {
            if isLoadingComments || comments.count >= Self.maxCommentsCount || (!commentsHasMore && !comments.isEmpty) {
                if comments.count >= Self.maxCommentsCount {
                    commentsHasMore = false
                }
                return
            }
        } else {
            commentsTask?.cancel()
            commentsTask = nil
            replyThreads = [:]
            comments = []
            commentsCursor = ""
            commentsHasMore = true
        }

        let expectedSessionId = currentSession.sessionId
        let expectedTargetId = discussionID
        let expectedSource = currentSession.source
        let cursorToFetch = commentsCursor
        let generation = playGeneration
        commentsRequestID &+= 1
        let requestID = commentsRequestID
        isLoadingComments = true
        commentPageFailed = false

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.playGeneration == generation && self.commentsRequestID == requestID {
                    self.isLoadingComments = false
                    self.commentsTask = nil
                }
            }
            do {
                let page = try await self.client.comments(mode: expectedSource, id: expectedTargetId, cursor: cursorToFetch)
                guard !Task.isCancelled,
                      self.playGeneration == generation,
                      self.commentsRequestID == requestID,
                      self.session?.sessionId == expectedSessionId,
                      self.discussionID == expectedTargetId,
                      self.session?.source == expectedSource
                else {
                    return
                }
                if cursorToFetch.isEmpty {
                    self.commentTotal = page.total
                    self.canSubmitComment = page.canPost && expectedSource != .hongguo
                }
                var existingIds = Set(self.comments.map(\.id))
                let fresh = page.items.filter { existingIds.insert($0.id).inserted }
                let remaining = max(0, Self.maxCommentsCount - self.comments.count)
                if remaining > 0 {
                    self.comments.append(contentsOf: fresh.prefix(remaining))
                }
                self.commentsCursor = page.nextCursor
                self.commentsHasMore = page.hasMore
                    && !page.nextCursor.isEmpty
                    && page.nextCursor != cursorToFetch
                    && self.comments.count < Self.maxCommentsCount
            } catch {
                guard !Task.isCancelled,
                      self.playGeneration == generation,
                      self.commentsRequestID == requestID
                else {
                    return
                }
                // 网络失败不代表已经到达末页，保留当前游标及之前的评论。
                self.commentPageFailed = true
            }
        }
        commentsTask = task
        await task.value
    }

    /// Synchronizes live settings updates (danmaku styling, subtitle toggles, bilingual switch, skip intro/outro).
    /// Always compares against internal `lastAppliedSettings` rather than externally mutated `currentSettings`.
    public func applySettings(_ settings: CoreSettings, autoSelectSubtitleIfNeeded: Bool = true) {
        let previous = lastAppliedSettings
        let wasDanmakuOn = previous?.danmaku ?? false
        let wereSubtitlesOn = previous?.subtitles ?? false
        let wasBilingual = previous?.subtitleBilingual ?? settings.subtitleBilingual

        currentSettings = settings
        lastAppliedSettings = settings
        danmakuEngine.apply(settings: settings)

        if manualSpeedOverride == nil && !isLiveSession {
            let previousRate = playbackRate
            let previousDefaultRate = player.defaultRate
            let previousAudioDefaultRate = audioPlayer?.defaultRate
            syncPlaybackRate()
            let rateChanged = abs(previousRate - playbackRate) > 0.001
            let defaultRateChanged = abs(previousDefaultRate - player.defaultRate) > 0.001
                || (audioPlayer != nil && abs((previousAudioDefaultRate ?? 0) - (audioPlayer?.defaultRate ?? 0)) > 0.001)
            if rateChanged || defaultRateChanged {
                applyEffectiveRate(startPlaying: false)
            }
            if rateChanged {
                updateNowPlayingInfo()
            }
        }
        applyAudioVolume()

        if let currentSession = session {
            if settings.danmaku && currentSession.danmaku.supported {
                let isLiveDanmaku = currentSession.danmaku.mode.lowercased() == "live"
                let needsStart = !wasDanmakuOn
                    || (isLiveDanmaku && !danmakuEngine.isLiveMode)
                    || (!isLiveDanmaku && !danmakuEngine.hasActiveVODEndpoint)
                if needsStart {
                    startDanmaku(for: currentSession, startSec: currentTimeSec)
                }
            } else if !settings.danmaku {
                danmakuEngine.clear()
            }

            if !settings.subtitles {
                beginSubtitleSelection(nil)
                subtitleAutoSelectAttemptedSessionId = nil
            } else if !currentSession.subtitles.isEmpty {
                let toggledOn = !wereSubtitlesOn
                let bilingualToggled = (previous != nil && wasBilingual != settings.subtitleBilingual)
                if toggledOn && !autoSelectSubtitleIfNeeded {
                    // Caller turned subtitles on specifically for an explicit manual track pick;
                    // record the session so subsequent `saveInlineSettings` round-trips never race it.
                    subtitleAutoSelectAttemptedSessionId = currentSession.sessionId
                } else {
                    let notYetAttempted = subtitleAutoSelectAttemptedSessionId != currentSession.sessionId
                    let needsInitialSelect = autoSelectSubtitleIfNeeded
                        && (toggledOn || (selectedSubtitleTrack == nil && notYetAttempted))
                    if needsInitialSelect || bilingualToggled {
                        subtitleAutoSelectAttemptedSessionId = currentSession.sessionId
                        let preferred = bestSubtitleTrack(
                            in: currentSession.subtitles,
                            preferBilingual: settings.subtitleBilingual
                        )
                        if let preferred, preferred.id != selectedSubtitleTrack?.id {
                            beginSubtitleSelection(preferred)
                        }
                    }
                }
            }
        }
    }

    /// Frame-accurate media time read directly from `AVPlayer` for 60fps Canvas danmaku & 10Hz subtitle rendering.
    public func livePlaybackTimeSec() -> Double {
        if let pending = pendingSeekSec {
            return pending
        }
        let seconds = player.currentTime().seconds
        if seconds.isFinite && seconds >= 0 {
            return seconds
        }
        return currentTimeSec
    }

    /// Configures a sleep timer (in minutes) or stop-after-current-episode mode for AudioPlayerStage.
    public func setSleepTimer(minutes: Int?, stopAfterCurrent: Bool = false) {
        sleepAfterCurrentTrack = stopAfterCurrent
        if let minutes, minutes > 0 {
            sleepTimerRemainingSec = minutes * 60
            lastSleepTimerTickClock = ProcessInfo.processInfo.systemUptime
        } else {
            sleepTimerRemainingSec = nil
        }
    }

    // MARK: - Picture in Picture

    private func cleanupRetiringPiPController() {
        guard let retiring = retiringPiPController else { return }
        if retiring.playerLayer !== pipController?.playerLayer {
            retiring.playerLayer.player = nil
        }
        retiring.delegate = nil
        retiringPiPController = nil
        retiringPiPDelegateBridge = nil
    }

    private func cleanupDetachedPiPController(_ target: AVPictureInPictureController) {
        if pipController === target {
            pipPossibleObservation?.invalidate()
            pipPossibleObservation = nil
            target.delegate = nil
            if target.playerLayer.superlayer == nil || activeSurfaceOwnerID == nil {
                target.playerLayer.player = nil
            }
            pipController = nil
            pipDelegateBridge = nil
            isPiPSupported = false
            isPiPActive = false
            isRestoringFromPiP = false
        }
    }

    public func attachPiPController(_ controller: AVPictureInPictureController?) {
        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil

        if let existing = pipController, existing !== controller {
            if controller != nil && (isRestoringFromPiP || existing.isPictureInPictureActive) {
                // Retain the outgoing PiP controller & delegate until `didStopPictureInPicture` finishes
                // so the iOS PiP-restore stop animation completes cleanly without losing delegate callbacks.
                cleanupRetiringPiPController()
                retiringPiPController = existing
                retiringPiPDelegateBridge = pipDelegateBridge
            } else {
                existing.delegate = nil
                if existing.playerLayer !== controller?.playerLayer && existing.playerLayer.superlayer == nil {
                    existing.playerLayer.player = nil
                }
                isRestoringFromPiP = false
            }
        }
        pipController = controller

        guard let controller else {
            pipDelegateBridge = nil
            isPiPSupported = false
            isPiPActive = retiringPiPController?.isPictureInPictureActive ?? false
            return
        }

        let bridge = PiPDelegateBridge(owner: self)
        pipDelegateBridge = bridge
        controller.delegate = bridge
        isPiPActive = controller.isPictureInPictureActive || (retiringPiPController?.isPictureInPictureActive ?? false)
        isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported() && controller.isPictureInPicturePossible

        pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] pip, _ in
            let possible = pip.isPictureInPicturePossible
            let pipID = ObjectIdentifier(pip)
            Task { @MainActor [weak self] in
                guard let self, let currentPiP = self.pipController, ObjectIdentifier(currentPiP) == pipID else { return }
                self.isPiPSupported = AVPictureInPictureController.isPictureInPictureSupported() && possible
            }
        }
    }

    public func detachPiPController(_ controller: AVPictureInPictureController) {
        guard pipController === controller else { return }
        attachPiPController(nil)
    }

    public func togglePiP() {
        guard let pip = pipController, isPiPSupported else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        }
    }

    // MARK: - External Player Handoff

    /// Opens the active stream URL in a third-party iOS player (Infuse, VLC, SenPlayer, nPlayer)
    /// while holding a background task so iOS does not suspend `127.0.0.1` before the external app connects.
    @discardableResult
    public func openInExternalPlayer(scheme: String) -> Bool {
        guard let streamUrl = session?.streamUrl, !streamUrl.isEmpty else { return false }
        let title = session?.title ?? currentCard?.title ?? ""
        let lower = scheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let handoffURL: URL?
        switch lower {
        case "infuse":
            handoffURL = ExternalPlayerApp.infuse.handoffURL(for: streamUrl, title: title)
        case "vlc", "vlc-x-callback":
            handoffURL = ExternalPlayerApp.vlc.handoffURL(for: streamUrl, title: title)
        case "senplayer":
            handoffURL = ExternalPlayerApp.senplayer.handoffURL(for: streamUrl, title: title)
        case "nplayer", "nplayer-http", "nplayer-https":
            handoffURL = ExternalPlayerApp.nplayer.handoffURL(for: streamUrl, title: title)
        default:
            if let encoded = ExternalPlayerApp.encodeQueryValue(streamUrl) {
                handoffURL = URL(string: "\(lower)://\(encoded)")
            } else {
                handoffURL = nil
            }
        }

        guard let url = handoffURL else { return false }

        // Pause local playback, flush progress, & mark handoff active with a 60s background task guard.
        shouldAutoPlayWhenReady = false
        player.pause()
        audioPlayer?.pause()
        isPlaying = false
        isBuffering = false
        if session != nil && !endedFired {
            reportProgress(finished: false, flush: true)
        }
        beginExternalPlayerHandoff()

        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !opened {
                    self.clearExternalPlayerHandoff()
                    self.emitToast("未安装该外部播放器或无法打开链接")
                }
            }
        }
        return true
    }

    public func clearExternalPlayerHandoff() {
        externalHandoffClearTask?.cancel()
        externalHandoffClearTask = nil
        isExternalPlayerHandoffActive = false
        if externalHandoffBgTask != .invalid {
            let taskId = externalHandoffBgTask
            externalHandoffBgTask = .invalid
            UIApplication.shared.endBackgroundTask(taskId)
        }
    }

    public func isExternalPlayerInstalled(_ app: ExternalPlayerApp) -> Bool {
        externalPlayerInstalledCache[app] ?? false
    }

    private func refreshExternalPlayerInstallCache() {
        var next: [ExternalPlayerApp: Bool] = [:]
        next.reserveCapacity(ExternalPlayerApp.allCases.count)
        for app in ExternalPlayerApp.allCases {
            if let probe = URL(string: "\(app.rawValue)://") {
                next[app] = UIApplication.shared.canOpenURL(probe)
            } else {
                next[app] = false
            }
        }
        if externalPlayerInstalledCache != next {
            externalPlayerInstalledCache = next
        }
    }

    private func beginExternalPlayerHandoff() {
        clearExternalPlayerHandoff()
        isExternalPlayerHandoffActive = true
        externalHandoffBgTask = UIApplication.shared.beginBackgroundTask(withName: "DuoFlowExternalPlayerHandoff") { [weak self] in
            Task { @MainActor [weak self] in
                self?.clearExternalPlayerHandoff()
            }
        }
        externalHandoffClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled else { return }
            self?.clearExternalPlayerHandoff()
        }
    }

    // MARK: - Private Session Setup

    private var effectiveRate: Float {
        isBoosted2x ? 2.0 : playbackRate
    }

    private func bestSubtitleTrack(in tracks: [SubtitleTrack], preferBilingual: Bool) -> SubtitleTrack? {
        tracks.first(where: { $0.bilingual == preferBilingual }) ?? tracks.first
    }

    private func buildAssetOptions(for url: URL, headers: [String: String]) -> [String: Any]? {
        guard !headers.isEmpty else { return nil }
        var options: [String: Any] = [:]
        var remainingHeaders: [String: String] = [:]
        var parsedCookies: [HTTPCookie] = []

        for (rawKey, rawValue) in headers {
            let lower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }

            if lower == "user-agent" {
                options[AVURLAssetHTTPUserAgentKey] = val
            } else if lower == "cookie", let host = url.host, !host.isEmpty {
                let pairs = val.split(separator: ";")
                for pair in pairs {
                    let parts = pair.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { continue }
                    let name = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { continue }
                    var props: [HTTPCookiePropertyKey: Any] = [
                        .domain: host,
                        .path: "/",
                        .name: name,
                        .value: value,
                    ]
                    if url.scheme?.lowercased() == "https" {
                        props[.secure] = "TRUE"
                    }
                    if let cookie = HTTPCookie(properties: props) {
                        parsedCookies.append(cookie)
                    }
                }
                // Also preserve raw Cookie header for streams that rely on AVURLAssetHTTPHeaderFieldsKey.
                remainingHeaders[rawKey] = val
            } else {
                remainingHeaders[rawKey] = val
            }
        }

        if !parsedCookies.isEmpty {
            options[AVURLAssetHTTPCookiesKey] = parsedCookies
        }
        if !remainingHeaders.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = remainingHeaders
        }
        return options.isEmpty ? nil : options
    }

    @discardableResult
    private func applyResolvedSession(
        _ resolved: PlaySession,
        card: MediaCard,
        request: PlayRequest,
        settings: CoreSettings,
        startAtSec: Double?,
        generation: UInt64,
        isFailoverAttempt: Bool,
        preparedItem: AVPlayerItem?
    ) -> PlayRequest? {
        let trimmedStream = resolved.streamUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedStreamURL = trimmedStream.isEmpty ? nil : URL(string: trimmedStream)

        // During live failover, skip routes that resolve to an empty URL or unsupported format (e.g. `.flv`)
        // and continue trying remaining untried routes before surfacing an error or external-player screen.
        if isFailoverAttempt && resolved.isLive {
            let isUnusable = (parsedStreamURL == nil)
                || requiresExternalPlayer(session: resolved, url: parsedStreamURL!)
            if isUnusable {
                if resolved.routes.count > 1 {
                    liveFailoverRoutes = resolved.routes
                }
                let candidateRoutes = resolved.routes.count > 1 ? resolved.routes : liveFailoverRoutes
                if let activeRouteId = candidateRoutes.first(where: { $0.active })?.id, !activeRouteId.isEmpty {
                    attemptedLiveRouteIds.insert(activeRouteId)
                }
                if !request.routeId.isEmpty {
                    attemptedLiveRouteIds.insert(request.routeId)
                }
                if let nextReq = advanceLiveFailoverRequest(
                    from: request,
                    routes: candidateRoutes,
                    toastPrefix: "线路中断，正在切换至"
                ) {
                    closeCoreSession(resolved.sessionId)
                    return nextReq
                }
                if !liveFailoverRoutes.isEmpty {
                    lastRequest?.routeId = ""
                    liveFailoverRoutes = []
                }
            }
        }

        if let leaked = activeCoreSessionIdBox.set(resolved.sessionId), leaked != resolved.sessionId {
            closeCoreSession(leaked)
        }
        var incoming = resolved
        if resolved.source == .hongguo, resolved.id == request.id, let hongguoCollectionOverride {
            incoming.actions.collected = hongguoCollectionOverride
        }
        session = incoming
        episodeDiscussion = resolved.hongguoEpisode != nil
        durationSec = Double(max(0, resolved.durationSec))

        let isAudioMode = card.isRadioCard
            || card.source.isAudioMode(modeInfos: modeInfos)
            || resolved.source.isAudioMode(modeInfos: modeInfos)
            || card.isAudioFile
        player.preventsDisplaySleepDuringVideoPlayback = !isAudioMode

        if resolved.isLive {
            sleepAfterCurrentTrack = false
            manualSpeedOverride = nil
            isBoosted2x = false
        }

        if !isAudioMode {
            backgroundEpisodeQueue = []
            setMiniBarSession(isAudioActive: false, card: nil, request: nil)
        }
        syncPlaybackRate(isLive: resolved.isLive)

        guard let streamURL = parsedStreamURL else {
            isLoading = false
            isBuffering = false
            shouldAutoPlayWhenReady = false
            setMiniBarSession(isAudioActive: false, card: nil, request: nil)
            backgroundEpisodeQueue = []
            errorMessage = "未获取到有效的播放地址"
            errorAction = .retry
            clearNowPlayingAndDeactivateAudioSession()
            return nil
        }

        if requiresExternalPlayer(session: resolved, url: streamURL) {
            isLoading = false
            isBuffering = false
            isPlaying = false
            shouldAutoPlayWhenReady = false
            needsExternalPlayer = true
            setMiniBarSession(isAudioActive: false, card: nil, request: nil)
            backgroundEpisodeQueue = []
            errorMessage = "当前流格式暂不支持内置播放器，请点击使用 Infuse / VLC 等外部播放器打开"
            errorAction = .none
            clearNowPlayingAndDeactivateAudioSession()
            return nil
        }

        if resolved.isLive && resolved.routes.count > 1 && isFailoverAttempt {
            liveFailoverRoutes = resolved.routes
        }

        if isAudioMode {
            if resolved.isLive && resolved.episodes.count <= 1 {
                backgroundEpisodeQueue = []
            } else if !resolved.episodes.isEmpty {
                backgroundEpisodeQueue = resolved.episodes
            }
            setMiniBarSession(isAudioActive: true, card: card, request: request)
        }

        if canStartPlayback {
            configureAudioSession(isAudioMode: isAudioMode)
        }

        var startSec: Double = 0
        if !resolved.isLive {
            startSec = startAtSec ?? Double(max(0, resolved.resumePositionSec))
            let isFreshStart = (startAtSec == nil || startAtSec == 0)
            if isFreshStart && settings.skipIntroOutro && resolved.skipIntroSec > 0 && startSec < Double(resolved.skipIntroSec) {
                startSec = Double(resolved.skipIntroSec)
            }
        }

        loadPlayerItems(
            for: resolved,
            streamURL: streamURL,
            startSec: startSec,
            generation: generation,
            preparedItem: preparedItem
        )
        refreshRemoteCommandStates()

        isLoading = false
        lastProgressReportClock = ProcessInfo.processInfo.systemUptime
        startPeriodicObserver()

        // Configure danmaku and subtitles.
        if resolved.danmaku.supported && settings.danmaku {
            startDanmaku(for: resolved, startSec: startSec)
        } else {
            danmakuEngine.clear()
        }

        if settings.subtitles && !resolved.subtitles.isEmpty {
            subtitleAutoSelectAttemptedSessionId = resolved.sessionId
            if let preferred = bestSubtitleTrack(in: resolved.subtitles, preferBilingual: settings.subtitleBilingual) {
                beginSubtitleSelection(preferred)
            }
        } else {
            selectedSubtitleTrack = nil
            subtitleCues = []
            subtitleErrorMessage = nil
        }

        updateNowPlayingInfo()
        fetchNowPlayingArtwork(
            coverURL: resolved.cover.isEmpty ? card.cover : resolved.cover,
            source: resolved.source,
            generation: generation
        )
        return nil
    }

    private func loadPlayerItems(
        for resolved: PlaySession,
        streamURL: URL,
        startSec: Double,
        generation: UInt64,
        preparedItem: AVPlayerItem? = nil
    ) {
        teardownAudioPlayer()
        clearCurrentItemObservers()
        playbackHealthySinceClock = nil
        needsReloadOnResume = false

        let item = preparedItem ?? AVPlayerItem(asset: AVURLAsset(
            url: streamURL, options: buildAssetOptions(for: streamURL, headers: resolved.headers)
        ))
        if resolved.isLive {
            item.preferredForwardBufferDuration = 4.0
        }

        currentTimeSec = startSec
        pendingSeekSec = startSec > 0 ? startSec : nil
        // 请求在途时用户可能已暂停或断开耳机，不能恢复发起请求时的意图。
        hasRenderedFirstFrame = false
        endedFired = false

        // Set up synchronized secondary audio track when Go returns split video + audio URLs.
        setupSecondaryAudioPlayerIfNeeded(
            for: resolved,
            startSec: startSec,
            generation: generation
        )

        attachItemObservers(to: item, sessionId: resolved.sessionId, generation: generation)
        if preparedItem == nil { player.replaceCurrentItem(with: item) }

        applyAudioVolume()
        let rate = effectiveRate
        player.defaultRate = rate
        audioPlayer?.defaultRate = rate
        // When `pendingSeekSec` is set, defer playback start until `.readyToPlay` completes the seek
        // so the stream does not flash 0:00 before jumping to the resume point.
        if canStartPlayback && pendingSeekSec == nil {
            player.play()
            if player.rate > 0 && abs(player.rate - rate) > 0.001 {
                player.rate = rate
            }
            isPlaying = (player.timeControlStatus == .playing)
            isBuffering = (player.timeControlStatus != .playing)
        } else if !canStartPlayback {
            player.pause()
            audioPlayer?.pause()
            isPlaying = false
            isBuffering = false
        } else {
            isPlaying = false
            isBuffering = true
        }
    }

    // MARK: - Split Video + Audio Synchronization (`PlaySession.audioUrl`)

    private func setupSecondaryAudioPlayerIfNeeded(
        for resolved: PlaySession,
        startSec: Double,
        generation: UInt64
    ) {
        let trimmedAudio = resolved.audioUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAudio.isEmpty,
              trimmedAudio != resolved.streamUrl,
              let audioURL = URL(string: trimmedAudio)
        else {
            return
        }

        let audioOptions = buildAssetOptions(for: audioURL, headers: resolved.headers)
        let audioAsset = AVURLAsset(url: audioURL, options: audioOptions)
        let audioItem = AVPlayerItem(asset: audioAsset)
        if resolved.isLive {
            audioItem.preferredForwardBufferDuration = 4.0
        }

        let secondary = AVPlayer(playerItem: audioItem)
        secondary.automaticallyWaitsToMinimizeStalling = true
        secondary.defaultRate = effectiveRate
        audioPendingSeekSec = startSec > 0 ? startSec : nil
        audioPlayer = secondary

        let obs = audioItem.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let itemError = observedItem.error
            Task { @MainActor [weak self] in
                guard let self,
                      self.playGeneration == generation,
                      self.audioPlayer === secondary
                else {
                    return
                }
                switch status {
                case .readyToPlay:
                    let targetSec = self.audioPendingSeekSec ?? self.livePlaybackTimeSec()
                    self.audioPendingSeekSec = nil
                    if targetSec > 0.05 && self.session?.isLive != true {
                        self.seekSecondaryAudio(to: targetSec, generation: generation, resumeAfter: true)
                    } else {
                        self.syncAudioPlayerPlayState()
                    }
                case .failed:
                    guard let sessionId = self.session?.sessionId else { return }
                    self.handleTransientPlaybackFailure(
                        error: itemError,
                        fallbackMessage: "伴音轨解码或加载失败，可尝试重试或使用外部播放器打开",
                        sessionId: sessionId,
                        generation: generation
                    )
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }
        observerBag.setAudioItemObservation(obs)
    }

    private func seekSecondaryAudio(to seconds: Double, generation: UInt64, resumeAfter: Bool) {
        guard let secondary = audioPlayer,
              playGeneration == generation,
              session?.isLive != true,
              seconds.isFinite
        else {
            return
        }
        let clamped = max(0, seconds)
        guard secondary.currentItem?.status == .readyToPlay else {
            audioPendingSeekSec = clamped
            return
        }
        audioPendingSeekSec = nil
        isAudioSeeking = true
        audioSeekRequestID &+= 1
        let reqID = audioSeekRequestID
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        secondary.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playGeneration == generation,
                      self.audioPlayer === secondary,
                      self.audioSeekRequestID == reqID
                else {
                    return
                }
                self.isAudioSeeking = false
                self.lastAudioDriftSeekClock = ProcessInfo.processInfo.systemUptime
                if resumeAfter {
                    self.syncAudioPlayerPlayState()
                }
            }
        }
    }

    private func teardownAudioPlayer() {
        observerBag.clearAudioItemObservation()
        audioPendingSeekSec = nil
        isAudioSeeking = false
        audioSeekRequestID &+= 1
        lastAudioDriftSeekClock = 0
        if let secondary = audioPlayer {
            secondary.pause()
            secondary.replaceCurrentItem(with: nil)
            audioPlayer = nil
        }
        if mutedPrimaryForSplitAudio {
            player.isMuted = false
            mutedPrimaryForSplitAudio = false
        }
    }

    private func syncAudioPlayerPlayState() {
        guard let secondary = audioPlayer else { return }
        if player.timeControlStatus == .playing && !isBuffering {
            if secondary.currentItem?.status == .readyToPlay && !isAudioSeeking {
                syncAudioDriftIfNeeded(force: false)
                if !isAudioSeeking {
                    secondary.defaultRate = effectiveRate
                    if secondary.timeControlStatus != .playing {
                        secondary.play()
                    }
                    if secondary.rate != effectiveRate {
                        secondary.rate = effectiveRate
                    }
                }
            }
        } else {
            if secondary.timeControlStatus != .paused {
                secondary.pause()
            }
        }
    }

    private func syncAudioDriftIfNeeded(force: Bool) {
        guard let secondary = audioPlayer,
              secondary.currentItem?.status == .readyToPlay,
              session?.isLive != true,
              pendingSeekSec == nil,
              !isAudioSeeking
        else {
            return
        }
        if !force && secondary.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            return
        }
        let nowClock = ProcessInfo.processInfo.systemUptime
        if !force && (nowClock - lastAudioDriftSeekClock) < Self.audioDriftSeekCooldownSec {
            return
        }
        let videoSec = player.currentTime().seconds
        let audioSec = secondary.currentTime().seconds
        guard videoSec.isFinite && videoSec >= 0 else { return }
        let drift = audioSec.isFinite ? abs(videoSec - audioSec) : Double.greatestFiniteMagnitude
        if force || drift > Self.audioDriftThresholdSec {
            lastAudioDriftSeekClock = nowClock
            seekSecondaryAudio(to: videoSec, generation: playGeneration, resumeAfter: true)
        }
    }

    private func requiresExternalPlayer(session: PlaySession, url: URL) -> Bool {
        let typeLower = session.streamType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if typeLower == "dash" {
            return true
        }
        if let scheme = url.scheme?.lowercased(), Self.unsupportedSchemes.contains(scheme) {
            return true
        }
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty && Self.unsupportedExtensions.contains(ext) {
            return true
        }
        return false
    }

    private func closeCoreSession(_ sessionId: String?) {
        guard let trimmed = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return
        }
        let coreClient = client
        Task {
            try? await coreClient.closePlay(sessionId: trimmed)
        }
    }

    private func startDanmaku(for resolved: PlaySession, startSec: Double) {
        switch resolved.danmaku.mode.lowercased() {
        case "vod":
            danmakuEngine.startVOD(endpoint: resolved.danmaku.endpoint, client: client, initialTimeSec: startSec)
        case "live":
            danmakuEngine.startLive(wsEndpoint: resolved.danmaku.wsEndpoint, client: client)
        default:
            danmakuEngine.clear()
        }
    }

    public func showToast(_ text: String) {
        emitToast(text)
    }

    private func emitToast(_ text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        onToast?(cleaned)
        transientToast = cleaned
        toastClearTask?.cancel()
        toastClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            if self?.transientToast == cleaned {
                self?.transientToast = nil
            }
        }
    }

    // MARK: - Audio Session, Foreground & Remote Command Center

    private final class AudioSessionTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: UInt64 = 0

        @discardableResult
        func advance() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            token &+= 1
            return token
        }

        func isCurrent(_ candidate: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return token == candidate
        }
    }

    private final class CoreSessionIdBox: @unchecked Sendable {
        private let lock = NSLock()
        private var sessionId: String?

        @discardableResult
        func set(_ newValue: String?) -> String? {
            let normalized = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = (normalized?.isEmpty == false) ? normalized : nil
            lock.lock()
            defer { lock.unlock() }
            let previous = sessionId
            sessionId = cleaned
            return previous
        }

        func take() -> String? {
            lock.lock()
            defer { lock.unlock() }
            let current = sessionId
            sessionId = nil
            return current
        }
    }

    private static let audioSessionQueue = DispatchQueue(label: "com.smysle.duoflow.audioSession", qos: .userInitiated)

    private func configureAudioSession(
        isAudioMode: Bool,
        force: Bool = false,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        let mode: AVAudioSession.Mode = isAudioMode ? .spokenAudio : .moviePlayback
        if !force && lastAudioSessionMode == mode && hasActivatedAudioSession {
            completion?()
            return
        }
        lastAudioSessionMode = mode
        let tokenBox = audioSessionTokenBox
        let token = tokenBox.advance()
        Self.audioSessionQueue.async { [weak self] in
            guard self != nil, tokenBox.isCurrent(token) else { return }
            let audioSession = AVAudioSession.sharedInstance()
            let succeeded: Bool
            do {
                try audioSession.setCategory(.playback, mode: mode)
                try audioSession.setActive(true)
                succeeded = true
            } catch {
                // Best-effort configuration (Simulator or background restrictions may fail silently).
                succeeded = false
            }
            Task { @MainActor [weak self] in
                guard let self, tokenBox.isCurrent(token) else { return }
                if succeeded {
                    self.lastAudioSessionMode = mode
                    self.hasActivatedAudioSession = true
                } else {
                    self.lastAudioSessionMode = nil
                    self.hasActivatedAudioSession = false
                }
                completion?()
            }
        }
    }

    private func deactivateAudioSession() {
        guard hasActivatedAudioSession || lastAudioSessionMode != nil else { return }
        lastAudioSessionMode = nil
        hasActivatedAudioSession = false
        let tokenBox = audioSessionTokenBox
        let token = tokenBox.advance()
        Self.audioSessionQueue.async {
            guard tokenBox.isCurrent(token) else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func clearNowPlayingAndDeactivateAudioSession() {
        artworkTask?.cancel()
        artworkTask = nil
        cachedArtwork = nil
        deactivateAudioSession()
        refreshRemoteCommandStates()
        let nowPlayingCenter = MPNowPlayingInfoCenter.default()
        nowPlayingCenter.nowPlayingInfo = nil
        nowPlayingCenter.playbackState = .stopped
    }

    private func setupForegroundNotifications() {
        let memoryToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.discardPrepared() }
        }
        observerBag.addNotificationToken(memoryToken)
        let fgToken = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearExternalPlayerHandoff()
                self?.refreshExternalPlayerInstallCache()
            }
        }
        observerBag.addNotificationToken(fgToken)
    }

    private func setupAudioSessionNotifications() {
        let interruptionToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw)
            else {
                return
            }
            let optionsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch type {
                case .began:
                    self.wasPlayingBeforeInterruption = self.isPlaying
                        || self.player.timeControlStatus == .playing
                        || self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    self.audioSessionTokenBox.advance()
                    self.hasActivatedAudioSession = false
                    self.lastAudioSessionMode = nil
                    self.player.pause()
                    self.audioPlayer?.pause()
                    self.isPlaying = false
                    if self.wasPlayingBeforeInterruption && !self.endedFired {
                        self.reportProgress(finished: false, flush: true)
                        self.updateNowPlayingInfo()
                    }
                case .ended:
                    let shouldResume = self.wasPlayingBeforeInterruption
                    self.wasPlayingBeforeInterruption = false
                    if shouldResume, options.contains(.shouldResume), self.player.currentItem != nil {
                        let generation = self.playGeneration
                        self.shouldAutoPlayWhenReady = true
                        self.configureAudioSession(isAudioMode: self.isAudioBackgroundActive, force: true) { [weak self] in
                            guard let self,
                                  self.playGeneration == generation,
                                  self.shouldAutoPlayWhenReady,
                                  self.player.currentItem != nil
                            else {
                                return
                            }
                            self.applyEffectiveRate(startPlaying: true)
                            self.syncAudioPlayerPlayState()
                            self.updateNowPlayingInfo()
                        }
                    }
                @unknown default:
                    break
                }
            }
        }
        observerBag.addNotificationToken(interruptionToken)

        let routeToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let reasonRaw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw),
                  reason == .oldDeviceUnavailable
            else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasActive = self.isPlaying
                    || self.player.timeControlStatus != .paused
                    || (self.audioPlayer?.timeControlStatus ?? .paused) != .paused
                self.wasPlayingBeforeInterruption = false
                self.shouldAutoPlayWhenReady = false
                if self.retryTask != nil {
                    self.needsReloadOnResume = true
                }
                self.retryTask?.cancel()
                self.retryTask = nil
                self.stallRecoveryTask?.cancel()
                self.stallRecoveryTask = nil
                self.playbackHealthySinceClock = nil
                self.player.pause()
                self.audioPlayer?.pause()
                self.isPlaying = false
                self.isBuffering = false
                if wasActive && !self.endedFired {
                    self.reportProgress(finished: false, flush: true)
                }
                self.updateNowPlayingInfo()
            }
        }
        observerBag.addNotificationToken(routeToken)
    }

    private func setupRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = false
        observerBag.addRemoteCommand(center.playCommand, target: center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.showsPauseControl else { return }
                self.togglePlayPause()
            }
            return .success
        })

        center.pauseCommand.isEnabled = false
        observerBag.addRemoteCommand(center.pauseCommand, target: center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.showsPauseControl else { return }
                self.togglePlayPause()
            }
            return .success
        })

        center.togglePlayPauseCommand.isEnabled = false
        observerBag.addRemoteCommand(center.togglePlayPauseCommand, target: center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.togglePlayPause()
            }
            return .success
        })

        center.nextTrackCommand.isEnabled = false
        observerBag.addRemoteCommand(center.nextTrackCommand, target: center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleRemoteNextTrack()
            }
            return .success
        })

        center.previousTrackCommand.isEnabled = false
        observerBag.addRemoteCommand(center.previousTrackCommand, target: center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleRemotePreviousTrack()
            }
            return .success
        })

        center.changePlaybackPositionCommand.isEnabled = false
        observerBag.addRemoteCommand(center.changePlaybackPositionCommand, target: center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = posEvent.positionTime
            Task { @MainActor [weak self] in
                self?.seek(to: target)
            }
            return .success
        })

        center.skipForwardCommand.isEnabled = false
        center.skipForwardCommand.preferredIntervals = [15]
        observerBag.addRemoteCommand(center.skipForwardCommand, target: center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor [weak self] in
                self?.seekBy(interval)
            }
            return .success
        })

        center.skipBackwardCommand.isEnabled = false
        center.skipBackwardCommand.preferredIntervals = [15]
        observerBag.addRemoteCommand(center.skipBackwardCommand, target: center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor [weak self] in
                self?.seekBy(-interval)
            }
            return .success
        })
    }

    public func refreshRemoteCommandStates() {
        let center = MPRemoteCommandCenter.shared()
        guard let currentSession = session, !needsExternalPlayer, errorMessage == nil else {
            center.playCommand.isEnabled = false
            center.pauseCommand.isEnabled = false
            center.togglePlayPauseCommand.isEnabled = false
            center.changePlaybackPositionCommand.isEnabled = false
            center.skipForwardCommand.isEnabled = false
            center.skipBackwardCommand.isEnabled = false
            center.nextTrackCommand.isEnabled = false
            center.previousTrackCommand.isEnabled = false
            return
        }
        let isLive = currentSession.isLive
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.changePlaybackPositionCommand.isEnabled = !isLive
        center.skipForwardCommand.isEnabled = !isLive
        center.skipBackwardCommand.isEnabled = !isLive
        center.nextTrackCommand.isEnabled = canRemoteNextTrack
        center.previousTrackCommand.isEnabled = canRemotePreviousTrack
    }

    private func handleRemoteNextTrack() {
        guard canRemoteNextTrack else { return }
        if let onRemoteNextTrack {
            onRemoteNextTrack()
            return
        }
        advanceBackgroundEpisode(delta: 1)
    }

    private func handleRemotePreviousTrack() {
        guard canRemotePreviousTrack else { return }
        if let onRemotePreviousTrack {
            onRemotePreviousTrack()
            return
        }
        advanceBackgroundEpisode(delta: -1)
    }

    private func updateNowPlayingInfo() {
        guard let currentSession = session, !needsExternalPlayer, errorMessage == nil else { return }
        let sourceLabel = modeInfos.first(where: { $0.id == currentSession.source })?.label ?? currentSession.source.fallbackLabel
        let resolvedArtist = [
            currentSession.author,
            currentCard?.author ?? "",
            sourceLabel,
            currentSession.source.fallbackLabel,
        ].first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? currentSession.source.fallbackLabel
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentSession.title.isEmpty ? (currentCard?.title ?? "正在播放") : currentSession.title,
            MPMediaItemPropertyArtist: resolvedArtist,
            MPNowPlayingInfoPropertyPlaybackRate: isActivelyAdvancing ? Double(effectiveRate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(effectiveRate),
            MPNowPlayingInfoPropertyIsLiveStream: currentSession.isLive
        ]
        if !currentSession.isLive {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTimeSec
            if durationSec > 0 {
                info[MPMediaItemPropertyPlaybackDuration] = durationSec
            }
        }
        if !currentSession.subtitle.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = currentSession.subtitle
        }
        if let cachedArtwork {
            info[MPMediaItemPropertyArtwork] = cachedArtwork
        }
        let nowPlayingCenter = MPNowPlayingInfoCenter.default()
        nowPlayingCenter.nowPlayingInfo = info
        nowPlayingCenter.playbackState = isPlaying ? .playing : .paused
    }

    private func fetchNowPlayingArtwork(coverURL: String, source: CoreMode, generation: UInt64) {
        artworkTask?.cancel()
        artworkTask = nil
        guard !coverURL.isEmpty, let loader = imageLoader else { return }

        artworkTask = Task { @MainActor [weak self] in
            guard let uiImage = await loader.loadImage(rawURL: coverURL, source: source),
                  uiImage.size.width > 0 && uiImage.size.height > 0,
                  !Task.isCancelled,
                  let self,
                  self.playGeneration == generation
            else {
                return
            }
            let artwork = MPMediaItemArtwork(boundsSize: uiImage.size) { _ in uiImage }
            self.cachedArtwork = artwork
            self.updateNowPlayingInfo()
        }
    }

    // MARK: - Observers, Stall Recovery, Transient Retry & Progress Reporting

    private func setupPlayerObservers() {
        let statusObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self, weak player] in
                guard let self, self.player === player else { return }
                switch status {
                case .playing:
                    self.stallRecoveryTask?.cancel()
                    self.stallRecoveryTask = nil
                    self.isPlaying = true
                    self.isBuffering = false
                    if self.sleepTimerRemainingSec != nil {
                        self.lastSleepTimerTickClock = ProcessInfo.processInfo.systemUptime
                    }
                    if self.playbackHealthySinceClock == nil {
                        self.playbackHealthySinceClock = ProcessInfo.processInfo.systemUptime
                    }
                    if self.isSurfaceReadyForDisplay {
                        self.hasRenderedFirstFrame = true
                    }
                    self.syncAudioPlayerPlayState()
                case .waitingToPlayAtSpecifiedRate:
                    // Strictly mark buffering and pause advancing state so Danmaku & secondary audio freeze cleanly.
                    self.playbackHealthySinceClock = nil
                    self.isPlaying = false
                    self.isBuffering = true
                    self.audioPlayer?.pause()
                case .paused:
                    self.playbackHealthySinceClock = nil
                    self.isPlaying = false
                    self.audioPlayer?.pause()
                    if self.pendingSeekSec == nil {
                        self.isBuffering = false
                    }
                @unknown default:
                    break
                }
                self.updateNowPlayingInfo()
            }
        }
        observerBag.addPlayerObservation(statusObs)
    }

    private func clearCurrentItemObservers() {
        observerBag.clearItemObservers()
    }

    private func attachItemObservers(to item: AVPlayerItem, sessionId: String, generation: UInt64) {
        clearCurrentItemObservers()

        let statusObs = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let itemError = observedItem.error
            let naturalSize = observedItem.presentationSize
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation, self.session?.sessionId == sessionId else { return }
                if naturalSize.width > 0 && naturalSize.height > 0 {
                    self.videoNaturalSize = naturalSize
                }
                switch status {
                case .readyToPlay:
                    let dur = observedItem.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.durationSec = dur
                    }
                    if let targetSec = self.pendingSeekSec {
                        let clamped = self.durationSec > 0 ? min(max(0, targetSec), self.durationSec) : max(0, targetSec)
                        self.seekRequestID &+= 1
                        let reqID = self.seekRequestID
                        self.pendingSeekSec = clamped
                        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
                        self.currentTimeSec = clamped
                        self.seekSecondaryAudio(to: clamped, generation: generation, resumeAfter: false)
                        self.player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                            Task { @MainActor [weak self] in
                                guard let self,
                                      self.playGeneration == generation,
                                      self.session?.sessionId == sessionId,
                                      self.seekRequestID == reqID
                                else {
                                    return
                                }
                                self.pendingSeekSec = nil
                                let settledSec: Double
                                if finished {
                                    settledSec = clamped
                                } else {
                                    let actual = self.player.currentTime().seconds
                                    settledSec = (actual.isFinite && actual >= 0) ? actual : clamped
                                    self.currentTimeSec = settledSec
                                }
                                self.danmakuEngine.handleSeek(to: settledSec)
                                if self.canStartPlayback {
                                    self.applyEffectiveRate(startPlaying: true)
                                    self.syncAudioPlayerPlayState()
                                } else {
                                    self.isBuffering = false
                                    self.isPlaying = false
                                }
                                self.updateNowPlayingInfo()
                            }
                        }
                    } else {
                        if self.canStartPlayback && self.player.timeControlStatus == .paused {
                            self.applyEffectiveRate(startPlaying: true)
                        }
                        if self.player.timeControlStatus == .playing {
                            self.isBuffering = false
                            self.isPlaying = true
                            self.syncAudioPlayerPlayState()
                        } else if !self.shouldAutoPlayWhenReady {
                            self.isBuffering = false
                        }
                        self.updateNowPlayingInfo()
                    }
                case .failed:
                    self.handleTransientPlaybackFailure(
                        error: itemError,
                        fallbackMessage: "视频解码或加载失败，可尝试重试或使用外部播放器打开",
                        sessionId: sessionId,
                        generation: generation
                    )
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }
        observerBag.addItemObservation(statusObs)

        let sizeObs = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] observedItem, _ in
            let size = observedItem.presentationSize
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation, self.session?.sessionId == sessionId else { return }
                if size.width > 0 && size.height > 0 && self.videoNaturalSize != size {
                    self.videoNaturalSize = size
                }
            }
        }
        observerBag.addItemObservation(sizeObs)

        let bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] observedItem, _ in
            let empty = observedItem.isPlaybackBufferEmpty
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation, self.session?.sessionId == sessionId else { return }
                if empty && self.canStartPlayback && self.player.timeControlStatus != .playing {
                    self.playbackHealthySinceClock = nil
                    self.isBuffering = true
                    self.isPlaying = false
                    self.audioPlayer?.pause()
                }
            }
        }
        observerBag.addItemObservation(bufferEmptyObs)

        let keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] observedItem, _ in
            let keepUp = observedItem.isPlaybackLikelyToKeepUp
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation, self.session?.sessionId == sessionId else { return }
                if keepUp && self.pendingSeekSec == nil {
                    if self.canStartPlayback && self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                        self.player.playImmediately(atRate: self.effectiveRate)
                    }
                    if self.player.timeControlStatus == .playing {
                        self.isBuffering = false
                        self.isPlaying = true
                        self.syncAudioPlayerPlayState()
                    }
                }
            }
        }
        observerBag.addItemObservation(keepUpObs)

        let stallToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation, self.session?.sessionId == sessionId else { return }
                self.handlePlaybackStalled(sessionId: sessionId, generation: generation)
            }
        }
        observerBag.addItemNotificationToken(stallToken)

        let endToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation, self.session?.sessionId == sessionId else { return }
                self.handlePlaybackEnded()
            }
        }
        observerBag.addItemNotificationToken(endToken)

        let failToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation, self.session?.sessionId == sessionId else { return }
                self.handleTransientPlaybackFailure(
                    error: err,
                    fallbackMessage: "播放中断，可重试或使用外部播放器",
                    sessionId: sessionId,
                    generation: generation
                )
            }
        }
        observerBag.addItemNotificationToken(failToken)
    }

    private func handlePlaybackStalled(sessionId: String, generation: UInt64) {
        guard canStartPlayback, retryTask == nil else { return }
        playbackHealthySinceClock = nil
        isBuffering = true
        isPlaying = false
        audioPlayer?.pause()

        let initialDelayNs = liveStallInitialDelayNs
        let reconnectDelayNs = liveStallReconnectDelayNs
        stallRecoveryTask?.cancel()
        stallRecoveryTask = Task { @MainActor [weak self] in
            // Attempt gentle resume after 1.5s if buffer recovers; for live streams, reconnect if still stalled after 8s.
            try? await Task.sleep(nanoseconds: initialDelayNs)
            guard !Task.isCancelled,
                  let self,
                  self.playGeneration == generation,
                  self.session?.sessionId == sessionId,
                  self.shouldAutoPlayWhenReady
            else {
                return
            }

            if self.player.timeControlStatus != .playing,
               let item = self.player.currentItem,
               item.status != .failed
            {
                self.player.defaultRate = self.effectiveRate
                if item.isPlaybackLikelyToKeepUp {
                    self.player.playImmediately(atRate: self.effectiveRate)
                } else {
                    self.player.play()
                }
            }

            guard self.session?.isLive == true else {
                self.stallRecoveryTask = nil
                return
            }
            try? await Task.sleep(nanoseconds: reconnectDelayNs)
            guard !Task.isCancelled,
                  self.playGeneration == generation,
                  self.session?.sessionId == sessionId,
                  self.shouldAutoPlayWhenReady,
                  self.player.timeControlStatus != .playing,
                  let currentSession = self.session,
                  let card = self.currentCard,
                  let req = self.lastRequest
            else {
                return
            }

            // Clear owning handle BEFORE invoking recovery so `startPlayInternal -> cancelPlaybackTasks()`
            // never cancels this currently executing recovery task.
            self.stallRecoveryTask = nil

            // Live stream remained stalled > 8s: share retry budget with transient failures (#594)
            // and never wipe `attemptedLiveRouteIds` in an endless loop.
            if self.uniqueLiveRouteCount(in: currentSession.routes) > 1 && self.liveFailoverRoutes.isEmpty {
                self.liveFailoverRoutes = currentSession.routes
            }
            let candidateRoutes = currentSession.routes.count > 1 ? currentSession.routes : self.liveFailoverRoutes
            var fallbackRoute: RouteRef?
            if candidateRoutes.count > 1 {
                if let activeRouteId = candidateRoutes.first(where: { $0.active })?.id, !activeRouteId.isEmpty {
                    self.attemptedLiveRouteIds.insert(activeRouteId)
                }
                if !req.routeId.isEmpty {
                    self.attemptedLiveRouteIds.insert(req.routeId)
                }
                fallbackRoute = Self.nextFallbackLiveRoute(in: candidateRoutes, excluding: self.attemptedLiveRouteIds)
            }

            let effectiveLimit = (fallbackRoute == nil)
                ? Self.maxTransientRetries
                : self.liveRetryCap(for: candidateRoutes)
            guard self.transientRetryCount < effectiveLimit else {
                self.surfacePlaybackFailure(
                    error: self.player.currentItem?.error,
                    fallbackMessage: "直播流长时间卡顿，请重试或切换线路"
                )
                return
            }

            self.transientRetryCount += 1
            var reconnectReq = req
            if let nextRoute = fallbackRoute {
                self.attemptedLiveRouteIds.insert(nextRoute.id)
                reconnectReq.routeId = nextRoute.id
                self.emitToast("直播卡顿，正在切换至 \(nextRoute.name)")
            }
            await self.startPlayInternal(
                card: card,
                request: reconnectReq,
                settings: self.currentSettings,
                startAtSec: nil,
                autoPlay: true,
                resetRetryCount: false
            )
        }
    }

    nonisolated public static func nextFallbackLiveRoute(
        in routes: [RouteRef],
        excluding attemptedRouteIds: Set<String>
    ) -> RouteRef? {
        guard routes.count > 1 else { return nil }
        if let activeIdx = routes.firstIndex(where: { $0.active }) {
            let activeId = routes[activeIdx].id
            for offset in 1..<routes.count {
                let candidate = routes[(activeIdx + offset) % routes.count]
                if !candidate.id.isEmpty,
                   candidate.id != activeId,
                   !attemptedRouteIds.contains(candidate.id)
                {
                    return candidate
                }
            }
            return nil
        }
        for candidate in routes {
            if !candidate.id.isEmpty && !attemptedRouteIds.contains(candidate.id) {
                return candidate
            }
        }
        return nil
    }

    private func surfacePlaybackFailure(error: Error?, fallbackMessage: String) {
        clearCurrentItemObservers()
        observerBag.clearAudioItemObservation()
        player.pause()
        audioPlayer?.pause()
        playbackHealthySinceClock = nil
        if !liveFailoverRoutes.isEmpty {
            lastRequest?.routeId = ""
            liveFailoverRoutes = []
        }
        isLoading = false
        isBuffering = false
        isPlaying = false
        shouldAutoPlayWhenReady = false
        needsExternalPlayer = true
        errorMessage = error?.localizedDescription ?? fallbackMessage
        errorAction = .retry
        clearNowPlayingAndDeactivateAudioSession()
    }

    private func handleTransientPlaybackFailure(
        error: Error?,
        fallbackMessage: String,
        sessionId: String,
        generation: UInt64
    ) {
        // Deduplicate overlapping AVFoundation failure callbacks (e.g. `status == .failed` +
        // `.AVPlayerItemFailedToPlayToEndTime` or split audio item failure) while a retry is pending.
        guard retryTask == nil else { return }
        if isBackgroundSuspended {
            needsReloadOnResume = true
            return
        }

        pendingSeekSec = nil
        playbackHealthySinceClock = nil
        stallRecoveryTask?.cancel()
        stallRecoveryTask = nil
        audioPlayer?.pause()

        if let currentSession = session,
           let card = currentCard,
           let req = lastRequest
        {
            var fallbackRoute: RouteRef?
            var effectiveMaxRetries = Self.maxTransientRetries

            if currentSession.isLive {
                if uniqueLiveRouteCount(in: currentSession.routes) > 1 && liveFailoverRoutes.isEmpty {
                    liveFailoverRoutes = currentSession.routes
                }
                let candidateRoutes = currentSession.routes.count > 1 ? currentSession.routes : liveFailoverRoutes
                if candidateRoutes.count > 1 {
                    if let activeRouteId = candidateRoutes.first(where: { $0.active })?.id, !activeRouteId.isEmpty {
                        attemptedLiveRouteIds.insert(activeRouteId)
                    }
                    if !req.routeId.isEmpty {
                        attemptedLiveRouteIds.insert(req.routeId)
                    }
                    fallbackRoute = Self.nextFallbackLiveRoute(in: candidateRoutes, excluding: attemptedLiveRouteIds)
                }
                effectiveMaxRetries = (fallbackRoute == nil)
                    ? Self.maxTransientRetries
                    : liveRetryCap(for: candidateRoutes)
            }

            if transientRetryCount < effectiveMaxRetries {
                let nextAttempt = transientRetryCount + 1
                let resumeSec: Double? = currentSession.isLive ? nil : max(0, currentTimeSec)
                let wantPlay = shouldAutoPlayWhenReady
                let backoffNs = transientRetryBackoffNs(nextAttempt)

                isPlaying = false
                isBuffering = true
                errorMessage = nil

                retryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: backoffNs)
                    guard !Task.isCancelled,
                          let self,
                          self.playGeneration == generation,
                          self.session?.sessionId == sessionId
                    else {
                        return
                    }
                    // Clear owning handle BEFORE invoking recovery so `startPlayInternal -> cancelPlaybackTasks()`
                    // never cancels this currently executing retry task.
                    self.retryTask = nil
                    if wantPlay && !self.shouldAutoPlayWhenReady {
                        return
                    }

                    // Commit retry count and fallback route consumption only once recovery actually starts
                    // so cancelling during backoff never burns untried routes or retry budget.
                    self.transientRetryCount = nextAttempt
                    let targetAutoPlay = self.shouldAutoPlayWhenReady

                    if let fallbackRoute {
                        self.attemptedLiveRouteIds.insert(fallbackRoute.id)
                        var nextReq = req
                        nextReq.routeId = fallbackRoute.id
                        self.emitToast("线路中断，正在切换至 \(fallbackRoute.name)")
                        await self.startPlayInternal(
                            card: card,
                            request: nextReq,
                            settings: self.currentSettings,
                            startAtSec: nil,
                            autoPlay: targetAutoPlay,
                            resetRetryCount: false
                        )
                    } else if nextAttempt == 1, let streamURL = URL(string: currentSession.streamUrl) {
                        // Retry 1: fast local AVPlayerItem reload on the same resolved stream URL.
                        self.loadPlayerItems(
                            for: currentSession,
                            streamURL: streamURL,
                            startSec: resumeSec ?? 0,
                            generation: generation
                        )
                    } else {
                        // Retry 2: re-fetch `/api/v1/play` to obtain fresh CDN URLs/tokens before failing.
                        await self.startPlayInternal(
                            card: card,
                            request: req,
                            settings: self.currentSettings,
                            startAtSec: resumeSec,
                            autoPlay: targetAutoPlay,
                            resetRetryCount: false
                        )
                    }
                }
                return
            }
        }

        // Retries exhausted: surface actionable error & external player fallback.
        surfacePlaybackFailure(error: error, fallbackMessage: fallbackMessage)
    }

    private func startPeriodicObserver() {
        observerBag.clearPeriodicObserver(on: player)
        let generation = playGeneration
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        let token = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] cmTime in
            let seconds = cmTime.seconds
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == generation else { return }
                self.onPeriodicTick(seconds: seconds)
            }
        }
        observerBag.setPeriodicObserver(token, player: player)
    }

    private func onPeriodicTick(seconds: Double) {
        guard !isBackgroundSuspended, let currentSession = session else { return }

        if pendingSeekSec == nil && seconds.isFinite && seconds >= 0 {
            if abs(progressState.currentTimeSec - seconds) > 0.005 {
                progressState.currentTimeSec = seconds
            }
        }

        if let itemDur = player.currentItem?.duration.seconds, itemDur.isFinite && itemDur > 0 {
            if abs(progressState.durationSec - itemDur) > 0.01 {
                progressState.durationSec = itemDur
            }
        }

        // Reconcile stuck buffering flags when AVPlayer is actively playing (e.g. transient `isPlaybackBufferEmpty` during HLS ABR switch).
        if player.timeControlStatus == .playing && pendingSeekSec == nil && (isBuffering || !isPlaying) {
            isBuffering = false
            isPlaying = true
            syncAudioPlayerPlayState()
            updateNowPlayingInfo()
        }

        let nowClock = ProcessInfo.processInfo.systemUptime

        // First-frame shutter fallback if layer was already ready across `replaceCurrentItem`.
        if !hasRenderedFirstFrame && player.timeControlStatus == .playing && (seconds > 0.02 || currentSession.isLive) {
            hasRenderedFirstFrame = true
        }

        // Reset transient retry & live failover state once playback runs continuously for >= 3 seconds.
        if isActivelyAdvancing {
            if let healthySince = playbackHealthySinceClock {
                if nowClock - healthySince >= 3.0 {
                    resetFailoverState()
                }
            } else {
                playbackHealthySinceClock = nowClock
            }
        } else {
            playbackHealthySinceClock = nil
        }

        // Keep split video+audio players tightly synchronized within 150ms.
        if isActivelyAdvancing && audioPlayer != nil {
            syncAudioDriftIfNeeded(force: false)
            if let secondary = audioPlayer,
               secondary.timeControlStatus == .paused,
               secondary.currentItem?.status == .readyToPlay
            {
                syncAudioPlayerPlayState()
            }
        }

        if currentSession.danmaku.supported && currentSession.danmaku.mode.lowercased() == "vod" {
            danmakuEngine.ensureSegmentsLoaded(around: currentTimeSec)
            danmakuEngine.syncRecentItems(currentTimeSec: currentTimeSec, force: false)
        }

        // Skip-outro check: only skip outro early when auto-advance is active AND a next item exists
        // so the final episode never cuts off prematurely or leaves video playing muted.
        let allowOutroAutoAdvance = currentSettings.autoNext
            || Self.shouldAutoAdvanceEpisodeAfterEnd(session: currentSession, autoNext: currentSettings.autoNext)
        if !currentSession.isLive,
           pendingSeekSec == nil,
           currentSettings.skipIntroOutro,
           allowOutroAutoAdvance,
           canRemoteNextTrack,
           currentSession.skipOutroSec > 0,
           durationSec > Double(currentSession.skipOutroSec) + 2,
           currentTimeSec >= durationSec - Double(currentSession.skipOutroSec)
        {
            handlePlaybackEnded(triggeredBySkipOutro: true)
            return
        }

        // Sleep timer countdown (for AudioPlayerStage) with zero fractional-second drift.
        if let remaining = sleepTimerRemainingSec, isActivelyAdvancing {
            let delta = Int(nowClock - lastSleepTimerTickClock)
            if delta >= 1 {
                lastSleepTimerTickClock += Double(delta)
                let nextRemaining = remaining - delta
                if nextRemaining <= 0 {
                    sleepTimerRemainingSec = nil
                    shouldAutoPlayWhenReady = false
                    player.pause()
                    audioPlayer?.pause()
                    isPlaying = false
                    isBuffering = false
                    if !endedFired {
                        reportProgress(finished: false, flush: true)
                    }
                    updateNowPlayingInfo()
                } else {
                    sleepTimerRemainingSec = nextRemaining
                }
            }
        } else if sleepTimerRemainingSec != nil {
            lastSleepTimerTickClock = nowClock
        }

        // Periodic progress report every 15 seconds while playing.
        if isActivelyAdvancing && (nowClock - lastProgressReportClock >= Self.progressReportIntervalSec) {
            lastProgressReportClock = nowClock
            reportProgress(finished: false)
        }
    }

    private func hasNextBuiltInItem(for currentSession: PlaySession) -> Bool {
        if currentSession.nextCard != nil {
            return true
        }
        let episodes = currentSession.episodes.isEmpty ? backgroundEpisodeQueue : currentSession.episodes
        if let idx = episodes.firstIndex(where: { $0.index == currentSession.currentEpisodeIndex }),
           idx + 1 < episodes.count
        {
            return true
        }
        return false
    }

    private func hasPreviousBuiltInItem(for currentSession: PlaySession) -> Bool {
        let episodes = currentSession.episodes.isEmpty ? backgroundEpisodeQueue : currentSession.episodes
        if let idx = episodes.firstIndex(where: { $0.index == currentSession.currentEpisodeIndex }),
           idx > 0
        {
            return true
        }
        return false
    }

    private func handlePlaybackEnded(triggeredBySkipOutro: Bool = false) {
        guard !endedFired else { return }
        endedFired = true
        if let currentSession = session, currentSession.isLive {
            audioPlayer?.pause()
            if shouldAutoPlayWhenReady {
                handleTransientPlaybackFailure(
                    error: player.currentItem?.error,
                    fallbackMessage: "直播流连接中断，可尝试重试或使用外部播放器打开",
                    sessionId: currentSession.sessionId,
                    generation: playGeneration
                )
            }
            return
        }
        if triggeredBySkipOutro {
            shouldAutoPlayWhenReady = false
            player.pause()
            isPlaying = false
            isBuffering = false
        }
        audioPlayer?.pause()
        reportProgress(finished: true, flush: true)

        if sleepAfterCurrentTrack {
            sleepAfterCurrentTrack = false
            shouldAutoPlayWhenReady = false
            player.pause()
            isPlaying = false
            isBuffering = false
            updateNowPlayingInfo()
            return
        }

        // Collection sessions advance automatically across episodes even when `autoNext` is disabled.
        if let currentSession = session,
           currentSession.isCollectionSession,
           let nextIndex = Self.nextEpisodeIndex(in: currentSession)
        {
            scheduleEpisode(nextIndex, automatic: true)
            return
        }

        if let onPlaybackEnded {
            onPlaybackEnded()
            return
        }

        if let currentSession = session,
           Self.shouldAutoAdvanceEpisodeAfterEnd(session: currentSession, autoNext: currentSettings.autoNext),
           let nextIndex = Self.nextEpisodeIndex(in: currentSession)
        {
            scheduleEpisode(nextIndex, automatic: true)
            return
        }

        // Background audio auto-next continues seamlessly even after `AudioPlayerStage` is dismissed.
        if isAudioBackgroundActive && currentSettings.autoNext {
            advanceBackgroundEpisode(delta: 1, automatic: true)
        }
    }

    @discardableResult
    private func reportProgress(finished: Bool, flush: Bool = false) -> Task<Void, Never>? {
        guard let currentSession = session, !currentSession.isLive else { return nil }
        let pos = max(0, Int(currentTimeSec))
        let dur = max(0, Int(durationSec > 0 ? durationSec : Double(currentSession.durationSec)))

        var card = currentCard ?? MediaCard(source: currentSession.source, id: currentSession.id)
        if !currentSession.title.isEmpty { card.title = currentSession.title }
        if !currentSession.subtitle.isEmpty { card.subtitle = currentSession.subtitle }
        if !currentSession.author.isEmpty { card.author = currentSession.author }
        if !currentSession.cover.isEmpty { card.cover = currentSession.cover }
        card.isLive = currentSession.isLive
        card.isVertical = currentSession.isVertical
        card.durationSec = dur
        card.progressSec = pos
        if !currentSession.episodes.isEmpty {
            card.episode = currentSession.currentEpisodeIndex + 1
            card.totalEpisodes = currentSession.episodes.count
        }

        let epIndex = currentSession.episodes.isEmpty
            ? (lastRequest?.episodeIndex ?? 0)
            : currentSession.currentEpisodeIndex
        let epRef = currentSession.episodes.first(where: { $0.index == currentSession.currentEpisodeIndex })?.ref ?? 0

        let report = ProgressReport(
            sessionId: currentSession.sessionId,
            source: currentSession.source,
            id: currentSession.id,
            episodeIndex: epIndex,
            episodeId: currentSession.hongguoEpisode?.id,
            ref: epRef,
            positionSec: pos,
            durationSec: dur,
            finished: finished,
            flush: flush,
            card: card
        )

        let apiClient = client
        let onFlushed = flush && report.source == .hongguo ? onHongguoProgressFlushed : nil
        return Task {
            guard (try? await apiClient.reportProgress(report)) != nil else { return }
            await onFlushed?()
        }
    }

    // MARK: - PiP Delegate Bridge

    private final class PiPDelegateBridge: NSObject, AVPictureInPictureControllerDelegate {
        weak var owner: PlaybackController?

        init(owner: PlaybackController) {
            self.owner = owner
        }

        func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            let pipID = ObjectIdentifier(pictureInPictureController)
            Task { @MainActor [weak self] in
                guard let owner = self?.owner else { return }
                guard let currentPiP = owner.pipController, ObjectIdentifier(currentPiP) == pipID else { return }
                owner.isRestoringFromPiP = false
                owner.isPiPActive = true
            }
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            let pipID = ObjectIdentifier(pictureInPictureController)
            Task { @MainActor [weak self] in
                guard let owner = self?.owner else { return }
                if let retiring = owner.retiringPiPController, ObjectIdentifier(retiring) == pipID {
                    owner.cleanupRetiringPiPController()
                    owner.isRestoringFromPiP = false
                    owner.isPiPActive = owner.pipController?.isPictureInPictureActive ?? false
                    owner.onPiPStateEndedOrFailedInBackground?()
                    return
                }
                guard let currentPiP = owner.pipController, ObjectIdentifier(currentPiP) == pipID else { return }
                let wasRestoring = owner.isRestoringFromPiP
                owner.isRestoringFromPiP = false
                owner.isPiPActive = false
                owner.onPiPStateEndedOrFailedInBackground?()
                if !wasRestoring {
                    owner.onPiPStoppedWhileOffStage?()
                    // If the off-stage callback did not tear down the controller (e.g., audio background mode),
                    // still release the orphaned detached `AVPlayerLayer` so it never leaks.
                    if let activePiP = owner.pipController,
                       ObjectIdentifier(activePiP) == pipID,
                       (owner.activeSurfaceOwnerID == nil || activePiP.playerLayer.superlayer == nil)
                    {
                        owner.cleanupDetachedPiPController(activePiP)
                    }
                }
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            failedToStartPictureInPictureWithError error: Error
        ) {
            let pipID = ObjectIdentifier(pictureInPictureController)
            Task { @MainActor [weak self] in
                guard let owner = self?.owner else { return }
                if let retiring = owner.retiringPiPController, ObjectIdentifier(retiring) == pipID {
                    owner.cleanupRetiringPiPController()
                    return
                }
                guard let currentPiP = owner.pipController, ObjectIdentifier(currentPiP) == pipID else { return }
                owner.isRestoringFromPiP = false
                owner.isPiPActive = false
                owner.onPiPStateEndedOrFailedInBackground?()
            }
        }

        private struct UncheckedCompletionBox: @unchecked Sendable {
            let invoke: (Bool) -> Void
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
        ) {
            let owner = self.owner
            let pipID = ObjectIdentifier(pictureInPictureController)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    if let currentPiP = owner?.pipController, ObjectIdentifier(currentPiP) == pipID {
                        owner?.isRestoringFromPiP = true
                        owner?.onPiPRestoreRequested?()
                    }
                }
                completionHandler(true)
            } else {
                let box = UncheckedCompletionBox(invoke: completionHandler)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if let currentPiP = owner?.pipController, ObjectIdentifier(currentPiP) == pipID {
                            owner?.isRestoringFromPiP = true
                            owner?.onPiPRestoreRequested?()
                        }
                    }
                    box.invoke(true)
                }
            }
        }
    }

    // MARK: - Non-isolated Observer Cleanup Bag

    private final class ObserverBag {
        private var notificationTokens: [NSObjectProtocol] = []
        private var itemNotificationTokens: [NSObjectProtocol] = []
        private var playerObservations: [NSKeyValueObservation] = []
        private var itemObservations: [NSKeyValueObservation] = []
        private var audioItemObservation: NSKeyValueObservation?
        private var remoteTargets: [(MPRemoteCommand, Any)] = []
        private var periodicObserver: Any?
        private weak var periodicPlayer: AVPlayer?

        func addNotificationToken(_ token: NSObjectProtocol) {
            notificationTokens.append(token)
        }

        func addItemNotificationToken(_ token: NSObjectProtocol) {
            itemNotificationTokens.append(token)
        }

        func clearPlayerObservers() {
            playerObservations.forEach { $0.invalidate() }
            playerObservations.removeAll()
        }

        func addPlayerObservation(_ observation: NSKeyValueObservation) {
            playerObservations.append(observation)
        }

        func addItemObservation(_ observation: NSKeyValueObservation) {
            itemObservations.append(observation)
        }

        func setAudioItemObservation(_ observation: NSKeyValueObservation) {
            audioItemObservation?.invalidate()
            audioItemObservation = observation
        }

        func clearAudioItemObservation() {
            audioItemObservation?.invalidate()
            audioItemObservation = nil
        }

        func clearItemObservers() {
            itemObservations.forEach { $0.invalidate() }
            itemObservations.removeAll()
            itemNotificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
            itemNotificationTokens.removeAll()
        }

        func addRemoteCommand(_ command: MPRemoteCommand, target: Any) {
            remoteTargets.append((command, target))
        }

        func setPeriodicObserver(_ token: Any, player: AVPlayer) {
            clearPeriodicObserver(on: player)
            periodicObserver = token
            periodicPlayer = player
        }

        func clearPeriodicObserver(on player: AVPlayer?) {
            if let token = periodicObserver {
                (player ?? periodicPlayer)?.removeTimeObserver(token)
                periodicObserver = nil
                periodicPlayer = nil
            }
        }

        func teardown() {
            clearPeriodicObserver(on: periodicPlayer)
            clearItemObservers()
            clearAudioItemObservation()
            clearPlayerObservers()
            notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
            notificationTokens.removeAll()
            for (command, target) in remoteTargets {
                command.removeTarget(target)
            }
            remoteTargets.removeAll()
        }

        deinit {
            teardown()
        }
    }
}
