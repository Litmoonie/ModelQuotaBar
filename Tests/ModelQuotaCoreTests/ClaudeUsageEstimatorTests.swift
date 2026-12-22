import Foundation
@testable import ModelQuotaCore
import XCTest

final class ClaudeUsageEstimatorTests: XCTestCase {
    private typealias Value = ClaudeUsageEstimator.Value
    private let hour: TimeInterval = 3_600
    private let day: TimeInterval = 86_400
    /// A multiple of 10 minutes, like the start of a 5-hour window.
    private let base: TimeInterval = 1_800_000_000

    private func estimator(_ responses: [(TimeInterval, Double)], fiveHour: [(TimeInterval, Double)] = [],
                           weekly: [(TimeInterval, Double)] = [], fiveHourResets: TimeInterval? = nil,
                           weekResets: TimeInterval? = nil) -> ClaudeUsageEstimator {
        ClaudeUsageEstimator(
            responses: responses.map { ClaudeLocalResponse(time: base + $0.0, cost: $0.1) },
            fiveHour: fiveHour.map { Value(time: base + $0.0, used: $0.1) },
            weekly: weekly.map { Value(time: base + $0.0, used: $0.1) },
            knownFiveHour: fiveHourResets.map { ClaudeQuota.Window(usedPercentage: 0, resetsAt: base + $0) },
            knownWeek: weekResets.map { ClaudeQuota.Window(usedPercentage: 0, resetsAt: base + $0) }
        )
    }

    // MARK: Rate

    func testRateNeedsEnoughOfficialIncrease() throws {
        let few = estimator([(300, 2), (900, 2)], fiveHour: [(0, 0), (600, 4), (1_200, 9)])
        XCTAssertNil(few.fiveHourRate(now: base + hour))
        XCTAssertNil(few.fiveHour(now: base + hour).map { $0.includesLocalUse ? $0 : nil } ?? nil)
        let enough = estimator([(300, 2), (900, 2)], fiveHour: [(0, 0), (600, 4), (1_200, 10)])
        XCTAssertEqual(try XCTUnwrap(enough.fiveHourRate(now: base + hour)), 2.5, accuracy: 1e-9)
        // One increase could be use elsewhere: it needs a second one to compare with.
        let single = estimator([(300, 2), (900, 2)], fiveHour: [(0, 0), (1_200, 10)])
        XCTAssertNil(single.fiveHourRate(now: base + hour))
    }

    func testSmallIncreasesAreJoinedSoThatRoundingCancelsOut() throws {
        // A quarter point per interval: the whole numbers rise in every fourth one only.
        let count = 60
        let slow = estimator((1...count).map { (Double($0) * 300 - 1, 1) },
                             fiveHour: (0...count).map { (Double($0) * 300, Double($0 / 4)) })
        XCTAssertEqual(try XCTUnwrap(slow.fiveHourRate(now: base + Double(count) * 300)), 0.25, accuracy: 0.03)
    }

    func testRateUsesNewestIncreasesFirst() throws {
        // The limit doubled: the newest 10 points cost twice as much as the older ones.
        let doubled = estimator([(300, 10), (900, 20), (1_500, 20)],
                                fiveHour: [(0, 0), (600, 20), (1_200, 40), (1_800, 60)])
        XCTAssertEqual(try XCTUnwrap(doubled.fiveHourRate(now: base + hour)), 1, accuracy: 1e-9)
    }

    func testRateIgnoresIntervalsThatMaySpanAReset() throws {
        // 40 minutes between values of unknown windows, then a drop, then two usable intervals.
        let mixed = estimator([(600, 50), (3_000, 50), (3_700, 2), (4_000, 3)],
                              fiveHour: [(0, 0), (2_400, 30), (3_600, 1), (3_900, 5), (4_200, 11)])
        XCTAssertEqual(try XCTUnwrap(mixed.fiveHourRate(now: base + 2 * hour)), 2, accuracy: 1e-9)
    }

    func testLongIntervalInsideKnownFiveHourWindowCounts() throws {
        // Usage was 0 when the known window started, 2 hours before the first official value.
        let responses: [(TimeInterval, Double)] = [(hour, 5), (3 * hour, 5)]
        let known = estimator(responses, fiveHour: [(2 * hour, 10), (4 * hour, 20)], fiveHourResets: 5 * hour)
        XCTAssertEqual(try XCTUnwrap(known.fiveHourRate(now: base + 4 * hour)), 2, accuracy: 1e-9)
        let unknown = estimator(responses, fiveHour: [(0, 0), (2 * hour, 10), (4 * hour, 20)])
        XCTAssertNil(unknown.fiveHourRate(now: base + 4 * hour))
    }

    func testWindowStartPrecedesAValueOfTheSameMoment() throws {
        // The 5 points at the very start of the window have no local cost. Both steps are needed for a rate.
        let responses: [(TimeInterval, Double)] = [(300, 1), (900, 1)]
        let fiveHour = estimator(responses, fiveHour: [(0, 5), (600, 10), (1_200, 15)], fiveHourResets: 5 * hour)
        XCTAssertEqual(try XCTUnwrap(fiveHour.fiveHourRate(now: base + hour)), 5, accuracy: 1e-9)
        let week = estimator(responses, weekly: [(0, 5), (600, 8), (1_200, 11)], weekResets: 7 * day)
        XCTAssertEqual(try XCTUnwrap(week.weeklyRate(now: base + hour)), 3, accuracy: 1e-9)
    }

    func testUseOutsideThisMacBarelyRaisesTheRate() throws {
        // 1 point per dollar; then 30 points appear with almost no local use (chat, phone).
        let outside = estimator([(300, 5), (900, 0.1), (1_500, 5)],
                                fiveHour: [(0, 0), (600, 5), (1_200, 35), (1_800, 40)])
        XCTAssertLessThan(try XCTUnwrap(outside.fiveHourRate(now: base + hour)), 1.1)
        // The same when it is the newest increase and large enough on its own.
        let newest = estimator([(300, 5), (900, 5), (1_500, 0.2)],
                               fiveHour: [(0, 0), (600, 5), (1_200, 10), (1_800, 25)])
        XCTAssertLessThan(try XCTUnwrap(newest.fiveHourRate(now: base + hour)), 1.1)
        // Many small ones cannot add up to a wrong rate either: at most twice the typical one.
        let polls = 20
        let chat = estimator([(100, 20), (400, 20)] + (2..<polls).map { (Double($0) * 300 + 100, 0.05) },
                             fiveHour: [(0, 0), (300, 20), (600, 40)] + (3...polls).map { (Double($0) * 300, 38 + Double($0) * 2) })
        XCTAssertLessThanOrEqual(try XCTUnwrap(chat.fiveHourRate(now: base + Double(polls) * 300)), 2)
    }

    func testIncreaseWithoutLocalUseIsNotCalibration() throws {
        let elsewhere = estimator([], fiveHour: [(0, 0), (600, 20), (1_200, 40)])
        XCTAssertNil(elsewhere.fiveHourRate(now: base + hour))
        let partly = estimator([(900, 5), (2_100, 5)], fiveHour: [(0, 0), (600, 30), (1_200, 35), (1_800, 60), (2_400, 65)])
        XCTAssertEqual(try XCTUnwrap(partly.fiveHourRate(now: base + hour)), 1, accuracy: 1e-9)
    }

    func testUseBeyondTheLimitIsNotCalibration() throws {
        // At 100% further use is paid with credits and does not raise the value.
        let full = estimator([(300, 5), (700, 5), (900, 500), (1_500, 500)],
                             fiveHour: [(0, 0), (600, 10), (800, 20), (1_200, 100), (1_800, 100)])
        XCTAssertEqual(try XCTUnwrap(full.fiveHourRate(now: base + hour)), 2, accuracy: 1e-9)
    }

    func testWeeklyRateDoesNotMixWeeks() throws {
        // 0% last week and the reset two days later are not an interval without any increase.
        let weeks = estimator([(day, 100), (2.5 * day, 4), (3.5 * day, 6)], weekly: [(0, 0), (3 * day, 4), (4 * day, 10)],
                              weekResets: 2 * day)
        XCTAssertEqual(try XCTUnwrap(weeks.weeklyRate(now: base + 4 * day)), 1, accuracy: 1e-9)
    }

    func testDamagedResetTimesAreHarmless() {
        for reset in [1e-300, 1, 1e12, 1e18, 1e30, 1e300, .greatestFiniteMagnitude] {
            let damaged = ClaudeUsageEstimator(
                responses: [ClaudeLocalResponse(time: base, cost: 1), ClaudeLocalResponse(time: base + 60, cost: 1)],
                fiveHour: [Value(time: -1e300, used: 5), Value(time: base, used: 10)],
                weekly: [Value(time: -1e300, used: 5), Value(time: base, used: 10)],
                knownFiveHour: ClaudeQuota.Window(usedPercentage: 5, resetsAt: reset),
                knownWeek: ClaudeQuota.Window(usedPercentage: 5, resetsAt: reset)
            )
            for estimate in [damaged.fiveHour(now: base + hour), damaged.weekly(now: base + hour)] {
                XCTAssertTrue(estimate.map { (0...100).contains($0.used) } ?? true, "reset \(reset)")
            }
        }
    }

    func testIntervalsOlderThanTheLocalDataAreIgnored() {
        // Part of the local use in this interval is older than the reader's retention.
        let old = estimator([(5 * hour, 1), (13 * hour, 1)], weekly: [(0, 0), (10 * hour, 25), (20 * hour, 50)])
        XCTAssertNotNil(old.weeklyRate(now: base + 14 * day))
        XCTAssertNil(old.weeklyRate(now: base + 14 * day + 1))
    }

    // MARK: Changed limits

    func testPlanChangeDiscardsOlderCalibration() throws {
        // 1 point per dollar; a plan upgrade then lowers 40% to 10% within the same week.
        let before: [(TimeInterval, Double)] = [(day, 40), (3 * day, 20), (4 * day, 30)]
        let upgraded = estimator(before, weekly: [(0, 0), (2 * day, 40), (3.5 * day, 10)], weekResets: 6.5 * day)
        XCTAssertNil(upgraded.weeklyRate(now: base + 5 * day))
        // Without a rate there is no estimate: the official value stays.
        XCTAssertNil(upgraded.weekly(now: base + 5 * day))

        // New values measure the new rate: 0.2 points per dollar.
        let measured = estimator([(day, 40), (3 * day, 20), (3.8 * day, 15), (4.5 * day, 15), (5.5 * day, 10)],
                                 weekly: [(0, 0), (2 * day, 40), (3.5 * day, 10), (4 * day, 13), (5 * day, 16)],
                                 weekResets: 6.5 * day)
        XCTAssertEqual(try XCTUnwrap(measured.weeklyRate(now: base + 6 * day)), 0.2, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(measured.weekly(now: base + 6 * day)).used, 18, accuracy: 1e-9)
    }

    func testPlanChangeAlsoDiscardsFiveHourCalibration() {
        let fiveHour: [(TimeInterval, Double)] = [(0, 0), (300, 10), (600, 20), (2_400, 4)]
        let responses: [(TimeInterval, Double)] = [(200, 5), (500, 5), (1_200, 10)]
        let same = estimator(responses, fiveHour: fiveHour, weekly: [(0, 30), (2_400, 31)], weekResets: day)
        XCTAssertNotNil(same.fiveHourRate(now: base + hour))
        let changed = estimator(responses, fiveHour: fiveHour, weekly: [(0, 30), (2_400, 8)], weekResets: day)
        XCTAssertNil(changed.fiveHourRate(now: base + hour))
    }

    func testWeeklyResetAndSmallStepsBackAreNotPlanChanges() throws {
        // Out-of-order status lines can step back a point or two.
        let use: [(TimeInterval, Double)] = [(0.5 * hour, 5), (1.5 * hour, 5)]
        let rise: [(TimeInterval, Double)] = [(0, 0), (hour, 5), (2 * hour, 10)]
        let step = estimator(use + [(3 * hour, 1)], weekly: rise + [(4 * hour, 8)], weekResets: 5 * day)
        XCTAssertEqual(try XCTUnwrap(step.weeklyRate(now: base + 5 * hour)), 1, accuracy: 1e-9)
        let reset = estimator(use, weekly: rise + [(30 * hour, 0)], weekResets: day)
        XCTAssertEqual(try XCTUnwrap(reset.weeklyRate(now: base + 31 * hour)), 1, accuracy: 1e-9)
        // With an unknown reset time a drop may be either, so older values are not trusted.
        let unknown = estimator(use, weekly: rise + [(30 * hour, 0)])
        XCTAssertNil(unknown.weeklyRate(now: base + 31 * hour))
    }

    // MARK: 5-hour window

    /// 2 points per dollar.
    private let calibration: [(TimeInterval, Double)] = [(100, 2.5), (400, 2.5)]
    private let calibrated: [(TimeInterval, Double)] = [(0, 0), (300, 5), (600, 10)]

    func testEstimateAddsLocalUseToLatestValue() throws {
        let current = estimator(calibration + [(hour, 3)], fiveHour: calibrated, fiveHourResets: 5 * hour)
        let estimate = try XCTUnwrap(current.fiveHour(now: base + 2 * hour))
        XCTAssertEqual(estimate.used, 16, accuracy: 1e-9)
        XCTAssertEqual(estimate.resetsAt, base + 5 * hour)
        XCTAssertTrue(estimate.includesLocalUse)
    }

    func testEstimateIsLimitedTo100() throws {
        let heavy = estimator(calibration + [(hour, 1_000)], fiveHour: calibrated, fiveHourResets: 5 * hour)
        XCTAssertEqual(heavy.fiveHour(now: base + 2 * hour)?.used, 100)
    }

    func testNextWindowStartsWithFirstUseRoundedDownToTenMinutes() throws {
        // First use 6 h 03 min after the base: the window runs from 6 h to 11 h.
        let next = estimator(calibration + [(6 * hour + 180, 2), (10.9 * hour, 1)], fiveHour: calibrated,
                             fiveHourResets: 5 * hour)
        XCTAssertNil(next.fiveHour(now: base + 6 * hour))
        XCTAssertEqual(try XCTUnwrap(next.fiveHour(now: base + 7 * hour)).used, 4, accuracy: 1e-9)
        XCTAssertNil(try XCTUnwrap(next.fiveHour(now: base + 7 * hour)).resetsAt)
        XCTAssertEqual(try XCTUnwrap(next.fiveHour(now: base + 11 * hour - 1)).used, 6, accuracy: 1e-9)
        XCTAssertNil(next.fiveHour(now: base + 11 * hour))
    }

    func testResponseAtTheWindowStartCounts() throws {
        let exact = estimator(calibration + [(6 * hour, 2)], fiveHour: calibrated, fiveHourResets: 5 * hour)
        XCTAssertEqual(try XCTUnwrap(exact.fiveHour(now: base + 6 * hour)).used, 4, accuracy: 1e-9)
    }

    func testOfficialValueStartsWindowWithoutLocalUse() throws {
        // 7% at 6 h was used elsewhere; local use follows.
        let elsewhere = estimator(calibration + [(7 * hour, 2)], fiveHour: calibrated + [(6 * hour, 7)],
                                  fiveHourResets: 5 * hour)
        XCTAssertEqual(try XCTUnwrap(elsewhere.fiveHour(now: base + 8 * hour)).used, 11, accuracy: 1e-9)
    }

    func testOfficialDropStartsANewWindow() throws {
        // The real window ended before the inferred one (6 h to 11 h): 1% at 9 h starts another one.
        let dropped = estimator(calibration + [(6 * hour, 20), (8.9 * hour, 1), (10 * hour, 2), (12 * hour, 3)],
                                fiveHour: calibrated + [(8 * hour, 45), (9 * hour, 1)], fiveHourResets: 5 * hour)
        XCTAssertEqual(try XCTUnwrap(dropped.fiveHour(now: base + 10.5 * hour)).used, 5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(dropped.fiveHour(now: base + 12.5 * hour)).used, 11, accuracy: 1e-9)
    }

    func testWithoutKnownWindowAPauseOfFiveHoursStartsOne() throws {
        // First use at 7h 08m, so the window runs from 7h to 12h.
        let pause = estimator(calibration + [(7 * hour + 480, 1), (8 * hour, 2), (12 * hour + 60, 4)], fiveHour: calibrated)
        XCTAssertEqual(try XCTUnwrap(pause.fiveHour(now: base + 9 * hour)).used, 6, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(pause.fiveHour(now: base + 12 * hour + 120)).used, 8, accuracy: 1e-9)
        // A response dated after now, written while the clock was wrong, does not start a window.
        let ahead = estimator(calibration + [(8 * hour, 2), (30 * hour, 1)], fiveHour: calibrated)
        XCTAssertEqual(try XCTUnwrap(ahead.fiveHour(now: base + 9 * hour)).used, 4, accuracy: 1e-9)
    }

    func testOfficialUseEndsAPauseToo() throws {
        // Local use at 12h, but the official value was already 30 at 9h: that window lasts until 14h.
        let elsewhere = estimator(calibration + [(12 * hour, 2), (14 * hour + 60, 3)],
                                  fiveHour: calibrated + [(8.5 * hour, 0), (9 * hour, 30)])
        XCTAssertEqual(try XCTUnwrap(elsewhere.fiveHour(now: base + 13 * hour)).used, 34, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(elsewhere.fiveHour(now: base + 15 * hour)).used, 6, accuracy: 1e-9)
    }

    func testOfficialZeroIsNoSignOfUse() throws {
        // Use until 4h, 0 at 4.5h, local use again from 9.2h on: 5 hours without use in between.
        let idle = estimator(calibration + [(9.2 * hour, 2), (9.6 * hour, 3)],
                             fiveHour: calibrated + [(4 * hour, 50), (4.5 * hour, 0)])
        XCTAssertEqual(try XCTUnwrap(idle.fiveHour(now: base + 9.7 * hour)).used, 10, accuracy: 1e-9)
    }

    func testNoResponsesGiveNoEstimate() {
        let empty = estimator([], fiveHour: calibrated, weekly: calibrated)
        XCTAssertNil(empty.fiveHour(now: base + hour).flatMap { $0.includesLocalUse ? $0 : nil })
        XCTAssertNil(empty.weekly(now: base + hour).flatMap { $0.includesLocalUse ? $0 : nil })
    }

    // MARK: Week

    func testWeekRepeatsAtTheSameTime() throws {
        // The known week ended 9 days ago; the current one started 2 days ago.
        let weeks = estimator([(0.5 * hour, 5), (1.5 * hour, 5), (3 * day, 100), (8 * day, 4)],
                              weekly: [(0, 0), (hour, 5), (2 * hour, 10)], weekResets: day / 2)
        let estimate = try XCTUnwrap(weeks.weekly(now: base + 9.5 * day))
        XCTAssertEqual(estimate.used, 4, accuracy: 1e-9)
        XCTAssertEqual(estimate.resetsAt, base + 14.5 * day)
    }

    func testUnknownWeekIsEstimatedForOneDay() throws {
        let unknown = estimator([(0.5 * hour, 5), (1.5 * hour, 5), (3 * hour, 1)], weekly: [(0, 0), (hour, 5), (2 * hour, 10)])
        XCTAssertEqual(try XCTUnwrap(unknown.weekly(now: base + 4 * hour)).used, 11, accuracy: 1e-9)
        XCTAssertNil(try XCTUnwrap(unknown.weekly(now: base + 4 * hour)).resetsAt)
        XCTAssertNil(unknown.weekly(now: base + 2 * hour + day + 1))
    }
}
