import Foundation
import Testing

@testable import Advisor

// Explore each short history once. Clocks are inputs, so the same histories
// run on every build, including ties and events exactly on the deadline.
// Check the shortest histories first so a failure reports a small example.
private func histories<Event>(_ events: [Event], length: Int, check: ([Event]) throws -> Void) rethrows {
    var count = 1
    for size in 1...length {
        count *= events.count
        for index in 0..<count {
            var n = index
            let history = (0..<size).map { _ in
                defer { n /= events.count }
                return events[n % events.count]
            }
            try check(history)
        }
    }
    // Follow with longer histories so several batches, windows or stalls
    // can interact. Use the high bits of a fixed-seed linear congruential
    // generator so a failing history is reproducible.
    var seed: UInt64 = 1
    for _ in 0..<128 {
        let history = (0..<40).map { _ in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return events[Int(seed >> 32) % events.count]
        }
        try check(history)
    }
}

private enum WriteEvent { case change, written, advance(Int) }

@Test func writeDelayFollowsThePendingChanges() throws {
    let start = SuspendingClock().now
    let events: [WriteEvent] = [.change, .written, .advance(1), .advance(9), .advance(10), .advance(11)]
    try histories(events, length: 5) { events in
        var debounce = WriteDebounce()
        var now = 0
        var changes = [Int]()
        for event in events {
            switch event {
            case .advance(let seconds): now += seconds
            case .written:
                debounce.written()
                changes.removeAll()
            case .change:
                changes.append(now)
                let deadline = min(now + 2, changes[0] + 10)
                let delay = debounce.delay(forChangeAt: start + .seconds(now))
                try #require(delay == .seconds(max(0, deadline - now)), "History: \(events)")
            }
        }
        // At the old deadline a fresh batch must still get the full quiet period.
        let probe = max(now, (changes.first ?? now) + 10)
        let delay = debounce.delay(forChangeAt: start + .seconds(probe))
        try #require(delay == (changes.isEmpty ? .seconds(2) : .zero), "History: \(events)")
    }
}

@Test func restartGrantsFollowTheSlidingWindow() throws {
    let start = Date(timeIntervalSince1970: 1_000)
    for (limit, window) in [(1, 60), (2, 6), (3, 60)] {
        try histories([0, 1, window - 1, window, window + 1], length: 5) { gaps in
            var budget = RestartBudget(limit: limit, window: TimeInterval(window))
            var grants = [Int]()
            var now = 0
            for gap in gaps {
                now += gap
                // Keep the whole history. A refusal never consumes a place.
                let recent = grants.filter { $0 > now - window }
                let granted = budget.take(at: start.addingTimeInterval(TimeInterval(now)))
                try #require(granted == (recent.count < limit), "Limit \(limit), window \(window), gaps \(gaps)")
                if granted { grants.append(now) }
            }
            // Bounded storage is itself a property of the budget.
            let kept: [Date] = try storedProperty("attempts", of: budget)
            let expected = grants.filter { $0 > now - window }.map { start.addingTimeInterval(TimeInterval($0)) }
            try #require(kept == expected, "Limit \(limit), window \(window), gaps \(gaps)")
        }
    }
}

private enum WatchEvent { case ping, check, answer, advance(Int) }

@Test func stallReportsFollowTheUnansweredPings() throws {
    let start = SuspendingClock().now
    for threshold in [3, 5] {
        let events: [WatchEvent] = [.ping, .check, .answer, .advance(1), .advance(threshold)]
        try histories(events, length: 6) { events in
            var detector = StallDetector(threshold: .seconds(threshold))
            var now = 0
            var pings = [Int]()
            var checks = [Int]()
            for event in events {
                let at = start + .seconds(now)
                let age = pings.first.map { now - $0 }
                let reported = checks.contains { $0 >= threshold }
                switch event {
                case .advance(let seconds): now += seconds
                case .ping:
                    let sent = detector.ping(at: at)
                    try #require(sent == pings.isEmpty, "Threshold \(threshold), history \(events)")
                    pings.append(now)
                case .check:
                    let result = detector.check(at: at)
                    let expected = age.flatMap { $0 >= threshold && !reported ? Duration.seconds($0) : nil }
                    try #require(result == expected, "Threshold \(threshold), history \(events)")
                    if let age { checks.append(age) }
                case .answer:
                    let result = detector.replied(at: at)
                    let expected = reported ? age.map { Duration.seconds($0) } : nil
                    try #require(result == expected, "Threshold \(threshold), history \(events)")
                    pings.removeAll()
                    checks.removeAll()
                }
            }
        }
    }
}
