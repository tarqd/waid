import XCTest
@testable import WaidCore

final class ChangeCoalescerTests: XCTestCase {
    /// When samples happen for `changes` (in time order), firing each due time
    /// that passes before the next change, as the daemon's timer would.
    func samples(_ changes: [(ChangeCoalescer.Change, Double)]) -> [Double] {
        var coalescer = ChangeCoalescer(debounce: 0.2, maxWait: 1, titleSpacing: 2)
        var due: Double?
        var fired: [Double] = []
        func fire(before now: Double) {
            guard let at = due, at <= now else { return }
            coalescer.sampled(at: at)
            fired.append(at)
            due = nil
        }
        for (change, now) in changes {
            fire(before: now)
            due = coalescer.changed(change, at: now)
        }
        fire(before: .infinity)
        return fired
    }

    func assertSamples(_ changes: [(ChangeCoalescer.Change, Double)], at expected: [Double], line: UInt = #line) {
        let actual = samples(changes)
        XCTAssertEqual(actual.count, expected.count, "\(actual)", line: line)
        for (a, e) in zip(actual, expected) { XCTAssertEqual(a, e, accuracy: 0.001, line: line) }
    }

    func testABurstIsSampledOnceAfterItSettles() {
        assertSamples([(.focus, 0), (.title, 0.1), (.title, 0.25)], at: [0.45])
    }

    func testAFocusBurstThatNeverSettlesIsSampledAtTheMaximumWait() {
        assertSamples((0..<10).map { (.focus, Double($0) * 0.15) }, at: [1, 1.55])
    }

    func testConstantTitleChangesAreSampledButNoFasterThanTheSpacing() {
        // Every 100 ms for just under 6 s: never quiet for the debounce.
        assertSamples((0..<59).map { (.title, Double($0) * 0.1 + 0.05) }, at: [1.05, 3.05, 5.05, 7.05])
    }

    func testATitleChangeAfterAQuietSpellIsNotDelayed() {
        assertSamples([(.title, 0), (.title, 10)], at: [0.2, 10.2])
    }

    func testAFocusChangeIsNotHeldBackByTitleSpacing() {
        // The second title waits for 2.2; the focus change doesn't.
        assertSamples([(.title, 0), (.title, 0.5), (.focus, 1.8)], at: [0.2, 2.0])
    }
}
