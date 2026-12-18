import Foundation
@testable import ModelQuotaCore
import XCTest

final class ClaudeDesktopUsageTests: XCTestCase {
    private let hour: TimeInterval = 3_600
    private let base: TimeInterval = 1_800_000_000

    private func parse(_ json: String) -> ClaudeDesktopUsage? {
        ClaudeDesktopUsage.parse(Data(json.utf8))
    }

    private func desktop(_ fiveHour: Double?, _ sevenDay: Double?, at offset: TimeInterval) -> ClaudeDesktopUsage {
        ClaudeDesktopUsage(fiveHourUsed: fiveHour, sevenDayUsed: sevenDay, sampledAt: base + offset)
    }

    private func snapshot(fiveHour: (Double, TimeInterval)?, sevenDay: (Double, TimeInterval)?,
                          capturedAt offset: TimeInterval) -> ClaudeQuota {
        ClaudeQuota(
            fiveHour: fiveHour.map { ClaudeQuota.Window(usedPercentage: $0.0, resetsAt: base + $0.1) },
            sevenDay: sevenDay.map { ClaudeQuota.Window(usedPercentage: $0.0, resetsAt: base + $0.1) },
            capturedAt: base + offset
        )
    }

    private func now(_ offset: TimeInterval) -> Date { Date(timeIntervalSince1970: base + offset) }

    // MARK: Parsing

    func testParsePicksLatestSampleRegardlessOfOrder() {
        let usage = parse(#"{"version":2,"samples":[{"t":3000,"org":"a","u":{"fh":47,"sd":58}},{"t":1000,"org":"a","u":{"fh":1,"sd":2}}]}"#)
        XCTAssertEqual(usage, ClaudeDesktopUsage(fiveHourUsed: 47, sevenDayUsed: 58, sampledAt: 3))
    }

    func testParseRejectsUnsupportedVersionAndMalformedFiles() {
        XCTAssertNil(parse(#"{"version":3,"samples":[{"t":1000,"u":{"fh":1,"sd":2}}]}"#))
        XCTAssertNil(parse(#"{"samples":[{"t":1000,"u":{"fh":1,"sd":2}}]}"#))
        XCTAssertNil(parse(#"{"version":2,"samples":[]}"#))
        XCTAssertNil(parse("not json"))
    }

    func testParseSkipsInvalidSamplesAndClamps() {
        let usage = parse(#"{"version":2,"samples":[{"t":1000,"u":{"fh":150,"sd":-5}},{"t":9000,"u":{}},{"t":-1,"u":{"fh":3}},{"bad":true},"x",{"t":2000,"u":{"fh":"x","sd":40}}]}"#)
        XCTAssertEqual(usage, ClaudeDesktopUsage(fiveHourUsed: nil, sevenDayUsed: 40, sampledAt: 2))
        let clamped = parse(#"{"version":2,"samples":[{"t":1000,"u":{"fh":150,"sd":-5}}]}"#)
        XCTAssertEqual(clamped, ClaudeDesktopUsage(fiveHourUsed: 100, sevenDayUsed: 0, sampledAt: 1))
    }

    func testReadMissingFileReturnsNil() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertNil(ClaudeDesktopUsage.read(from: url))
    }

    func testReadFromFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        try #"{"version":2,"samples":[{"t":5000,"org":"a","u":{"fh":12,"sd":34}}]}"#
            .write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeDesktopUsage.read(from: url),
                       ClaudeDesktopUsage(fiveHourUsed: 12, sevenDayUsed: 34, sampledAt: 5))
    }

    // MARK: Summary

    func testNoSourcesGivesNoSummary() {
        XCTAssertNil(ClaudeUsageSummary(statusLine: nil, desktop: nil, now: now(0)))
    }

    func testStatusLineOnlyIsUnchanged() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: nil, now: now(hour)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 60, resetDate: now(2 * hour), resetInferred: false))
        XCTAssertEqual(summary.sevenDay?.remainingPercent, 90)
        XCTAssertEqual(summary.updatedSource, .statusLine)
        XCTAssertEqual(summary.updatedAt, now(0))

        let expired = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: nil, now: now(3 * hour)))
        XCTAssertEqual(expired.fiveHour, .init(remainingPercent: 100, resetDate: now(2 * hour), resetInferred: true))
    }

    func testOlderDesktopSampleIsIgnored() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: desktop(90, 90, at: -60),
                                                       now: now(60)))
        XCTAssertEqual(summary.fiveHour?.remainingPercent, 60)
        XCTAssertEqual(summary.sevenDay?.remainingPercent, 90)
        XCTAssertEqual(summary.updatedSource, .statusLine)
    }

    func testNewerDesktopSampleInSameWindowKeepsResetTime() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: desktop(55, 12, at: 600),
                                                       now: now(900)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 45, resetDate: now(2 * hour), resetInferred: false))
        XCTAssertEqual(summary.sevenDay, .init(remainingPercent: 88, resetDate: now(48 * hour), resetInferred: false))
        XCTAssertEqual(summary.updatedSource, .desktop)
        XCTAssertEqual(summary.updatedAt, now(600))
    }

    func testNewerDesktopSampleReplacesHigherUsageInSameWindow() throws {
        // After a plan upgrade the same usage is a smaller share of the new limit.
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (30, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: desktop(20, 8, at: 600),
                                                       now: now(900)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 80, resetDate: now(2 * hour), resetInferred: false))
        XCTAssertEqual(summary.sevenDay, .init(remainingPercent: 92, resetDate: now(48 * hour), resetInferred: false))
        XCTAssertEqual(summary.updatedSource, .desktop)
    }

    func testRefreshHintNeedsDesktopSourceAndOldData() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: nil, capturedAt: 0)
        let statusLineOnly = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: nil, now: now(hour)))
        XCTAssertFalse(statusLineOnly.desktopAvailable)
        XCTAssertFalse(statusLineOnly.suggestsDesktopRefresh(now: now(hour)))

        // An older desktop sample is ignored for display but shows the desktop app is in use.
        let withDesktop = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: desktop(90, 9, at: -60),
                                                           now: now(hour)))
        XCTAssertTrue(withDesktop.desktopAvailable)
        XCTAssertEqual(withDesktop.updatedSource, .statusLine)
        XCTAssertFalse(withDesktop.suggestsDesktopRefresh(now: now(30 * 60)))
        XCTAssertTrue(withDesktop.suggestsDesktopRefresh(now: now(30 * 60 + 1)))
    }

    func testSameWindowStillInfersResetAfterResetTime() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: nil, capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: desktop(55, nil, at: 600),
                                                       now: now(2 * hour + 1)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 100, resetDate: now(2 * hour), resetInferred: true))
    }

    func testDesktopSampleAfterStoredResetUsesUnknownWindow() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: desktop(15, 20, at: 3 * hour),
                                                       now: now(4 * hour)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 85, resetDate: nil, resetInferred: false))
        XCTAssertEqual(summary.sevenDay, .init(remainingPercent: 80, resetDate: now(48 * hour), resetInferred: false))
    }

    func testDesktopOnlyWindowsExpireAfterWindowLength() throws {
        let fresh = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: desktop(47, 58, at: 0),
                                                     now: now(4 * hour)))
        XCTAssertEqual(fresh.fiveHour, .init(remainingPercent: 53, resetDate: nil, resetInferred: false))
        XCTAssertEqual(fresh.sevenDay, .init(remainingPercent: 42, resetDate: nil, resetInferred: false))
        XCTAssertEqual(fresh.updatedSource, .desktop)

        let stale = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: desktop(47, 58, at: 0),
                                                     now: now(5 * hour)))
        XCTAssertEqual(stale.fiveHour, .init(remainingPercent: 100, resetDate: nil, resetInferred: true))
        XCTAssertEqual(stale.sevenDay?.resetInferred, false)

        let week = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: desktop(47, 58, at: 0),
                                                    now: now(7 * 24 * hour)))
        XCTAssertEqual(week.sevenDay, .init(remainingPercent: 100, resetDate: nil, resetInferred: true))
    }

    func testDesktopFillsMissingStoredWindow() throws {
        let stored = snapshot(fiveHour: nil, sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: desktop(30, nil, at: 60),
                                                       now: now(120)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 70, resetDate: nil, resetInferred: false))
        XCTAssertEqual(summary.sevenDay?.remainingPercent, 90)
        XCTAssertEqual(summary.updatedSource, .desktop)
    }

    func testStaleStatusLineRepeatDoesNotHideNewerDesktopSample() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let input = """
            {"rate_limits":{"five_hour":{"used_percentage":34,"resets_at":\(base + 2 * hour)},\
            "seven_day":{"used_percentage":16,"resets_at":\(base + 100 * hour)}}}
            """
        try ClaudeQuota.capture(Data(input.utf8), to: url, now: now(0))
        // Desktop records new usage after the 5-hour reset; an idle CLI session then re-emits stale data.
        let sample = desktop(8, 19, at: 3 * hour)
        try ClaudeQuota.capture(Data(input.utf8), to: url, now: now(4 * hour))

        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: ClaudeQuota.read(from: url), desktop: sample,
                                                       now: now(4 * hour)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 92, resetDate: nil, resetInferred: false))
        XCTAssertEqual(summary.sevenDay?.remainingPercent, 81)
        XCTAssertEqual(summary.updatedSource, .desktop)
    }

    func testDesktopSampleBeforeStoredWindowStartIsIgnored() {
        // Stored window starts at 3h (resets at 8h); a sample at 2h belongs to the previous window.
        let stored = snapshot(fiveHour: (40, 8 * hour), sevenDay: nil, capturedAt: 0)
        let result = ClaudeUsageSummary.window(stored.fiveHour, desktopUsed: 90, sampledAt: base + 2 * hour,
                                               length: ClaudeUsageSummary.fiveHourLength, now: now(4 * hour))
        XCTAssertEqual(result.display?.remainingPercent, 60)
        XCTAssertFalse(result.fromDesktop)
    }
}
