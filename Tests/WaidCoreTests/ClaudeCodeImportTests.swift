import XCTest
@testable import WaidCore

/// Importing sessions whose transcripts hold bookkeeping, span several files
/// or change between imports. All transcript content is invented.
final class ClaudeCodeImportTests: XCTestCase {
    var root: URL!
    var store: Store!
    var ingestor: ClaudeCodeIngestor!
    let project = "-Users-t-widget"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try Store(path: ":memory:")
        ingestor = ClaudeCodeIngestor(root: root)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: Fixtures

    /// One transcript line at `time` on 2026-10-09 (UTC), or with no timestamp.
    func line(_ type: String, _ time: String? = nil, session: String = "s1", cwd: String? = nil,
              text: String? = nil, sidechain: Bool = false, extra: [String: Any] = [:]) -> String {
        var object: [String: Any] = ["type": type, "sessionId": session]
        if let time { object["timestamp"] = "2026-10-09T\(time):00.000Z" }
        if let cwd { object["cwd"] = cwd }
        if let text { object["message"] = ["role": type, "content": text] }
        if sidechain { object["isSidechain"] = true }
        object.merge(extra) { $1 }
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
    }

    func talk(_ start: String, _ end: String, session: String = "s1", cwd: String? = "/Users/t/widget",
              sidechain: Bool = false) -> [String] {
        [line("user", start, session: session, cwd: cwd, text: "fix the widget", sidechain: sidechain),
         line("assistant", end, session: session, cwd: cwd, text: "fixed", sidechain: sidechain)]
    }

    /// Every bookkeeping type issue #26 lists, each with a timestamp, though
    /// some have none in practice, and none with a cwd.
    func bookkeeping(_ time: String, session: String = "s1") -> [String] {
        ["data-flow-records", "queue-operation", "api-request", "api-request-route", "api-request-blob", "last-prompt",
         "mode", "permission-mode", "session-owner", "worktree-state", "ai-title", "custom-title",
        ].map { line($0, time, session: session) }
    }

    /// Title lines as Claude Code writes them, without a timestamp.
    func custom(_ title: String) -> String { line("custom-title", extra: ["customTitle": title]) }
    func ai(_ title: String) -> String { line("ai-title", extra: ["aiTitle": title]) }
    func summary(_ title: String) -> String { line("summary", extra: ["summary": title]) }

    func write(_ lines: [String], to path: String? = nil, session: String = "s1") throws {
        let url = root.appendingPathComponent(path ?? "\(project)/\(session).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(lines.joined(separator: "\n").utf8).write(to: url)
    }

    func segments(_ lines: [String]) -> [ClaudeCodeIngestor.Segment] {
        ClaudeCodeIngestor.segments(fromTranscript: Data(lines.joined(separator: "\n").utf8), splitGap: 900)
    }

    func at(_ time: String) -> Date { TimeRange.parseDate("2026-10-09T\(time):00Z")! }

    /// Imported observations as "external id start-end" in minutes since midnight.
    func imported() throws -> [String] {
        try activities().map {
            let minutes = [$0.start, $0.end!].map { Int($0.timeIntervalSince(at("00:00")) / 60) }
            return "\($0.externalID!) \(minutes[0])-\(minutes[1])"
        }
    }

    func activities() throws -> [Activity] {
        var filter = Store.ActivityFilter()
        filter.includeHidden = true
        return try store.activities(in: DateInterval(start: at("00:00"), duration: 86400), filter: filter)
    }

    /// Rows as an import before #26 left them.
    @discardableResult
    func oldRow(_ index: Int, _ start: String, _ end: String, session: String = "s1") throws -> Int64 {
        try store.upsertExternal(source: ClaudeCodeIngestor.source, externalID: "\(session)#\(index)",
                                 start: at(start), end: at(end), title: "old", path: nil)
    }

    // MARK: Segments

    func testBookkeepingNeitherCreatesNorStretchesASegment() {
        let lines = bookkeeping("09:50") + talk("10:00", "10:05") + bookkeeping("10:15") + bookkeeping("10:29")
            + bookkeeping("12:00") + talk("14:00", "14:05") + bookkeeping("14:10")

        let result = segments(lines)

        XCTAssertEqual(result.map(\.start), [at("10:00"), at("14:00")])
        XCTAssertEqual(result.map(\.end), [at("10:05"), at("14:05")])
        XCTAssertEqual(result.map(\.index), [0, 1])
        XCTAssertEqual(result.map(\.cwd), ["/Users/t/widget", "/Users/t/widget"])
    }

    func testSystemAndAttachmentLinesAreNotActivity() {
        let lines = talk("10:00", "10:05") + [
            line("system", "10:10", cwd: "/Users/t/widget", extra: ["subtype": "away_summary"]),
            line("attachment", "12:00", cwd: "/Users/t/widget"),
        ]
        XCTAssertEqual(segments(lines).map(\.end), [at("10:05")])
    }

    func testASegmentWithoutACwdTakesTheSessionsMostCommonOne() {
        let lines = talk("08:00", "08:05", cwd: "/Users/t/other") + talk("10:00", "10:05") + talk("11:00", "11:05")
            + talk("12:00", "12:05", cwd: nil)
        XCTAssertEqual(segments(lines).map(\.cwd), ["/Users/t/other", "/Users/t/widget", "/Users/t/widget", "/Users/t/widget"])
    }

    func testACwdOnlyOnOtherLinesStillGivesThePath() {
        let lines = [line("attachment", "09:00", cwd: "/Users/t/widget")] + talk("10:00", "10:05", cwd: nil)
        XCTAssertEqual(segments(lines).map(\.cwd), ["/Users/t/widget"])
    }

    func testAFolderNameIsDecodedOnlyWhenOneDirectoryMatches() throws {
        for path in ["src/my-app", "src/.hidden/x_y", "a/b-c", "a-b/c"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        func decode(_ folder: String) -> String? { ClaudeCodeIngestor.directory(encodedAs: folder, under: root.path) }

        XCTAssertEqual(decode("-src-my-app"), root.path + "/src/my-app")
        XCTAssertEqual(decode("-src--hidden-x-y"), root.path + "/src/.hidden/x_y")
        XCTAssertNil(decode("-a-b-c"), "/a/b-c and /a-b/c are both possible")
        XCTAssertNil(decode("-src-gone"))
        XCTAssertNil(decode("src"))
    }

    // MARK: Titles

    func testTitlePreference() {
        let talk = talk("10:00", "10:05")
        func title(_ lines: [String]) -> String? { segments(lines).first?.title }

        XCTAssertEqual(title([summary("Summary")] + talk + [custom("Custom"), ai("Generated")]), "Custom")
        XCTAssertEqual(title([summary("Summary")] + talk + [ai("Generated")]), "Generated")
        XCTAssertEqual(title([summary("Summary")] + talk), "Summary")
        XCTAssertEqual(title(talk), "fix the widget")
    }

    func testBlankTitlesAreIgnoredAndLongOnesCut() {
        let talk = talk("10:00", "10:05")
        XCTAssertEqual(segments(talk + [ai("Generated"), custom(" \n"), ai("")]).map(\.title), ["Generated"])
        XCTAssertEqual(segments(talk + [summary(" ")]).map(\.title), ["fix the widget"])

        let long = segments(talk + [custom(String(repeating: "x", count: 200))])[0].title
        XCTAssertEqual(long, String(repeating: "x", count: 119) + "…")
    }

    func testARenamedSessionTitlesEachSegmentWithTheLatestTitleByItsEnd() {
        var lines = talk("08:00", "08:05") + [custom("Plan"), custom("Plan")]
        lines += talk("10:00", "10:05") + [custom("Build")]
        lines += talk("10:06", "10:10") + [custom("Build")]
        lines += talk("12:00", "12:05") + [custom("Plan")]
        XCTAssertEqual(segments(lines).map(\.title), ["Plan", "Build", "Plan"])
    }

    func testACustomTitleDoesNotReachBackToSegmentsWithAGeneratedOne() {
        var lines = talk("08:00", "08:05") + [ai("Generated")]
        lines += talk("10:00", "10:05") + [custom("Custom"), ai("Generated again")]
        lines += talk("12:00", "12:05")
        XCTAssertEqual(segments(lines).map(\.title), ["Generated", "Custom", "Custom"])
    }

    func testASegmentBeforeTheFirstTitleGetsThatTitle() {
        var lines = [summary("Summary")] + talk("08:00", "08:05")
        lines += talk("10:00", "10:05") + [ai("First")]
        lines += talk("12:00", "12:05") + [custom("Second")]
        XCTAssertEqual(segments(lines).map(\.title), ["First", "First", "Second"])
    }

    func testATitleAfterRepeatedOldLinesIsNotDatedByThem() {
        let morning = talk("08:00", "08:05") + [ai("Morning")]
        let lines = morning + talk("12:00", "12:05") + talk("08:00", "08:05") + [ai("Noon")]
        XCTAssertEqual(segments(lines).map(\.title), ["Morning", "Noon"])
    }

    func testSubagentTranscriptsDoNotTitleTheSession() {
        let main = talk("10:00", "10:05")
        let subagent = talk("10:01", "10:10", sidechain: true) + [custom("Subagent"), ai("Subagent"), summary("Subagent")]
        let transcripts = [main, subagent].map { Data($0.joined(separator: "\n").utf8) }
        XCTAssertEqual(ClaudeCodeIngestor.segments(fromTranscripts: transcripts, splitGap: 900).map(\.title), ["fix the widget"])
    }

    // MARK: Re-importing

    func testAReimportUpdatesTitlesOfExistingObservations() throws {
        let morning = talk("10:00", "10:05"), noon = talk("12:00", "12:05")
        try write(morning + noon)
        try ingestor.ingest(into: store)
        let before = try activities()
        XCTAssertEqual(before.map(\.title), ["fix the widget", "fix the widget"])
        let widget = try store.ensureProject("widget")
        try store.assign(activityIDs: before.map(\.id), projectID: widget.id)

        try write(morning + [ai("Generated")] + noon + [custom("Custom")])
        try ingestor.ingest(into: store)

        let after = try activities()
        XCTAssertEqual(after.map(\.title), ["Generated", "Custom"])
        XCTAssertEqual(after.map(\.id), before.map(\.id))
        XCTAssertEqual(after.map(\.assignedProjectID), [widget.id, widget.id])
    }

    func testAFullImportRemovesStaleSegmentsAndLeavesOtherSessionsAlone() throws {
        try write(talk("10:00", "10:05") + bookkeeping("12:00"))
        try write(bookkeeping("12:00", session: "s2"), session: "s2")
        try write(talk("15:00", "15:05", session: "s10"), session: "s10")
        try oldRow(0, "10:00", "10:15")
        try oldRow(1, "12:00", "12:10")
        try oldRow(0, "12:00", "12:10", session: "s2")
        try oldRow(0, "15:00", "15:05", session: "s10")
        try oldRow(3, "16:00", "16:05", session: "gone")
        // An agent's own record under the same source isn't an imported segment.
        try store.upsertExternal(source: ClaudeCodeIngestor.source, externalID: "s1", start: at("17:00"), end: at("17:10"),
                                 title: "logged", path: nil)

        let report = try ingestor.ingest(into: store, full: true)

        XCTAssertEqual(try imported(), ["s1#0 600-605", "s10#0 900-905", "gone#3 960-965", "s1 1020-1030"])
        XCTAssertEqual(report.segmentsRemoved, 2)
        XCTAssertEqual(report.filesFailed, [])
        XCTAssertEqual(try ingestor.ingest(into: store, full: true).segmentsRemoved, 0)
    }

    func testEditsFollowTheirSegmentWhenItsIndexChanges() throws {
        try write(bookkeeping("08:00") + talk("10:00", "10:05") + talk("12:00", "12:05"))
        try oldRow(0, "08:00", "08:10")
        let first = try oldRow(1, "09:50", "10:15")
        let second = try oldRow(2, "12:00", "12:15")
        let widget = try store.ensureProject("widget"), other = try store.ensureProject("other")
        let category = try XCTUnwrap(try store.categories().first).id
        try store.assign(activityIDs: [first], projectID: widget.id)
        try store.assign(activityIDs: [second], projectID: other.id, categoryID: category)
        try store.setHidden(activityIDs: [second], hidden: true)

        try ingestor.ingest(into: store, full: true)

        let result = try activities()
        XCTAssertEqual(try imported(), ["s1#0 600-605", "s1#1 720-725"])
        XCTAssertEqual(result.map(\.id), [first, second])
        XCTAssertEqual(result.map(\.assignedProjectID), [widget.id, other.id])
        XCTAssertEqual(result.map(\.assignedCategoryID), [nil, category])
        XCTAssertEqual(result.map(\.hidden), [false, true])
    }

    func testASegmentThatSplitsKeepsItsEditsOnBothParts() throws {
        // Bookkeeping used to bridge the quiet hour between them.
        try write(talk("10:00", "10:05") + talk("11:00", "11:05"))
        let widget = try store.ensureProject("widget")
        try store.assign(activityIDs: [try oldRow(0, "10:00", "11:05")], projectID: widget.id)

        try ingestor.ingest(into: store, full: true)

        XCTAssertEqual(try imported(), ["s1#0 600-605", "s1#1 660-665"])
        XCTAssertEqual(try activities().map(\.assignedProjectID), [widget.id, widget.id])
    }

    // MARK: Subagents

    func testSubagentTranscriptsAreMergedIntoTheirSession() throws {
        let subagent = "\(project)/s1/subagents/agent-1.jsonl"
        try write([line("user", "10:00", cwd: "/Users/t/widget", text: "plan the release")] + talk("12:00", "12:05"))
        try write(talk("10:01", "10:10", sidechain: true) + talk("10:20", "10:25", sidechain: true), to: subagent)
        let expected = ["s1#0 600-625", "s1#1 720-725"]

        try ingestor.ingest(into: store)
        XCTAssertEqual(try imported(), expected)
        XCTAssertEqual(try activities().map(\.title), ["plan the release", "plan the release"])

        // Only the main transcript changes: the subagent's time stays.
        let old = Date(timeIntervalSinceNow: -86400)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent(subagent).path)
        let report = try ingestor.ingest(into: store)
        XCTAssertEqual(report.filesScanned, 1)
        XCTAssertEqual(try imported(), expected)
    }

    func testASessionWithoutItsMainTranscriptIsLeftAlone() throws {
        try write(talk("10:00", "10:05", sidechain: true), to: "\(project)/s1/subagents/agent-1.jsonl")
        try oldRow(0, "10:00", "11:00")

        try ingestor.ingest(into: store, full: true)

        XCTAssertEqual(try imported(), ["s1#0 600-660"])
    }

    func testASessionWithAnUnreadableTranscriptIsLeftAlone() throws {
        let subagent = "\(project)/s1/subagents/agent-1.jsonl"
        try write(talk("10:00", "10:05"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent(subagent), withIntermediateDirectories: true)
        try oldRow(0, "10:00", "11:00")

        let report = try ingestor.ingest(into: store, full: true)

        XCTAssertEqual(report.filesFailed.count, 1)
        XCTAssertEqual(try imported(), ["s1#0 600-660"])
    }

    func testTheSessionIDIsFoundPastALongFirstLine() throws {
        let snapshot = #"{"type":"file-history-snapshot","blob":"\#(String(repeating: "x", count: 200_000))"}"#
        try write([snapshot] + talk("10:00", "10:05"))
        try ingestor.ingest(into: store)
        XCTAssertEqual(try imported(), ["s1#0 600-605"])
    }
}
