import Foundation

/// Preferences are distinct from the last explicit connection intent.
/// Older settings used a single boolean for all three meanings.
public struct HarborProxyConnectionPreferences: Equatable, Sendable {
    public let resume: Bool
    public let intended: Bool
    public let keepOnQuit: Bool

    public init(legacyResume: Bool?, intended: Bool?, keepOnQuit: Bool?, hasOwnedProxy: Bool) {
        self.resume = legacyResume ?? true
        self.intended = intended ?? legacyResume ?? hasOwnedProxy
        self.keepOnQuit = keepOnQuit ?? true
    }

    public var shouldResume: Bool { resume && intended }
}

/// User-selected connection handling on an explicit Selector change.
public enum HarborProxySwitchMode: String, Codable, Sendable, CaseIterable {
    case immediate
    case smooth
}

/// Direct mode preserves the resident listeners and explicit proxy rules.
public enum HarborProxyRoutingMode: String, Codable, Sendable, CaseIterable {
    case rules
    case global
    case direct

    public var title: String {
        switch self {
        case .rules: "规则"
        case .global: "全局"
        case .direct: "直连"
        }
    }
}

package enum HarborProxyAutomaticScope: Codable, Hashable, Sendable {
    case all
    case favorites
    case subscription(String)

    package func includes(_ node: HarborProxyNode, favorites: Set<String>) -> Bool {
        switch self {
        case .all: true
        case .favorites: favorites.contains(node.id)
        case .subscription(let id): node.subscriptionID == id
        }
    }
}
