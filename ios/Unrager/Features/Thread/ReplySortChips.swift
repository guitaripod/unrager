import UIKit
import UnragerKit

/// The chips over a thread's replies: the orders X can put the whole
/// conversation in, the one on screen filled in.
extension ReplySort {
    static var chips: [LensChip] {
        allCases.map { LensChip(id: $0.rawValue, title: $0.title, count: nil, tint: $0.tint) }
    }

    var title: String {
        switch self {
        case .top: return "Top"
        case .newest: return "Newest"
        case .liked: return "Most liked"
        }
    }

    /// What VoiceOver says once the replies have taken the order.
    var announcement: String {
        switch self {
        case .top: return "Top replies first"
        case .newest: return "Newest replies first"
        case .liked: return "Most liked replies first"
        }
    }

    private var tint: UIColor {
        self == .liked ? DesignSystem.Color.like : DesignSystem.Color.accent
    }
}
