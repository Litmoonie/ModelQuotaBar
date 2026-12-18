import CryptoKit
import Darwin
import Foundation

public struct ClaudeQuota: Codable, Sendable {
    public static var snapshotURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ModelQuotaBar/claude-quota.json")
    }

    public struct Window: Codable, Equatable, Sendable {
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

    /// Last activity seen from one Claude Code session, keyed by a hash of its session id.
    /// `activity` is a hash of the session's cumulative API time and cost, which change
    /// only when the session receives a new API response.
    struct SessionMark: Codable, Equatable, Sendable {
        let activity: String
        let seenAt: TimeInterval
    }

    /// One status-line input, reduced to what the merge needs.
    struct Emission {
        var fiveHour: Window?
        var sevenDay: Window?
        /// Hash of `session_id`; nil for inputs without one.
        var session: String?
        /// Hash of `cost.total_api_duration_ms` and `cost.total_cost_usd`; nil without both.
        var activity: String?
    }

    /// How far the status-line data of one input can be trusted.
    enum Freshness: Equatable {
        /// A known session reports new API activity: its data follows a new response and is
        /// authoritative, even when usage is lower (a plan upgrade lowers the percentage).
        case fresh
        /// No new activity, or a session seen for the first time: the data may be what an
        /// idle session re-emits. It may only fill a window that is missing or expired.
        case stale
        /// Input without a session id: per-window rules from before session tracking.
        case legacy
    }

    fileprivate struct StatusLineInput: Decodable {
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

        struct Cost: Decodable {
            let apiDurationMs: Double?
            let costUSD: Double?

            enum CodingKeys: String, CodingKey {
                case apiDurationMs = "total_api_duration_ms"
                case costUSD = "total_cost_usd"
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                apiDurationMs = try? values.decode(Double.self, forKey: .apiDurationMs)
                costUSD = try? values.decode(Double.self, forKey: .costUSD)
            }
        }

        let rateLimits: RateLimits?
        let sessionID: String?
        let cost: Cost?

        enum CodingKeys: String, CodingKey {
            case rateLimits = "rate_limits"
            case sessionID = "session_id"
            case cost
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            rateLimits = try values.decodeIfPresent(RateLimits.self, forKey: .rateLimits)
            sessionID = try? values.decode(String.self, forKey: .sessionID)
            cost = try? values.decode(Cost.self, forKey: .cost)
        }
    }

    public let fiveHour: Window?
    public let sevenDay: Window?
    let capturedAt: TimeInterval
    /// Session activity marks used to tell fresh status-line data from idle repeats.
    var sessions: [String: SessionMark]? = nil
    public var capturedDate: Date { Date(timeIntervalSince1970: capturedAt) }

    static let sameWindowTolerance: TimeInterval = 60
    /// Longer than the weekly window: older sessions can no longer carry a current window.
    static let sessionRetention: TimeInterval = 8 * 86_400
    static let maximumSessions = 200

    public static func capture(_ input: Data, to url: URL = snapshotURL, now: Date = Date()) throws {
        let emission = Emission(try JSONDecoder().decode(StatusLineInput.self, from: input))
        let hasWindow = merge(existing: nil, incoming: emission, now: now) != nil
        // An input without rate limits (e.g. at session start, before the first response)
        // still records the session, so that its first response already counts as fresh.
        let recordsActivity = emission.session != nil && emission.activity != nil
            && FileManager.default.fileExists(atPath: url.path)
        guard hasWindow || recordsActivity else {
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
                guard let snapshot = merge(existing: read(from: url), incoming: emission, now: now) else {
                    return
                }
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
                return
            }
            guard errno == EWOULDBLOCK || errno == EINTR else { return }
            if attempt < 19 { Thread.sleep(forTimeInterval: 0.05) }
        }
    }

    static func hashPrefix(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func sessionKey(_ sessionID: String) -> String {
        hashPrefix("session:" + sessionID)
    }

    /// Doubles print in their shortest round-trip form, so equal values hash equally.
    static func activityKey(apiDurationMs: Double?, costUSD: Double?) -> String? {
        let api = apiDurationMs.flatMap { $0.isFinite ? $0 : nil }
        let cost = costUSD.flatMap { $0.isFinite ? $0 : nil }
        guard api != nil || cost != nil else { return nil }
        return hashPrefix("activity:\(api.map { "\($0)" } ?? "-")|\(cost.map { "\($0)" } ?? "-")")
    }

    static func freshness(of emission: Emission, sessions: [String: SessionMark]) -> Freshness {
        guard let session = emission.session else { return .legacy }
        guard let activity = emission.activity, let mark = sessions[session] else {
            // First input seen from this session: it may be an idle session re-emitting
            // old values. Record it; its next API response makes it fresh.
            return .stale
        }
        return mark.activity == activity ? .stale : .fresh
    }

    static func merge(existing: ClaudeQuota?, incoming: Emission, now: Date) -> ClaudeQuota? {
        let timestamp = now.timeIntervalSince1970
        var sessions = (existing?.sessions ?? [:]).filter { timestamp - $0.value.seenAt <= sessionRetention }
        let freshness = freshness(of: incoming, sessions: sessions)

        func current(_ window: Window?) -> Window? {
            guard let window = window?.normalized, window.resetsAt > timestamp else { return nil }
            return window
        }

        // The window to store for one slot, or nil to keep the stored one.
        func resolve(_ incoming: Window?, over stored: Window?) -> Window? {
            guard let incoming = current(incoming) else { return nil }
            guard let stored = current(stored) else { return incoming }
            switch freshness {
            case .fresh:
                return incoming
            case .stale:
                return nil
            case .legacy:
                if abs(incoming.resetsAt - stored.resetsAt) <= sameWindowTolerance {
                    return Window(usedPercentage: max(stored.usedPercentage, incoming.usedPercentage),
                                  resetsAt: incoming.resetsAt)
                }
                return incoming.resetsAt > stored.resetsAt ? incoming : nil
            }
        }

        let fiveHourUpdate = resolve(incoming.fiveHour, over: existing?.fiveHour)
        let sevenDayUpdate = resolve(incoming.sevenDay, over: existing?.sevenDay)
        let fiveHour = fiveHourUpdate ?? existing?.fiveHour
        let sevenDay = sevenDayUpdate ?? existing?.sevenDay
        guard fiveHour != nil || sevenDay != nil else { return nil }

        let changed = fiveHour != existing?.fiveHour || sevenDay != existing?.sevenDay
        // Fresh data confirms the snapshot even when the values are unchanged.
        let confirmed = freshness == .fresh && (fiveHourUpdate != nil || sevenDayUpdate != nil)
        var recorded = false
        if let session = incoming.session, let activity = incoming.activity,
           sessions[session]?.activity != activity {
            sessions[session] = SessionMark(activity: activity, seenAt: timestamp)
            recorded = true
        }
        // Nothing accepted, changed or learned: keep the file and its capturedAt untouched.
        guard changed || confirmed || recorded else { return nil }

        if sessions.count > maximumSessions {
            let newest = sessions.sorted { $0.value.seenAt > $1.value.seenAt }.prefix(maximumSessions)
            sessions = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        // capturedAt is when Claude Code last confirmed the data. Stale data that only fills
        // a missing window does not move it, and it never moves backwards.
        let capturedAt: TimeInterval
        if let previous = existing?.capturedAt {
            let advances = confirmed || (changed && freshness == .legacy)
            capturedAt = advances ? max(previous, timestamp) : previous
        } else {
            capturedAt = timestamp
        }
        return ClaudeQuota(fiveHour: fiveHour, sevenDay: sevenDay, capturedAt: capturedAt,
                           sessions: sessions.isEmpty ? nil : sessions)
    }

    public static func read(from url: URL = snapshotURL) -> ClaudeQuota? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(ClaudeQuota.self, from: data) else { return nil }
        let fiveHour = snapshot.fiveHour?.normalized
        let sevenDay = snapshot.sevenDay?.normalized
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return ClaudeQuota(fiveHour: fiveHour, sevenDay: sevenDay, capturedAt: snapshot.capturedAt,
                           sessions: snapshot.sessions)
    }
}

extension ClaudeQuota {
    enum CodingKeys: String, CodingKey {
        case fiveHour, sevenDay, capturedAt, sessions
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try values.decodeIfPresent(Window.self, forKey: .fiveHour)
        sevenDay = try values.decodeIfPresent(Window.self, forKey: .sevenDay)
        capturedAt = try values.decode(TimeInterval.self, forKey: .capturedAt)
        // Session marks only help the merge: a damaged table must not hide the quota.
        sessions = try? values.decodeIfPresent([String: SessionMark].self, forKey: .sessions)
    }
}

extension ClaudeQuota.Emission {
    fileprivate init(_ input: ClaudeQuota.StatusLineInput) {
        fiveHour = input.rateLimits?.fiveHour
        sevenDay = input.rateLimits?.sevenDay
        session = input.sessionID.flatMap { $0.isEmpty ? nil : ClaudeQuota.sessionKey($0) }
        activity = ClaudeQuota.activityKey(apiDurationMs: input.cost?.apiDurationMs,
                                           costUSD: input.cost?.costUSD)
    }
}
