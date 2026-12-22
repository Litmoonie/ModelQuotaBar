import AppKit
import ModelQuotaCore
import Foundation

@main
@MainActor
final class ModelQuotaBarApp: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let codexFiveHourItem = disabledItem("")
    private let claudeFiveHourItem = disabledItem("")
    private let codexWeeklyItem = disabledItem("")
    private let claudeWeeklyItem = disabledItem("")
    private let claudeUpdatedItem = disabledItem("")
    private let claudeRefreshHintItem = disabledItem("Right-click the Claude menu bar icon to refresh")
    private let deepSeekBalanceItem = disabledItem("")
    private let logErrorItem = disabledItem("")
    private let logErrorSeparator = NSMenuItem.separator()
    private let rateLimitReader = RateLimitReader()
    private let claudeLocalUsageReader = ClaudeLocalUsageReader()
    private let deepSeekCoordinator = DeepSeekStatusCoordinator()
    private let codexRefreshInterval: TimeInterval = 10
    private let deepSeekAutoRefreshInterval: TimeInterval = 300
    private var timer: Timer?
    private var latestSnapshot: RateLimitSnapshot?
    private var claudeQuota: ClaudeQuota?
    private var claudeDesktopSamples: [ClaudeDesktopUsage] = []
    private var claudeLocalResponses: [ClaudeLocalResponse] = []
    private var latestError: Error?
    private var deepSeekState = DeepSeekDisplayState.loading
    private var lastDeepSeekRefresh: Date?
    private var refreshTask: Task<Void, Never>?
    private var claudeLocalUsageTask: Task<Void, Never>?
    private var deepSeekRefreshTask: Task<Void, Never>?

    static func main() {
        if CommandLine.arguments.contains("--capture-claude-quota") {
            do {
                try ClaudeQuota.capture(FileHandle.standardInput.readDataToEndOfFile())
                exit(0)
            } catch {
                exit(1)
            }
        }

        if CommandLine.arguments.contains("--self-test") {
            runSelfTestAndExit()
        }

        if CommandLine.arguments.contains("--print-snapshot") {
            printSnapshotAndExit()
        }

        let application = NSApplication.shared
        let delegate = ModelQuotaBarApp()
        application.delegate = delegate
        application.setActivationPolicy(.accessory)
        application.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.title = "Codex ..."
        installMenu()
        performRefresh(forceDeepSeek: true)
        timer = Timer.scheduledTimer(
            timeInterval: codexRefreshInterval,
            target: self,
            selector: #selector(timerFired),
            userInfo: nil,
            repeats: true
        )
    }

    @objc private func timerFired() {
        performRefresh(forceDeepSeek: false)
    }

    @objc private func refresh() {
        performRefresh(forceDeepSeek: true)
    }

    private func performRefresh(forceDeepSeek: Bool) {
        refreshDeepSeekIfNeeded(force: forceDeepSeek)

        refreshTask?.cancel()
        refreshTask = Task {
            async let localQuotas = Task.detached(priority: .utility) { [rateLimitReader] in
                (Result { try rateLimitReader.latestSnapshot() }, ClaudeQuota.read(), ClaudeDesktopUsage.readSamples())
            }.value
            let (result, nextClaudeQuota, nextDesktopSamples) = await localQuotas

            guard !Task.isCancelled else {
                return
            }

            switch result {
            case .success(let snapshot):
                latestError = nil
                latestSnapshot = snapshot
            case .failure(let error):
                latestError = error
                latestSnapshot = nil
            }

            claudeQuota = nextClaudeQuota
            claudeDesktopSamples = nextDesktopSamples
            statusItem.button?.title = statusTitle()
            updateMenu()
            refreshClaudeLocalUsage()
        }
    }

    /// Runs apart from the other sources: the first scan of the session files takes seconds.
    private func refreshClaudeLocalUsage() {
        // Without official Claude data there is nothing to estimate from, so no files are read.
        guard claudeLocalUsageTask == nil, claudeQuota != nil || !claudeDesktopSamples.isEmpty else { return }
        claudeLocalUsageTask = Task {
            claudeLocalResponses = await Task.detached(priority: .utility) { [claudeLocalUsageReader] in
                claudeLocalUsageReader.responses()
            }.value
            claudeLocalUsageTask = nil
            statusItem.button?.title = statusTitle()
            updateMenu()
        }
    }

    private func refreshDeepSeekIfNeeded(force: Bool) {
        if force {
            deepSeekRefreshTask?.cancel()
            deepSeekState = .loading
            updateMenu()
        } else {
            guard deepSeekRefreshTask == nil else { return }
            if let lastDeepSeekRefresh,
               Date().timeIntervalSince(lastDeepSeekRefresh) < deepSeekAutoRefreshInterval {
                return
            }
        }

        deepSeekRefreshTask = Task {
            let nextState = await deepSeekCoordinator.refresh()
            guard !Task.isCancelled else { return }
            deepSeekState = nextState
            lastDeepSeekRefresh = Date()
            deepSeekRefreshTask = nil
            updateMenu()
        }
    }

    private func statusTitle() -> String {
        let codex = latestSnapshot.map { String($0.primary.remainingPercent) }
        guard let claude = claudeSummary(now: Date()) else {
            return codex.map { "Codex \($0)%" } ?? "Codex --"
        }
        let claudeFiveHour = claude.fiveHour.map { "\($0.isEstimated ? "~" : "")\($0.remainingPercent)" } ?? "--"
        return "CX \(codex ?? "--") · CC \(claudeFiveHour)"
    }

    private func claudeSummary(now: Date) -> ClaudeUsageSummary? {
        ClaudeUsageSummary(statusLine: claudeQuota, desktop: claudeDesktopSamples, responses: claudeLocalResponses,
                           now: now)
    }

    private func installMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in [codexFiveHourItem, claudeFiveHourItem, codexWeeklyItem,
                     claudeWeeklyItem, claudeUpdatedItem, claudeRefreshHintItem, deepSeekBalanceItem,
                     .separator(), logErrorItem, logErrorSeparator] {
            menu.addItem(item)
        }
        menu.addItem(actionItem("Refresh", #selector(refresh)))
        menu.addItem(actionItem("Quit", #selector(quit)))
        deepSeekBalanceItem.target = self
        updateMenu()
        statusItem.menu = menu
    }

    private func updateMenu() {
        let now = Date()
        let claudeSummary = claudeSummary(now: now)
        let hasClaudeQuota = claudeSummary != nil
        claudeFiveHourItem.isHidden = !hasClaudeQuota
        claudeWeeklyItem.isHidden = !hasClaudeQuota
        claudeUpdatedItem.isHidden = !hasClaudeQuota
        claudeRefreshHintItem.isHidden = !(claudeSummary?.suggestsDesktopRefresh(now: now) ?? false)

        if let claudeSummary {
            let claude = menuQuota(claudeSummary.fiveHour, now: now)
            let weekly = menuQuota(claudeSummary.sevenDay, now: now)
            let age = claudeUpdateAge(since: claudeSummary.updatedAt, now: now)
            let source = claudeSummary.updatedSource == .desktop ? " (desktop)" : ""
            let estimated = [claudeSummary.fiveHour, claudeSummary.sevenDay].contains { $0?.isEstimated == true }
            claudeFiveHourItem.title = "Claude 5-hour remaining \(claude)"
            claudeWeeklyItem.title = "Claude weekly \(weekly)"
            claudeUpdatedItem.title = "Claude updated \(age)\(source)\(estimated ? " · ~ estimated since" : "")"
        }
        codexFiveHourItem.title = "Codex 5-hour remaining \(menuQuota(latestSnapshot?.primary, now: now))"
        codexWeeklyItem.title = "Codex weekly \(menuQuota(latestSnapshot?.secondary, now: now))"
        let balance = deepSeekState.balance
        deepSeekBalanceItem.title = "DS balance \(balance.display)"
        deepSeekBalanceItem.action = balance.action == .setAPIKey ? #selector(setDeepSeekAPIKey) : nil
        deepSeekBalanceItem.isEnabled = deepSeekBalanceItem.action != nil
        logErrorItem.title = latestError?.localizedDescription ?? ""
        logErrorItem.isHidden = latestError == nil
        logErrorSeparator.isHidden = latestError == nil
    }

    @objc func setDeepSeekAPIKey() {
        let alert = NSAlert()
        alert.messageText = "Set DeepSeek API Key"
        alert.informativeText = "Used to read your DeepSeek account balance. The key is stored in macOS Keychain."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "sk-..."
        alert.accessoryView = field

        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }

        let apiKey = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            return
        }

        do {
            try DeepSeekAPIKeyStore.saveAPIKey(apiKey)
            lastDeepSeekRefresh = nil
            performRefresh(forceDeepSeek: true)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func quit() {
        refreshTask?.cancel()
        deepSeekRefreshTask?.cancel()
        timer?.invalidate()
        NSApplication.shared.terminate(nil)
    }
}

private func printSnapshotAndExit() -> Never {
    do {
        let snapshot = try RateLimitReader().latestSnapshot()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

private func runSelfTestAndExit() -> Never {
    do {
        try runSelfTest()
        print("Self-test passed.")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Self-test failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

private func runSelfTest() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

    let file = root.appendingPathComponent("session.jsonl")
    let codexInput = #"{"timestamp":"2026-06-16T00:01:00.000Z","payload":{"rate_limits":{"primary":{"used_percent":78,"window_minutes":300,"resets_at":1781616753}}}}"#
    try codexInput.write(to: file, atomically: true, encoding: .utf8)

    // One second after primary.resets_at, so the self-test covers inferred reset behavior.
    let now = Date(timeIntervalSince1970: 1_781_616_754)
    let snapshot = try RateLimitReader(sessionsDirectory: root).latestSnapshot(now: now)
    try check(snapshot.primary.remainingPercent == 99, "expected inferred 99%, got \(snapshot.primary.remainingPercent)%")
    try check(snapshot.primary.resetInferred, "expected primary reset to be inferred")

    let claudeURL = root.appendingPathComponent("claude-quota.json")
    try ClaudeQuota.capture(Data("{}".utf8), to: claudeURL, now: now)
    try check(!FileManager.default.fileExists(atPath: claudeURL.path), "expected no empty Claude snapshot")
    let claudeInput = #"{"cwd":"private-path","rate_limits":{"five_hour":{"used_percentage":42.25,"resets_at":1781616755},"seven_day":{"used_percentage":18,"resets_at":1781616754}}}"#
    try ClaudeQuota.capture(Data(claudeInput.utf8), to: claudeURL, now: now)
    try ClaudeQuota.capture(Data("{}".utf8), to: claudeURL, now: now)
    let claude = ClaudeQuota.read(from: claudeURL)
    try check(claude?.fiveHour?.display(now: now).remainingPercent == 58, "expected 58% Claude 5-hour")
    try check(claude?.sevenDay == nil, "expected expired Claude week to be ignored")
    let reset = claude?.fiveHour?.display(now: now.addingTimeInterval(1))
    try check(reset?.remainingPercent == 100 && reset?.resetInferred == true,
              "expected expired Claude window to display an inferred reset")
    let expiredClaudeInput = #"{"rate_limits":{"five_hour":{"used_percentage":99,"resets_at":1781616754}}}"#
    try ClaudeQuota.capture(Data(expiredClaudeInput.utf8), to: claudeURL, now: now)
    try check(ClaudeQuota.read(from: claudeURL)?.fiveHour?.display(now: now).remainingPercent == 58,
              "expected expired Claude input to preserve the current window")
    let storedClaude = try String(contentsOf: claudeURL, encoding: .utf8)
    try check(!storedClaude.contains("private-path"), "expected quota-only Claude snapshot")
    let weeklyOnly = #"{"rate_limits":{"seven_day":{"used_percentage":18,"resets_at":1781793973}}}"#
    try ClaudeQuota.capture(Data(weeklyOnly.utf8), to: claudeURL, now: now)
    let claudeWeekly = ClaudeQuota.read(from: claudeURL)
    try check(claudeWeekly?.fiveHour?.display(now: now).remainingPercent == 58,
              "expected weekly-only input to preserve the current 5-hour window")
    try check(claudeWeekly?.sevenDay?.display(now: now).remainingPercent == 82, "expected 82% Claude weekly")
    let malformedWindow = #"{"rate_limits":{"five_hour":{"used_percentage":22},"seven_day":{"used_percentage":22,"resets_at":1781793973}}}"#
    try ClaudeQuota.capture(Data(malformedWindow.utf8), to: claudeURL, now: now)
    let partialClaude = ClaudeQuota.read(from: claudeURL)
    try check(partialClaude?.fiveHour?.display(now: now).remainingPercent == 58,
              "expected malformed Claude 5-hour input to preserve the current window")
    try check(partialClaude?.sevenDay?.display(now: now).remainingPercent == 78,
              "expected valid Claude weekly despite malformed 5-hour window")

    let desktopHistory = #"{"version":2,"samples":[{"t":1781600000000,"org":"o","u":{"fh":10,"sd":20}},{"t":1781616700000,"org":"o","u":{"fh":70,"sd":30}}]}"#
    let desktopURL = root.appendingPathComponent("plan-usage-history.json")
    try desktopHistory.write(to: desktopURL, atomically: true, encoding: .utf8)
    let desktop = ClaudeDesktopUsage.readSamples(from: desktopURL)
    try check(desktop.last?.fiveHourUsed == 70 && desktop.last?.sevenDayUsed == 30, "expected latest Claude desktop sample")
    let desktopOnly = ClaudeUsageSummary(statusLine: nil, desktop: desktop, now: now)
    try check(desktopOnly?.fiveHour?.remainingPercent == 30 && desktopOnly?.fiveHour?.resetDate == nil,
              "expected desktop-only Claude 5-hour without reset time")
    try check(desktopOnly?.updatedSource == .desktop, "expected desktop as Claude update source")

    let deepSeekBalanceJSON = #"""
    {
      "is_available": true,
      "balance_infos": [
        {
          "currency": "USD",
          "total_balance": "4.20",
          "granted_balance": "0.00",
          "topped_up_balance": "4.20"
        },
        {
          "currency": "CNY",
          "total_balance": "32.15",
          "granted_balance": "0.00",
          "topped_up_balance": "32.15"
        }
      ]
    }
    """#
    let deepSeekBalance = try DeepSeekBalanceClient.parseCNYBalance(from: Data(deepSeekBalanceJSON.utf8))
    let expectedBalance = Decimal(string: "32.15", locale: Locale(identifier: "en_US_POSIX"))
    try check(deepSeekBalance == expectedBalance, "expected DeepSeek CNY balance 32.15, got \(deepSeekBalance)")
}

private struct SelfTestFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func menuQuota(_ window: RateLimitWindow?, now: Date) -> String {
    QuotaFormatting.menuValue(
        remainingPercent: window?.remainingPercent, resetDate: window?.resetsAt,
        resetInferred: window?.resetInferred ?? false, now: now
    )
}

private func menuQuota(_ window: ClaudeUsageSummary.WindowDisplay?, now: Date) -> String {
    QuotaFormatting.menuValue(
        remainingPercent: window?.remainingPercent, resetDate: window?.resetDate,
        resetInferred: window?.resetInferred ?? false, isEstimated: window?.isEstimated ?? false, now: now
    )
}

private func claudeUpdateAge(since date: Date, now: Date) -> String {
    let minutes = Int(max(0, now.timeIntervalSince(date) / 60))
    switch minutes {
    case 0: return "just now"
    case ..<60: return "\(minutes)m ago"
    case ..<1_440: return "\(minutes / 60)h \(minutes % 60)m ago"
    default: return "\(minutes / 1_440)d ago"
    }
}

private func check(_ condition: Bool, _ message: String) throws {
    if !condition {
        throw SelfTestFailure(message: message)
    }
}

@MainActor
private func disabledItem(_ title: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
}

@MainActor
private func actionItem(_ title: String, _ selector: Selector) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
    item.target = NSApplication.shared.delegate
    return item
}
