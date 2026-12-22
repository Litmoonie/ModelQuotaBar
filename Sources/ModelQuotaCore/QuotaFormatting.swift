import Foundation

public enum QuotaFormatting {
    static func resetCountdown(until date: Date, now: Date) -> String? {
        let minutes = max(0, date.timeIntervalSince(now) / 60)
        guard minutes < Double(Int.max) else { return nil }
        let wholeMinutes = Int(minutes)

        switch wholeMinutes {
        case 0: return "resets in <1m"
        case ..<60: return "resets in \(wholeMinutes)m"
        case ..<1_440: return "resets in \(wholeMinutes / 60)h \(wholeMinutes % 60)m"
        default: return "resets in \(wholeMinutes / 1_440)d \((wholeMinutes % 1_440) / 60)h"
        }
    }

    public static func menuValue(
        remainingPercent: Int?,
        resetDate: Date?,
        resetInferred: Bool,
        isEstimated: Bool = false,
        now: Date
    ) -> String {
        guard let remainingPercent else { return "--" }
        let percent = "\(isEstimated ? "~" : "")\(remainingPercent)%"
        if resetInferred { return "\(percent) (reset)" }
        guard let resetDate, resetDate > now,
              let countdown = resetCountdown(until: resetDate, now: now) else { return percent }
        return "\(percent) · \(countdown)"
    }
}
