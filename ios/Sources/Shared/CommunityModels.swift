import Foundation

public struct CommentSubmission: Encodable, Sendable {
    let id: String
    let text: String
    let replyId: String?
    let replyToReplyId: String?
}

public struct EmotePackage: Decodable, Sendable {
    public struct Emote: Decodable, Sendable {
        let text: String
        let url: String?
    }
    let title: String
    let emotes: [Emote]?
}

extension PlaySession {
    var hongguoEpisode: Episode? {
        guard source == .hongguo else { return nil }
        return episodes.first { $0.index == currentEpisodeIndex && !$0.id.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    func discussionID(episode: Bool) -> String {
        if episode, let ep = hongguoEpisode { return id + ":" + ep.id }
        return commentTargetId
    }
}
