import Foundation
import XCTest
@testable import WaidCore

final class TimeEntryTests: XCTestCase {
    var store: Store!
    let t0 = TimeRange.parseDate("2026-10-09T09:00:00Z")!

    override func setUpWithError() throws {
        store = try Store(path: ":memory:")
    }

    func testEntriesCannotOverlap() throws {
        let a = try store.createEntry(NewTimeEntry(start: t0, end: t0 + 3600, origin: .manual), now: t0 + 7200)
        XCTAssertThrowsError(try store.createEntry(NewTimeEntry(start: t0 + 1800, end: t0 + 5400, origin: .manual), now: t0 + 7200)) {
            XCTAssertTrue("\($0)".contains("#\(a.id)"), "names the conflicting entry: \($0)")
        }
        // Touching is fine.
        let b = try store.createEntry(NewTimeEntry(start: t0 + 3600, end: t0 + 5400, origin: .manual), now: t0 + 7200)

        var grow = TimeEntryChanges()
        grow.end = .some(t0 + 4000)
        XCTAssertThrowsError(try store.updateEntry(id: a.id, grow, now: t0 + 7200))
        var move = TimeEntryChanges()
        move.start = t0 - 600
        XCTAssertEqual(try store.updateEntry(id: a.id, move, now: t0 + 7200).duration(), 4200, "updating itself isn't an overlap")

        XCTAssertThrowsError(try store.createEntry(NewTimeEntry(start: t0, end: t0, origin: .manual)))
        try store.deleteEntry(id: b.id)
        XCTAssertNil(try store.timeEntry(id: b.id))
    }

    func testTimers() throws {
        let p = try store.ensureProject("waid")
        let first = try store.startTimer(projectID: p.id, title: "code", now: t0)
        XCTAssertNil(first.stopped)
        XCTAssertEqual(try store.runningEntry()?.id, first.started.id)
        XCTAssertEqual(first.started.duration(now: t0 + 600), 600)

        // A finished entry can't be created over the running timer.
        XCTAssertThrowsError(try store.createEntry(NewTimeEntry(start: t0 + 60, end: t0 + 120, origin: .manual), now: t0 + 600))

        let second = try store.startTimer(projectID: nil, now: t0 + 900)
        XCTAssertEqual(second.stopped?.end, t0 + 900)
        XCTAssertEqual(try store.stopTimer(now: t0 + 1000)?.id, second.started.id)
        XCTAssertNil(try store.stopTimer(now: t0 + 1100))
    }
}

final class SuggesterTests: XCTestCase {
    var store: Store!
    var waid: Project!
    var chat: Project!
    let t0 = TimeRange.parseDate("2026-10-09T09:00:00Z")!
    var day: DateInterval { DateInterval(start: t0 - 9 * 3600, duration: 86400) }
    var now: Date { t0 + 8 * 3600 }

    override func setUpWithError() throws {
        store = try Store(path: ":memory:")
        waid = try store.ensureProject("waid")
        chat = try store.ensureProject("Chat")
        try store.addRule(projectID: waid.id, field: .appName, op: .equals, pattern: "Xcode")
        try store.addRule(projectID: chat.id, field: .appName, op: .equals, pattern: "Slack")
    }

    private func window(_ app: String, _ title: String, from: Double, minutes: Double) throws {
        try store.work(ActivitySample(appName: app, title: title), from: t0 + from * 60, to: t0 + (from + minutes) * 60)
    }

    func testMergesAcrossInterruptionsAndDropsShortBlocks() throws {
        try window("Xcode", "Store.swift", from: 0, minutes: 20)
        try window("Slack", "#general", from: 20, minutes: 2)       // absorbed interruption
        try window("Xcode", "Tests.swift", from: 22, minutes: 18)
        try window("Finder", "Downloads", from: 40, minutes: 10)     // uncategorized
        try window("Slack", "#team", from: 50, minutes: 5)           // too short alone
        try window("Xcode", "main.swift", from: 90, minutes: 15)     // separate block after a long gap

        let drafts = try store.suggestEntries(in: day, now: now).drafts
        XCTAssertEqual(drafts.map { $0.entry.project }, ["waid", "waid"])
        XCTAssertEqual(drafts[0].entry.start, t0)
        XCTAssertEqual(drafts[0].entry.duration(), 40 * 60)
        XCTAssertEqual(drafts[0].entry.title, "Store.swift · Tests.swift")
        XCTAssertEqual(drafts[0].entry.status, .draft)
        XCTAssertEqual(drafts[1].entry.duration(), 15 * 60)

        // Re-running replaces suggestions rather than duplicating them.
        XCTAssertEqual(try store.suggestEntries(in: day, now: now).drafts.count, 2)
        XCTAssertEqual(try store.timeEntries(in: day).count, 2)
    }

    func testRerunningKeepsEditedDraftsAndSkipsTheirTime() throws {
        try window("Xcode", "Store.swift", from: 0, minutes: 30)
        try window("Slack", "#team", from: 60, minutes: 30)
        let first = try store.suggestEntries(in: day, now: now)
        XCTAssertEqual(first.drafts.map { $0.entry.project }, ["waid", "Chat"])
        XCTAssertEqual([first.keptCount, first.replacedCount], [0, 0])

        // Move one to another project and shorten it, so part of its block is free again.
        var changes = TimeEntryChanges()
        changes.projectID = .some(chat.id)
        changes.title = .some("Design review")
        changes.end = .some(t0 + 15 * 60)
        let edited = try store.updateEntry(id: first.drafts[0].entry.id, changes, now: now + 60)

        let second = try store.suggestEntries(in: day, now: now + 120)
        XCTAssertEqual([second.keptCount, second.replacedCount], [1, 1])
        XCTAssertEqual(try store.timeEntry(id: edited.id), edited, "the edited draft is unchanged")
        XCTAssertEqual(second.drafts.map { $0.entry.start }, [t0 + 15 * 60, t0 + 60 * 60], "its time is skipped")
        XCTAssertEqual(try store.timeEntries(in: day).count, 3)

        // Still kept on every later run.
        XCTAssertEqual(try store.suggestEntries(in: day, now: now + 180).keptCount, 1)
        XCTAssertEqual(try store.timeEntry(id: edited.id), edited)
    }

    func testSkipsTimeAlreadyLoggedAndAgentsByDefault() throws {
        try window("Xcode", "Store.swift", from: 0, minutes: 60)
        try store.createEntry(NewTimeEntry(start: t0 + 20 * 60, end: t0 + 30 * 60, origin: .manual), now: now)
        try store.upsertExternal(source: Source.agent("claude-code"), externalID: "s#0", start: t0 + 120 * 60,
                                 end: t0 + 180 * 60, title: "agent work", path: "/src/waid")
        try store.addRule(projectID: waid.id, field: .path, op: .prefix, pattern: "/src/waid")

        var drafts = try store.suggestEntries(in: day, now: now).drafts
        XCTAssertEqual(drafts.map { $0.entry.duration() / 60 }, [20, 30], "split around the logged entry, agent ignored")

        var withAgents = EntrySuggester()
        withAgents.includeAgents = true
        drafts = try store.suggestEntries(in: day, using: withAgents, now: now).drafts
        XCTAssertEqual(drafts.map { $0.entry.duration() / 60 }, [20, 30, 60])
        XCTAssertEqual(drafts.last?.entry.title, "agent work")
    }

    private func agent(_ id: String, path: String, from: Double, minutes: Double) throws {
        try store.upsertExternal(source: Source.agent("claude-code"), externalID: id, start: t0 + from * 60,
                                 end: t0 + (from + minutes) * 60, title: "agent work", path: path)
    }

    func testReportsAgentTimeLeftOutOnceForParallelSessions() throws {
        try store.addRule(projectID: waid.id, field: .path, op: .prefix, pattern: "/src/waid")
        try agent("a#0", path: "/src/waid", from: 0, minutes: 60)
        try agent("b#0", path: "/src/waid", from: 30, minutes: 60)   // in parallel for 30 minutes
        try agent("c#0", path: "/src/other", from: 120, minutes: 10) // no project

        let suggestions = try store.suggestEntries(in: day, now: now)
        XCTAssertEqual(suggestions.drafts.count, 0)
        XCTAssertEqual(suggestions.excluded, .init(agentSeconds: 100 * 60, unattributedSeconds: 0, belowMinSeconds: 0))

        var withAgents = EntrySuggester()
        withAgents.includeAgents = true
        let included = try store.suggestEntries(in: day, using: withAgents, now: now)
        XCTAssertEqual(included.drafts.map { $0.entry.duration() / 60 }, [90])
        XCTAssertEqual(included.excluded, .init(agentSeconds: 0, unattributedSeconds: 10 * 60, belowMinSeconds: 0))
    }

    func testReportsUnattributedAndTooShortTimeOutsideEntries() throws {
        try window("Xcode", "Store.swift", from: 0, minutes: 20)
        try window("Finder", "Downloads", from: 20, minutes: 2)    // absorbed into the draft
        try window("Xcode", "Tests.swift", from: 22, minutes: 18)
        try window("Finder", "Downloads", from: 60, minutes: 15)   // 5 of these are logged below
        try window("Slack", "#team", from: 100, minutes: 5)        // too short
        try agent("a#0", path: "/src/other", from: 30, minutes: 20) // 10 alongside the draft
        try store.createEntry(NewTimeEntry(start: t0 + 60 * 60, end: t0 + 65 * 60, origin: .manual), now: now)

        let suggestions = try store.suggestEntries(in: day, now: now)
        XCTAssertEqual(suggestions.drafts.map { $0.entry.duration() / 60 }, [40])
        XCTAssertEqual(suggestions.excluded,
                       .init(agentSeconds: 10 * 60, unattributedSeconds: 10 * 60, belowMinSeconds: 5 * 60))
    }

    func testUnloggedCountsOnlyUncoveredCategorizedTime() throws {
        try window("Xcode", "Store.swift", from: 0, minutes: 60)
        try window("Finder", "Downloads", from: 60, minutes: 30)
        var draft = NewTimeEntry(start: t0 + 40 * 60, end: t0 + 50 * 60, origin: .manual)
        draft.status = .draft
        try store.createEntry(draft, now: now)  // drafts don't count as logged
        try store.createEntry(NewTimeEntry(start: t0, end: t0 + 15 * 60, origin: .manual), now: now)

        let unlogged = try store.unloggedTime(in: .instants(day), groupBy: .project, now: now)
        XCTAssertEqual(unlogged.groups.map(\.key), ["waid"])
        XCTAssertEqual(unlogged.seconds, 45 * 60)
    }
}
