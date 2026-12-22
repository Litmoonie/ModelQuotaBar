import Foundation
@testable import ModelQuotaCore
import XCTest

final class QuotaFormattingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)

    func testResetCountdownFormatAtTimeBoundaries() {
        let cases: [(TimeInterval, String)] = [
            (0, "resets in <1m"),
            (30, "resets in <1m"),
            (60, "resets in 1m"),
            (3_599, "resets in 59m"),
            (3_600, "resets in 1h 0m"),
            (86_399, "resets in 23h 59m"),
            (86_400, "resets in 1d 0h"),
            (324_000, "resets in 3d 18h")
        ]
        for (seconds, expected) in cases {
            let date = now.addingTimeInterval(seconds)
            XCTAssertEqual(QuotaFormatting.resetCountdown(until: date, now: now), expected, "\(seconds)s")
        }
    }

    func testMenuValueShowsActiveCountdownInferredResetOrMissingQuota() {
        let future = now.addingTimeInterval(2_460)
        XCTAssertEqual(menuValue(72, resetDate: future), "72% · resets in 41m")
        XCTAssertEqual(menuValue(99, resetDate: now, inferred: true), "99% (reset)")
        XCTAssertEqual(menuValue(100, resetDate: now, inferred: true), "100% (reset)")
        XCTAssertEqual(menuValue(nil, resetDate: future), "--")
        XCTAssertEqual(menuValue(82, resetDate: nil), "82%")
        XCTAssertEqual(menuValue(82, resetDate: now), "82%")
    }

    func testEstimatedValueIsMarked() {
        XCTAssertEqual(menuValue(86, resetDate: now.addingTimeInterval(41 * 60), estimated: true), "~86% · resets in 41m")
        XCTAssertEqual(menuValue(86, resetDate: nil, estimated: true), "~86%")
        XCTAssertEqual(menuValue(nil, resetDate: nil, estimated: true), "--")
    }

    private func menuValue(_ percent: Int?, resetDate: Date?, inferred: Bool = false,
                           estimated: Bool = false) -> String {
        QuotaFormatting.menuValue(remainingPercent: percent, resetDate: resetDate,
                                 resetInferred: inferred, isEstimated: estimated, now: now)
    }
}
