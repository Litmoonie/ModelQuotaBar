import Darwin
import Foundation

/// One Claude Code response made on this Mac.
public struct ClaudeLocalResponse: Equatable, Sendable {
    let time: TimeInterval
    /// Relative plan usage, on the scale of API list prices in US dollars. Only ratios between
    /// responses matter: `ClaudeUsageEstimator` measures how many percentage points a dollar is.
    let cost: Double
}

/// Relative plan usage per million tokens.
///
/// Claude does not publish how tokens count towards plan limits. API list prices come close, but the
/// official weekly percentages of November and December 2026 fit clearly better when cache writes
/// count like plain input and cache reads count half their list price.
struct ClaudeTokenWeights: Equatable {
    let input: Double
    let cacheRead: Double
    /// Every listed model charges five times the input price for output.
    var output: Double { 5 * input }

    /// API list prices, newest first within a family: unknown versions use the family's first entry.
    private static let prices: [(model: String, input: Double, cacheRead: Double)] = [
        ("opus-5-6", 4, 0.2), ("opus-5-5", 4, 0.2), ("opus-5", 5, 0.5), ("opus-4", 5, 0.5),
        ("fable-5-2", 8, 0.2), ("fable-5-1", 10, 0.25), ("fable-5", 10, 1),
        ("sonnet-5-6", 2, 0.1), ("sonnet-5-5", 2, 0.1), ("sonnet-5", 2, 0.2), ("sonnet-4", 3, 0.3),
        ("haiku-5-5", 0.1, 0.01), ("haiku-4", 1, 0.1)
    ]

    /// Nil for entries that did not use the plan: Claude Code's own `<synthetic>` messages and ids
    /// such as `us.anthropic.claude-…` on Amazon Bedrock. Sessions billed elsewhere under Claude's
    /// own model ids (an API key, Google Cloud) cannot be told apart and are counted.
    init?(model: String) {
        guard model.hasPrefix("claude-") else { return nil }
        let name = model.dropFirst("claude-".count)
        let family = name.prefix { $0 != "-" } + "-"
        // Without a date or a suffix such as "[1m]". All 4.x versions share the entry of version 4.
        let parts: [Substring] = name.prefix { $0 != "[" }.split(separator: "-")
        let version = parts.filter { $0.count < 8 }.joined(separator: "-")
        let price = Self.prices.first { $0.model == version }
            ?? Self.prices.first { $0.model.hasSuffix("-4") && version.hasPrefix($0.model + "-") }
            ?? Self.prices.first { $0.model.hasPrefix(family) } ?? Self.prices[0]
        input = price.input
        cacheRead = price.cacheRead / 2
    }
}

/// Announced periods in which usage counts less towards the plan limits.
enum ClaudePromotion {
    /// December 21, 2026, 11 am PT to January 3, 2027, 4 pm PT: usage counts half towards the 5-hour and
    /// weekly limits. https://support.claude.com/en/articles/19096155-holiday-2026-usage-promotion
    static let holiday2026: Range<TimeInterval> = 1_797_879_600..<1_799_020_800

    static func share(at time: TimeInterval) -> Double { holiday2026.contains(time) ? 0.5 : 1 }
}

/// Reads the token counts of local Claude Code responses from its session transcripts
/// (`~/.claude/projects/**/*.jsonl`), which terminal and desktop sessions both write.
///
/// Only the time, response id, model and token counts are used. Message content is never kept.
/// Files are append-only, so after the first scan only appended lines are read.
public final class ClaudeLocalUsageReader: @unchecked Sendable {
    /// Long enough to cover the weekly window and the official values used for calibration.
    public static let retention: TimeInterval = 14 * 86_400

    private struct FileState {
        var device: dev_t
        var inode: ino_t
        var modified: timespec
        var size: Int
        /// End of the last complete line read.
        var offset: Int
        var responses: [String: ClaudeLocalResponse]
    }

    private struct Line: Decodable {
        struct Message: Decodable {
            struct Usage: Decodable {
                let input_tokens: Double?
                let output_tokens: Double?
                let cache_read_input_tokens: Double?
                let cache_creation_input_tokens: Double?
                let speed: String?
            }

            let id: String?
            let model: String?
            let usage: Usage?
        }

        let type: String?
        let timestamp: String?
        let requestId: String?
        let message: Message?
    }

    private static let usageMarker = Data(#""usage""#.utf8)
    private static let assistantMarker = Data(#""assistant""#.utf8)

    private let directory: URL
    private let blockSize: Int
    private let lock = NSLock()
    private var files: [String: FileState] = [:]
    private var lastCutoff = -TimeInterval.infinity
    private var totalBytesRead = 0

    var bytesRead: Int { lock.withLock { totalBytesRead } }

    public convenience init(
        directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
    ) {
        self.init(directory: directory, blockSize: 1 << 20)
    }

    init(directory: URL, blockSize: Int) {
        self.directory = directory
        self.blockSize = max(1, blockSize)
    }

    /// Local responses of the last `retention` seconds, oldest first, each counted once.
    public func responses(now: Date = Date()) -> [ClaudeLocalResponse] {
        lock.lock()
        defer { lock.unlock() }
        let cutoff = now.timeIntervalSince1970 - Self.retention
        // The clock was set back: responses dropped as too old are needed again.
        if cutoff < lastCutoff - 3_600 { files = [:] }
        lastCutoff = cutoff

        var seen = Set<String>()
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [],
                                                        options: [.skipsHiddenFiles])
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "jsonl" else { continue }
            var info = stat()
            // Lines are never newer than the file, so older files hold nothing of interest.
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  Double(info.st_mtimespec.tv_sec) >= cutoff else { continue }
            seen.insert(url.path)
            update(url, info: info, cutoff: cutoff)
        }
        files = files.filter { seen.contains($0.key) }.mapValues { state in
            var state = state
            state.responses = state.responses.filter { $0.value.time >= cutoff }
            return state
        }

        // Resumed and forked sessions copy earlier lines into a new file: count each response once.
        var merged: [String: ClaudeLocalResponse] = [:]
        for state in files.values {
            merged.merge(state.responses, uniquingKeysWith: Self.combine)
        }
        return merged.values.sorted { $0.time < $1.time }
    }

    private func update(_ url: URL, info: stat, cutoff: TimeInterval) {
        let size = Int(info.st_size)
        var state = files[url.path]
        if let known = state, known.device == info.st_dev, known.inode == info.st_ino {
            if known.size == size, known.modified.tv_sec == info.st_mtimespec.tv_sec,
               known.modified.tv_nsec == info.st_mtimespec.tv_nsec { return }
            if size <= known.size { state = nil }
        } else {
            state = nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        // Unless a line still ends right before the offset, the file was rewritten.
        if let offset = state?.offset, offset > 0,
           (try? handle.seek(toOffset: UInt64(offset - 1))) == nil || (try? handle.read(upToCount: 1))?.first != 0x0A {
            state = nil
        }
        var next = state ?? FileState(device: info.st_dev, inode: info.st_ino, modified: info.st_mtimespec,
                                      size: 0, offset: 0, responses: [:])
        guard scan(handle, to: size, cutoff: cutoff, into: &next) else { return }
        next.modified = info.st_mtimespec
        next.size = size
        files[url.path] = next
    }

    private func scan(_ handle: FileHandle, to end: Int, cutoff: TimeInterval, into state: inout FileState) -> Bool {
        guard (try? handle.seek(toOffset: UInt64(state.offset))) != nil else { return false }
        var position = state.offset
        var pending = Data()
        while position < end {
            // Frees each block before the next one: the first scan can cover hundreds of megabytes.
            let count = autoreleasepool {
                guard let block = try? handle.read(upToCount: min(blockSize, end - position)) else { return 0 }
                guard let newline = block.lastIndex(of: 0x0A) else {
                    pending.append(block)
                    return block.count
                }
                pending.append(block[...newline])
                for line in pending.split(separator: 0x0A) {
                    if let (id, response) = Self.parse(line), response.time >= cutoff {
                        state.responses[id] = Self.combine(state.responses[id], response)
                    }
                }
                state.offset += pending.count
                pending = Data(block[(newline + 1)...])
                return block.count
            }
            guard count > 0 else { return false }
            position += count
            totalBytesRead += count
        }
        return true
    }

    /// One response spans several lines with the same id: it counts when its last line was written,
    /// because usage is charged when a response completes. Copies in forked sessions keep the time
    /// but can have their output tokens set to 0, so the highest cost is the complete one.
    private static func combine(_ known: ClaudeLocalResponse?, _ other: ClaudeLocalResponse) -> ClaudeLocalResponse {
        guard let known else { return other }
        return ClaudeLocalResponse(time: max(known.time, other.time), cost: max(known.cost, other.cost))
    }

    static func parse(_ line: Data) -> (id: String, response: ClaudeLocalResponse)? {
        guard line.range(of: usageMarker) != nil, line.range(of: assistantMarker) != nil,
              let entry = try? JSONDecoder().decode(Line.self, from: line), entry.type == "assistant",
              let message = entry.message, let id = message.id, let usage = message.usage,
              // Fast mode is paid with usage credits, not with the plan.
              usage.speed != "fast",
              let weights = message.model.flatMap(ClaudeTokenWeights.init(model:)),
              let time = entry.timestamp.flatMap(timestamp) else { return nil }

        func tokens(_ value: Double?) -> Double {
            guard let value, value.isFinite, value > 0 else { return 0 }
            return value
        }
        let input = tokens(usage.input_tokens) + tokens(usage.cache_creation_input_tokens)
        let cost = input * weights.input + tokens(usage.output_tokens) * weights.output
            + tokens(usage.cache_read_input_tokens) * weights.cacheRead
        return ("\(id)|\(entry.requestId ?? "")",
                ClaudeLocalResponse(time: time, cost: cost / 1_000_000 * ClaudePromotion.share(at: time)))
    }

    nonisolated(unsafe) private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let plainFormatter = ISO8601DateFormatter()

    private static func timestamp(_ text: String) -> TimeInterval? {
        (fractionalFormatter.date(from: text) ?? plainFormatter.date(from: text))?.timeIntervalSince1970
    }
}
