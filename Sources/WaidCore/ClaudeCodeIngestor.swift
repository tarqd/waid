import Foundation

/// Imports Claude Code sessions as agent time.
///
/// Claude Code writes one JSONL transcript per session under
/// `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`, and one more for each
/// subagent in folders below that, under the same session id. A session's
/// transcripts are read together and split into segments wherever the
/// conversation goes quiet for longer than `splitGap`, so a session left open
/// overnight doesn't count as eight hours of work.
public struct ClaudeCodeIngestor {
    public static let source = Source.agent("claude-code")
    private static let lastRunKey = "ingest.claude-code.last_run"

    public var root: URL
    public var splitGap: TimeInterval

    public init(root: URL? = nil, splitGap: TimeInterval = 15 * 60) {
        self.root = root ?? Self.defaultRoot()
        self.splitGap = splitGap
    }

    public static func defaultRoot() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir).appendingPathComponent("projects")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    }

    public struct Segment: Equatable {
        public var sessionID: String
        public var index: Int
        public var start: Date
        public var end: Date
        public var cwd: String?
        public var gitBranch: String?
        public var title: String?
    }

    public struct Report: Codable, Equatable {
        public var filesScanned = 0
        public var segmentsUpserted = 0
        /// Observations deleted because their session no longer has them.
        public var segmentsRemoved = 0
        public var filesFailed: [String] = []
    }

    /// Imports sessions with a transcript changed since the last run (or all,
    /// if `full`). Each imported session ends up with exactly the segments its
    /// transcripts hold now; sessions with no main transcript left on disk
    /// keep the observations they have.
    @discardableResult
    public func ingest(into store: Store, full: Bool = false) throws -> Report {
        var report = Report()
        let startedAt = Date()
        let since = full ? nil : try store.value(forKey: Self.lastRunKey).flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
        else { return report }

        var transcripts: [(url: URL, isMain: Bool, changed: Bool)] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            var changed = true
            if let since,
               let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified < since.addingTimeInterval(-60) {
                changed = false
            }
            if changed { report.filesScanned += 1 }
            // Subagent transcripts sit deeper than <project>/<session>.jsonl.
            transcripts.append((url, enumerator.level <= 2, changed))
        }

        if transcripts.contains(where: \.changed) {
            // Main transcripts first, so they title the session.
            transcripts.sort { ($0.isMain ? 0 : 1, $0.url.path) < ($1.isMain ? 0 : 1, $1.url.path) }
            var sessions: [String: [(url: URL, isMain: Bool, changed: Bool)]] = [:]
            var unreadable: [URL] = []
            for transcript in transcripts {
                do {
                    guard let id = try Self.sessionID(ofTranscriptAt: transcript.url) else { continue }
                    sessions[id, default: []].append(transcript)
                } catch {
                    unreadable.append(transcript.url)
                    report.filesFailed.append("\(transcript.url.path): \(error)")
                }
            }
            for (id, files) in sessions.sorted(by: { $0.key < $1.key }) {
                // Without all of its transcripts a session would lose segments
                // it still has. Paths name the session they belong to.
                guard files.contains(where: \.changed), let main = files.first(where: \.isMain),
                      !unreadable.contains(where: { $0.path.contains(id) })
                else { continue }
                do {
                    try ingest(sessionID: id, files: files.map(\.url), main: main.url, into: store, report: &report)
                } catch {
                    report.filesFailed.append("\(main.url.path): \(error)")
                }
            }
        }
        try store.setValue(String(startedAt.timeIntervalSince1970), forKey: Self.lastRunKey)
        return report
    }

    private func ingest(sessionID: String, files: [URL], main: URL, into store: Store, report: inout Report) throws {
        var segments = Self.segments(fromTranscripts: try files.map { try Data(contentsOf: $0) }, splitGap: splitGap)
        if segments.contains(where: { $0.cwd == nil }) {
            // Segments only lack a cwd when the whole session does.
            let decoded = Self.directory(encodedAs: main.deletingLastPathComponent().lastPathComponent)
            for i in segments.indices { segments[i].cwd = segments[i].cwd ?? decoded }
        }
        let spans = segments.map { segment in
            var meta: [String: String] = ["session_id": sessionID]
            if let branch = segment.gitBranch { meta["git_branch"] = branch }
            return Store.ExternalSpan(
                start: segment.start, end: segment.end, title: segment.title, path: segment.cwd,
                meta: (try? JSONEncoder().encode(meta)).flatMap { String(data: $0, encoding: .utf8) })
        }
        report.segmentsRemoved += try store.replaceExternal(source: Self.source, group: sessionID, with: spans)
        report.segmentsUpserted += spans.count
    }

    /// The first session id in a transcript, reading no further than it has to.
    private static func sessionID(ofTranscriptAt url: URL) throws -> String? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var pending = Data()
        while true {
            let chunk = try handle.read(upToCount: 1 << 16) ?? Data()
            pending.append(chunk)
            var lines = pending.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            // The last piece may be half a line, unless the file ends there.
            let rest = chunk.isEmpty ? Data() : Data(lines.removeLast())
            for line in lines {
                if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                   let id = object["sessionId"] as? String {
                    return id
                }
            }
            if chunk.isEmpty { return nil }
            pending = rest
        }
    }

    /// The one existing directory whose path Claude Code encodes as `folder`,
    /// or nil. The encoding turns every character but ASCII letters and digits
    /// into `-`, so `/a/b-c` and `/a/b/c` share a name: if several directories
    /// match, or one that might can't be read, the path is left unknown.
    static func directory(encodedAs folder: String, under base: String = "/") -> String? {
        guard folder.hasPrefix("-") else { return nil }
        let fm = FileManager.default
        var matches: [String] = []
        var searching: [(path: String, rest: Substring)] = [(base, folder.dropFirst())]
        while let (path, rest) = searching.popLast() {
            guard let names = try? fm.contentsOfDirectory(atPath: path) else { return nil }
            for name in names {
                let encoded = encode(name)
                guard rest == encoded || rest.hasPrefix(encoded + "-") else { continue }
                let child = (path as NSString).appendingPathComponent(name)
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: child, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
                if rest == encoded {
                    matches.append(child)
                } else {
                    searching.append((child, rest.dropFirst(encoded.count + 1)))
                }
            }
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func encode(_ name: String) -> String {
        String(name.utf16.map { unit -> Character in
            guard let scalar = Unicode.Scalar(unit), scalar.isASCII,
                  scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
            else { return "-" }
            return Character(scalar)
        })
    }

    public static func segments(fromTranscript data: Data, splitGap: TimeInterval) -> [Segment] {
        segments(fromTranscripts: [data], splitGap: splitGap)
    }

    /// The segments of one session, from all of its transcripts, the main one
    /// first. Only `user` and `assistant` lines are activity: the rest is
    /// bookkeeping, or `system` and `attachment` lines, which are also written
    /// while nobody is working (away summaries, context added on resume).
    /// Titles come from the main transcript, one per segment: see `Titles`.
    public static func segments(fromTranscripts transcripts: [Data], splitGap: TimeInterval) -> [Segment] {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()

        var sessionID: String?
        var titles = Titles()
        var firstPrompt: String?
        var lastCwd: String?
        var cwdCounts: [String: Int] = [:]
        var events: [(date: Date, cwd: String?, branch: String?)] = []

        let lines = transcripts.enumerated().lazy.flatMap { index, data in
            data.split(separator: UInt8(ascii: "\n")).lazy.map { (isMain: index == 0, line: $0) }
        }
        for (isMain, line) in lines {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            let type = object["type"] as? String
            if isMain { titles.readTitle(type: type, object) }
            if type == "summary" { continue }
            sessionID = sessionID ?? (object["sessionId"] as? String)
            let cwd = (object["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            lastCwd = cwd ?? lastCwd
            guard type == "user" || type == "assistant",
                  let stamp = object["timestamp"] as? String,
                  let date = fractional.date(from: stamp) ?? plain.date(from: stamp)
            else { continue }
            if let cwd { cwdCounts[cwd, default: 0] += 1 }
            events.append((date, cwd, object["gitBranch"] as? String))
            if isMain { titles.readConversation(at: date) }
            // A subagent's prompt is written by the agent that started it.
            if firstPrompt == nil, type == "user", object["isMeta"] as? Bool != true, object["isSidechain"] as? Bool != true,
               let message = object["message"] as? [String: Any],
               let text = promptText(message["content"]) {
                firstPrompt = text
            }
        }
        guard let sessionID, !events.isEmpty else { return [] }
        events.sort { $0.date < $1.date }

        var segments: [Segment] = []
        for event in events {
            if var last = segments.last, event.date.timeIntervalSince(last.end) <= splitGap {
                last.end = event.date
                last.cwd = last.cwd ?? event.cwd
                last.gitBranch = last.gitBranch ?? event.branch
                segments[segments.count - 1] = last
            } else {
                segments.append(Segment(
                    sessionID: sessionID, index: segments.count, start: event.date, end: event.date,
                    cwd: event.cwd, gitBranch: event.branch, title: nil))
            }
        }
        // The session's most common cwd, ties broken by name to be stable.
        let sessionCwd = cwdCounts.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? lastCwd
        for i in segments.indices {
            segments[i].cwd = segments[i].cwd ?? sessionCwd
            segments[i].title = (titles.title(at: segments[i].end) ?? firstPrompt).map { truncate($0, to: 120) }
        }
        return segments
    }

    /// The titles a main transcript gives its session, read in file order.
    ///
    /// Title lines have no timestamp, so each is dated by the conversation
    /// before it. That is the latest date so far, not the previous line's:
    /// transcripts only grow, but can repeat old lines with their old dates.
    /// Claude Code writes the current titles again and again, so most title
    /// lines change nothing.
    private struct Titles {
        private typealias Change = (date: Date, title: String)
        private var custom: [Change] = []
        private var generated: [Change] = []
        private var earliest: String?
        private var summary: String?
        private var latestDate = Date.distantPast

        mutating func readConversation(at date: Date) { latestDate = max(latestDate, date) }

        mutating func readTitle(type: String?, _ object: [String: Any]) {
            func text(_ key: String) -> String? {
                let trimmed = (object[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed?.isEmpty == false ? trimmed : nil
            }
            switch type {
            case "custom-title":
                guard let title = text("customTitle") else { return }
                if custom.last?.title != title { custom.append((latestDate, title)) }
                earliest = earliest ?? title
            case "ai-title":
                guard let title = text("aiTitle") else { return }
                if generated.last?.title != title { generated.append((latestDate, title)) }
                earliest = earliest ?? title
            case "summary":
                summary = summary ?? text("summary")
            default:
                return
            }
        }

        /// The title at `end`, the end of a segment: the custom one if the user
        /// had set one by then, else the generated one. A segment that ended
        /// before the first title gets that title. Later titles don't reach
        /// back to segments that had one of their own.
        func title(at end: Date) -> String? {
            (custom.last { $0.date <= end } ?? generated.last { $0.date <= end })?.title ?? earliest ?? summary
        }
    }

    /// The first human-typed prompt; skips tool results and command wrappers.
    private static func promptText(_ content: Any?) -> String? {
        var text: String?
        if let string = content as? String {
            text = string
        } else if let blocks = content as? [[String: Any]] {
            text = blocks.first { $0["type"] as? String == "text" }?["text"] as? String
        }
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, !trimmed.hasPrefix("<")
        else { return nil }
        return trimmed
    }

    private static func truncate(_ s: String, to length: Int) -> String {
        let single = s.replacingOccurrences(of: "\n", with: " ")
        return single.count <= length ? single : String(single.prefix(length - 1)) + "…"
    }
}
