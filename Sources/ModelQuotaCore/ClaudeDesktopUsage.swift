import Foundation

/// One plan-usage sample written by the Claude desktop app.
///
/// The desktop app fetches plan usage at launch, when its menu bar icon is
/// right-clicked, and every 15 minutes for 24 hours after such a right-click.
/// It stores samples in `plan-usage-history.json` (format version 2):
/// `{"version":2,"samples":[{"t":<ms>,"org":"...","u":{"fh":<used %>,"sd":<used %>}}]}`.
/// Samples carry no reset times. This file is read only; nothing is copied or stored.
public struct ClaudeDesktopUsage: Equatable, Sendable {
    public static var historyURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
    }

    static let supportedVersion = 2
    static let maximumFileSize = 1 << 20

    public let fiveHourUsed: Double?
    public let sevenDayUsed: Double?
    public let sampledAt: TimeInterval
    public var sampledDate: Date { Date(timeIntervalSince1970: sampledAt) }

    private struct History: Decodable {
        let version: Int
        let samples: [LenientSample]
    }

    /// Decodes any JSON element; malformed samples become nil instead of failing the file.
    private struct LenientSample: Decodable {
        let sample: Sample?

        init(from decoder: Decoder) throws {
            sample = try? Sample(from: decoder)
        }
    }

    private struct Sample: Decodable {
        struct Usage: Decodable {
            let fh: Double?
            let sd: Double?

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                fh = try? values.decode(Double.self, forKey: .fh)
                sd = try? values.decode(Double.self, forKey: .sd)
            }

            enum CodingKeys: String, CodingKey { case fh, sd }
        }

        let t: Double
        let org: String?
        let u: Usage
    }

    /// All valid samples of the organization used last, oldest first.
    public static func readSamples(from url: URL = historyURL) -> [ClaudeDesktopUsage] {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? Int, size <= maximumFileSize,
              let data = try? Data(contentsOf: url) else { return [] }
        return parse(data)
    }

    static func parse(_ data: Data) -> [ClaudeDesktopUsage] {
        guard let history = try? JSONDecoder().decode(History.self, from: data),
              history.version == supportedVersion else { return [] }

        func percent(_ value: Double?) -> Double? {
            guard let value, value.isFinite else { return nil }
            return min(100, max(0, value))
        }

        let samples = history.samples.compactMap(\.sample).compactMap { sample -> (org: String?, usage: ClaudeDesktopUsage)? in
            guard sample.t.isFinite, sample.t > 0 else { return nil }
            let usage = ClaudeDesktopUsage(fiveHourUsed: percent(sample.u.fh),
                                           sevenDayUsed: percent(sample.u.sd),
                                           sampledAt: sample.t / 1000)
            return usage.fiveHourUsed != nil || usage.sevenDayUsed != nil ? (sample.org, usage) : nil
        }.sorted { $0.usage.sampledAt < $1.usage.sampledAt }
        // Another organization has its own usage and limits.
        let org = samples.last?.org
        return samples.filter { $0.org == org }.map(\.usage)
    }
}

/// Claude quota for display: the newest official value from the status-line snapshot or the
/// Claude desktop app's samples, plus an estimate of the local Claude Code use since then.
public struct ClaudeUsageSummary: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case statusLine
        case desktop
    }

    public struct WindowDisplay: Equatable, Sendable {
        public let remainingPercent: Int
        /// Nil when the reset time is unknown (desktop sample outside a known window).
        public let resetDate: Date?
        public let resetInferred: Bool
        /// Local use since the last official value changed the number shown.
        public var isEstimated = false
    }

    public let fiveHour: WindowDisplay?
    public let sevenDay: WindowDisplay?
    /// Time and source of the last official value.
    public let updatedAt: Date
    public let updatedSource: Source
    /// The Claude desktop app has recorded usage samples, so it can refresh the data.
    public let desktopAvailable: Bool

    static let fiveHourLength: TimeInterval = 5 * 3_600
    static let sevenDayLength: TimeInterval = 7 * 86_400
    /// The desktop app polls every 15 minutes while active; older data means its polling is paused.
    static let desktopRefreshHintAge: TimeInterval = 30 * 60

    /// True when the shown data is old and a right-click on the Claude desktop app's
    /// menu bar icon would fetch new usage and resume its polling for 24 hours.
    public func suggestsDesktopRefresh(now: Date = Date()) -> Bool {
        desktopAvailable && now.timeIntervalSince(updatedAt) > Self.desktopRefreshHintAge
    }

    /// `desktop` and `responses` must be sorted by time.
    public init?(statusLine: ClaudeQuota?, desktop: [ClaudeDesktopUsage], responses: [ClaudeLocalResponse] = [],
                 now: Date = Date()) {
        // Samples dated after now were written while the clock was wrong.
        let desktop = desktop.filter { $0.sampledDate <= now }
        guard statusLine != nil || !desktop.isEmpty else { return nil }
        desktopAvailable = !desktop.isEmpty
        let capturedAt = statusLine?.capturedAt
        // A desktop sample is used only when it is newer than the status-line snapshot.
        let newerDesktop = desktop.last.flatMap { sample -> ClaudeDesktopUsage? in
            guard let capturedAt else { return sample }
            return sample.sampledAt > capturedAt ? sample : nil
        }

        let five = Self.window(statusLine?.fiveHour, desktopUsed: newerDesktop?.fiveHourUsed,
                               sampledAt: newerDesktop?.sampledAt, length: Self.fiveHourLength, now: now)
        let seven = Self.window(statusLine?.sevenDay, desktopUsed: newerDesktop?.sevenDayUsed,
                                sampledAt: newerDesktop?.sampledAt, length: Self.sevenDayLength, now: now)
        guard five.display != nil || seven.display != nil else { return nil }

        let estimator = ClaudeUsageEstimator(
            responses: responses,
            fiveHour: Self.officialValues(statusLine?.fiveHour, length: Self.fiveHourLength, capturedAt: capturedAt,
                                          desktop, \.fiveHourUsed),
            weekly: Self.officialValues(statusLine?.sevenDay, length: Self.sevenDayLength, capturedAt: capturedAt,
                                        desktop, \.sevenDayUsed),
            knownFiveHour: statusLine?.fiveHour, knownWeek: statusLine?.sevenDay
        )
        fiveHour = Self.adding(estimator.fiveHour(now: now.timeIntervalSince1970), to: five.display)
        sevenDay = Self.adding(estimator.weekly(now: now.timeIntervalSince1970), to: seven.display)
        if let newerDesktop, five.fromDesktop || seven.fromDesktop {
            updatedAt = newerDesktop.sampledDate
            updatedSource = .desktop
        } else if let statusLine {
            updatedAt = statusLine.capturedDate
            updatedSource = .statusLine
        } else {
            return nil
        }
    }

    /// Every official value of one window kind, oldest first.
    private static func officialValues(
        _ stored: ClaudeQuota.Window?,
        length: TimeInterval,
        capturedAt: TimeInterval?,
        _ samples: [ClaudeDesktopUsage],
        _ used: KeyPath<ClaudeDesktopUsage, Double?>
    ) -> [ClaudeUsageEstimator.Value] {
        var values = samples.compactMap { sample in
            sample[keyPath: used].map { ClaudeUsageEstimator.Value(time: sample.sampledAt, used: $0) }
        }
        // The capture time belongs to the value only inside its window. Otherwise the window had ended
        // before and just stayed in the snapshot, or an idle session filled it in later.
        if let stored, let capturedAt, capturedAt >= stored.resetsAt - length, capturedAt < stored.resetsAt {
            values.append(.init(time: capturedAt, used: stored.usedPercentage))
            values.sort { $0.time < $1.time }
        }
        return values
    }

    /// The estimate replaces the official display when it changes the number shown.
    private static func adding(_ estimate: ClaudeUsageEstimator.Estimate?, to official: WindowDisplay?) -> WindowDisplay? {
        guard let estimate, estimate.includesLocalUse else { return official }
        let remaining = Int((100 - estimate.used).rounded())
        let resetDate = estimate.resetsAt.map { Date(timeIntervalSince1970: $0) }
        if let official {
            // Usage only grows within a window, so its official value limits what can remain.
            let isSameWindow = resetDate != nil && resetDate == official.resetDate
            guard remaining != official.remainingPercent,
                  !isSameWindow || remaining < official.remainingPercent else { return official }
        }
        return WindowDisplay(remainingPercent: remaining, resetDate: resetDate, resetInferred: false, isEstimated: true)
    }

    static func window(
        _ stored: ClaudeQuota.Window?,
        desktopUsed: Double?,
        sampledAt: TimeInterval?,
        length: TimeInterval,
        now: Date
    ) -> (display: WindowDisplay?, fromDesktop: Bool) {
        func display(_ window: ClaudeQuota.Window) -> WindowDisplay {
            let shown = window.display(now: now)
            return WindowDisplay(remainingPercent: shown.remainingPercent, resetDate: window.resetDate,
                                 resetInferred: shown.resetInferred)
        }

        let storedDisplay = stored.map(display)
        guard let used = desktopUsed, let sampledAt else { return (storedDisplay, false) }

        if let stored {
            if sampledAt < stored.resetsAt - length {
                // Sample predates the stored window: it belongs to an earlier window.
                return (storedDisplay, false)
            }
            if sampledAt < stored.resetsAt {
                // Same window: keep its reset time and take the newer sample's usage as is.
                // It can be lower than the stored value: a plan upgrade lowers the percentage.
                let merged = ClaudeQuota.Window(usedPercentage: used, resetsAt: stored.resetsAt)
                return (display(merged), true)
            }
        }

        // Sample from a window whose reset time is unknown.
        if now.timeIntervalSince1970 - sampledAt >= length {
            return (WindowDisplay(remainingPercent: 100, resetDate: nil, resetInferred: true), true)
        }
        return (WindowDisplay(remainingPercent: Int((100 - used).rounded()), resetDate: nil,
                              resetInferred: false), true)
    }
}
