// 源自 MyDouyin mobile-v0.4.0（Apache-2.0），已适配 DuoFlow 的接口、音频会话和设置。
import Foundation

protocol AudioWireValue: Codable, Hashable {
    init()
}

extension String: AudioWireValue {}
extension Int: AudioWireValue {}
extension Int64: AudioWireValue {}
extension Double: AudioWireValue {}
extension Bool: AudioWireValue {}
extension Array: AudioWireValue where Element: Codable & Hashable {}
extension Dictionary: AudioWireValue where Key == String, Value: Codable & Hashable {}

@propertyWrapper
struct AudioDefault<Value: AudioWireValue & Sendable>: Codable, Sendable, Hashable {
    var wrappedValue: Value

    init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = container.decodeNil() ? Value() : try container.decode(Value.self)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode<Value: AudioWireValue & Sendable>(_ type: AudioDefault<Value>.Type, forKey key: Key) throws -> AudioDefault<Value> {
        try decodeIfPresent(type, forKey: key) ?? AudioDefault(wrappedValue: Value())
    }
}

struct CoreFanqieAudioTone: Codable, Sendable, Hashable {
    @AudioDefault var id: Int64 = 0
    @AudioDefault var title: String = ""
    @AudioDefault var displayName: String = ""
    @AudioDefault var description: String = ""
    @AudioDefault var badge: String = ""
    @AudioDefault var multiTone: Bool = false
    @AudioDefault var gender: Int = 0

    var displayLabel: String {
        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDisplay.isEmpty { return trimmedDisplay }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? "音色 \(id)" : trimmedTitle
    }
}

struct CoreFanqieAudioTones: Codable, Sendable, Hashable {
    @AudioDefault var bookId: String = ""
    @AudioDefault var defaultToneId: Int64 = 0
    @AudioDefault var ttsStatus: String = ""
    @AudioDefault var tones: [CoreFanqieAudioTone] = []
}

struct CoreFanqieAudioPlay: Codable, Sendable, Hashable {
    @AudioDefault var sessionId: String = ""
    @AudioDefault var bookId: String = ""
    @AudioDefault var itemId: String = ""
    @AudioDefault var toneId: Int64 = 0
    @AudioDefault var toneTitle: String = ""
    @AudioDefault var streamUrl: String = ""
    @AudioDefault var durationMs: Int64 = 0
    @AudioDefault var codec: String = ""
    @AudioDefault var bitrate: Int = 0
    @AudioDefault var size: Int64 = 0
    var expiresAt: String? = nil
}

struct CoreFanqieAudioStreamRequest: Codable, Sendable, Hashable {
    @AudioDefault var sessionId: String = ""
    var bookId: String
    var itemId: String
    @AudioDefault var toneId: Int64 = 0
    @AudioDefault var taskId: String = ""
    @AudioDefault var isLocalBook: Bool = false
    @AudioDefault var blockReaderSentencePart: Bool = false
}

struct CoreFanqieAudioStreamSegment: Codable, Sendable, Hashable {
    @AudioDefault var partNo: Int = 0
    @AudioDefault var sentenceIndex: Int = 0
    @AudioDefault var durationMs: Int64 = 0
    @AudioDefault var predictDurationMs: Int64 = 0
    @AudioDefault var streamUrl: String = ""
    @AudioDefault var paraIndex: Int = 0
    @AudioDefault var hasParaIndex: Bool = false
    @AudioDefault var startOffset: Int = 0
    @AudioDefault var endOffset: Int = 0
    @AudioDefault var text: String = ""
}

struct CoreFanqieAudioStream: Codable, Sendable, Hashable {
    @AudioDefault var sessionId: String = ""
    @AudioDefault var bookId: String = ""
    @AudioDefault var itemId: String = ""
    @AudioDefault var toneId: Int64 = 0
    @AudioDefault var toneTitle: String = ""
    var offAudio: CoreFanqieAudioPlay? = nil
    @AudioDefault var taskId: String = ""
    @AudioDefault var segments: [CoreFanqieAudioStreamSegment] = []
    @AudioDefault var isEnd: Bool = false
    @AudioDefault var status: Int = 0
    @AudioDefault var reqGapMs: Int = 0
    @AudioDefault var predictDurationMs: Int64 = 0
    @AudioDefault var startSentenceIndex: Int = 0
    @AudioDefault var notSupportAudioSync: Bool = false
}
