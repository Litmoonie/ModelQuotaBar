import Foundation
@testable import ModelQuotaCore
import XCTest

final class RateLimitReaderTests: XCTestCase {
    func testReadsLatestValidCodexEventAndInfersReset() throws {
        try withSession { reader, file in
            let lines = [
                #"{"timestamp":"2026-06-16T00:00:00.000Z","payload":{"rate_limits":{"primary":{"used_percent":70,"resets_at":1781616753}}}}"#,
                #"{"timestamp":"2026-06-16T00:01:00Z","payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":78,"resets_at":1781616753},"secondary":{"used_percent":18,"resets_at":1781793973},"plan_type":"plus"}}}"#,
                #"{"timestamp":"2026-06-16T00:02:00.000Z","payload":{"rate_limits":{"limit_id":"alternate-model","primary":{"used_percent":90}}}}"#,
                #"{"timestamp":"2026-06-16T00:03:00.000Z","payload":{"rate_limits":{"primary":{"used_percent":"NaN"}}}}"#
            ].joined(separator: "\n")
            try lines.write(to: file, atomically: true, encoding: .utf8)
            let now = Date(timeIntervalSince1970: 1_781_616_754)
            let snapshot = try reader.latestSnapshot(now: now)
            XCTAssertEqual(snapshot.primary.remainingPercent, 99)
            XCTAssertTrue(snapshot.primary.resetInferred)
            XCTAssertEqual(snapshot.secondary?.remainingPercent, 82)
            XCTAssertEqual(snapshot.planType, "plus")
        }
    }

    func testCacheRecalculatesResetAndReadsAppendedEvents() throws {
        try withSession { reader, file in
            let first = #"{"timestamp":1000,"payload":{"rate_limits":{"primary":{"used_percent":30,"resets_at":1500}}}}"#
            try first.write(to: file, atomically: true, encoding: .utf8)
            let beforeReset = Date(timeIntervalSince1970: 1_499)
            let original = try reader.latestSnapshot(now: beforeReset)
            XCTAssertEqual(original.primary.remainingPercent, 70)
            XCTAssertEqual(try reader.latestSnapshot(now: beforeReset), original)

            let afterReset = Date(timeIntervalSince1970: 1_500)
            let expired = try reader.latestSnapshot(now: afterReset)
            XCTAssertEqual(expired.primary.remainingPercent, 99)
            XCTAssertTrue(expired.primary.resetInferred)

            let newEvent = #"{"timestamp":1500,"payload":{"rate_limits":{"primary":{"used_percent":5,"resets_at":2000}}}}"#
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(("\n" + newEvent).utf8))

            let fresh = try reader.latestSnapshot(now: afterReset)
            XCTAssertEqual(fresh.primary.remainingPercent, 95)
            XCTAssertFalse(fresh.primary.resetInferred)
        }
    }

    func testLargeFileReadsOnlyTailAndChoosesMaximumTimestamp() throws {
        try withSession { reader, file in
            let log = unrelatedLines(targetBytes: 5 * 1024 * 1024)
                + event(timestamp: 1_100, used: 30) + "\n"
                + event(timestamp: 1_000, used: 10)
            try log.write(to: file, atomically: true, encoding: .utf8)

            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)
            XCTAssertLessThan(reader.bytesRead, 1024 * 1024)
        }
    }

    func testTailSearchExpandsToFindEventAtStart() throws {
        try withSession(initialBlockSize: 4 * 1024) { reader, file in
            let log = event(timestamp: 1_000, used: 30) + "\n" + unrelatedLines(targetBytes: 1024 * 1024)
            try log.write(to: file, atomically: true, encoding: .utf8)

            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)
            XCTAssertEqual(reader.bytesRead, log.utf8.count)
        }
    }

    func testTailSearchReadsEventAcrossBlockBoundary() throws {
        try withSession(initialBlockSize: 64) { reader, file in
            let prefix = unrelatedLines(targetBytes: 1_024)
            let line = event(timestamp: 1_000, used: 30) + "\n"
            XCTAssertGreaterThan(line.utf8.count, 64)
            try (prefix + line).write(to: file, atomically: true, encoding: .utf8)

            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)
            XCTAssertLessThan(reader.bytesRead, prefix.utf8.count)
        }
    }

    func testAppendReadsOnlyNewBytes() throws {
        try withSession { reader, file in
            let log = unrelatedLines(targetBytes: 1024 * 1024) + event(timestamp: 1_000, used: 30) + "\n"
            try log.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)
            let initialBytes = reader.bytesRead

            let added = event(timestamp: 1_100, used: 5) + "\n"
            try append(added, to: file)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 95)
            XCTAssertEqual(reader.bytesRead - initialBytes, added.utf8.count)
        }
    }

    func testAppendCompletesPartialJSONLine() throws {
        try withSession { reader, file in
            try (event(timestamp: 1_000, used: 30) + "\n").write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)

            let line = event(timestamp: 1_100, used: 5) + "\n"
            try append(String(line.prefix(60)), to: file)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)
            let beforeCompletion = reader.bytesRead

            try append(String(line.dropFirst(60)), to: file)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 95)
            XCTAssertEqual(reader.bytesRead - beforeCompletion, line.utf8.count)
        }
    }

    func testInvalidatedUnterminatedEventFallsBackToEarlierEvent() throws {
        try withSession { reader, file in
            let log = event(timestamp: 1_000, used: 30) + "\n"
                + unrelatedLines(targetBytes: 512 * 1024) + event(timestamp: 1_100, used: 5)
            try log.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 95)
            XCTAssertLessThan(reader.bytesRead, log.utf8.count)

            try append("invalid suffix\n", to: file)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)
        }
    }

    func testTruncatingExistingFileDiscardsCachedEvent() throws {
        try withSession { reader, file in
            let log = unrelatedLines(targetBytes: 1_024) + event(timestamp: 1_100, used: 30) + "\n"
            try log.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)

            let shorter = event(timestamp: 1_000, used: 5)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.write(contentsOf: Data(shorter.utf8))
            try handle.truncate(atOffset: UInt64(shorter.utf8.count))
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 95)
        }
    }

    func testLargerAtomicReplacementDiscardsCachedEvent() throws {
        try withSession { reader, file in
            let log = event(timestamp: 1_100, used: 30) + "\n"
            try log.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 70)

            let replacement = event(timestamp: 1_000, used: 5) + "\n" + unrelatedLines(targetBytes: 1_024)
            try replacement.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(try reader.latestSnapshot().primary.remainingPercent, 95)
        }
    }

    func testUnchangedLogDoesNotReadContentAgain() throws {
        try withSession { reader, file in
            try event(timestamp: 1_000, used: 30).write(to: file, atomically: true, encoding: .utf8)
            let snapshot = try reader.latestSnapshot()
            let bytes = reader.bytesRead
            XCTAssertGreaterThan(bytes, 0)
            XCTAssertEqual(try reader.latestSnapshot(), snapshot)
            XCTAssertEqual(reader.bytesRead, bytes)
        }
    }

    private func event(timestamp: Int, used: Int) -> String {
        """
        {"timestamp":\(timestamp),"payload":{"rate_limits":{"primary":{"used_percent":\(used)}}}}
        """
    }

    private func unrelatedLines(targetBytes: Int) -> String {
        let line = #"{"type":"unrelated","message":"This session event has no quota information."}"# + "\n"
        return String(repeating: line, count: targetBytes / line.utf8.count)
    }

    private func append(_ text: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func withSession(
        initialBlockSize: Int? = nil,
        _ test: (RateLimitReader, URL) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let reader = initialBlockSize.map { RateLimitReader(sessionsDirectory: root, initialBlockSize: $0) }
            ?? RateLimitReader(sessionsDirectory: root)
        try test(reader, root.appendingPathComponent("session.jsonl"))
    }
}
