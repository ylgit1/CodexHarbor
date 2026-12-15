import Foundation

/// Aggregate request telemetry when it changes, independently of proxy status updates.
package struct WorkbenchSummary: Equatable, Sendable {
    package struct Series: Equatable, Sendable {
        package let labels: [String]
        package var counts: [Int]
        package var tokens: Int?
    }

    package private(set) var week: Series
    package private(set) var today: Series
    package private(set) var latestRequest: ConnectionActivityEvent?
    package private(set) var changes: [ConnectionActivityEvent]

    package init(events: [ConnectionActivityEvent], records: [CodexTokenUsageRecord],
                 kind: CodexConnectionKind?, profileID: UUID?,
                 now: Date = .now, calendar: Calendar = .current) {
        let midnight = calendar.startOfDay(for: now)
        let dates = (-6...0).map { calendar.date(byAdding: .day, value: $0, to: midnight) ?? midnight }
        let labels = dates.dropLast().map {
            "\(calendar.component(.month, from: $0))/\(calendar.component(.day, from: $0))"
        } + ["今天"]
        week = Series(labels: labels, counts: Array(repeating: 0, count: 7))
        // Only draw elapsed hours. Repeated hours on a DST transition share a bucket.
        let hour = calendar.component(.hour, from: now)
        today = Series(labels: (0..<24).map { String(format: "%02d:00", $0) },
                       counts: Array(repeating: 0, count: hour + 1))
        changes = []
        var turnDates: [String: Date] = [:]
        for event in events where event.timestamp <= now {
            switch event.kind {
            case .codexRequest:
                if let profileID, kind == event.connectionKind, event.profileID == profileID,
                   event.timestamp > (latestRequest?.timestamp ?? .distantPast) {
                    latestRequest = event
                }
                guard let day = dates.lastIndex(where: { $0 <= event.timestamp }) else { continue }
                week.counts[day] += 1
                if day == 6 {
                    let requestHour = calendar.component(.hour, from: event.timestamp)
                    today.counts[min(hour, requestHour)] += 1
                }
                if let id = event.sourceID {
                    turnDates[id] = max(turnDates[id] ?? .distantPast, event.timestamp)
                }
            case .connectionSwitch, .profileCreate, .codexReload:
                let index = changes.firstIndex { $0.timestamp < event.timestamp } ?? changes.count
                if index < 3 {
                    changes.insert(event, at: index)
                    if changes.count > 3 { changes.removeLast() }
                }
            default: continue
            }
        }
        // A request without a matching turn has unknown usage, not zero tokens.
        for record in records {
            guard let date = turnDates.removeValue(forKey: record.id) else { continue }
            week.tokens = (week.tokens ?? 0) + record.totalTokens
            if date >= midnight { today.tokens = (today.tokens ?? 0) + record.totalTokens }
        }
    }
}

package enum WorkbenchNodes {
    /// Only opaque catalog identifiers are stored, inside the existing encrypted proxy state.
    package static func recent(_ ids: [String], replacing replacements: [String: String] = [:],
                               valid: Set<String>? = nil) -> [String] {
        var seen = Set<String>()
        var result = [String]()
        for id in ids {
            let current = replacements[id] ?? id
            guard valid?.contains(current) != false, seen.insert(current).inserted else { continue }
            result.append(current)
            if result.count == 12 { break }
        }
        return result
    }

    package static func groups(nodes: [HarborProxyNode], favorites: Set<String>, recentIDs: [String],
                               activeID: String?) -> (favorites: [HarborProxyNode], recent: [HarborProxyNode]) {
        let order = recent([activeID].compactMap { $0 } + recentIDs)
        let recentSet = Set(order)
        let byID = Dictionary(nodes.lazy.filter { recentSet.contains($0.id) }.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        let favoriteNodes = nodes.filter { favorites.contains($0.id) }
        let preferred = [activeID].compactMap { $0 }
        let pinned = HarborProxyNodeDeduplication.onePerAddress(favoriteNodes, prioritizing: preferred)
        let history = HarborProxyNodeDeduplication.onePerAddress(order.compactMap { byID[$0] })
        let current = pinned.filter { $0.id == activeID }
        return (Array((current + pinned.filter { $0.id != activeID }).prefix(4)), Array(history.prefix(4)))
    }
}
