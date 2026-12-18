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

    // MARK: Session-aware merge

    func testPlanUpgradeLowersUsageWithinSameWindow() throws {
        try withSnapshotURL { url in
            try capture(status(apiMs: 100, five: (60, 1_500), week: (30, 9_000)), to: url)
            let later = now.addingTimeInterval(60)
            try capture(status(apiMs: 250, five: (20, 1_500), week: (10, 9_000)), to: url, at: later)
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour, .init(usedPercentage: 20, resetsAt: 1_500))
            XCTAssertEqual(snapshot.sevenDay, .init(usedPercentage: 10, resetsAt: 9_000))
            XCTAssertEqual(snapshot.capturedDate, later)
        }
    }

    func testFirstInputFromSessionOnlyRecordsIt() throws {
        try withSnapshotURL { url in
            try capture(fiveHour(used: 60, resetsAt: 1_500), to: url)
            // A session seen for the first time may be idle and re-emitting old values.
            try capture(status(session: "c", apiMs: 10, five: (90, 1_500)), to: url, at: now.addingTimeInterval(10))
            var snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 60)
            XCTAssertEqual(snapshot.capturedDate, now)
            XCTAssertEqual(snapshot.sessions?.count, 1)

            // Its next API response is authoritative, also when lower.
            let fresh = now.addingTimeInterval(20)
            try capture(status(session: "c", apiMs: 30, five: (20, 1_500)), to: url, at: fresh)
            snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 20)
            XCTAssertEqual(snapshot.capturedDate, fresh)
        }
    }

    func testStartupInputWithoutRateLimitsRecordsSession() throws {
        try withSnapshotURL { url in
            // Without a snapshot, an input without windows writes nothing.
            try capture(#"{"session_id":"b","cost":{"total_api_duration_ms":0,"total_cost_usd":0}}"#, to: url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

            try capture(status(session: "a", apiMs: 100, five: (60, 1_500)), to: url)
            // Session b starts: its first status line has no rate limits yet, but it is recorded.
            try capture(#"{"session_id":"b","cost":{"total_api_duration_ms":0,"total_cost_usd":0}}"#,
                        to: url, at: now.addingTimeInterval(10))
            var snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.sessions?.count, 2)
            XCTAssertEqual(snapshot.capturedDate, now)

            // So b's first response after an upgrade already counts, also when lower.
            let response = now.addingTimeInterval(20)
            try capture(status(session: "b", apiMs: 5_000, cost: 0.05, five: (20, 1_500)), to: url, at: response)
            snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 20)
            XCTAssertEqual(snapshot.capturedDate, response)
        }
    }

    func testSessionWithoutActivityNeverBecomesFresh() throws {
        try withSnapshotURL { url in
            try capture(fiveHour(used: 60, resetsAt: 1_500), to: url)
            let initial = try Data(contentsOf: url)
            try capture(status(session: "d", apiMs: nil, five: (20, 1_500)), to: url)
            try capture(status(session: "d", apiMs: nil, five: (10, 1_500)), to: url)
            XCTAssertEqual(try Data(contentsOf: url), initial)
        }
    }

    func testIdleRepeatsNeitherRaiseNorLowerUsage() throws {
        try withSnapshotURL { url in
            try capture(status(session: "a", apiMs: 100, five: (30, 1_500), week: (10, 9_000)), to: url)

            // First input of another, idle session: recorded, but its windows change nothing.
            try capture(status(session: "b", apiMs: 50, five: (80, 1_500), week: (40, 9_000)),
                        to: url, at: now.addingTimeInterval(30))
            let afterIdle = try Data(contentsOf: url)
            var snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 30)
            XCTAssertEqual(snapshot.sevenDay?.usedPercentage, 10)
            XCTAssertEqual(snapshot.capturedDate, now)
            XCTAssertEqual(snapshot.sessions?.count, 2)

            // Repeats without new API activity, higher or lower, do not even rewrite the file.
            try capture(status(session: "b", apiMs: 50, five: (90, 1_500)), to: url, at: now.addingTimeInterval(60))
            try capture(status(session: "a", apiMs: 100, five: (5, 1_500), week: (1, 9_000)),
                        to: url, at: now.addingTimeInterval(90))
            XCTAssertEqual(try Data(contentsOf: url), afterIdle)

            // New API activity in the idle session makes its data authoritative.
            let resumed = now.addingTimeInterval(120)
            try capture(status(session: "b", apiMs: 70, five: (35, 1_500)), to: url, at: resumed)
            snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 35)
            XCTAssertEqual(snapshot.sevenDay?.usedPercentage, 10)
            XCTAssertEqual(snapshot.capturedDate, resumed)
        }
    }

    func testFreshConfirmationRefreshesCapturedAtOnlyOnce() throws {
        try withSnapshotURL { url in
            try capture(status(apiMs: 100, five: (30, 1_500)), to: url)
            let confirmed = now.addingTimeInterval(60)
            try capture(status(apiMs: 180, five: (30, 1_500)), to: url, at: confirmed)
            XCTAssertEqual(ClaudeQuota.read(from: url)?.capturedDate, confirmed)

            let written = try Data(contentsOf: url)
            try capture(status(apiMs: 180, five: (30, 1_500)), to: url, at: now.addingTimeInterval(120))
            XCTAssertEqual(try Data(contentsOf: url), written)
        }
    }

    func testStaleInputOnlyFillsMissingOrExpiredWindows() throws {
        try withSnapshotURL { url in
            try capture(status(session: "a", apiMs: 100, five: (30, 1_500)), to: url)
            // Idle session b: its later-resetting 5-hour window does not replace the current one,
            // but its weekly window fills the missing slot, without moving capturedAt.
            try capture(status(session: "b", apiMs: 5, five: (5, 19_000), week: (40, 9_000)),
                        to: url, at: now.addingTimeInterval(30))
            var snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour, .init(usedPercentage: 30, resetsAt: 1_500))
            XCTAssertEqual(snapshot.sevenDay, .init(usedPercentage: 40, resetsAt: 9_000))
            XCTAssertEqual(snapshot.capturedDate, now)

            // Once the stored 5-hour window has expired, b's repeat fills it.
            let afterReset = Date(timeIntervalSince1970: 1_600)
            try capture(status(session: "b", apiMs: 5, five: (5, 19_000), week: (40, 9_000)), to: url, at: afterReset)
            snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour, .init(usedPercentage: 5, resetsAt: 19_000))
            XCTAssertEqual(snapshot.capturedDate, now)
        }
    }

    func testFreshInputKeepsWindowItDoesNotCarryAndDropsExpiredOnes() throws {
        try withSnapshotURL { url in
            try capture(status(apiMs: 100, five: (30, 1_500), week: (10, 9_000)), to: url)
            try capture(status(apiMs: 200, five: (35, 1_500), week: (2, 900)), to: url)
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 35)
            XCTAssertEqual(snapshot.sevenDay, .init(usedPercentage: 10, resetsAt: 9_000))
        }
    }

    func testCapturedAtNeverMovesBackwards() throws {
        try withSnapshotURL { url in
            try capture(status(apiMs: 100, five: (30, 1_500)), to: url)
            let later = now.addingTimeInterval(60)
            try capture(status(apiMs: 200, five: (40, 1_500)), to: url, at: later)
            // A capture that started earlier but got the lock later.
            try capture(status(apiMs: 300, five: (45, 1_500)), to: url, at: now.addingTimeInterval(30))
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 45)
            XCTAssertEqual(snapshot.capturedDate, later)
        }
    }

    func testSnapshotStoresNoSessionIdentifiersOrActivityValues() throws {
        try withSnapshotURL { url in
            try capture(status(session: "secret-session-id", apiMs: 123_456, cost: 17.4321, five: (30, 1_500)),
                        to: url)
            let stored = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            XCTAssertFalse(stored.contains("secret-session-id"))
            XCTAssertFalse(stored.contains("17.4321"))
            XCTAssertFalse(stored.contains("123456"))
            let sessions = try XCTUnwrap(ClaudeQuota.read(from: url)?.sessions)
            XCTAssertEqual(Array(sessions.keys), [ClaudeQuota.sessionKey("secret-session-id")])
            XCTAssertEqual(sessions.values.first?.activity,
                           ClaudeQuota.activityKey(apiDurationMs: 123_456, costUSD: 17.4321))
        }
    }

    func testSessionMarksArePrunedAndCapped() throws {
        let timestamp = now.timeIntervalSince1970
        var marks: [String: ClaudeQuota.SessionMark] = [
            "expired": .init(activity: "x", seenAt: timestamp - ClaudeQuota.sessionRetention - 1)
        ]
        for index in 0..<(ClaudeQuota.maximumSessions + 10) {
            marks["s\(index)"] = .init(activity: "x", seenAt: timestamp - 1_000 + Double(index))
        }
        let existing = ClaudeQuota(fiveHour: .init(usedPercentage: 30, resetsAt: 1_500), sevenDay: nil,
                                   capturedAt: 900, sessions: marks)
        let incoming = ClaudeQuota.Emission(fiveHour: .init(usedPercentage: 40, resetsAt: 1_500), sevenDay: nil,
                                            session: "new", activity: "y")
        let merged = try XCTUnwrap(ClaudeQuota.merge(existing: existing, incoming: incoming, now: now))
        let sessions = try XCTUnwrap(merged.sessions)
        XCTAssertEqual(sessions.count, ClaudeQuota.maximumSessions)
        XCTAssertNil(sessions["expired"])
        XCTAssertNil(sessions["s0"])
        XCTAssertNotNil(sessions["new"])
        // The new session is only recorded: the window and capturedAt stay.
        XCTAssertEqual(merged.fiveHour?.usedPercentage, 30)
        XCTAssertEqual(merged.capturedAt, 900)
    }

    func testDamagedSessionTableDoesNotHideQuota() throws {
        try withSnapshotURL { url in
            try Data(#"{"fiveHour":{"used_percentage":30,"resets_at":1500},"capturedAt":1000,"sessions":"x"}"#.utf8)
                .write(to: url)
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.fiveHour?.usedPercentage, 30)
            XCTAssertNil(snapshot.sessions)
        }
    }

    func testConcurrentCapturesRecordEverySession() throws {
        try withSnapshotURL { url in
            let inputs = (1...40).map {
                Data(status(session: "session-\($0)", apiMs: Double($0), five: (Double($0), 1_500)).utf8)
            }
            let now = self.now
            DispatchQueue.concurrentPerform(iterations: inputs.count) { index in
                do {
                    try ClaudeQuota.capture(inputs[index], to: url, now: now)
                } catch {
                    XCTFail("Capture \(index) failed: \(error)")
                }
            }
            let snapshot = try XCTUnwrap(ClaudeQuota.read(from: url))
            XCTAssertEqual(snapshot.sessions?.count, inputs.count)
            XCTAssertNotNil(snapshot.fiveHour)
        }
    }

    private func status(
        session: String = "session",
        apiMs: Double?,
        cost: Double = 0.5,
        five: (Double, Int)? = nil,
        week: (Double, Int)? = nil
    ) -> String {
        var limits: [String] = []
        if let five { limits.append(#""five_hour":{"used_percentage":\#(five.0),"resets_at":\#(five.1)}"#) }
        if let week { limits.append(#""seven_day":{"used_percentage":\#(week.0),"resets_at":\#(week.1)}"#) }
        var fields = [#""session_id":"\#(session)""#, #""rate_limits":{\#(limits.joined(separator: ","))}"#]
        if let apiMs { fields.append(#""cost":{"total_api_duration_ms":\#(apiMs),"total_cost_usd":\#(cost)}"#) }
        return "{\(fields.joined(separator: ","))}"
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
