import Foundation
import Testing
@testable import CodexHarborCore

@Suite("Workbench real data")
struct WorkbenchSummaryTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    @Test func bucketsAndCurrentProfile() throws {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 14)))
        let current = UUID(), other = UUID()
        let today = calendar.startOfDay(for: now)
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: today))
        let old = try #require(calendar.date(byAdding: .day, value: -7, to: today))
        func request(_ date: Date, _ profile: UUID, _ turn: String, success: Bool = true) -> ConnectionActivityEvent {
            .init(timestamp: date, connectionKind: .account, profileID: profile,
                  kind: .codexRequest, succeeded: success, sourceID: turn)
        }
        let currentRequest = request(today.addingTimeInterval(3600), current, "today", success: false)
        let events = [
            request(old, current, "outside"),
            request(yesterday, current, "yesterday"),
            currentRequest,
            request(today.addingTimeInterval(7200), other, "other"),
            request(now.addingTimeInterval(3600), current, "future")
        ]
        let records = [
            CodexTokenUsageRecord(id: "today", timestamp: currentRequest.timestamp, inputTokens: 60, outputTokens: 40, totalTokens: 100),
            CodexTokenUsageRecord(id: "yesterday", timestamp: yesterday, inputTokens: 100, outputTokens: 100, totalTokens: 200),
            CodexTokenUsageRecord(id: "outside", timestamp: old, inputTokens: 500, outputTokens: 500, totalTokens: 1000)
        ]
        let summary = WorkbenchSummary(events: events, records: records, kind: .account,
                                       profileID: current, now: now, calendar: calendar)
        #expect(summary.week.counts == [0, 0, 0, 0, 0, 1, 2])
        #expect(summary.today.counts.count == 15)
        #expect(summary.today.counts[1] == 1)
        #expect(summary.today.counts[2] == 1)
        #expect(summary.week.tokens == 300)
        #expect(summary.today.tokens == 100)
        #expect(summary.latestRequest == currentRequest)
    }

    @Test func missingTokensAndRecentChanges() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let profile = UUID()
        let events = (0..<5).map { index in
            ConnectionActivityEvent(timestamp: now.addingTimeInterval(-Double(index) * 60),
                                    connectionKind: .account, profileID: profile,
                                    kind: .connectionSwitch, succeeded: true)
        }
        let request = ConnectionActivityEvent(timestamp: now, connectionKind: .account, profileID: profile,
                                               kind: .codexRequest, succeeded: true, sourceID: "no-token")
        let summary = WorkbenchSummary(events: Array(events.reversed()) + [request], records: [],
                                       kind: .account, profileID: profile, now: now, calendar: calendar)
        #expect(summary.today.tokens == nil)
        #expect(summary.week.tokens == nil)
        #expect(summary.changes.map(\.id) == Array(events.prefix(3)).map(\.id))
        #expect(summary.today.counts.reduce(0, +) == 1)
    }

    @Test func favoritesAndHistory() {
        func node(_ id: String, host: String? = nil) -> HarborProxyNode {
            HarborProxyNode(id: id, name: id, protocolName: "vless", host: host ?? "\(id).example.com",
                            port: 443, credential: "fixture", network: "ws", security: "tls", subscriptionID: "test")
        }
        let nodes = [node("a"), node("duplicate", host: "a.example.com"), node("b"), node("c"), node("d"), node("e")]
        let groups = WorkbenchNodes.groups(nodes: nodes, favorites: Set(nodes.map(\.id)),
                                           recentIDs: ["b", "duplicate", "a", "missing", "c", "d", "e"], activeID: "a")
        #expect(groups.favorites.map(\.id) == ["a", "b", "c", "d"])
        #expect(groups.recent.map(\.id) == ["a", "b", "c", "d"])
        #expect(WorkbenchNodes.recent(["old", "b", "new", "gone"], replacing: ["old": "new"], valid: ["new", "b"]) == ["new", "b"])
        #expect(WorkbenchNodes.recent((0..<20).map(String.init)).count == 12)
    }
}
