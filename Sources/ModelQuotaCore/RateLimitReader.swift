import Darwin
import Foundation

public struct RateLimitSnapshot: Codable, Equatable, Sendable {
    public var timestamp: Date
    public var primary: RateLimitWindow
    public var secondary: RateLimitWindow?
    public var planType: String?
    public var sessionsDirectory: String

    public init(
        timestamp: Date,
        primary: RateLimitWindow,
        secondary: RateLimitWindow?,
        planType: String?,
        sessionsDirectory: String
    ) {
        self.timestamp = timestamp
        self.primary = primary
        self.secondary = secondary
        self.planType = planType
        self.sessionsDirectory = sessionsDirectory
    }
}

public struct RateLimitWindow: Codable, Equatable, Sendable {
    public var remainingPercent: Int
    public var usedPercent: Double
    public var windowMinutes: Int?
    public var resetsAt: Date?
    public var resetInferred: Bool

    public init(
        remainingPercent: Int,
        usedPercent: Double,
        windowMinutes: Int?,
        resetsAt: Date?,
        resetInferred: Bool = false
    ) {
        self.remainingPercent = remainingPercent
        self.usedPercent = usedPercent
        self.windowMinutes = windowMinutes
        self.resetsAt = resetsAt
        self.resetInferred = resetInferred
    }
}

public enum RateLimitReaderError: Error, LocalizedError {
    case sessionsDirectoryMissing(String)
    case rateLimitNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .sessionsDirectoryMissing(let path):
            return "Codex sessions directory was not found: \(path)"
        case .rateLimitNotFound(let path):
            return "No Codex rate limit event was found in: \(path)"
        }
    }
}

public final class RateLimitReader: @unchecked Sendable {
    private struct LogFile {
        let url: URL
        let metadata: FileMetadata
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct FileMetadata: Equatable {
        let identity: FileIdentity
        let modified: Date
        let size: Int

        init(_ info: stat) {
            identity = FileIdentity(device: info.st_dev, inode: info.st_ino)
            modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                            + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            size = Int(info.st_size)
        }
    }

    private struct Scan {
        let offset: Int
        let completedEvent: RateLimitEvent?
        let trailingEvent: RateLimitEvent?
        let mayHaveEarlierEvent: Bool

        var event: RateLimitEvent? { newerEvent(completedEvent, trailingEvent) }
    }

    private struct CachedFile {
        let metadata: FileMetadata
        let scan: Scan
    }

    private let fileManager: FileManager
    private let sessionsDirectory: URL
    private let initialBlockSize: Int
    private let lock = NSLock()
    private var cache: [URL: CachedFile] = [:]
    private var totalBytesRead = 0

    var bytesRead: Int { lock.withLock { totalBytesRead } }

    public convenience init(
        sessionsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex")
            .appendingPathComponent("sessions"),
        fileManager: FileManager = .default
    ) {
        self.init(sessionsDirectory: sessionsDirectory, fileManager: fileManager, initialBlockSize: 256 * 1024)
    }

    init(
        sessionsDirectory: URL,
        fileManager: FileManager = .default,
        initialBlockSize: Int
    ) {
        self.sessionsDirectory = sessionsDirectory
        self.fileManager = fileManager
        self.initialBlockSize = max(1, initialBlockSize)
    }

    public func latestSnapshot(now: Date = Date()) throws -> RateLimitSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let path = sessionsDirectory.path
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw RateLimitReaderError.sessionsDirectoryMissing(path)
        }

        let enumerator = fileManager.enumerator(
            at: sessionsDirectory,
            includingPropertiesForKeys: [],
            options: [.skipsHiddenFiles]
        )

        var files: [LogFile] = []

        while let fileURL = enumerator?.nextObject() as? URL {
            let ext = fileURL.pathExtension.lowercased()
            guard ext == "jsonl" || ext == "json" else { continue }
            var info = stat()
            guard lstat(fileURL.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                continue
            }
            files.append(LogFile(url: fileURL, metadata: FileMetadata(info)))
        }

        files.sort { $0.metadata.modified > $1.metadata.modified }
        let currentFiles = Set(files.map(\.url))
        cache = cache.filter { currentFiles.contains($0.key) }

        var latest: RateLimitEvent?

        for file in files {
            if let latest, file.metadata.modified <= latest.timestamp {
                break
            }

            latest = newerEvent(latest, latestEvent(in: file))
        }

        guard let latest else {
            throw RateLimitReaderError.rateLimitNotFound(path)
        }

        return RateLimitSnapshot(
            timestamp: latest.timestamp,
            primary: latest.primary.window(eventTimestamp: latest.timestamp, now: now),
            secondary: latest.secondary?.window(eventTimestamp: latest.timestamp, now: now),
            planType: latest.planType,
            sessionsDirectory: path
        )
    }

    private func latestEvent(in file: LogFile) -> RateLimitEvent? {
        let cached = cache[file.url]
        if let cached, cached.metadata == file.metadata {
            return cached.scan.event
        }
        cache[file.url] = nil

        guard let handle = try? FileHandle(forReadingFrom: file.url) else { return nil }
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return nil
        }
        let metadata = FileMetadata(info)

        do {
            let scan: Scan
            if let cached, cached.metadata.identity == metadata.identity,
               metadata.size > cached.metadata.size {
                scan = try scanAppend(handle, size: metadata.size, previous: cached.scan)
            } else {
                scan = try scanTail(handle, size: metadata.size)
            }
            cache[file.url] = CachedFile(metadata: metadata, scan: scan)
            return scan.event
        } catch {
            return nil
        }
    }

    private func scanAppend(_ handle: FileHandle, size: Int, previous: Scan) throws -> Scan {
        let data = try read(handle, offset: previous.offset, count: size - previous.offset)
        let lines = Self.scanLines(data, startingAt: data.startIndex)
        let completed = newerEvent(previous.completedEvent, lines.completedEvent)
        if completed == nil, lines.trailingEvent == nil, previous.mayHaveEarlierEvent {
            // An unterminated event that ended the tail search became invalid.
            return try scanTail(handle, size: size)
        }
        return Scan(offset: previous.offset + lines.offset, completedEvent: completed,
                    trailingEvent: lines.trailingEvent,
                    mayHaveEarlierEvent: previous.mayHaveEarlierEvent && completed == nil)
    }

    private func scanTail(_ handle: FileHandle, size: Int) throws -> Scan {
        var end = size
        var blockSize = initialBlockSize
        var partialLine = Data()
        var offset: Int?
        var trailingEvent: RateLimitEvent?

        while true {
            let start = max(0, end - blockSize)
            var block = try read(handle, offset: start, count: end - start)
            block.append(partialLine)

            // Carry the leading fragment into the next block, including its delimiter.
            let firstLine = start == 0 ? block.startIndex : block.firstIndex(of: 0x0A).map { $0 + 1 }
            if let firstLine {
                let lines = Self.scanLines(block, startingAt: firstLine)
                if offset == nil {
                    offset = start + lines.offset
                    trailingEvent = lines.trailingEvent
                }
                if lines.completedEvent != nil || trailingEvent != nil || start == 0 {
                    return Scan(offset: offset ?? 0, completedEvent: lines.completedEvent,
                                trailingEvent: trailingEvent,
                                mayHaveEarlierEvent: start > 0 && lines.completedEvent == nil)
                }
                partialLine = Data(block[..<firstLine])
            } else {
                partialLine = block
            }
            end = start
            blockSize += min(blockSize, max(0, end - blockSize))
        }
    }

    private func read(_ handle: FileHandle, offset: Int, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try handle.seek(toOffset: UInt64(offset))
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
                throw CocoaError(.fileReadUnknown)
            }
            totalBytesRead += chunk.count
            data.append(chunk)
        }
        return data
    }

    private static func scanLines(_ data: Data, startingAt start: Int) -> Scan {
        let lines = data[start...]
        let offset = lines.lastIndex(of: 0x0A).map { $0 + 1 } ?? start
        var completedEvent: RateLimitEvent?
        for line in data[start..<offset].split(separator: 0x0A) {
            completedEvent = newerEvent(completedEvent, RateLimitEvent.parse(line))
        }
        return Scan(offset: offset, completedEvent: completedEvent,
                    trailingEvent: RateLimitEvent.parse(data[offset...]), mayHaveEarlierEvent: false)
    }
}

private struct RateLimitEvent {
    private static let marker = Data("rate_limits".utf8)

    let timestamp: Date
    let primary: LoggedRateLimit
    let secondary: LoggedRateLimit?
    let planType: String?

    static func parse(_ line: Data) -> RateLimitEvent? {
        guard line.range(of: marker) != nil,
              let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let timestamp = dateValue(json["timestamp"]),
              let payload = json["payload"] as? [String: Any],
              let rateLimits = payload["rate_limits"] as? [String: Any],
              rateLimits["limit_id"] as? String ?? "codex" == "codex",
              let primary = rateLimits["primary"] as? [String: Any],
              let primaryWindow = LoggedRateLimit(from: primary) else {
            return nil
        }
        return RateLimitEvent(
            timestamp: timestamp,
            primary: primaryWindow,
            secondary: (rateLimits["secondary"] as? [String: Any]).flatMap(LoggedRateLimit.init),
            planType: rateLimits["plan_type"] as? String
        )
    }
}

private func newerEvent(_ earlier: RateLimitEvent?, _ later: RateLimitEvent?) -> RateLimitEvent? {
    guard let earlier else { return later }
    guard let later, later.timestamp > earlier.timestamp else { return earlier }
    return later
}

private struct LoggedRateLimit {
    let usedPercent: Double
    let resetsAt: Date?
    let windowMinutes: Int?

    init?(from dictionary: [String: Any]) {
        guard let usedPercent = doubleValue(dictionary["used_percent"]), usedPercent.isFinite else {
            return nil
        }
        self.usedPercent = usedPercent
        resetsAt = doubleValue(dictionary["resets_at"]).map { Date(timeIntervalSince1970: $0) }
        windowMinutes = intValue(dictionary["window_minutes"])
    }

    func window(eventTimestamp: Date, now: Date) -> RateLimitWindow {
        // Codex may not log a fresh event when the window resets.
        if let resetsAt, eventTimestamp < resetsAt, now >= resetsAt {
            return RateLimitWindow(
                remainingPercent: 99,
                usedPercent: 1,
                windowMinutes: windowMinutes,
                resetsAt: resetsAt,
                resetInferred: true
            )
        }
        return RateLimitWindow(
            remainingPercent: Int(max(0, min(100, 100 - usedPercent)).rounded()),
            usedPercent: usedPercent,
            windowMinutes: windowMinutes,
            resetsAt: resetsAt
        )
    }
}

private func intValue(_ value: Any?) -> Int? {
    if let int = value as? Int { return int }
    if let number = value as? NSNumber { return number.intValue }
    if let string = value as? String { return Int(string) }
    return nil
}

private func doubleValue(_ value: Any?) -> Double? {
    if let double = value as? Double { return double }
    if let int = value as? Int { return Double(int) }
    if let number = value as? NSNumber { return number.doubleValue }
    if let string = value as? String { return Double(string) }
    return nil
}

nonisolated(unsafe) private let fractionalTimestampFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

nonisolated(unsafe) private let plainTimestampFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
}()

private func dateValue(_ value: Any?) -> Date? {
    if let number = value as? NSNumber {
        return Date(timeIntervalSince1970: number.doubleValue)
    }

    guard let string = value as? String else {
        return nil
    }

    return fractionalTimestampFormatter.date(from: string) ?? plainTimestampFormatter.date(from: string)
}
