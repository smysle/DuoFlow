import Foundation

/// Scheme B's 6 top-level mode groups mirroring `tv/android/.../ModeGroups.kt`.
public enum ModeGroup: String, CaseIterable, Identifiable, Sendable {
    case shortVideo = "short_video"
    case hongguo = "hongguo"
    case videoCommunity = "video_community"
    case vodDrama = "vod_drama"
    case liveHub = "live_hub"
    case readListen = "read_listen"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .shortVideo: return "短视频"
        case .hongguo: return "红果短剧"
        case .videoCommunity: return "视频社区"
        case .vodDrama: return "影视剧集"
        case .liveHub: return "聚合直播"
        case .readListen: return "阅读听书"
        }
    }

    public var symbolName: String {
        switch self {
        case .shortVideo: return "play.rectangle.on.rectangle.fill"
        case .hongguo: return "film.stack.fill"
        case .videoCommunity: return "tv.fill"
        case .vodDrama: return "popcorn.fill"
        case .liveHub: return "dot.radiowaves.left.and.right"
        case .readListen: return "book.pages.fill"
        }
    }

    public var defaultModes: [CoreMode] {
        switch self {
        case .shortVideo: return [.douyin, .tiktok]
        case .hongguo: return [.hongguo]
        case .videoCommunity: return [.bili, .youtube]
        case .vodDrama: return [.renren, .tvbox, .dongpian]
        case .liveHub: return [.live]
        case .readListen: return [.fanqie, .ximalaya, .weread]
        }
    }

    public static func fromGroupId(_ raw: String) -> ModeGroup {
        ModeGroup(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .vodDrama
    }

    public static func of(_ mode: CoreMode, modeInfos: [ModeInfo] = []) -> ModeGroup {
        if let info = modeInfos.first(where: { $0.id == mode }), !info.group.isEmpty {
            return fromGroupId(info.group)
        }
        if mode == .radio {
            return .readListen
        }
        for group in ModeGroup.allCases where group.defaultModes.contains(mode) {
            return group
        }
        return .vodDrama
    }

    public func modes(modeInfos: [ModeInfo] = []) -> [CoreMode] {
        guard !modeInfos.isEmpty else { return defaultModes }
        var out: [CoreMode] = []
        for m in defaultModes where ModeGroup.of(m, modeInfos: modeInfos) == self {
            out.append(m)
        }
        for info in modeInfos where !out.contains(info.id) && ModeGroup.of(info.id, modeInfos: modeInfos) == self {
            out.append(info.id)
        }
        return out
    }

    public func visibleModes(hidden: Set<CoreMode> = [], modeInfos: [ModeInfo] = []) -> [CoreMode] {
        let all = modes(modeInfos: modeInfos)
        return hidden.isEmpty ? all : all.filter { !hidden.contains($0) }
    }

    public static func visibleGroups(hidden: Set<CoreMode> = [], modeInfos: [ModeInfo] = []) -> [ModeGroup] {
        allCases.filter { !$0.visibleModes(hidden: hidden, modeInfos: modeInfos).isEmpty }
    }

    public static func allModes(modeInfos: [ModeInfo] = []) -> [CoreMode] {
        guard !modeInfos.isEmpty else { return CoreMode.allBuiltins }
        var out = CoreMode.allBuiltins
        for info in modeInfos where !out.contains(info.id) {
            out.append(info.id)
        }
        return out
    }

    public static func symbolName(for mode: CoreMode) -> String {
        switch mode.id {
        case "douyin": return "music.note"
        case "tiktok": return "globe.americas.fill"
        case "hongguo": return "flame.fill"
        case "bili": return "play.tv.fill"
        case "youtube": return "play.rectangle.fill"
        case "renren": return "film.fill"
        case "tvbox": return "sparkles.tv.fill"
        case "dongpian": return "movieclapper.fill"
        case "live": return "antenna.radiowaves.left.and.right"
        case "fanqie": return "book.fill"
        case "weread": return "books.vertical.fill"
        case "ximalaya": return "headphones"
        case "radio": return "radio.fill"
        default: return "puzzlepiece.extension.fill"
        }
    }
}

/// Persists the last-used `CoreMode` per `ModeGroup` in UserDefaults.
public struct ModeGroupMemory: Equatable, Sendable {
    private var remembered: [ModeGroup: CoreMode]

    public init(_ remembered: [ModeGroup: CoreMode] = [:]) {
        self.remembered = remembered
    }

    public func remembering(_ mode: CoreMode, modeInfos: [ModeInfo] = []) -> ModeGroupMemory {
        let group = ModeGroup.of(mode, modeInfos: modeInfos)
        if remembered[group] == mode { return self }
        var copy = remembered
        copy[group] = mode
        return ModeGroupMemory(copy)
    }

    public func primaryMode(
        for group: ModeGroup,
        currentMode: CoreMode,
        hidden: Set<CoreMode> = [],
        modeInfos: [ModeInfo] = []
    ) -> CoreMode {
        let visible = group.visibleModes(hidden: hidden, modeInfos: modeInfos)
        let candidates = visible.isEmpty ? group.modes(modeInfos: modeInfos) : visible
        if candidates.contains(currentMode) { return currentMode }
        if let saved = remembered[group], candidates.contains(saved) { return saved }
        return candidates.first ?? .douyin
    }

    public func encode() -> String {
        ModeGroup.allCases.compactMap { group in
            remembered[group].map { "\(group.rawValue)=\($0.id)" }
        }.joined(separator: ",")
    }

    public static func decode(_ raw: String?) -> ModeGroupMemory {
        guard let raw, !raw.isEmpty else { return ModeGroupMemory() }
        var dict: [ModeGroup: CoreMode] = [:]
        for pair in raw.split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2,
                  let group = ModeGroup(rawValue: String(parts[0])),
                  !parts[1].isEmpty else { continue }
            dict[group] = CoreMode(String(parts[1]))
        }
        return ModeGroupMemory(dict)
    }
}
