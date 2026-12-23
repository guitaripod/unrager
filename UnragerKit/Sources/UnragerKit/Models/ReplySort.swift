import Foundation

/// The order a conversation's replies come in. X ranks the whole conversation,
/// not only the replies already read, and every reply keeps the answers under
/// it whatever the order.
public enum ReplySort: String, CaseIterable, Codable, Sendable {
    case top, newest, liked

    /// The fewest separate conversations under a post worth putting in order.
    public static let fewestBranches = 3
}

/// One order of a conversation's replies, as far as it has been read.
public struct ReplyList: Equatable, Sendable {
    public private(set) var ids: [String]
    public private(set) var cursor: String?
    /// Whether X has nothing more to send in this order.
    public private(set) var isComplete: Bool

    public init(ids: [String] = [], cursor: String? = nil, isComplete: Bool = false) {
        self.ids = ids
        self.cursor = cursor
        self.isComplete = isComplete
    }

    /// Takes in the page `cursor` leads on from. The order is complete once X
    /// hands out no further cursor, or answers one with nothing new.
    public mutating func append(_ page: [String], cursor: String?) {
        var seen = Set(ids)
        let added = page.filter { seen.insert($0).inserted }
        isComplete = cursor == nil || (added.isEmpty && !ids.isEmpty)
        ids += added
        self.cursor = cursor
    }

    public mutating func remove(_ id: String) {
        ids.removeAll { $0 == id }
    }
}

/// Puts replies in order on the device: when the whole conversation is already
/// in hand, or when the server is too old to ask X for the order.
public enum ReplyBranches {
    /// The replies split into the separate conversations under the post: each
    /// opens with a reply whose parent isn't among those before it, and carries
    /// the answers under it in the order they came.
    public static func split(_ replies: [Tweet]) -> [[Tweet]] {
        var branches: [[Tweet]] = []
        var branchOf: [String: Int] = [:]
        for reply in replies {
            if let parent = reply.inReplyToTweetID, let branch = branchOf[parent] {
                branches[branch].append(reply)
                branchOf[reply.restID] = branch
            } else {
                branchOf[reply.restID] = branches.count
                branches.append([reply])
            }
        }
        return branches
    }

    /// The replies with their conversations ordered by the reply that opens
    /// each, equal ones left as they came. `top` is X's own ranking, which only
    /// X can work out, so it changes nothing.
    public static func sorted(_ replies: [Tweet], by sort: ReplySort) -> [Tweet] {
        guard sort != .top else { return replies }
        return split(replies).enumerated().sorted { a, b in
            guard let first = a.element.first, let second = b.element.first else { return a.offset < b.offset }
            switch sort {
            case .newest where first.createdAt != second.createdAt: return first.createdAt > second.createdAt
            case .liked where first.likeCount != second.likeCount: return first.likeCount > second.likeCount
            default: return a.offset < b.offset
            }
        }.flatMap(\.element)
    }
}
