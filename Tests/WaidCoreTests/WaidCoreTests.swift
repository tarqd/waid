import Foundation
import XCTest
@testable import WaidCore

final class RecorderTests: XCTestCase {
    var store: Store!
    let t0 = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUpWithError() throws {
        store = try Store(path: ":memory:")
    }

    func testSameWindowExtendsSpan() throws {
        let recorder = ActivityRecorder(store: store, interval: 5)
        let editor = ActivitySample(bundleID: "com.apple.dt.Xcode", appName: "Xcode", title: "main.swift")
        for i in 0..<4 { try recorder.record(.sample(editor), at: t0.addingTimeInterval(Double(i) * 5)) }
        let spans = try store.activities(in: DateInterval(start: t0, duration: 3600))
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].duration(), 15)
    }

    func testTitleChangeAndGapStartNewSpans() throws {
        let recorder = ActivityRecorder(store: store, interval: 5)
        try recorder.record(.sample(ActivitySample(appName: "Xcode", title: "a.swift")), at: t0)
        try recorder.record(.sample(ActivitySample(appName: "Xcode", title: "b.swift")), at: t0.addingTimeInterval(5))
        // Machine slept for an hour.
        try recorder.record(.sample(ActivitySample(appName: "Xcode", title: "b.swift")), at: t0.addingTimeInterval(3605))
        let spans = try store.activities(in: DateInterval(start: t0, duration: 7200))
        XCTAssertEqual(spans.map(\.title), ["a.swift", "b.swift", "b.swift"])
        XCTAssertEqual(spans[0].duration(), 5, "closed at the switch, not the last sample")
        XCTAssertEqual(spans[1].duration(), 0, "not extended across the sleep gap")
    }

    func testASpinnerInFrontOfTheTitleIsNotASwitch() throws {
        let recorder = ActivityRecorder(store: store, interval: 5)
        let titles = ["◐ Fix tests", "◑ Fix tests", "⠂ Fix tests", "✳ Fix tests", "Fix tests", "◐ Write docs", "⠂", "⠐"]
        for (i, title) in titles.enumerated() {
            try recorder.record(.sample(ActivitySample(appName: "Ghostty", title: title)), at: t0 + Double(i))
        }
        let spans = try store.activities(in: DateInterval(start: t0, duration: 3600))
        XCTAssertEqual(spans.map(\.title), ["◐ Fix tests", "◐ Write docs", "⠂", "⠐"], "stored as first seen")
        XCTAssertEqual(spans.map { $0.end!.timeIntervalSince($0.start) }, [5, 1, 1, 0])
    }

    func testRestartedRecorderClosesWhatItLeftOpen() throws {
        let crashed = ActivityRecorder(store: store, interval: 5)
        try crashed.record(.sample(ActivitySample(appName: "Xcode", title: "a.swift")), at: t0)
        try crashed.record(.sample(ActivitySample(appName: "Xcode", title: "a.swift")), at: t0.addingTimeInterval(5))

        let restarted = ActivityRecorder(store: store, interval: 5)
        try restarted.record(.sample(ActivitySample(appName: "Safari", title: "Docs")), at: t0.addingTimeInterval(600))
        let spans = try store.activities(in: DateInterval(start: t0, duration: 3600))
        XCTAssertEqual(spans.map(\.title), ["a.swift", "Docs"])
        XCTAssertEqual(spans.map(\.open), [false, true], "closed at its last heartbeat")
        XCTAssertEqual(spans[0].duration(), 5)
    }

    func testIdleKeepsTheExtentAndCountsOnlyThePresentTime() throws {
        let recorder = ActivityRecorder(store: store, interval: 5)
        let s = ActivitySample(appName: "Safari", title: "Docs")
        var idle = s
        for i in 0...20 {
            idle.idleSeconds = Double(max(0, i * 5 - 30))  // last input at t0+30
            try recorder.record(.sample(idle), at: t0.addingTimeInterval(Double(i) * 5))
        }
        let spans = try store.activities(in: DateInterval(start: t0, duration: 3600))
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].end, t0 + 100, "not trimmed")
        XCTAssertEqual(spans[0].duration(), 30, accuracy: 0.001)
    }
}

/// The recorder writes the focus, active and locked streams from one signal
/// at a time, read back through the Store.
final class RecorderStreamTests: XCTestCase {
    var store: Store!
    let t0 = TimeRange.parseDate("2026-10-09T09:00:00Z")!
    let berlin = TimeZone(identifier: "Europe/Berlin")!
    let editor = ActivitySample(appName: "Xcode", title: "main.swift")

    override func setUpWithError() throws {
        store = try Store(path: ":memory:")
    }

    /// Start and end offsets from `t0`, and whether still open.
    func spans(_ stream: Observation.Stream, hours: Double = 3) throws -> [[Double]] {
        try store.observations(stream, in: DateInterval(start: t0 - 3600, duration: hours * 3600)).map {
            [$0.start.timeIntervalSince(t0), $0.end.timeIntervalSince(t0), $0.open ? 1 : 0]
        }
    }

    func testAScriptedDayWritesFocusActiveAndLockedObservations() throws {
        let recorder = ActivityRecorder(store: store, interval: 5)
        func sample(_ at: Double, idle: Double = 0) throws {
            var s = editor
            s.idleSeconds = idle
            try recorder.record(.sample(s), at: t0 + at, zone: berlin)
        }
        // Input until +30, then a pause without input until +90.
        for t in stride(from: 0.0, through: 30, by: 5) { try sample(t) }
        for t in stride(from: 35.0, through: 90, by: 5) { try sample(t, idle: t - 30) }
        // Input again, then the screen locks and the machine sleeps an hour.
        for t in stride(from: 100.0, through: 120, by: 5) { try sample(t) }
        try recorder.record(.lock, at: t0 + 122, zone: berlin)
        try recorder.record(.sleep, at: t0 + 123, zone: berlin)
        try recorder.record(.wake, at: t0 + 3722, zone: berlin)
        try recorder.record(.unlock, at: t0 + 3725, zone: berlin)
        for t in stride(from: 3730.0, through: 3750, by: 5) { try sample(t) }

        XCTAssertEqual(try spans(.focus), [[0, 122, 0], [3730, 3750, 1]], "focus is never trimmed")
        XCTAssertEqual(try spans(.active), [[0, 30, 0], [100, 122, 0], [3730, 3750, 1]])
        XCTAssertEqual(try spans(.locked), [[122, 3722, 0]], "wake closes it; the later unlock changes nothing")
        let observed = try store.observations(.locked, in: DateInterval(start: t0, duration: 7200))
        XCTAssertEqual(observed.map(\.zone), ["Europe/Berlin"])
        XCTAssertEqual(observed.map(\.localDate), ["2026-10-09"])

        // Evidence counts present time: the 70 s pause is within the idle
        // threshold, and the locked hour is away.
        let evidence = try store.evidence(in: .instants(DateInterval(start: t0, duration: 7200)), groupBy: .app)
        XCTAssertEqual(evidence, [Store.EvidenceRow(key: "Xcode", secondsBySource: [Source.window: 142])])
    }

    func testARestartedRecorderClosesEveryStreamAtItsStoredEndAndCarriesOn() throws {
        let crashed = ActivityRecorder(store: store, interval: 5)
        for t in [0.0, 5, 10] { try crashed.record(.sample(editor), at: t0 + t, zone: berlin) }
        try crashed.record(.lock, at: t0 + 12, zone: berlin)
        try crashed.record(.sample(editor), at: t0 + 20, zone: berlin)  // a heartbeat while locked

        let restarted = ActivityRecorder(store: store, interval: 5)
        for t in [600.0, 605] { try restarted.record(.sample(editor), at: t0 + t, zone: berlin) }
        XCTAssertEqual(try spans(.locked), [[12, 20, 0]], "closed at its last heartbeat")
        XCTAssertEqual(try spans(.focus), [[0, 12, 0], [600, 605, 1]])
        XCTAssertEqual(try spans(.active), [[0, 12, 0], [600, 605, 1]])

        // Left open by a crash mid-sample, not mid-lock.
        let again = ActivityRecorder(store: store, interval: 5)
        try again.record(.sample(editor), at: t0 + 700, zone: berlin)
        XCTAssertEqual(try spans(.focus), [[0, 12, 0], [600, 605, 0], [700, 700, 1]])
        XCTAssertEqual(try spans(.active), [[0, 12, 0], [600, 605, 0], [700, 700, 1]])
    }

    func testEvidenceAndSuggestionsFromRecordedSamplesCountOnlyPresentTime() throws {
        let acme = try store.ensureProject("Acme / Phase 2")
        try store.addRule(projectID: acme.id, field: .title, op: .contains, pattern: "acme")
        let recorder = ActivityRecorder(store: store, interval: 5)
        var sample = ActivitySample(appName: "Xcode", title: "acme-integration")
        // 30 minutes of input, 10 minutes reading without input, 20 more of input.
        for t in stride(from: 0.0, through: 3600, by: 5) {
            sample.idleSeconds = (1800..<2400).contains(t) ? t - 1800 : 0
            try recorder.record(.sample(sample), at: t0 + t, zone: berlin)
        }
        let now = t0 + 3600
        let hour = DateInterval(start: t0, duration: 3600)
        XCTAssertEqual(try store.evidence(in: .instants(hour), groupBy: .project),
                       [Store.EvidenceRow(key: "Acme / Phase 2", secondsBySource: [Source.window: 3000])])
        let drafts = try store.suggestEntries(in: hour, now: now).drafts.map(\.entry)
        XCTAssertEqual(drafts.map { [$0.start.timeIntervalSince(t0) / 60, $0.duration() / 60] }, [[0, 30], [40, 20]])
        XCTAssertEqual(try store.unloggedTime(in: .instants(hour), groupBy: .project, now: now).seconds, 50 * 60)
    }

    func testObservationsCrossingLocalMidnightSplitThere() throws {
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let midnight = TimeRange.parseDate("2026-10-10T00:00:00+09:00")!
        let recorder = ActivityRecorder(store: store, interval: 5)
        for t in stride(from: -10.0, through: 10, by: 5) {
            try recorder.record(.sample(editor), at: midnight + t, zone: tokyo)
        }
        // Then the machine sleeps across the next midnight.
        try recorder.record(.sleep, at: midnight + 86000, zone: tokyo)
        try recorder.record(.wake, at: midnight + 86400 + 600, zone: tokyo)

        let day = DateInterval(start: midnight - 3600, duration: 2 * 86400)
        for stream in [Observation.Stream.focus, .active] {
            let observed = try store.observations(stream, in: day)
            XCTAssertEqual(observed.map { [$0.start, $0.end].map { $0.timeIntervalSince(midnight) } }, [[-10, 0], [0, 10]], "\(stream)")
            XCTAssertEqual(observed.map(\.localDate), ["2026-10-09", "2026-10-10"], "\(stream)")
            XCTAssertEqual(observed.map(\.zone), ["Asia/Tokyo", "Asia/Tokyo"], "\(stream)")
        }
        XCTAssertEqual(try store.activities(in: day).map(\.title), ["main.swift", "main.swift"], "same payload")
        let locked = try store.observations(.locked, in: day)
        XCTAssertEqual(locked.map { [$0.start, $0.end].map { $0.timeIntervalSince(midnight) } }, [[86000, 86400], [86400, 87000]])
        XCTAssertEqual(locked.map(\.localDate), ["2026-10-10", "2026-10-11"])
    }

    func testInputEndingBeforeMidnightLeavesNoEmptyActiveObservationAfterIt() throws {
        let midnight = TimeRange.parseDate("2026-10-10T00:00:00Z")!
        let utc = TimeZone(identifier: "UTC")!
        let recorder = ActivityRecorder(store: store, interval: 5)
        try recorder.record(.sample(editor), at: midnight - 5, zone: utc)
        try recorder.record(.sample(editor), at: midnight + 3, zone: utc)
        // The next sample says input stopped 2 s before midnight.
        var idle = editor
        idle.idleSeconds = 10
        try recorder.record(.sample(idle), at: midnight + 8, zone: utc)

        let active = try store.observations(.active, in: DateInterval(start: midnight - 60, duration: 120))
        XCTAssertEqual(active.map { [$0.start, $0.end].map { $0.timeIntervalSince(midnight) } }, [[-5, 0]])
        XCTAssertEqual(active.map(\.open), [false])
    }
}

final class RuleTests: XCTestCase {
    func testRulesApplyRetroactivelyByPriorityAndAssignmentWins() throws {
        let store = try Store(path: ":memory:")
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let a = try store.insertActivity(start: t0, end: t0 + 600, source: Source.window,
                                         sample: ActivitySample(appName: "Safari", url: "https://github.com/tarqd/waid"))
        let b = try store.insertActivity(start: t0 + 600, end: t0 + 900, source: Source.window,
                                         sample: ActivitySample(appName: "Safari", url: "https://news.ycombinator.com"))
        let waid = try store.ensureProject("waid")
        let browsing = try store.ensureProject("Browsing")
        try store.addRule(projectID: browsing.id, field: .appName, op: .equals, pattern: "safari")
        try store.addRule(projectID: waid.id, field: .url, op: .regex, pattern: "github\\.com/tarqd/waid", priority: 10)

        let range = DateInterval(start: t0, duration: 3600)
        var spans = try store.activities(in: range)
        XCTAssertEqual(spans.map(\.project), ["waid", "Browsing"])

        try store.assign(activityIDs: [b], projectID: waid.id)
        spans = try store.activities(in: range)
        XCTAssertEqual(spans.map(\.project), ["waid", "waid"])

        var filter = Store.ActivityFilter()
        filter.uncategorizedOnly = true
        try store.assign(activityIDs: [a], projectID: .some(nil))
        XCTAssertTrue(try store.activities(in: range, filter: filter).isEmpty, "rules still categorize a")
    }

    func testInvalidRegexRejected() throws {
        let store = try Store(path: ":memory:")
        let p = try store.ensureProject("x")
        XCTAssertThrowsError(try store.addRule(projectID: p.id, field: .title, op: .regex, pattern: "("))
    }
}

final class EvidenceTests: XCTestCase {
    func testDayGroupingUsesTheStoredLocalDateAndClipsToRange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let store = try Store(path: ":memory:")
        store.processZone = calendar.timeZone
        let midnight = calendar.date(from: DateComponents(year: 2026, month: 10, day: 9))!
        try store.work(ActivitySample(appName: "Terminal"), from: midnight - 1800, to: midnight + 3600)
        try store.insertActivity(start: midnight, end: midnight + 600, source: Source.agent("claude-code"))

        let rows = try store.evidence(in: .instants(DateInterval(start: midnight - 86400, end: midnight + 86400)),
                                     groupBy: .day)
        XCTAssertEqual(rows.map(\.key), ["2026-10-08", "2026-10-09"])
        XCTAssertEqual(rows[0].secondsBySource, ["window": 1800])
        XCTAssertEqual(rows[1].secondsBySource, ["window": 3600, "agent:claude-code": 600])

        let clipped = try store.evidence(in: .instants(DateInterval(start: midnight, duration: 1200)), groupBy: .source)
        XCTAssertEqual(clipped.first { $0.key == "window" }?.secondsBySource["window"], 1200)
    }
}

final class DaySplitTests: XCTestCase {
    var calendar = Calendar(identifier: .gregorian)
    var store: Store!
    var midnight: Date!
    var range: DateInterval { DateInterval(start: midnight - 86400, end: midnight + 86400) }
    var now: Date { midnight + 6 * 3600 }

    override func setUpWithError() throws {
        calendar.timeZone = TimeZone(identifier: "UTC")!
        store = try Store(path: ":memory:")
        store.processZone = calendar.timeZone
        midnight = calendar.date(from: DateComponents(year: 2026, month: 10, day: 9))!
    }

    func testSummaryAndTimesheetSplitEntriesAtMidnight() throws {
        let waid = try store.ensureProject("waid")
        try store.createEntry(NewTimeEntry(start: midnight - 1800, end: midnight + 3600, projectID: waid.id,
                                           title: "late night", origin: .manual), now: now)

        let days = try store.summary(in: .instants(range), groupBy: .day, now: now)
        XCTAssertEqual(days.groups.map(\.key), ["2026-10-08", "2026-10-09"])
        XCTAssertEqual(days.groups.map(\.seconds), [1800, 3600])
        XCTAssertEqual(days.seconds, 5400)

        let rows = try store.timesheet(in: .instants(range), now: now)
        XCTAssertEqual(rows.map(\.date), ["2026-10-08", "2026-10-09"])
        XCTAssertEqual(rows.map(\.hours), [0.5, 1])
        XCTAssertEqual(rows.map(\.notes), [["late night"], ["late night"]])
    }

    func testUnloggedSplitsAtMidnightAndGroupsByClient() throws {
        let acme = try store.createProject(name: "Phase 2", clientID: try store.ensureClient(named: "Acme").id)
        try store.addRule(projectID: acme.id, field: .appName, op: .equals, pattern: "Xcode")
        try store.work(ActivitySample(appName: "Xcode", title: "acme"), from: midnight - 1800, to: midnight + 3600)

        let days = try store.unloggedTime(in: .instants(range), groupBy: .day, now: now)
        XCTAssertEqual(days.groups.map(\.key), ["2026-10-08", "2026-10-09"])
        XCTAssertEqual(days.groups.map(\.seconds), [1800, 3600])
        XCTAssertEqual(days.seconds, 5400)

        let clients = try store.unloggedTime(in: .instants(range), groupBy: .client, now: now)
        XCTAssertEqual(clients.groups.map(\.key), ["Acme"])
        XCTAssertEqual(clients.groups.map(\.seconds), [5400])
        XCTAssertEqual(try store.unloggedTime(in: .instants(range), groupBy: .project, now: now).groups.map(\.key), ["Acme / Phase 2"])
    }
}

final class TimeRangeTests: XCTestCase {
    func testResolve() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let now = TimeRange.parseDate("2026-10-09T15:00:00-04:00")!
        let oct9 = LocalDate(year: 2026, month: 10, day: 9)
        XCTAssertEqual(try TimeRange.resolve(range: "today", start: nil, end: nil, now: now, calendar: calendar),
                       .localDates(oct9...oct9))
        XCTAssertEqual(try TimeRange.resolve(range: nil, start: nil, end: nil, now: now, calendar: calendar),
                       .localDates(oct9...oct9))
        XCTAssertEqual(try TimeRange.resolve(range: "this_month", start: nil, end: nil, now: now, calendar: calendar),
                       .localDates(LocalDate("2026-10-01")!...LocalDate("2026-10-31")!))

        XCTAssertEqual(try TimeRange.resolve(range: nil, start: "2026-10-01", end: "2026-10-02", now: now, calendar: calendar),
                       .localDates(LocalDate("2026-10-01")!...LocalDate("2026-10-02")!), "bare end date is inclusive")

        XCTAssertEqual(
            try TimeRange.resolve(range: nil, start: "2026-10-01T09:00:00+09:00", end: "2026-10-01T17:00:00Z", now: now, calendar: calendar),
            .instants(DateInterval(start: TimeRange.parseDate("2026-10-01T00:00:00Z")!, end: TimeRange.parseDate("2026-10-01T17:00:00Z")!)),
            "timestamps with an offset are instants")

        XCTAssertThrowsError(try TimeRange.resolve(range: "fortnight", start: nil, end: nil))
        XCTAssertThrowsError(try TimeRange.resolve(range: nil, start: "2026-10-02", end: "2026-10-01T00:00:00Z"))
    }
}

final class ClaudeCodeIngestorTests: XCTestCase {
    let transcript = """
        {"type":"summary","summary":"Build time tracker MCP","leafUuid":"x"}
        {"type":"user","isMeta":true,"sessionId":"s1","cwd":"/Users/t/waid","timestamp":"2026-10-09T10:00:00.000Z","message":{"role":"user","content":"<command-name>/clear</command-name>"}}
        {"type":"user","sessionId":"s1","cwd":"/Users/t/waid","gitBranch":"main","timestamp":"2026-10-09T10:00:05.000Z","message":{"role":"user","content":"build an MCP server"}}
        {"type":"assistant","sessionId":"s1","cwd":"/Users/t/waid","timestamp":"2026-10-09T10:12:00.500Z","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}
        not json
        {"type":"user","sessionId":"s1","cwd":"/Users/t/waid","timestamp":"2026-10-09T14:00:00Z","message":{"role":"user","content":[{"type":"text","text":"continue"}]}}
        {"type":"assistant","sessionId":"s1","cwd":"/Users/t/waid","timestamp":"2026-10-09T14:05:00Z","message":{"role":"assistant","content":"done"}}
        """

    func testSegmentsSplitOnGaps() {
        let segments = ClaudeCodeIngestor.segments(fromTranscript: Data(transcript.utf8), splitGap: 900)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].start, TimeRange.parseDate("2026-10-09T10:00:00Z"))
        XCTAssertEqual(segments[0].end.timeIntervalSince(segments[0].start), 720.5, accuracy: 0.01)
        XCTAssertEqual(segments[1].end.timeIntervalSince(segments[1].start), 300)
        XCTAssertEqual(segments[0].title, "Build time tracker MCP")
        XCTAssertEqual(segments[0].cwd, "/Users/t/waid")
        XCTAssertEqual(segments[0].gitBranch, "main")
    }

    func testIngestIsIdempotentAndKeepsAssignments() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let projectDir = dir.appendingPathComponent("-Users-t-waid")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(transcript.utf8).write(to: projectDir.appendingPathComponent("s1.jsonl"))

        let store = try Store(path: ":memory:")
        let ingestor = ClaudeCodeIngestor(root: dir)
        XCTAssertEqual(try ingestor.ingest(into: store).segmentsUpserted, 2)
        let range = DateInterval(start: TimeRange.parseDate("2026-10-09T00:00:00Z")!, duration: 86400)
        let first = try store.activities(in: range)
        XCTAssertEqual(first.count, 2)

        let p = try store.ensureProject("waid")
        try store.assign(activityIDs: [first[0].id], projectID: p.id)
        try ingestor.ingest(into: store, full: true)
        let second = try store.activities(in: range)
        XCTAssertEqual(second.count, 2)
        XCTAssertEqual(second[0].project, "waid")
        XCTAssertEqual(second[0].source, "agent:claude-code")
    }
}
