import Foundation

/// Decides when a run of change notifications should be sampled.
///
/// - A burst collapses into one sample, `debounce` after its last change, so
///   the sample sees what the burst settled on.
/// - A burst that never settles is sampled anyway `maxWait` after it began.
/// - Samples caused by title changes alone are at least `titleSpacing` apart,
///   so a title that counts or animates can't sample without limit. The first
///   one after a quiet spell isn't delayed, and a focus change never is.
///
/// Times are seconds on any one monotonic clock.
public struct ChangeCoalescer {
    public enum Change: Sendable {
        /// Another app or window came to the front.
        case focus
        /// The window in front changed its title.
        case title
    }

    private let debounce: TimeInterval
    private let maxWait: TimeInterval
    private let titleSpacing: TimeInterval
    private var pending: (kind: Change, since: TimeInterval)?
    private var lastTitleSample: TimeInterval?

    public init(debounce: TimeInterval = 0.2, maxWait: TimeInterval = 1, titleSpacing: TimeInterval = 2) {
        self.debounce = debounce
        self.maxWait = maxWait
        self.titleSpacing = titleSpacing
    }

    /// Notes a change at `now` and returns when to sample, replacing any
    /// time returned before.
    public mutating func changed(_ change: Change, at now: TimeInterval) -> TimeInterval {
        var burst = pending ?? (change, now)
        // A focus change doesn't inherit the wait of the titles before it.
        if change == .focus && burst.kind == .title { burst = (.focus, now) }
        pending = burst
        let settled = min(now + debounce, burst.since + maxWait)
        guard burst.kind == .title, let lastTitleSample else { return settled }
        return max(settled, lastTitleSample + titleSpacing)
    }

    /// Notes that the pending burst was sampled at `now`.
    public mutating func sampled(at now: TimeInterval) {
        if pending?.kind == .title { lastTitleSample = now }
        pending = nil
    }
}
