import Foundation
@testable import ModelQuotaCore
import XCTest

final class ClaudeLocalUsageTests: XCTestCase {
    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    /// One transcript line `secondsAgo` before `now`. By default it costs $1: 50,000 Opus 5.5 output tokens.
    private func line(_ id: String, _ secondsAgo: TimeInterval, output: Int = 50_000, input: Int = 0, read: Int = 0,
                      write: Int = 0, model: String = "claude-opus-5-5", speed: String = "standard",
                      type: String = "assistant") -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let time = formatter.string(from: now.addingTimeInterval(-secondsAgo))
        return #"{"type":"\#(type)","timestamp":"\#(time)","requestId":"r-\#(id)","message":{"id":"\#(id)","model":"\#(model)","# +
            #""content":[{"type":"text","text":"private words"}],"usage":{"input_tokens":\#(input),"output_tokens":\#(output),"# +
            #""cache_read_input_tokens":\#(read),"cache_creation_input_tokens":\#(write),"speed":"\#(speed)"}}}"#
    }

    private func write(_ lines: [String], to name: String, terminated: Bool = true, age: TimeInterval = 0) throws {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + (terminated ? "\n" : "")).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    private func append(_ text: String, to name: String) throws {
        let url = directory.appendingPathComponent(name)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
    }

    /// Replaces the content but keeps the file itself, unlike an atomic write.
    private func overwrite(_ lines: [String], in name: String, age: TimeInterval) throws {
        let url = directory.appendingPathComponent(name)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    private func costs(_ reader: ClaudeLocalUsageReader) -> [Double] {
        reader.responses(now: now).map { ($0.cost * 1_000).rounded() / 1_000 }
    }

    // MARK: Weights

    func testWeightsOfTokenTypes() throws {
        func cost(_ line: String) throws -> Double {
            try XCTUnwrap(ClaudeLocalUsageReader.parse(Data(line.utf8))).response.cost
        }
        XCTAssertEqual(try cost(line("a", 0, output: 1_000_000)), 20, accuracy: 1e-9)
        XCTAssertEqual(try cost(line("a", 0, output: 0, input: 1_000_000)), 4, accuracy: 1e-9)
        XCTAssertEqual(try cost(line("a", 0, output: 0, write: 1_000_000)), 4, accuracy: 1e-9)
        XCTAssertEqual(try cost(line("a", 0, output: 0, read: 1_000_000)), 0.1, accuracy: 1e-9)
    }

    func testWeightsOfModels() throws {
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-opus-5-5")?.input, 4)
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-opus-5")?.input, 5)
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-opus-4-8")?.input, 5)
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-fable-5-1[1m]")?.output, 50)
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-haiku-4-5-20251001")?.input, 1)
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-opus-5-20260724")?.input, 5)
        // Unknown versions use the newest listed one of the family, unknown families the newest Opus.
        let newest = try XCTUnwrap(ClaudeTokenWeights(model: "claude-opus-5-6"))
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-opus-5-7"), newest)
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-fable-5-3")?.input, 8)
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-sonnet-6")?.input, 2)
        XCTAssertEqual(ClaudeTokenWeights(model: "claude-novel-1"), newest)
        XCTAssertNil(ClaudeTokenWeights(model: "<synthetic>"))
        XCTAssertNil(ClaudeTokenWeights(model: "us.anthropic.claude-opus-5-5-v1:0"))
    }

    func testUsageCountsHalfDuringTheHolidayPromotion() throws {
        func cost(_ timestamp: String) throws -> Double {
            let line = #"{"type":"assistant","timestamp":"\#(timestamp)","message":{"id":"a","model":"claude-opus-5-5","# +
                #""usage":{"output_tokens":50000}}}"#
            return try XCTUnwrap(ClaudeLocalUsageReader.parse(Data(line.utf8))).response.cost
        }
        XCTAssertEqual(try cost("2026-12-21T18:59:59.999Z"), 1, accuracy: 1e-9)
        XCTAssertEqual(try cost("2026-12-21T19:00:00.000Z"), 0.5, accuracy: 1e-9)
        XCTAssertEqual(try cost("2027-01-03T23:59:59.999Z"), 0.5, accuracy: 1e-9)
        XCTAssertEqual(try cost("2027-01-04T00:00:00.000Z"), 1, accuracy: 1e-9)
    }

    func testOnlyPlanUsageOfResponsesCounts() {
        XCTAssertNotNil(ClaudeLocalUsageReader.parse(Data(line("a", 0).utf8)))
        XCTAssertNil(ClaudeLocalUsageReader.parse(Data(line("a", 0, speed: "fast").utf8)))
        XCTAssertNil(ClaudeLocalUsageReader.parse(Data(line("a", 0, type: "user").utf8)))
        XCTAssertNil(ClaudeLocalUsageReader.parse(Data(line("a", 0, model: "<synthetic>").utf8)))
        XCTAssertNil(ClaudeLocalUsageReader.parse(Data(#"{"type":"assistant","message":{"usage":"x"}}"#.utf8)))
        XCTAssertNil(ClaudeLocalUsageReader.parse(Data(#"broken "usage" "assistant""#.utf8)))
    }

    // MARK: Reading

    func testReadsNestedFilesSortedByTime() throws {
        try write([line("b", 100)], to: "project/session.jsonl")
        try write([line("a", 200, output: 100_000)], to: "project/session/subagents/agent.jsonl")
        try write([line("c", 50)], to: "project/notes.txt")
        XCTAssertEqual(costs(ClaudeLocalUsageReader(directory: directory)), [2, 1])
    }

    func testMissingDirectoryGivesNothing() {
        let reader = ClaudeLocalUsageReader(directory: directory.appendingPathComponent("missing"))
        XCTAssertTrue(reader.responses(now: now).isEmpty)
    }

    func testRepeatedLinesOfOneResponseCountOnceAtTheLastLine() throws {
        try write([line("a", 90), line("a", 60), line("b", 30)], to: "p/s.jsonl")
        let responses = ClaudeLocalUsageReader(directory: directory).responses(now: now)
        XCTAssertEqual(responses.map(\.time), [now.timeIntervalSince1970 - 60, now.timeIntervalSince1970 - 30])
        XCTAssertEqual(responses.map(\.cost), [1, 1])
    }

    func testRequestsWithTheSameMessageIdCountSeparately() throws {
        try write([line("a", 90), line("a", 60).replacingOccurrences(of: "r-a", with: "r-b")], to: "p/s.jsonl")
        XCTAssertEqual(costs(ClaudeLocalUsageReader(directory: directory)), [1, 1])
    }

    func testCopiesInForkedSessionsCountOnceWithFullUsage() throws {
        // Claude Code can write copied responses with 0 output tokens.
        try write([line("a", 90, input: 250_000)], to: "p/original.jsonl")
        try write([line("a", 90, output: 0, input: 250_000), line("b", 30)], to: "p/fork.jsonl")
        XCTAssertEqual(costs(ClaudeLocalUsageReader(directory: directory)), [2, 1])
        // It does not matter which copy comes first.
        try write([line("c", 60), line("c", 60, output: 0), line("d", 50, output: 0), line("d", 50)], to: "p/both.jsonl")
        XCTAssertEqual(costs(ClaudeLocalUsageReader(directory: directory)), [2, 1, 1, 1])
    }

    func testOldResponsesAndFilesAreSkipped() throws {
        let old = ClaudeLocalUsageReader.retention + 60
        try write([line("old", old), line("a", 60)], to: "p/current.jsonl")
        try write([line("b", 60)], to: "p/untouched.jsonl", age: old)
        let reader = ClaudeLocalUsageReader(directory: directory)
        XCTAssertEqual(costs(reader), [1])
        // Kept responses also expire while the app keeps running.
        XCTAssertTrue(reader.responses(now: now.addingTimeInterval(ClaudeLocalUsageReader.retention)).isEmpty)
    }

    func testResponsesReturnWhenTheClockIsSetBack() throws {
        let day: TimeInterval = 86_400
        try write([line("a", 10 * day), line("b", 60)], to: "p/s.jsonl")
        let reader = ClaudeLocalUsageReader(directory: directory)
        XCTAssertEqual(costs(reader), [1, 1])
        XCTAssertEqual(reader.responses(now: now.addingTimeInterval(5 * day)).count, 1)
        XCTAssertEqual(costs(reader), [1, 1])
        // A small correction of the clock does not cause another scan.
        let read = reader.bytesRead
        XCTAssertEqual(reader.responses(now: now.addingTimeInterval(-60)).count, 2)
        XCTAssertEqual(reader.bytesRead, read)
    }

    func testReadsOnlyAppendedLines() throws {
        try write([line("a", 90)], to: "p/s.jsonl")
        let reader = ClaudeLocalUsageReader(directory: directory)
        XCTAssertEqual(costs(reader), [1])
        let first = reader.bytesRead
        XCTAssertEqual(costs(reader), [1])
        XCTAssertEqual(reader.bytesRead, first)

        let added = line("b", 30) + "\n"
        try append(added, to: "p/s.jsonl")
        XCTAssertEqual(costs(reader), [1, 1])
        XCTAssertEqual(reader.bytesRead, first + added.utf8.count)
    }

    func testUnfinishedLineCountsOnceItIsComplete() throws {
        let unfinished = line("b", 30)
        try write([line("a", 90), String(unfinished.prefix(200))], to: "p/s.jsonl", terminated: false)
        let reader = ClaudeLocalUsageReader(directory: directory)
        XCTAssertEqual(costs(reader), [1])
        try append(String(unfinished.dropFirst(200)) + "\n", to: "p/s.jsonl")
        XCTAssertEqual(costs(reader), [1, 1])
    }

    func testReplacedAndDeletedFilesAreForgotten() throws {
        try write([line("a", 90), line("b", 60)], to: "p/s.jsonl")
        let reader = ClaudeLocalUsageReader(directory: directory)
        XCTAssertEqual(costs(reader), [1, 1])
        try write([line("c", 30, output: 150_000)], to: "p/s.jsonl")
        XCTAssertEqual(costs(reader), [3])
        try FileManager.default.removeItem(at: directory.appendingPathComponent("p/s.jsonl"))
        XCTAssertTrue(costs(reader).isEmpty)
    }

    func testReplacementOfAnotherSizeIsReadFromTheStart() throws {
        // Every line has the same length, so a line also ends at the old position in the new content.
        try write([line("a", 90)], to: "p/s.jsonl")
        let reader = ClaudeLocalUsageReader(directory: directory)
        XCTAssertEqual(costs(reader), [1])
        try write([line("b", 80), line("c", 70)], to: "p/s.jsonl")
        XCTAssertEqual(costs(reader), [1, 1])
        XCTAssertEqual(reader.responses(now: now).map(\.time), [80, 70].map { now.timeIntervalSince1970 - $0 })
    }

    func testFileRewrittenInPlaceIsReadFromTheStart() throws {
        try write([line("a", 90), line("b", 80)], to: "p/s.jsonl", age: 50)
        let reader = ClaudeLocalUsageReader(directory: directory)
        XCTAssertEqual(costs(reader), [1, 1])
        // Same size.
        try overwrite([line("a", 90), line("b", 80, output: 20_000)], in: "p/s.jsonl", age: 40)
        XCTAssertEqual(costs(reader), [1, 0.4])
        // Smaller.
        try overwrite([line("c", 70, output: 10_000)], in: "p/s.jsonl", age: 30)
        XCTAssertEqual(costs(reader), [0.2])
        // Larger, without a line end at the former position.
        try overwrite([line("longer-id", 60), line("d", 50), line("e", 40)], in: "p/s.jsonl", age: 20)
        XCTAssertEqual(costs(reader), [1, 1, 1])
    }

    func testOnlyRegularFilesAreRead() throws {
        try write([line("a", 30)], to: "folder.jsonl/s.jsonl")
        // Opening a named pipe would wait for a writer forever.
        let pipe = directory.appendingPathComponent("pipe.jsonl").path
        XCTAssertEqual(mkfifo(pipe, 0o600), 0)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: pipe)
        let reader = ClaudeLocalUsageReader(directory: directory), now = now
        let finished = expectation(description: "read")
        DispatchQueue.global().async {
            if reader.responses(now: now).count == 1 { finished.fulfill() }
        }
        wait(for: [finished], timeout: 5)
    }

    func testBlockBoundariesDoNotMatter() throws {
        let lines = (0..<5).map { line("m\($0)", 100 - Double($0), output: 50_000 * ($0 + 1)) }
        try write(lines, to: "p/s.jsonl")
        for blockSize in [1, 7, 64, 333, 1_000, 1 << 20] {
            XCTAssertEqual(costs(ClaudeLocalUsageReader(directory: directory, blockSize: blockSize)), [1, 2, 3, 4, 5],
                           "block size \(blockSize)")
        }
    }
}
