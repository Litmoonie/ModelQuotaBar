import Foundation
@testable import ModelQuotaCore
import XCTest

final class ClaudeDesktopUsageTests: XCTestCase {
    private let hour: TimeInterval = 3_600
    private let base: TimeInterval = 1_800_000_000

    private func parse(_ json: String) -> [ClaudeDesktopUsage] {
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

    func testParseSortsSamplesByTime() {
        let samples = parse(#"{"version":2,"samples":[{"t":3000,"org":"a","u":{"fh":47,"sd":58}},{"t":1000,"org":"a","u":{"fh":1,"sd":2}}]}"#)
        XCTAssertEqual(samples, [ClaudeDesktopUsage(fiveHourUsed: 1, sevenDayUsed: 2, sampledAt: 1),
                                 ClaudeDesktopUsage(fiveHourUsed: 47, sevenDayUsed: 58, sampledAt: 3)])
    }

    func testParseKeepsOnlyTheOrganizationUsedLast() {
        let samples = parse(#"{"version":2,"samples":[{"t":1000,"org":"a","u":{"fh":60}},{"t":2000,"org":"b","u":{"fh":5}},{"t":3000,"org":"a","u":{"fh":62}},{"t":4000,"org":"b","u":{}}]}"#)
        XCTAssertEqual(samples, [ClaudeDesktopUsage(fiveHourUsed: 60, sevenDayUsed: nil, sampledAt: 1),
                                 ClaudeDesktopUsage(fiveHourUsed: 62, sevenDayUsed: nil, sampledAt: 3)])
    }

    func testParseRejectsUnsupportedVersionAndMalformedFiles() {
        XCTAssertTrue(parse(#"{"version":3,"samples":[{"t":1000,"u":{"fh":1,"sd":2}}]}"#).isEmpty)
        XCTAssertTrue(parse(#"{"samples":[{"t":1000,"u":{"fh":1,"sd":2}}]}"#).isEmpty)
        XCTAssertTrue(parse(#"{"version":2,"samples":[]}"#).isEmpty)
        XCTAssertTrue(parse("not json").isEmpty)
    }

    func testParseSkipsInvalidSamplesAndClamps() {
        let usage = parse(#"{"version":2,"samples":[{"t":1000,"u":{"fh":150,"sd":-5}},{"t":9000,"u":{}},{"t":-1,"u":{"fh":3}},{"bad":true},"x",{"t":2000,"u":{"fh":"x","sd":40}}]}"#)
        XCTAssertEqual(usage, [ClaudeDesktopUsage(fiveHourUsed: 100, sevenDayUsed: 0, sampledAt: 1),
                               ClaudeDesktopUsage(fiveHourUsed: nil, sevenDayUsed: 40, sampledAt: 2)])
    }

    func testReadMissingFileGivesNoSamples() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(ClaudeDesktopUsage.readSamples(from: url).isEmpty)
    }

    func testReadFromFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        try #"{"version":2,"samples":[{"t":5000,"org":"a","u":{"fh":12,"sd":34}}]}"#
            .write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeDesktopUsage.readSamples(from: url),
                       [ClaudeDesktopUsage(fiveHourUsed: 12, sevenDayUsed: 34, sampledAt: 5)])
    }

    // MARK: Summary

    func testNoSourcesGivesNoSummary() {
        XCTAssertNil(ClaudeUsageSummary(statusLine: nil, desktop: [], now: now(0)))
    }

    func testStatusLineOnlyIsUnchanged() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [], now: now(hour)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 60, resetDate: now(2 * hour), resetInferred: false))
        XCTAssertEqual(summary.sevenDay?.remainingPercent, 90)
        XCTAssertEqual(summary.updatedSource, .statusLine)
        XCTAssertEqual(summary.updatedAt, now(0))

        let expired = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [], now: now(3 * hour)))
        XCTAssertEqual(expired.fiveHour, .init(remainingPercent: 100, resetDate: now(2 * hour), resetInferred: true))
    }

    func testOlderDesktopSampleIsIgnored() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [desktop(90, 90, at: -60)],
                                                       now: now(60)))
        XCTAssertEqual(summary.fiveHour?.remainingPercent, 60)
        XCTAssertEqual(summary.sevenDay?.remainingPercent, 90)
        XCTAssertEqual(summary.updatedSource, .statusLine)
    }

    func testNewerDesktopSampleInSameWindowKeepsResetTime() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [desktop(55, 12, at: 600)],
                                                       now: now(900)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 45, resetDate: now(2 * hour), resetInferred: false))
        XCTAssertEqual(summary.sevenDay, .init(remainingPercent: 88, resetDate: now(48 * hour), resetInferred: false))
        XCTAssertEqual(summary.updatedSource, .desktop)
        XCTAssertEqual(summary.updatedAt, now(600))
    }

    func testNewerDesktopSampleReplacesHigherUsageInSameWindow() throws {
        // After a plan upgrade the same usage is a smaller share of the new limit.
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (30, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [desktop(20, 8, at: 600)],
                                                       now: now(900)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 80, resetDate: now(2 * hour), resetInferred: false))
        XCTAssertEqual(summary.sevenDay, .init(remainingPercent: 92, resetDate: now(48 * hour), resetInferred: false))
        XCTAssertEqual(summary.updatedSource, .desktop)
    }

    func testRefreshHintNeedsDesktopSourceAndOldData() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: nil, capturedAt: 0)
        let statusLineOnly = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [], now: now(hour)))
        XCTAssertFalse(statusLineOnly.desktopAvailable)
        XCTAssertFalse(statusLineOnly.suggestsDesktopRefresh(now: now(hour)))

        // An older desktop sample is ignored for display but shows the desktop app is in use.
        let withDesktop = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [desktop(90, 9, at: -60)],
                                                           now: now(hour)))
        XCTAssertTrue(withDesktop.desktopAvailable)
        XCTAssertEqual(withDesktop.updatedSource, .statusLine)
        XCTAssertFalse(withDesktop.suggestsDesktopRefresh(now: now(30 * 60)))
        XCTAssertTrue(withDesktop.suggestsDesktopRefresh(now: now(30 * 60 + 1)))
    }

    func testSameWindowStillInfersResetAfterResetTime() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: nil, capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [desktop(55, nil, at: 600)],
                                                       now: now(2 * hour + 1)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 100, resetDate: now(2 * hour), resetInferred: true))
    }

    func testDesktopSampleAfterStoredResetUsesUnknownWindow() throws {
        let stored = snapshot(fiveHour: (40, 2 * hour), sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [desktop(15, 20, at: 3 * hour)],
                                                       now: now(4 * hour)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 85, resetDate: nil, resetInferred: false))
        XCTAssertEqual(summary.sevenDay, .init(remainingPercent: 80, resetDate: now(48 * hour), resetInferred: false))
    }

    func testDesktopOnlyWindowsExpireAfterWindowLength() throws {
        let fresh = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: [desktop(47, 58, at: 0)],
                                                     now: now(4 * hour)))
        XCTAssertEqual(fresh.fiveHour, .init(remainingPercent: 53, resetDate: nil, resetInferred: false))
        XCTAssertEqual(fresh.sevenDay, .init(remainingPercent: 42, resetDate: nil, resetInferred: false))
        XCTAssertEqual(fresh.updatedSource, .desktop)

        let stale = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: [desktop(47, 58, at: 0)],
                                                     now: now(5 * hour)))
        XCTAssertEqual(stale.fiveHour, .init(remainingPercent: 100, resetDate: nil, resetInferred: true))
        XCTAssertEqual(stale.sevenDay?.resetInferred, false)

        let week = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: [desktop(47, 58, at: 0)],
                                                    now: now(7 * 24 * hour)))
        XCTAssertEqual(week.sevenDay, .init(remainingPercent: 100, resetDate: nil, resetInferred: true))
    }

    func testDesktopFillsMissingStoredWindow() throws {
        let stored = snapshot(fiveHour: nil, sevenDay: (10, 48 * hour), capturedAt: 0)
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: [desktop(30, nil, at: 60)],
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

        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: ClaudeQuota.read(from: url), desktop: [sample],
                                                       now: now(4 * hour)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 92, resetDate: nil, resetInferred: false))
        XCTAssertEqual(summary.sevenDay?.remainingPercent, 81)
        XCTAssertEqual(summary.updatedSource, .desktop)
    }

    func testSampleDatedAfterNowIsIgnored() throws {
        let samples = [desktop(30, 13, at: 0), desktop(80, 20, at: 10 * hour)]
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: samples, now: now(hour)))
        XCTAssertEqual(summary, ClaudeUsageSummary(statusLine: nil, desktop: [samples[0]], now: now(hour)))
        XCTAssertEqual(summary.fiveHour?.remainingPercent, 70)
        XCTAssertNil(ClaudeUsageSummary(statusLine: nil, desktop: [samples[1]], now: now(hour)))
    }

    func testDesktopSampleBeforeStoredWindowStartIsIgnored() {
        // Stored window starts at 3h (resets at 8h); a sample at 2h belongs to the previous window.
        let stored = snapshot(fiveHour: (40, 8 * hour), sevenDay: nil, capturedAt: 0)
        let result = ClaudeUsageSummary.window(stored.fiveHour, desktopUsed: 90, sampledAt: base + 2 * hour,
                                               length: ClaudeUsageSummary.fiveHourLength, now: now(4 * hour))
        XCTAssertEqual(result.display?.remainingPercent, 60)
        XCTAssertFalse(result.fromDesktop)
    }

    // MARK: Estimate from local use

    private func use(_ cost: Double, at offset: TimeInterval) -> ClaudeLocalResponse {
        ClaudeLocalResponse(time: base + offset, cost: cost)
    }

    func testLocalUseSinceLastSampleLowersRemaining() throws {
        // 20 points for $10 in the current window: 2 points per dollar. The week gained 5 points: 0.5 per dollar.
        let stored = snapshot(fiveHour: (0, 5 * hour), sevenDay: (10, 48 * hour), capturedAt: 60)
        let samples = [desktop(10, 12, at: 0.4 * hour), desktop(20, 15, at: hour)]
        let responses = [use(5, at: 0.2 * hour), use(5, at: 0.5 * hour), use(5, at: 2 * hour)]
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: samples, responses: responses,
                                                       now: now(3 * hour)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 70, resetDate: now(5 * hour), resetInferred: false,
                                               isEstimated: true))
        XCTAssertEqual(summary.sevenDay?.isEstimated, true)
        XCTAssertEqual(summary.sevenDay?.resetDate, now(48 * hour))
        // The age and source still describe the last official value.
        XCTAssertEqual(summary.updatedAt, now(hour))
        XCTAssertEqual(summary.updatedSource, .desktop)
    }

    func testNoLocalUseKeepsOfficialDisplay() throws {
        let stored = snapshot(fiveHour: (0, 5 * hour), sevenDay: (10, 48 * hour), capturedAt: 60)
        let samples = [desktop(10, 12, at: 0.4 * hour), desktop(20, 15, at: hour)]
        let responses = [use(5, at: 0.2 * hour), use(5, at: 0.5 * hour)]
        for time in [2 * hour, 6 * hour, 60 * hour] {
            XCTAssertEqual(ClaudeUsageSummary(statusLine: stored, desktop: samples, responses: responses, now: now(time)),
                           ClaudeUsageSummary(statusLine: stored, desktop: samples, now: now(time)))
        }
    }

    func testTooSmallToChangeTheNumberStaysOfficial() throws {
        let stored = snapshot(fiveHour: (0, 5 * hour), sevenDay: nil, capturedAt: 60)
        let samples = [desktop(10, nil, at: 0.4 * hour), desktop(20, nil, at: hour)]
        let summary = try XCTUnwrap(ClaudeUsageSummary(
            statusLine: stored, desktop: samples,
            responses: [use(5, at: 0.2 * hour), use(5, at: 0.5 * hour), use(0.2, at: 2 * hour)], now: now(3 * hour)
        ))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 80, resetDate: now(5 * hour), resetInferred: false))
    }

    func testUseAfterResetIsShownInsteadOfInferredReset() throws {
        // Both windows ended; without local use the menu would claim 100% (reset).
        let stored = snapshot(fiveHour: (0, 5 * hour), sevenDay: (10, 8 * hour), capturedAt: 60)
        let samples = [desktop(10, 15, at: 0.4 * hour), desktop(20, 20, at: hour)]
        let responses = [use(5, at: 0.2 * hour), use(5, at: 0.5 * hour), use(5, at: 9 * hour)]
        let official = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: samples, now: now(10 * hour)))
        XCTAssertEqual(official.fiveHour?.resetInferred, true)
        XCTAssertEqual(official.sevenDay?.resetInferred, true)

        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: samples, responses: responses,
                                                       now: now(10 * hour)))
        // The end of the new 5-hour window is not known; the week resets at the same time every week.
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 90, resetDate: nil, resetInferred: false,
                                               isEstimated: true))
        XCTAssertEqual(summary.sevenDay, .init(remainingPercent: 95, resetDate: now((8 + 7 * 24) * hour),
                                               resetInferred: false, isEstimated: true))
    }

    func testNewOfficialValueReplacesEstimate() throws {
        let stored = snapshot(fiveHour: (0, 5 * hour), sevenDay: nil, capturedAt: 60)
        let responses = [use(10, at: 0.5 * hour), use(5, at: 2 * hour)]
        let samples = [desktop(20, nil, at: hour), desktop(26, nil, at: 2.5 * hour)]
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: samples, responses: responses,
                                                       now: now(3 * hour)))
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 74, resetDate: now(5 * hour), resetInferred: false))
    }

    func testValueOfWindowThatEndedBeforeCaptureIsNotUsed() throws {
        // The snapshot was confirmed at 6h by weekly data only; its 5-hour window had ended at 5h.
        let stored = snapshot(fiveHour: (90, 5 * hour), sevenDay: (10, 48 * hour), capturedAt: 6 * hour)
        let samples = [desktop(0, nil, at: 0), desktop(10, nil, at: 0.4 * hour), desktop(20, nil, at: 0.8 * hour)]
        let responses = [use(5, at: 0.2 * hour), use(5, at: 0.5 * hour), use(5, at: 6.5 * hour)]
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: samples, responses: responses,
                                                       now: now(7 * hour)))
        XCTAssertEqual(summary.fiveHour?.remainingPercent, 90)
        XCTAssertEqual(summary.fiveHour?.isEstimated, true)
    }

    func testWindowFilledInByIdleSessionLimitsWhatRemains() throws {
        // Confirmed at 1h; an idle session then filled in the next 5-hour window (6h to 11h) at 40%.
        let stored = snapshot(fiveHour: (40, 11 * hour), sevenDay: nil, capturedAt: hour)
        let samples = [desktop(0, nil, at: 0), desktop(10, nil, at: 0.2 * hour), desktop(20, nil, at: 0.4 * hour)]
        func fiveHour(_ cost: Double) throws -> ClaudeUsageSummary.WindowDisplay? {
            let responses = [use(5, at: 0.1 * hour), use(5, at: 0.3 * hour), use(cost, at: 8 * hour)]
            return try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: samples, responses: responses,
                                                    now: now(9 * hour))).fiveHour
        }
        // 2 points per dollar: 10 points of local use are part of the official 40, 60 points are more.
        XCTAssertEqual(try fiveHour(5), .init(remainingPercent: 60, resetDate: now(11 * hour), resetInferred: false))
        XCTAssertEqual(try fiveHour(30), .init(remainingPercent: 40, resetDate: now(11 * hour), resetInferred: false,
                                               isEstimated: true))
    }

    func testWindowFilledInByIdleSessionIsNotCalibration() throws {
        // The week ended at 48h; 3% of the next one was filled in, but last confirmed at 40h.
        let stored = snapshot(fiveHour: nil, sevenDay: (3, (48 + 7 * 24) * hour), capturedAt: 40 * hour)
        let samples = [desktop(nil, 10, at: 0), desktop(nil, 15, at: 10 * hour), desktop(nil, 20, at: 20 * hour)]
        let responses = [use(5, at: 5 * hour), use(5, at: 15 * hour), use(8, at: 50 * hour)]
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: stored, desktop: samples, responses: responses,
                                                       now: now(51 * hour)))
        // Not mistaken for a plan change: 1 point per dollar still applies.
        XCTAssertEqual(summary.sevenDay, .init(remainingPercent: 92, resetDate: now((48 + 7 * 24) * hour),
                                               resetInferred: false, isEstimated: true))
    }

    func testUseElsewhereBeforeTheFirstLocalUseIsKept() throws {
        // No status line. Chat took a new window to 80% before Claude Code was used on this Mac.
        let day = 24 * hour
        let samples = [desktop(0, nil, at: 0), desktop(10, nil, at: 450), desktop(20, nil, at: 900),
                       desktop(60, nil, at: day), desktop(70, nil, at: day + 900), desktop(80, nil, at: day + 1_800)]
        let responses = [use(1, at: 300), use(1, at: 700), use(0.5, at: day + 3_000)]
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: samples, responses: responses,
                                                       now: now(day + hour)))
        // 10 points per dollar on top of the official 80.
        XCTAssertEqual(summary.fiveHour, .init(remainingPercent: 15, resetDate: nil, resetInferred: false,
                                               isEstimated: true))
    }

    func testUseElsewhereDoesNotEmptyTheQuota() throws {
        // 1 point per dollar, then 15 points from chat next to $0.20 of local use, then $2 of local use.
        let samples = [desktop(0, nil, at: 0), desktop(5, nil, at: 300), desktop(10, nil, at: 600), desktop(25, nil, at: 900)]
        let responses = [use(5, at: 200), use(5, at: 500), use(0.2, at: 800), use(2, at: 1_000)]
        let summary = try XCTUnwrap(ClaudeUsageSummary(statusLine: nil, desktop: samples, responses: responses, now: now(1_200)))
        XCTAssertEqual(summary.fiveHour?.remainingPercent, 73)
        XCTAssertEqual(summary.fiveHour?.isEstimated, true)
    }
}
