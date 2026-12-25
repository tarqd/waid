# waid design

## Goal

A Timing-class automatic time tracker for macOS that is **local-only** (no cloud service, no account, no subscription) and **agent-native** (agents can read, categorize and add to your time data over MCP, and agent work is tracked as time). It's built around how professional-services people work: client engagements with budgets, internal projects, and time split by kind of work (presales, implementation, meetings).

## Decisions

| # | Decision | Why |
|---|---|---|
| 1 | macOS only for v1 | Capture quality is the product. macOS has a coherent API for it (NSWorkspace, Accessibility, AppleScript); Linux/Windows can come later behind the same `ActivitySample` boundary. |
| 2 | Swift + SwiftUI, SwiftPM, zero third-party dependencies | Native APIs, a native app later, and nothing to audit or update. SQLite comes from the system. |
| 3 | One SQLite file (WAL mode) is the only state | The daemon writes, and the MCP server and future app read and write concurrently. Backups and sync are "copy the file". |
| 4 | Headless daemon + stdio MCP server first, GUI second | Proves the hard part (capture) and the differentiator (MCP) before investing in UI. |
| 5 | Samples are merged into untrimmed observations as they're written; presence is derived when you ask | Storage stays small (one row per contiguous stretch of a stream, not one per 5 s), and nothing is thrown away at capture: the idle threshold is a setting read at query time, so changing it re-reads every past day with no data rewrite, and away time stays answerable. |
| 6 | Rules are evaluated at query time, assignments win | Adding a rule recategorizes history instantly, which makes agent-proposed rules cheap to try and to undo. |
| 7 | Activity sources (`window`, `agent:*`, later `browser:*`/`editor:*`) overlap and are reported separately | An agent working for 2 h while you're in Slack is real information; summing it with your window time would be a lie. |
| 8 | LLM categorization happens through MCP, not inside waid | The user's own agent (Claude Code, Claude Desktop, …) calls `top_uncategorized` → `create_rule`. waid never stores an API key or makes a network call. A built-in local model could be added later as an optional feature. |
| 9 | Hand-rolled MCP (stdio, protocol 2025-06-18, tools only) | About 200 lines, no dependency. Switch to the official Swift SDK if we need resources, prompts or HTTP transport. |
| 10 | **Activities** (observed) and **time entries** (claimed) are separate tables, as in Timing | Activities are automatic, fine-grained evidence you categorize but don't edit. Entries are intentional, coarse, editable, and what reports and billing use. Mixing them makes both worse. |
| 11 | Time entries never overlap | Entries are one timeline of what you claim; overlap is almost always a mistake. Parallel agent work stays an activity. |
| 12 | Entries link to activities by time overlap, not a join table | Resizing an entry automatically changes its evidence; there's nothing to keep in sync. |
| 13 | Drafts are only created on demand (`suggest_time_entries`), and agent time is excluded unless asked | Background drafts pile up unreviewed; agent time isn't automatically the user's to claim. A per-project "auto-confirm agent work" setting can come later. |
| 14 | Entries record their `author` (`user` or `agent:<MCP client name>`) and `origin` (timer, manual, from_activities, suggested) | You can always see, filter and undo what an agent wrote. |
| 15 | Projects are one table: with a client it's an engagement (status prospect/active/closed, optional hours budget and dates), without one it's internal | Engagements and internal projects behave the same everywhere else. Presales is just a prospect engagement, so if the deal is won its history stays with the client. |
| 16 | Category (kind of work) is a second dimension next to project, not a level in a tree | "How much presales across all clients this quarter" is a simple group-by, and there's no need for an "Acme / Meetings" in every client. |
| 17 | Rules set a project, a category, or both, and each is resolved independently | "App is Zoom → Meetings" plus "title contains Acme → Acme / Phase 2" gives Acme × Meetings without one rule per combination. |
| 18 | Billable is derived (project billable AND category not never-billable) and stored on the entry, unless set explicitly | Presales stays non-billable on a billable engagement, and internal work is never billable. Storing it means later changes to defaults don't rewrite history. |
| 19 | Clients carry domains; a URL on a client's domain attributes the activity to that client even with no project | Lots of client work happens in the browser (Jira, Confluence, their admin consoles). |
| 20 | Budgets are in hours only; no rates or invoicing | waid feeds the billing system (timesheet CSV), it doesn't replace it. |
| 21 | The daemon samples on focus-change events and keeps a timer as the heartbeat | Polling alone dates every switch up to one interval late and misses visits shorter than it. App activation and Accessibility notifications (focused window, main window, title) give the switch instant; the timer bounds what a crash loses, keeps the active stream current, and covers apps that post no notifications. Easy to reverse: drop the observer and the timer is the old daemon. |

## Architecture

```
            ┌──────────── waid daemon (launchd) ──────────────────────────────────┐
NSWorkspace │ FocusChangeObserver ─► MacActivitySampler ─► ActivityRecorder ─┐     │
AX / AS     │ (and a heartbeat timer)                                       ▼     │
            │ ClaudeCodeIngestor (every 5 min) ─►  Store ◄────────────────────────┼── waid mcp (stdio) ◄── Claude Code / Desktop / any MCP client
~/.claude/  │                                    (SQLite)                         │
            └───────────────────────────────────────▲─────────────────────────────┘
                                                    └────────── SwiftUI app (next)
```

- `WaidCore`: `Database` (SQLite wrapper), `Store` (schema, queries, summaries), `ChangeCoalescer` (when a run of focus and title changes is sampled), `ActivityRecorder` (writes the focus, active and locked streams from samples and lock/sleep/wake/unlock signals), `RuleEngine`, `TimeRange`, `ClaudeCodeIngestor`.
- `WaidCapture`: the only macOS-specific code. `FocusChangeObserver` reports when the front window may have changed; `MacActivitySampler` reads what is in front.
- `WaidMCP`: `MCPServer` (JSON-RPC over stdio) and `WaidTools` (the tool surface).
- `waid`: the CLI (`daemon`, `mcp`, `report`, `import`, `status`).

### Data model

```
clients       id, name, domains[]                                -- acme.com attributes URLs to Acme
projects      id, name, client_id NULL,                          -- client set = engagement, NULL = internal
              status (prospect | active | closed),               -- shown as "Acme / Phase 2" or "waid"
              billable, budget_hours, starts_on, ends_on, color
categories    id, name, billable                                 -- Presales (never billable), Implementation…
rules         id, project_id NULL, category_id NULL,             -- attribute activities at query time
              field, op, pattern, priority

observations  id, stream (focus | active | locked),              -- OBSERVED: evidence, three untrimmed streams
              source (window | agent:*),
              start_ts, end_ts,  -- end never NULL: an open observation ends at its last heartbeat
              open,              -- at most one open per (stream, source)
              zone, local_date,  -- IANA zone it happened in and its date there (ADR-0002)
              bundle_id, app_name, title, url, path,  -- focus payload; NULL on other streams
              external_id,       -- focus only; (source, external_id) unique, so importers are idempotent
              project_id, category_id, hidden, note,  -- overrides; otherwise rules decide
              meta

time_entries  id, start_ts, end_ts (NULL = running timer),       -- CLAIMED: editable, never overlapping
              zone, start_date, end_date (NULL while running),   -- local dates in the entry's zone
              project_id, category_id, title, notes, tags, billable,
              origin (timer | manual | from_activities | suggested | away),
              author (user | agent:<client>),
              status (draft | confirmed)

kv            key, value                                         -- bookkeeping and settings, e.g. importer last run,
                                                                 -- idle_threshold_seconds (default 180)
```

The schema is one CREATE block of STRICT tables, and SQLite enforces the observation rules itself: CHECKs keep `end_ts >= start_ts` and the payload and `external_id` on focus, a trigger rejects an observation overlapping another of the same stream and source (imported agent segments, which have an `external_id`, may overlap each other, since sessions run in parallel), and a trigger rejects changes to the time, identity, zone and payload of a closed observation with no `external_id`. Overrides and `meta` stay editable on any row, and imported rows stay upsertable. An Activity is a focus observation (`GLOSSARY.md`).

The closed-row trigger also freezes `open` and `external_id`: the trigger only guards rows that are closed and have no `external_id`, so reopening a row or giving it one would take it out of the trigger's reach and let its time be rewritten.

The daemon stamps each observation with the system zone at capture. Any other row written without a zone of its own takes the zone you were in at its start: the zone of the nearest earlier observation the daemon recorded, else the process zone (ADR-0002). Time entries and timers take this chain unless `create_time_entry` or `update_time_entry` is given a `zone` (an IANA identifier), and so do imported agent sessions and `record_agent_work`, whose transcripts carry UTC timestamps. Imported rows don't feed the chain, since their own zone came from it. An entry's local dates are recomputed in its zone on every write.

Terms below (Summary, Evidence, Unlogged time, Report) are defined in [`GLOSSARY.md`](../GLOSSARY.md).

Claimed time:
- **Summary** (`summarize`, `waid report`): time entry totals, confirmed only unless drafts are asked for, with billable time and utilization (billable ÷ total). Grouped by client, project, category or local date. This is the number to quote and bill.

Evidence for claiming time (the `evidence` tool, `waid report --evidence|--unlogged`), never presented as claimed time:
- **Evidence**: activity totals, where your time actually went, per source and never summed across sources (decision 7). Grouped by client, project, category, app, source or local date.
- **Unlogged time**: work a suggestion would offer you to claim (stretches where one project dominates, agents excluded) that no confirmed entry covers ("3 h on Acme you haven't logged, 2.5 h of it billable"). Billable follows the project and category, as for time entries (#18). Grouped by client, project, category or local date.

Two professional-services **Reports** sit on top of Summaries:
- **Budget status**: confirmed hours against `budget_hours` per engagement, plus unconfirmed drafts, remaining hours and burn.
- **Timesheet**: one row per day × project × category, with entry titles and notes as the billing narrative, exportable as CSV.

Days in every report are **local dates**: the date where the time happened, stored on each row in its own zone (ADR-0002), not the zone the report runs in, so a Tuesday in Tokyo stays Tuesday from anywhere. An observation has exactly one local date, its `local_date`, since the recorder closes and reopens at local midnight. A time entry keeps its `start_date` and `end_date`, and day grouping splits it at the midnights of its own zone: a 23:00 to 01:00 entry is one entry and two timesheet rows. Ranges agree with those day labels: named ranges (`today`, `this_week`, …) and date-only inputs select observations by `local_date` and time entries whose dates overlap the range's (a running entry is open-ended); weeks start on Monday whatever the locale. Explicit RFC 3339 timestamps select exact instants, and each piece is still labelled with its stored date. "Today" is the date now in the zone of the latest observation, else the process zone. See `GLOSSARY.md` (Local date). Suggestions and Unlogged time lay their buckets over each selected date's instants in the zones its activities were stamped with.

### Suggesting entries

`suggest_time_entries` cuts the range into 1-minute buckets and labels each with the project holding most of its counted activity time, plus the category holding most of that project's time. Buckets that are idle, unattributed or contested get no label. Runs with the same project and category within 5 minutes are merged, absorbing a short interruption between them (Xcode, a quick Slack check, Xcode → one block). Time already covered by entries is cut out, blocks under 10 minutes are dropped, and each draft is titled from its biggest window titles or agent session titles. Re-running replaces earlier suggestions in the range but never touches confirmed entries, drafts the user made, or suggested drafts edited since (`updated_ts` differs from `created_ts`); the time those cover is skipped, and the response counts the drafts kept and replaced.

The response also says what was left out (`excluded`), so an empty result explains itself: agent sessions when they aren't included, activities with no project, and blocks under the minimum. Each is clock time no time entry covers, with parallel sessions counted once. Agents run alongside your own work, so the figures can overlap and aren't summed. Buckets that are contested or mostly idle aren't reported.

### Capture details

- The front app is sampled whenever it may have changed (another app activated, or the front app's focused window, main window or window title changed, with a burst collapsed into one sample 200 ms after it settles, or 1 s after it began; title changes alone cause at most one sample every 2 s) and on a 5 s heartbeat, and every sample, lock, sleep, wake and unlock is passed to the recorder with the system zone. Accessibility requests time out after 1 s so a hung app can't stall the run loop. An app that can't be subscribed to yet, because it is still launching, is asked again while it stays in front.
- `focus`: a change of app, title, URL or document starts a new observation (a progress spinner in front of a title is ignored, and the title is stored as first seen), and the previous one is closed at the moment of the switch. Gaps longer than 3× the interval close it at its last heartbeat. Nothing is trimmed: a window left in front while you read or step away stays one observation.
- `active`: extends while input was seen within one interval of a sample, and closes at the last input instant once it wasn't. The next input opens a new one.
- `locked`: sleep, screens-did-sleep, session-resign and `com.apple.screenIsLocked` close the open focus and active observations and open a locked one; did-wake, screens-did-wake, session-became-active and `com.apple.screenIsUnlocked` close it. Sleep delivers no heartbeats, so closing on wake covers the gap. Wake fires while the lock screen is still up, so after a screen lock or session resign the daemon ignores did-wake and screens-did-wake, and only screen-unlocked or session-became-active end it.
- Before an observation is extended past local midnight in the stamp zone, it is closed at that midnight and continued in a new one, so each has one local date. On start, the recorder closes whatever a previous run left open at its stored end.
- **Present** time is the `active` stream with gaps no longer than the idle threshold T bridged. T is `idle_threshold_seconds` in `kv` (default 180 s, from 0 to 24 hours), read at query time and changed with `set_idle_threshold` or `waid settings idle-threshold`, and the active observations are read over the range widened by T on both sides, so a gap at a range's edge is judged by the input beyond it.
- **Attribution** (`TimeAccounting.counted`): a `window` focus observation counts its extent intersected with present time, minus locked time. Any other source (an agent session) counts its full extent, since it says nothing about whether you were present and runs behind a locked screen; agent observations never make you present. An **Activity** keeps its extent (the focus observation's start and end) and carries its counted intervals; its duration is their sum. Evidence, the suggester's bucket labelling, unlogged time and `top_uncategorized` clip each counted interval to the range rather than the extent; on a date range, which selects an activity by its local date, all of its counted intervals count.
- **Away** time (`Store.away(in:)`) is observed time, a window in front or the machine locked, minus present time; locked time is always away. Agent observations are not observed time for this. No tool exposes it yet.
- Claude Code transcripts (`~/.claude/projects/**/*.jsonl`) become one span per active segment. Only `user` and `assistant` lines count as activity. Bookkeeping lines (`data-flow-records`, `queue-operation`, `api-request`, …) don't, nor do `system` and `attachment` lines, which are also written while nobody is working. Segments split on gaps over 15 min.
- Each segment is titled separately, since long sessions get renamed: the latest `custom-title` (set by the user) at or before its end, else the latest `ai-title` (generated). A segment that ended before the session's first title gets that title. A custom title set later doesn't replace the generated title of earlier segments. Sessions with neither use the `summary`, then the first prompt. Title lines carry no timestamp, so each is dated by the latest conversation line written before it; one written between two segments therefore counts for the earlier one too. Only the main transcript's titles count, not its subagents'.
- A session's subagent transcripts (`<session>/subagents/**`) carry its session id, so a session is imported from all of its transcripts together, and time when any of its agents was working counts once.
- A segment's working directory is stored as `path`, falling back to the session's most common one. If the session has none, the project folder's name is decoded, but only if exactly one existing directory matches: the encoding turns every character but ASCII letters and digits into `-`, so a name can stand for several paths. Otherwise `path` stays NULL.
- An import replaces everything it holds for a session (`<session id>#<index>`), so segments that no longer exist are deleted. Project, category, note and hidden overrides follow the time they were set on, not the index. Sessions whose main transcript is gone from disk, or with a transcript that can't be read, are left as they are.
- Imports skip unchanged transcripts, so a change to these rules reaches older sessions only with `waid import --full`. Databases from before bookkeeping lines were ignored, or from before segments were titled from `custom-title` and `ai-title`, need it once.

## Roadmap

**Next: make the daemon trustworthy on a real Mac**
- [ ] Dogfood for a week and tune the interval, idle threshold and sampling cost.
- [ ] Privacy controls: excluded apps/URLs, private browsing detection, a "pause tracking" switch, title redaction.
- [ ] Firefox URL capture (no AppleScript; needs AX on the URL bar or an extension).
- [ ] Signed and notarized build so the Accessibility permission sticks across updates.

**SwiftUI app**
- [ ] A menu bar item with the current activity, timer, pause control and today's total.
- [ ] Calendar import (EventKit, on-device): meetings become activities, attributed to clients by attendee domain.
- [ ] A day timeline with activities and entries side by side: drag over activities to create an entry, review and confirm drafts, and a rule editor.
- [ ] Reports and CSV/JSON export.
- [ ] The app embeds the daemon (an `SMAppService` login item) instead of a hand-installed launchd plist.

**Agents**
- [ ] Generic importers: Codex CLI, Cursor, Aider, and git commits as time anchors.
- [ ] MCP prompts: "categorize my week", "draft timesheet for client X".
- [ ] Optional HTTP MCP transport on localhost, for clients that can't spawn processes.
- [ ] Optional on-device categorization model, for people who don't run an agent.

**Later**
- [ ] Sync between your own Macs through a folder you control (iCloud Drive or Syncthing), merging change logs per device.
- [ ] Linux/Windows capture backends.
