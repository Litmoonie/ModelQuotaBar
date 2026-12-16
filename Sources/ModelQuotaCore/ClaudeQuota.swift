import Darwin
import Foundation

public struct ClaudeQuota: Codable, Sendable {
    public static var snapshotURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ModelQuotaBar/claude-quota.json")
    }

    public struct Window: Codable, Sendable {
        let usedPercentage: Double
        let resetsAt: TimeInterval
        public var resetDate: Date { Date(timeIntervalSince1970: resetsAt) }

        enum CodingKeys: String, CodingKey {
            case usedPercentage = "used_percentage"
            case resetsAt = "resets_at"
        }

        var normalized: Window? {
            guard usedPercentage.isFinite, resetsAt.isFinite, resetsAt > 0 else {
                return nil
            }
            return Window(usedPercentage: min(100, max(0, usedPercentage)), resetsAt: resetsAt)
        }

        public struct Display: Equatable, Sendable {
            public let remainingPercent: Int
            public let resetInferred: Bool
        }

        public func display(now: Date = Date()) -> Display {
            if resetsAt <= now.timeIntervalSince1970 {
                return Display(remainingPercent: 100, resetInferred: true)
            }
            let clamped = min(100, max(0, usedPercentage))
            return Display(remainingPercent: Int((100 - clamped).rounded()), resetInferred: false)
        }
    }

    private struct StatusLineInput: Decodable {
        struct RateLimits: Decodable {
            let fiveHour: Window?
            let sevenDay: Window?

            enum CodingKeys: String, CodingKey {
                case fiveHour = "five_hour"
                case sevenDay = "seven_day"
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                fiveHour = try? values.decode(Window.self, forKey: .fiveHour)
                sevenDay = try? values.decode(Window.self, forKey: .sevenDay)
            }
        }

        let rateLimits: RateLimits?

        enum CodingKeys: String, CodingKey {
            case rateLimits = "rate_limits"
        }
    }

    public let fiveHour: Window?
    public let sevenDay: Window?
    let capturedAt: TimeInterval
    public var capturedDate: Date { Date(timeIntervalSince1970: capturedAt) }

    public static func capture(_ input: Data, to url: URL = snapshotURL, now: Date = Date()) throws {
        let limits = try JSONDecoder().decode(StatusLineInput.self, from: input).rateLimits
        let incoming = ClaudeQuota(fiveHour: limits?.fiveHour, sevenDay: limits?.sevenDay,
                                   capturedAt: now.timeIntervalSince1970)
        guard merge(existing: nil, incoming: incoming, now: now) != nil else {
            return
        }

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = directory.appendingPathComponent("claude-quota.lock")
        let fd = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }

        for attempt in 0..<20 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                defer { flock(fd, LOCK_UN) }
                guard let snapshot = merge(existing: read(from: url), incoming: incoming, now: now) else {
                    return
                }
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
                return
            }
            guard errno == EWOULDBLOCK || errno == EINTR else { return }
            if attempt < 19 { Thread.sleep(forTimeInterval: 0.05) }
        }
    }

    static func merge(existing: ClaudeQuota?, incoming: ClaudeQuota, now: Date) -> ClaudeQuota? {
        let timestamp = now.timeIntervalSince1970

        func acceptedWindow(_ incoming: Window?, replacing existing: Window?) -> Window? {
            guard let incoming = incoming?.normalized, incoming.resetsAt > timestamp else { return nil }
            guard let existing = existing?.normalized, existing.resetsAt > timestamp else { return incoming }
            if abs(incoming.resetsAt - existing.resetsAt) <= 60 {
                // A repeat of the stored window (idle sessions re-emit it) changes nothing:
                // returning nil keeps capturedAt as the time of the last real change.
                if incoming.resetsAt == existing.resetsAt, incoming.usedPercentage <= existing.usedPercentage {
                    return nil
                }
                return Window(usedPercentage: max(existing.usedPercentage, incoming.usedPercentage),
                              resetsAt: incoming.resetsAt)
            }
            return incoming.resetsAt > existing.resetsAt ? incoming : nil
        }

        let fiveHour = acceptedWindow(incoming.fiveHour, replacing: existing?.fiveHour)
        let sevenDay = acceptedWindow(incoming.sevenDay, replacing: existing?.sevenDay)
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return ClaudeQuota(fiveHour: fiveHour ?? existing?.fiveHour,
                           sevenDay: sevenDay ?? existing?.sevenDay, capturedAt: timestamp)
    }

    public static func read(from url: URL = snapshotURL) -> ClaudeQuota? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(ClaudeQuota.self, from: data) else { return nil }
        let fiveHour = snapshot.fiveHour?.normalized
        let sevenDay = snapshot.sevenDay?.normalized
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return ClaudeQuota(fiveHour: fiveHour, sevenDay: sevenDay, capturedAt: snapshot.capturedAt)
    }
}
