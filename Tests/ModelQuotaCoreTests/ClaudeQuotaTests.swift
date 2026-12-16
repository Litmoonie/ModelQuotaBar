import Foundation
@testable import ModelQuotaCore
import XCTest

final class ClaudeQuotaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)

    func testExpiredAndPartialInputsPreserveFiveHourQuota() throws {
        try withSnapshotURL { url in
            try capture(#"{"cwd":"private-path","rate_limits":{"five_hour":{"used_percentage":30,"resets_at":1500}}}"#, to: url)
            let initial = try Data(contentsOf: url)
            XCTAssertFalse(String(decoding: initial, as: UTF8.self).contains("private-path"))

            try capture(#"{"rate_limits":{"five_hour":{"used_percentage":80,"resets_at":1000}}}"#, to: url)
            XCTAssertEqual(try Data(contentsOf: url), initial)

            try capture(#"{"rate_limits":{"seven_day":{"used_percentage":18,"resets_at":4000}}}"#, to: url)
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.display(now: now).remainingPercent, 70)
            XCTAssertEqual(snapshot.sevenDay?.display(now: now).remainingPercent, 82)
        }
    }

    func testSameWindowKeepsHigherUsageAcrossTimestampDrift() throws {
        try withSnapshotURL { url in
            try capture(fiveHour(used: 30, resetsAt: 1_500), to: url)
            try capture(fiveHour(used: 10, resetsAt: 1_500), to: url)
            try capture(fiveHour(used: 15, resetsAt: 1_560), to: url)
            let window = try XCTUnwrap(ClaudeQuota.read(from: url)?.fiveHour)
            XCTAssertEqual(window.display(now: now).remainingPercent, 70)
            XCTAssertEqual(window.resetsAt, 1_560)
        }
    }

    func testNewWindowReplacesHigherUsageAndOlderWindowIsIgnored() throws {
        try withSnapshotURL { url in
            try capture(fiveHour(used: 80, resetsAt: 1_500), to: url)
            try capture(fiveHour(used: 12, resetsAt: 1_700), to: url)
            let fresh = try Data(contentsOf: url)
            try capture(fiveHour(used: 90, resetsAt: 1_500), to: url, at: now.addingTimeInterval(1))
            XCTAssertEqual(try Data(contentsOf: url), fresh)
            XCTAssertEqual(ClaudeQuota.read(from: url)?.fiveHour?.display(now: now).remainingPercent, 88)
        }
    }

    func testNewWindowWithinToleranceDoesNotInheritUsageAfterReset() throws {
        try withSnapshotURL { url in
            try capture(fiveHour(used: 80, resetsAt: 1_030), to: url)
            let reset = now.addingTimeInterval(30)
            try capture(fiveHour(used: 12, resetsAt: 1_050), to: url, at: reset)
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.display(now: reset).remainingPercent, 88)
            XCTAssertEqual(snapshot.capturedDate, reset)
        }
    }

    func testEmptyInputDoesNotCreateOrRewriteSnapshot() throws {
        try withSnapshotURL { url in
            try capture("{}", to: url)
            try capture(#"{"rate_limits":null}"#, to: url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

            try capture(fiveHour(used: 30, resetsAt: 1_500), to: url)
            let initial = try Data(contentsOf: url)
            try capture("{}", to: url, at: now.addingTimeInterval(1))
            XCTAssertEqual(try Data(contentsOf: url), initial)
            XCTAssertEqual(ClaudeQuota.read(from: url)?.capturedDate, now)
        }
    }

    func testRepeatedStaleInputDoesNotRewriteOrRefreshCapturedAt() throws {
        try withSnapshotURL { url in
            let both = #"{"rate_limits":{"five_hour":{"used_percentage":30,"resets_at":1500},"seven_day":{"used_percentage":16,"resets_at":9000}}}"#
            try capture(both, to: url)
            let initial = try Data(contentsOf: url)

            // Same windows re-emitted, equal or lower usage: nothing changes.
            try capture(both, to: url, at: now.addingTimeInterval(60))
            try capture(fiveHour(used: 20, resetsAt: 1_500), to: url, at: now.addingTimeInterval(120))
            XCTAssertEqual(try Data(contentsOf: url), initial)

            // Idle session after the 5-hour reset: expired 5-hour window plus the unchanged week.
            let afterReset = now.addingTimeInterval(600)
            try capture(both, to: url, at: afterReset)
            XCTAssertEqual(try Data(contentsOf: url), initial)
            XCTAssertEqual(ClaudeQuota.read(from: url)?.capturedDate, now)

            // A real change in one window refreshes capturedAt and keeps the other window.
            let later = now.addingTimeInterval(700)
            try capture(#"{"rate_limits":{"five_hour":{"used_percentage":5,"resets_at":19000},"seven_day":{"used_percentage":16,"resets_at":9000}}}"#,
                        to: url, at: later)
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.capturedDate, later)
            XCTAssertEqual(snapshot.fiveHour?.resetsAt, 19_000)
            XCTAssertEqual(snapshot.sevenDay?.usedPercentage, 16)
        }
    }

    func testLegacyEmptySnapshotReadsAsDisabled() throws {
        try withSnapshotURL { url in
            try Data(#"{"capturedAt":1000}"#.utf8).write(to: url)
            XCTAssertNil(ClaudeQuota.read(from: url))
        }
    }

    func testInvalidWindowDoesNotPreventOtherWindowFromUpdating() throws {
        try withSnapshotURL { url in
            let invalid = [
                #"{"used_percentage":30}"#,
                #"{"used_percentage":"30","resets_at":1500}"#,
                #"{"used_percentage":"NaN","resets_at":1500}"#,
                #"{"used_percentage":30,"resets_at":0}"#
            ]
            for (index, window) in invalid.enumerated() {
                let weeklyUsage = 15 + index
                try capture("""
                    {"rate_limits":{"five_hour":\(window),"seven_day":{"used_percentage":\(weeklyUsage),"resets_at":4000}}}
                    """, to: url)
                let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
                XCTAssertNil(snapshot.fiveHour)
                XCTAssertEqual(snapshot.sevenDay?.display(now: now).remainingPercent, 100 - weeklyUsage)
            }
        }
    }

    func testConcurrentCapturesKeepHighestUsage() throws {
        try withSnapshotURL { url in
            let inputs = (1...50).map { Data(fiveHour(used: Double($0), resetsAt: 1_500).utf8) }
            let now = self.now
            DispatchQueue.concurrentPerform(iterations: inputs.count) { index in
                do {
                    try ClaudeQuota.capture(inputs[index], to: url, now: now)
                } catch {
                    XCTFail("Capture \(index) failed: \(error)")
                }
            }
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 50)
        }
    }

    func testLockOpenFailureKeepsSnapshotUnchanged() throws {
        try withSnapshotURL { url in
            let initial = Data(#"{"fiveHour":{"used_percentage":30,"resets_at":1500},"capturedAt":1000}"#.utf8)
            try initial.write(to: url)
            let lock = url.deletingLastPathComponent().appendingPathComponent("claude-quota.lock")
            try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
            try capture(fiveHour(used: 50, resetsAt: 1_500), to: url)
            XCTAssertEqual(try Data(contentsOf: url), initial)
        }
    }

    func testDisplayInfersResetAndRoundsOrClampsActiveUsage() throws {
        try withSnapshotURL { url in
            let values: [(Double, Double, Int)] = [(100.4, 100, 0), (-3, 0, 100), (42.25, 42.25, 58)]
            for (index, value) in values.enumerated() {
                let (used, storedUsage, remaining) = value
                let reset = 2_000 + index * 100
                try capture(fiveHour(used: used, resetsAt: reset), to: url)
                let stored = try JSONDecoder().decode(ClaudeQuota.self, from: Data(contentsOf: url))
                XCTAssertEqual(stored.fiveHour?.usedPercentage, storedUsage)
                let window = try XCTUnwrap(stored.fiveHour)
                XCTAssertEqual(window.display(now: now).remainingPercent, remaining)
                XCTAssertFalse(window.display(now: now).resetInferred)
                let resetDisplay = window.display(now: Date(timeIntervalSince1970: Double(reset)))
                XCTAssertEqual(resetDisplay.remainingPercent, 100)
                XCTAssertTrue(resetDisplay.resetInferred)
            }
        }
    }

    private func fiveHour(used: Double, resetsAt: Int) -> String {
        """
        {"rate_limits":{"five_hour":{"used_percentage":\(used),"resets_at":\(resetsAt)}}}
        """
    }

    private func capture(_ input: String, to url: URL, at date: Date? = nil) throws {
        try ClaudeQuota.capture(Data(input.utf8), to: url, now: date ?? now)
    }

    private func withSnapshotURL(_ test: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try test(root.appendingPathComponent("claude-quota.json"))
    }
}
