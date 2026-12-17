import Foundation
import SwiftUI

/// A single timed subtitle cue; bilingual cues place the primary language in `primary`
/// and the translation/secondary line in `secondary`.
public struct SubtitleCue: Equatable, Identifiable, Sendable {
    public let id: Int
    public let startSec: Double
    public let endSec: Double
    public let primary: String
    public let secondary: String
    public let isBilingual: Bool

    public init(
        id: Int,
        startSec: Double,
        endSec: Double,
        primary: String,
        secondary: String = "",
        isBilingual: Bool = false
    ) {
        self.id = id
        self.startSec = startSec
        self.endSec = endSec
        self.primary = primary
        self.secondary = secondary
        self.isBilingual = isBilingual
    }
}

/// Pure Swift parser for WebVTT and SRT subtitle streams served by `/api/v1/subtitle`.
public enum SubtitleParser {
    private static let timingRegex: NSRegularExpression = {
        let pattern = #"((?:\d+:)?\d{1,2}:\d{2}(?:[.,]\d{1,3})?)\s*-->\s*((?:\d+:)?\d{1,2}:\d{2}(?:[.,]\d{1,3})?)"#
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    private static let tagRegex: NSRegularExpression = {
        let pattern = #"<[^>]+>|\{\\[^}]*\}"#
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    private static let numericEntityRegex: NSRegularExpression = {
        let pattern = #"&#(?:[xX]([0-9a-fA-F]{1,6})|(\d{1,7}));"#
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    private static let blockSeparatorRegex: NSRegularExpression = {
        return try! NSRegularExpression(pattern: #"\n[ \t]*\n+"#, options: [])
    }()

    /// Parses WebVTT or SRT text into time-sorted `SubtitleCue` entries.
    /// Multi-line cues are only split into `(primary, secondary)` when `isBilingualTrack` is true
    /// or when the lines form a CJK/East-Asian + Latin dual-language pair, ensuring monolingual
    /// wrapped 2-line captions are never truncated when bilingual mode is turned off.
    public static func parse(_ text: String, isBilingualTrack: Bool = false) -> [SubtitleCue] {
        guard !text.isEmpty, !Task.isCancelled else { return [] }

        var normalized = text
        if normalized.hasPrefix("\u{FEFF}") {
            normalized.removeFirst()
        }
        normalized = normalized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var cues: [SubtitleCue] = []
        var needsSort = false
        enumerateBlocks(in: normalized) { block in
            let lines = block.components(separatedBy: "\n")
            var matchedTiming: (index: Int, startSec: Double, endSec: Double)?
            for (idx, line) in lines.enumerated() {
                if Task.isCancelled { return }
                if let timing = matchTiming(in: line) {
                    matchedTiming = (idx, timing.startSec, timing.endSec)
                    break
                }
            }
            guard let timing = matchedTiming,
                  timing.endSec > timing.startSec
            else {
                return
            }
            let timingIndex = timing.index

            var bodyLines: [String] = []
            for line in lines.dropFirst(timingIndex + 1) {
                if Task.isCancelled { return }
                bodyLines.append(contentsOf: cleanCueLines(line))
            }
            guard let firstLine = bodyLines.first else { return }

            let primary: String
            let secondary: String
            let isBilingualCue: Bool

            if bodyLines.count > 1 {
                let restLines = bodyLines.dropFirst().joined(separator: "\n")
                if isBilingualTrack || isDualLanguagePair(firstLine, restLines) {
                    primary = firstLine
                    secondary = restLines
                    isBilingualCue = true
                } else {
                    // Monolingual caption wrapped across multiple lines: keep intact in `primary`.
                    primary = bodyLines.joined(separator: "\n")
                    secondary = ""
                    isBilingualCue = false
                }
            } else {
                primary = firstLine
                secondary = ""
                isBilingualCue = false
            }

            if let last = cues.last, last.startSec > timing.startSec { needsSort = true }
            cues.append(SubtitleCue(
                id: cues.count,
                startSec: timing.startSec,
                endSec: timing.endSec,
                primary: primary,
                secondary: secondary,
                isBilingual: isBilingualCue
            ))
        }

        guard !Task.isCancelled else { return [] }
        // 通常文件已按时间排列，只有乱序时才需要排序并重编连续编号。
        guard needsSort else { return cues }
        cues.sort { lhs, rhs in
            if lhs.startSec != rhs.startSec {
                return lhs.startSec < rhs.startSec
            }
            return lhs.id < rhs.id
        }

        for idx in cues.indices {
            if Task.isCancelled { return [] }
            let item = cues[idx]
            guard item.id != idx else { continue }
            cues[idx] = SubtitleCue(
                id: idx,
                startSec: item.startSec,
                endSec: item.endSec,
                primary: item.primary,
                secondary: item.secondary,
                isBilingual: item.isBilingual
            )
        }
        return cues
    }

    /// Parses `HH:MM:SS.mmm`, `HH:MM:SS,mmm`, `HH:MM:SS`, `MM:SS.mmm`, `MM:SS,mmm`, or `MM:SS` into seconds.
    public static func parseTimestamp(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let dotParts = trimmed.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let clockPart = dotParts.first, !clockPart.isEmpty else { return nil }

        let segments = clockPart.split(separator: ":")
        guard segments.count == 2 || segments.count == 3 else { return nil }

        var totalSeconds: Double = 0
        for segment in segments {
            guard let value = Double(segment), value >= 0 else { return nil }
            totalSeconds = totalSeconds * 60.0 + value
        }

        if dotParts.count == 2 {
            let fracStr = String(dotParts[1])
            let padded = fracStr.padding(toLength: 3, withPad: "0", startingAt: 0)
            let prefix3 = String(padded.prefix(3))
            guard let millis = Double(prefix3), millis >= 0 else { return nil }
            totalSeconds += millis / 1000.0
        }

        return totalSeconds
    }

    /// Finds ALL active overlapping cues at `timeSec` in a time-sorted `cues` array using binary search,
    /// returned in chronological order.
    public static func activeCues(in cues: [SubtitleCue], at timeSec: Double) -> [SubtitleCue] {
        guard !cues.isEmpty, timeSec.isFinite, timeSec >= 0 else { return [] }

        // Find the rightmost index where cues[idx].startSec <= timeSec.
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].startSec <= timeSec {
                low = mid + 1
            } else {
                high = mid
            }
        }

        let startIndex = low - 1
        guard startIndex >= 0 else { return [] }

        // Scan backward across an overlap window to gather all simultaneous cues (dialog + signs/notes).
        let lowerBound = max(0, startIndex - 128)
        var matched: [SubtitleCue] = []
        var idx = startIndex
        while idx >= lowerBound {
            let cue = cues[idx]
            if timeSec >= cue.startSec && timeSec < cue.endSec {
                matched.append(cue)
            }
            idx -= 1
        }
        return matched.reversed()
    }

    // MARK: - Private Helpers

    /// Detects a dual-language CJK/East-Asian + Latin subtitle pair (e.g., Chinese + English).
    private static func isDualLanguagePair(_ first: String, _ second: String) -> Bool {
        let firstEA = containsEastAsianScript(first)
        let secondEA = containsEastAsianScript(second)
        if firstEA && !secondEA && containsLatinLetters(second) {
            return true
        }
        if !firstEA && containsLatinLetters(first) && secondEA {
            return true
        }
        return false
    }

    private static func containsEastAsianScript(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
                || (0x20000...0x2A6DF).contains(v)
            {
                return true
            }
        }
        return false
    }

    private static func containsLatinLetters(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x41...0x5A).contains(v)
                || (0x61...0x7A).contains(v)
                || (0x00C0...0x024F).contains(v)
            {
                return true
            }
        }
        return false
    }

    private static func enumerateBlocks(in text: String, _ consume: @escaping (String) -> Void) {
        guard !Task.isCancelled else { return }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        var currentStart = 0
        // 仅保留当前块的临时对象。长时间没有分隔符时也通过进度回调响应取消。
        blockSeparatorRegex.enumerateMatches(in: text, options: .reportProgress, range: range) { match, _, stop in
            guard !Task.isCancelled else {
                stop.pointee = true
                return
            }
            guard let match else { return }
            let blockRange = NSRange(location: currentStart, length: match.range.location - currentStart)
            autoreleasepool { consume(nsText.substring(with: blockRange)) }
            if Task.isCancelled { stop.pointee = true }
            currentStart = NSMaxRange(match.range)
        }
        if !Task.isCancelled, currentStart < nsText.length {
            consume(nsText.substring(from: currentStart))
        }
    }

    private static func matchTiming(in line: String) -> (startSec: Double, endSec: Double)? {
        let nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)
        guard let match = timingRegex.firstMatch(in: line, options: [], range: range),
              match.numberOfRanges >= 3
        else {
            return nil
        }

        let startRaw = nsLine.substring(with: match.range(at: 1))
        let endRaw = nsLine.substring(with: match.range(at: 2))
        guard let startSec = parseTimestamp(startRaw),
              let endSec = parseTimestamp(endRaw)
        else {
            return nil
        }
        return (startSec, endSec)
    }

    private static func cleanCueLines(_ line: String) -> [String] {
        let nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)
        let stripped = tagRegex.stringByReplacingMatches(in: line, options: [], range: range, withTemplate: "")
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: "\u{00A0}")
        let decoded = decodeHTMLEntities(stripped)
        return decoded
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }

        // First decode numeric character references: decimal (&#34;) and hex (&#x27;).
        var result = text
        let nsText = result as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = numericEntityRegex.matches(in: result, options: [], range: fullRange)
        if !matches.isEmpty {
            let mutable = NSMutableString(string: result)
            for match in matches.reversed() {
                let hexRange = match.range(at: 1)
                let decRange = match.range(at: 2)
                var codePoint: UInt32?
                if hexRange.location != NSNotFound {
                    let hexStr = nsText.substring(with: hexRange)
                    codePoint = UInt32(hexStr, radix: 16)
                } else if decRange.location != NSNotFound {
                    let decStr = nsText.substring(with: decRange)
                    codePoint = UInt32(decStr, radix: 10)
                }
                if let cp = codePoint, let scalar = UnicodeScalar(cp) {
                    mutable.replaceCharacters(in: match.range, with: String(scalar))
                }
            }
            result = mutable as String
        }

        // Decode named entities with `&amp;` last to prevent double-unescaping.
        return result
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// Renders all active (including overlapping) subtitle cues over video stages with bilingual toggle,
/// font scaling, and 10Hz live `AVPlayer` time tracking when playing.
public struct SubtitleOverlay: View {
    public let cues: [SubtitleCue]
    public let currentTimeSec: Double
    public let enabled: Bool
    public let bilingual: Bool
    public let isBilingualTrack: Bool
    public let fontScale: Double
    public var bottomPadding: CGFloat
    public var horizontalPadding: CGFloat
    public var isPlaying: Bool
    public var progressState: PlaybackProgressState?
    public var timeProvider: (() -> Double)?

    public init(
        cues: [SubtitleCue],
        currentTimeSec: Double,
        enabled: Bool = true,
        bilingual: Bool = true,
        isBilingualTrack: Bool = false,
        fontScale: Double = 1.0,
        bottomPadding: CGFloat = 18,
        horizontalPadding: CGFloat = 20,
        isPlaying: Bool = false,
        progressState: PlaybackProgressState? = nil,
        timeProvider: (() -> Double)? = nil
    ) {
        self.cues = cues
        self.currentTimeSec = currentTimeSec
        self.enabled = enabled
        self.bilingual = bilingual
        self.isBilingualTrack = isBilingualTrack
        self.fontScale = fontScale
        self.bottomPadding = bottomPadding
        self.horizontalPadding = horizontalPadding
        self.isPlaying = isPlaying
        self.progressState = progressState
        self.timeProvider = timeProvider
    }

    public var body: some View {
        if enabled && !cues.isEmpty {
            if isPlaying, let timeProvider {
                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                    subtitleStack(at: timeProvider())
                }
            } else if let progressState {
                PausedSubtitleProgressObserver(progressState: progressState) { timeSec in
                    subtitleStack(at: timeSec)
                }
            } else {
                subtitleStack(at: currentTimeSec)
            }
        }
    }

    private func subtitleStack(at timeSec: Double) -> some View {
        let active = SubtitleParser.activeCues(in: cues, at: timeSec)
        let clampedScale = CGFloat(DuoPlaybackLimits.clamp(fontScale, to: DuoPlaybackLimits.subtitleSize))

        return VStack {
            Spacer(minLength: 0)
            if !active.isEmpty {
                VStack(spacing: 6) {
                    ForEach(active) { cue in
                        let suppressSecondary = !bilingual && (isBilingualTrack || cue.isBilingual)
                        VStack(spacing: 4) {
                            Text(cue.primary)
                                .font(.system(size: 16 * clampedScale, weight: .semibold))
                                .foregroundStyle(Color.white)
                                .multilineTextAlignment(.center)
                                .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)

                            if !cue.secondary.isEmpty && !suppressSecondary {
                                Text(cue.secondary)
                                    .font(.system(size: 13.5 * clampedScale, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.88))
                                    .multilineTextAlignment(.center)
                                    .shadow(color: .black.opacity(0.85), radius: 2, x: 0, y: 1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.black.opacity(0.66))
                        )
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.bottom, bottomPadding)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 0.12), value: active.map(\.id))
    }
}

/// Observes `PlaybackProgressState` ONLY while paused so scrubbing updates subtitles immediately
/// without causing 4Hz SwiftUI re-renders on the parent player stages.
private struct PausedSubtitleProgressObserver<Content: View>: View {
    @ObservedObject var progressState: PlaybackProgressState
    let content: (Double) -> Content

    var body: some View {
        content(progressState.currentTimeSec)
    }
}
