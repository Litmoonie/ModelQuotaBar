import Foundation

/// Estimates current Claude usage from the last official value and the local responses since then.
///
/// Official values (status line, desktop samples) can be minutes to days old. Local responses are
/// converted to percentage points with a rate measured from the official values themselves: points
/// gained per dollar of local use, over the newest increases. The rate is never hard-coded, because
/// plans, models and temporary limits change it. Without enough data there is no estimate.
struct ClaudeUsageEstimator {
    /// Usage reported by Claude at one time, in percent.
    struct Value: Equatable {
        let time: TimeInterval
        let used: Double
    }

    struct Estimate: Equatable {
        let used: Double
        /// Nil when the end of the window is not known.
        let resetsAt: TimeInterval?
        /// False when there was no local use after the official value (or since the window start).
        let includesLocalUse: Bool
    }

    static let fiveHourLength: TimeInterval = 5 * 3_600
    static let weekLength: TimeInterval = 7 * 86_400
    /// Official increase, in points, over which the rate is measured. More points mean less
    /// rounding error, fewer points follow a changed limit sooner.
    static let fiveHourCalibrationPoints = 10.0
    static let weeklyCalibrationPoints = 5.0
    /// Official values are whole numbers, so an increase of 2 points can be at most twice the real one.
    static let calibrationStep = 2.0
    /// Official values further apart may lie in different windows, unless the window is known.
    static let maximumFiveHourGap: TimeInterval = 30 * 60
    static let maximumWeeklyGap: TimeInterval = 86_400
    /// Status lines can arrive out of order and step back a little; a larger drop is real.
    static let dropTolerance = 2.0

    private let times: [TimeInterval]
    /// Cumulative cost up to and including each response.
    private let totals: [Double]
    private let fiveHourValues: [Value]
    private let weeklyValues: [Value]
    private let knownFiveHour: ClaudeQuota.Window?
    private let knownWeek: ClaudeQuota.Window?

    /// `responses` and the values must be sorted by time. The known windows are the latest ones
    /// with an official reset time; they may have ended.
    init(responses: [ClaudeLocalResponse], fiveHour: [Value], weekly: [Value],
         knownFiveHour: ClaudeQuota.Window?, knownWeek: ClaudeQuota.Window?) {
        times = responses.map(\.time)
        var sum = 0.0
        totals = responses.map { sum += $0.cost; return sum }
        fiveHourValues = fiveHour
        weeklyValues = weekly
        self.knownFiveHour = knownFiveHour
        self.knownWeek = knownWeek
    }

    // MARK: Current usage

    /// Current 5-hour usage. Nil when no window is active, or when there was local use but no rate.
    func fiveHour(now: TimeInterval) -> Estimate? {
        guard let window = fiveHourWindow(now: now) else { return nil }
        return estimate(from: fiveHourValues, start: window.start, resetsAt: window.isKnown ? window.end : nil,
                        rate: fiveHourRate(now: now), now: now)
    }

    /// Current weekly usage. Nil when the current week is unknown, or when there was local use but no rate.
    func weekly(now: TimeInterval) -> Estimate? {
        if let start = weekStart(at: now) {
            return estimate(from: weeklyValues, start: start, resetsAt: start + Self.weekLength,
                            rate: weeklyRate(now: now), now: now)
        }
        // Unknown reset time: the longer ago the last value, the likelier a reset since then.
        guard let last = weeklyValues.last(where: { $0.time <= now }),
              now - last.time <= Self.maximumWeeklyGap else { return nil }
        return estimate(from: weeklyValues, start: last.time, resetsAt: nil, rate: weeklyRate(now: now), now: now)
    }

    private func estimate(from values: [Value], start: TimeInterval, resetsAt: TimeInterval?, rate: Double?,
                          now: TimeInterval) -> Estimate? {
        // A window starts at 0, and a response at its very start already belongs to it.
        let latest = values.last { $0.time >= start && $0.time <= now } ?? Value(time: start.nextDown, used: 0)
        let cost = cost(after: latest.time, through: now)
        guard cost > 0 else { return Estimate(used: latest.used, resetsAt: resetsAt, includesLocalUse: false) }
        guard let rate else { return nil }
        return Estimate(used: min(100, latest.used + rate * cost), resetsAt: resetsAt, includesLocalUse: true)
    }

    // MARK: Rate

    func fiveHourRate(now: TimeInterval) -> Double? {
        var values = fiveHourValues
        var window: ClosedRange<TimeInterval>?
        if let known = knownFiveHour {
            // Usage is 0 when a window starts. In front, it also precedes a value of the same moment.
            let start = known.resetsAt - Self.fiveHourLength
            window = start...known.resetsAt
            values.insert(Value(time: start, used: 0), at: 0)
            values.sort { $0.time < $1.time }
        }
        return rate(values, points: Self.fiveHourCalibrationPoints, now: now) { earlier, later in
            if let window, window.contains(earlier) || window.contains(later) {
                return window.contains(earlier) && window.contains(later)
            }
            return later - earlier <= Self.maximumFiveHourGap
        }
    }

    func weeklyRate(now: TimeInterval) -> Double? {
        var values = weeklyValues
        if let week = weekStart(at: now) {
            // Usage is 0 when a week starts. The retention covers at most three such times.
            values = (0...2).map { Value(time: week - Double($0) * Self.weekLength, used: 0) } + values
            values.sort { $0.time < $1.time }
        }
        return rate(values, points: Self.weeklyCalibrationPoints, now: now) { earlier, later in
            if let week = weekStart(at: earlier) { return later < week + Self.weekLength }
            return later - earlier <= Self.maximumWeeklyGap
        }
    }

    /// Points per dollar over the newest official increases that add up to `points`.
    private func rate(_ values: [Value], points: Double, now: TimeInterval,
                      sameWindow: (TimeInterval, TimeInterval) -> Bool) -> Double? {
        // Local use is complete only within the retention of the reader.
        let cutoff = max(limitChange(now: now), now - ClaudeLocalUsageReader.retention)
        // Official increases with their local cost, newest first, joined to steps of a minimum size.
        var steps: [(rise: Double, cost: Double)] = []
        var step = (rise: 0.0, cost: 0.0)
        for (earlier, later) in zip(values, values.dropFirst()).reversed() where later.time <= now {
            guard earlier.time >= cutoff else { break }
            // At 100% further use is paid with usage credits and no longer raises the value.
            guard later.used >= earlier.used, later.used < 100, sameWindow(earlier.time, later.time) else { continue }
            let cost = cost(after: earlier.time, through: later.time)
            guard cost > 0 else { continue }
            step.rise += later.used - earlier.used
            step.cost += cost
            guard step.rise >= Self.calibrationStep else { continue }
            steps.append(step)
            step = (0, 0)
        }
        // A single step cannot be checked against others.
        guard steps.count > 1 else { return nil }

        // Use outside this Mac (chat, phone) raises the official value with little local cost. A step
        // therefore counts at most twice the typical rate: the cost-weighted median of all steps.
        let half = steps.reduce(0) { $0 + $1.cost } / 2
        var covered = 0.0
        let typical = steps.sorted { $0.rise * $1.cost < $1.rise * $0.cost }
            .first { covered += $0.cost; return covered >= half }.map { $0.rise / $0.cost } ?? 0
        var total = (rise: 0.0, cost: 0.0)
        for step in steps {
            total.rise += min(step.rise, 2 * typical * step.cost)
            total.cost += step.cost
            if total.rise >= points { return total.rise / total.cost }
        }
        return nil
    }

    /// Time of the newest official value that follows a change of the limits themselves (another
    /// plan, a manual reset). Older values say nothing about the current rate.
    ///
    /// Within a week usage only grows, so a drop means the limits changed. Without a known weekly
    /// reset time any drop counts, since a reset cannot be told from a change.
    private func limitChange(now: TimeInterval) -> TimeInterval {
        for (earlier, later) in zip(weeklyValues, weeklyValues.dropFirst()).reversed() where later.time <= now {
            guard earlier.used - later.used > Self.dropTolerance else { continue }
            if let week = weekStart(at: earlier.time), later.time >= week + Self.weekLength { continue }
            return later.time
        }
        return -.infinity
    }

    // MARK: Windows

    /// Start of the week containing `time`: the weekly limit resets at the same time every week.
    private func weekStart(at time: TimeInterval) -> TimeInterval? {
        guard let known = knownWeek else { return nil }
        return known.resetsAt + ((time - known.resetsAt) / Self.weekLength).rounded(.down) * Self.weekLength
    }

    /// The 5-hour window containing `now`. Without a current official reset time it is followed from
    /// the last known one: the next window starts with the first use after the previous window ended.
    private func fiveHourWindow(now: TimeInterval) -> (start: TimeInterval, end: TimeInterval, isKnown: Bool)? {
        if let known = knownFiveHour, known.resetsAt > now {
            return (known.resetsAt - Self.fiveHourLength, known.resetsAt, true)
        }
        guard var cursor = knownFiveHour?.resetsAt ?? windowStartAfterPause(before: now) else { return nil }

        while true {
            // The first sign of use: a local response or an official value above 0.
            let next = index(after: cursor, inclusive: true)
            let response = next < times.count ? times[next] : .infinity
            let value = fiveHourValues.first { $0.time >= cursor && $0.used > 0 }?.time ?? .infinity
            let use = min(response, value)
            guard use <= now else { return nil }
            var start = max(cursor, Self.windowStart(use))

            // An official drop means that a new window started between the two values.
            let end = min(now, start + Self.fiveHourLength)
            let inside = fiveHourValues.filter { $0.time >= start && $0.time <= end }
            for (earlier, later) in zip(inside, inside.dropFirst()) where later.used < earlier.used {
                let next = index(after: earlier.time)
                let use = min(next < times.count ? times[next] : .infinity, later.time)
                start = max(earlier.time.nextUp, Self.windowStart(use))
            }
            if start + Self.fiveHourLength > now { return (start, start + Self.fiveHourLength, false) }
            cursor = start + Self.fiveHourLength
        }
    }

    /// Claude starts a 5-hour window at the first use, rounded down to 10 minutes.
    private static func windowStart(_ use: TimeInterval) -> TimeInterval { (use / 600).rounded(.down) * 600 }

    /// The latest sign of use after a pause of at least 5 hours starts a window. Official values above 0
    /// are signs too: use elsewhere, such as chat, can come before the first local response.
    private func windowStartAfterPause(before now: TimeInterval) -> TimeInterval? {
        let signs = (times + fiveHourValues.filter { $0.used > 0 }.map(\.time)).filter { $0 <= now }.sorted()
        guard var index = signs.indices.last else { return nil }
        while index > 0, signs[index] - signs[index - 1] < Self.fiveHourLength { index -= 1 }
        return Self.windowStart(signs[index])
    }

    // MARK: Local cost

    /// Index of the first response after `time` (or at it, when `inclusive`).
    private func index(after time: TimeInterval, inclusive: Bool = false) -> Int {
        var low = 0, high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time || (!inclusive && times[middle] == time) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func cost(after start: TimeInterval, through end: TimeInterval) -> Double {
        let first = index(after: start), last = index(after: end)
        guard last > first else { return 0 }
        return totals[last - 1] - (first > 0 ? totals[first - 1] : 0)
    }
}
