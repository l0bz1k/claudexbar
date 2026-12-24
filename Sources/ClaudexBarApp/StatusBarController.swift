import AppKit
import ClaudexBarCore
import UserNotifications

@MainActor
final class StatusBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let settings = AppSettings.shared
    private let logger = SanitizedLogger.shared
    private let smartSwitchDetector = SmartProviderDetector()
    private let providers: [ProviderID: any UsageProvider] = [
        // Claude and Codex go through Paranoid Mode's gate (a pass-through
        // while the mode is off); the API-key providers don't.
        .codex: CodexProvider(httpClient: ParanoidMode.gatedClient()),
        // Persist rotated tokens after every refresh so ClaudexBar's own
        // credential stays valid without re-login.
        .claude: ClaudeProvider(httpClient: ParanoidMode.gatedClient(), persistRefreshed: { credentials in
            try? ClaudeCredentialStore().save(credentials)
        }, diagnostics: { line in
            SanitizedLogger.shared.log(provider: .claude, message: line)
        }),
        .openrouter: OpenRouterProvider(),
        .opencodeGo: OpenCodeGoProvider(),
        .opencodeFree: OpenCodeFreeProvider()
    ]

    // Last known data, restored from the previous run; "fresh" are the
    // providers that have answered since launch.
    private var snapshots: [ProviderID: UsageSnapshot] = SnapshotStore.load()
    private var freshProviders: Set<ProviderID> = []
    private var errors: [ProviderID: UsageError] = [:]
    private var statusOverrides: [ProviderID: String] = [:]
    private var codexReauthProcess: Process?
    private var claudeReauthInProgress = false
    private var appearanceObservation: NSKeyValueObservation?
    private var refreshTimer: Timer?
    private var countdownTimer: Timer?
    private var smartSwitchTimer: Timer?
    private var cliUpdateCheckTimer: Timer?
    private var appUpdateCheckTimer: Timer?
    /// A newer release of this fork, shown at the top of the menu.
    private var availableUpdate: UpdateChecker.Update?
    private var updateInstallInProgress = false
    private var smartSwitchEngine: SmartProviderSwitchEngine?
    private var usageDeltaTracker = UsageDeltaTracker()
    private var refreshesInFlight: Set<ProviderID> = []
    /// After an HTTP 429, skip this provider's polls until then (growing with
    /// consecutive 429s, reset by a success). Polling a rate-limited endpoint
    /// every minute only produces more 429s.
    private var rateLimitBackoff: [ProviderID: (until: Date, strikes: Int)] = [:]
    /// Last error written to the log per provider, so a persistent condition
    /// (e.g. a provider with no key configured) is logged once, not every poll.
    private var lastLoggedError: [ProviderID: String] = [:]
    /// Latest gate result, for the Paranoid Mode menu's status line.
    private var lastGeoCheck: GeoCheck?
    private var opencodeFreeProbeInFlight = false
    private var presentedMenu: NSMenu?
    private var cliUpdateSnapshot: CLIUpdateSnapshot?
    private var cliUpdateCheckInProgress = false
    private var cliUpdateInProgress = false
    private var notificationStore = NotificationCycleStore()
    private var lastAuthNotificationAt: [ProviderID: Date] = [:]
    private let autoStarter = SessionAutoStarter(store: UserDefaultsAutoStartStore())
    private var autoStartInFlight: Set<ProviderID> = []
    // Once a window's resetAt is known (it's actively ticking), a one-shot
    // timer is armed for right after that boundary instead of waiting on the
    // polling-based idle heuristic to notice after the fact.
    private var scheduledResetCheckTimers: [ProviderID: Timer] = [:]
    private var goldenAnchorTimers: [ProviderID: (at: Date, timer: Timer)] = [:]
    private var goldenHoldLogged: [ProviderID: Date] = [:]
    private var scheduledResetCheckFor: [ProviderID: Date] = [:]
    private var pendingHighConfidenceCheck: Set<ProviderID> = []
    private var wakeObserver: NSObjectProtocol?
    private var providerSelection: ProviderSelection {
        get {
            ProviderSelection(activeProvider: settings.activeProvider, enabledProviders: settings.enabledProviders)
        }
        set {
            settings.activeProvider = newValue.activeProvider
            settings.enabledProviders = newValue.enabledProviders
        }
    }
    private var activeProvider: ProviderID {
        get { providerSelection.activeProvider }
        set {
            var selection = providerSelection
            selection.activeProvider = newValue
            providerSelection = selection
        }
    }

    func start() {
        AppUpdater.scheduleBackupCleanup()
        ExecutableResolver.warmUp()
        CLIUpdateManager.refreshClaudeCodeIdentity()
        AppPaths.ensureDirectories()
        AppPaths.housekeeping()
        settings.removeLegacyCodexAccountSettings()
        requestNotificationAuthorizationIfAvailable()
        smartSwitchEngine = SmartProviderSwitchEngine(activeProvider: settings.activeProvider)
        configureButton()
        observeWake()
        Task { await ParanoidMode.gate.startMonitoringNetworkChanges() }
        updateImage()
        refreshAll()
        scheduleTimers()
        configureCLIUpdates()
        checkCLIUpdatesQuietly()
        checkForUpdatesIfDue()
    }

    /// Refresh shortly after the Mac wakes instead of waiting for the next
    /// timer tick: after a long sleep every snapshot is stale, and a window
    /// may have reset overnight. The short delay lets Wi‑Fi/VPN reconnect.
    private func observeWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                guard let self else { return }
                self.logger.log(provider: self.activeProvider, message: "woke from sleep, refreshing")
                self.refreshAll()
                self.checkForUpdatesIfDue()
            }
        }
    }

    private var activeEnabledProvider: ProviderID? {
        providerSelection.enabledProviders.contains(activeProvider) ? activeProvider : nil
    }

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // No pressed-state highlight behind the custom pill.
        (button.cell as? NSButtonCell)?.highlightsBy = []

        // Re-render the pill when the system appearance (light/dark) changes.
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in self.updateImage() }
        }
    }

    private func scheduleTimers() {
        refreshTimer?.invalidate()
        countdownTimer?.invalidate()
        smartSwitchTimer?.invalidate()
        cliUpdateCheckTimer?.invalidate()
        appUpdateCheckTimer?.invalidate()

        // Hourly tick, daily check: the last-check time is persisted, so a
        // sleeping Mac or a relaunch doesn't reset or skip the schedule.
        appUpdateCheckTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.checkForUpdatesIfDue() }
        }

        refreshTimer = Timer.scheduledTimer(withTimeInterval: settings.refreshInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.refreshAll() }
        }
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.updateImage() }
        }
        if settings.smartSwitchEnabled {
            smartSwitchTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in self.evaluateSmartSwitch() }
            }
        }
        cliUpdateCheckTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.checkCLIUpdatesQuietly() }
        }
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        switch NSApp.currentEvent?.type {
        case .rightMouseUp:
            showMenu()
        default:
            toggleProvider()
        }
    }

    private func toggleProvider() {
        let enabled = providerSelection.enabledProviders
        guard enabled.count > 1 else { return }
        let index = enabled.firstIndex(of: activeProvider) ?? -1
        let next = enabled[(index + 1) % enabled.count]
        activeProvider = next
        smartSwitchEngine?.recordManualSelection(next, now: Date())
        updateImage()
        refreshActiveProvider()
    }

    private func evaluateSmartSwitch() {
        guard settings.smartSwitchEnabled else { return }
        let enabled = Set(providerSelection.enabledProviders)
        guard enabled.count > 1 else { return }

        if smartSwitchEngine == nil {
            smartSwitchEngine = SmartProviderSwitchEngine(activeProvider: activeProvider)
        }
        if smartSwitchEngine?.activeProvider != activeProvider {
            smartSwitchEngine?.recordExternalSelection(activeProvider)
        }

        let signals = SmartProviderSignals(
            foregroundProvider: smartSwitchDetector.foregroundProvider()
                .flatMap { enabled.contains($0) ? $0 : nil },
            usageDeltaProvider: usageDeltaTracker.dominantProvider()
                .flatMap { enabled.contains($0) ? $0 : nil }
        )

        guard let provider = smartSwitchEngine?.evaluate(signals: signals, now: Date()) else { return }
        activeProvider = provider
        updateImage()
        refreshActiveProvider(notify: false)
    }

    /// Polls every provider in the background, checked or not: the checkmarks
    /// only choose which ones the tray cycles through, while the menu always
    /// shows current limits for all of them.
    private func refreshAll() {
        updateImage()
        ProviderID.displayOrder.forEach { refresh(provider: $0) }
    }

    /// Manual "Refresh All": pulse the pill so the user gets clear feedback that
    /// a refresh was triggered (the data itself may be unchanged), then refetch.
    @objc private func refreshAllManually() {
        pulseRefreshIndicator()
        rateLimitBackoff = [:] // an explicit refresh always goes out
        refreshAll()
    }

    private func pulseRefreshIndicator() {
        guard let button = statusItem.button else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            button.animator().alphaValue = 0.3
        }, completionHandler: { [weak button] in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.35
                button?.animator().alphaValue = 1.0
            }
        })
    }

    private func refresh(provider: ProviderID, notify: Bool = true) {
        guard let usageProvider = providers[provider] else { return }
        guard !refreshesInFlight.contains(provider) else { return }
        if let backoff = rateLimitBackoff[provider], Date() < backoff.until { return }
        refreshesInFlight.insert(provider)
        Task {
            let result = await usageProvider.fetchUsage()
            await MainActor.run {
                refreshesInFlight.remove(provider)
                switch result {
                case .success(let snapshot):
                    if let plan = snapshot.plan, plan != snapshots[provider]?.plan {
                        logger.log(provider: provider, message: "plan: \(plan)")
                    }
                    snapshots[provider] = provider == .opencodeFree ? decorateWithNextCheck(snapshot) : snapshot
                    freshProviders.insert(provider)
                    SnapshotStore.save(snapshots)
                    if provider == .opencodeFree { maybeCheckOpencodeFree(snapshot: snapshot) }
                    evaluateResetNotifications(provider: provider, resets: snapshot.resets)
                    evaluateCreditNotifications(provider: provider, credit: snapshot.credit)
                    errors[provider] = nil
                    // After rate limits, speed back up one step per success
                    // instead of jumping straight to the base interval (which
                    // just runs into the limit again — Claude's usage endpoint
                    // allows only a few calls).
                    if let strikes = rateLimitBackoff[provider]?.strikes, strikes > 1 {
                        let delay = min(10 * 60, settings.refreshInterval * pow(2, Double(strikes - 1)))
                        rateLimitBackoff[provider] = (Date().addingTimeInterval(delay), strikes - 1)
                    } else {
                        rateLimitBackoff[provider] = nil
                    }
                    lastLoggedError[provider] = nil
                    usageDeltaTracker.record(provider: provider, snapshot: snapshot)
                    logger.log(provider: provider, message: "usage ok")
                    handleAutoStart(provider: provider, snapshot: snapshot)
                case .failure(let error):
                    errors[provider] = error
                    var message = error.sanitizedDescription
                    if case .rateLimited = error {
                        let strikes = (rateLimitBackoff[provider]?.strikes ?? 0) + 1
                        // The server's own Retry-After wins (capped at an hour,
                        // as Claude Code does); else back off 2, 4, 8… 10 min.
                        let asked = usageProvider.rateLimitRetryAfter()
                        let delay = asked.map { min(3600, max(settings.refreshInterval, $0)) }
                            ?? min(10 * 60, settings.refreshInterval * pow(2, Double(strikes)))
                        rateLimitBackoff[provider] = (Date().addingTimeInterval(delay), strikes)
                        message += " — next try in \(Int((delay / 60).rounded(.up))) min\(asked != nil ? " (server's Retry-After)" : "")"
                    }
                    if lastLoggedError[provider] != message || error == .rateLimited {
                        lastLoggedError[provider] = message
                        logger.log(provider: provider, message: message)
                    }
                }
                if provider.isCodingCLI { updateLastGeoCheck() }
                updateImage()
                if notify {
                    evaluateNotifications()
                }
            }
        }
    }

    /// The last snapshot still counts as current data: fetched since launch,
    /// and either no error since, or only a rate limit (the service answered,
    /// it just won't hand out a new reading yet) within the last 15 minutes.
    /// Network and server errors make it "last known data" right away.
    private func isCurrent(_ provider: ProviderID, now: Date = Date()) -> Bool {
        guard let snapshot = snapshots[provider], freshProviders.contains(provider) else { return false }
        switch errors[provider] {
        case nil: return true
        case .rateLimited?: return now.timeIntervalSince(snapshot.fetchedAt) < 15 * 60
        default: return false
        }
    }

    private func refreshActiveProvider(notify: Bool = true) {
        guard let provider = activeEnabledProvider else {
            updateImage()
            return
        }
        // Everything is polled in the background; switching the tray to a
        // provider with a reading from this polling round needs no extra call
        // (an extra call is what trips Claude's usage rate limit).
        if errors[provider] == nil, freshProviders.contains(provider),
           let fetchedAt = snapshots[provider]?.fetchedAt,
           Date().timeIntervalSince(fetchedAt) < settings.refreshInterval {
            updateImage()
            return
        }
        refresh(provider: provider, notify: notify)
    }

    /// Opt-in: when enabled for this provider and its 5-hour/monthly window
    /// looks idle/unstarted (see SessionAutoStarter), sends one trivial
    /// message through the real CLI to anchor it early. Off by default;
    /// every decision and outcome is written to the log.
    private func handleAutoStart(provider: ProviderID, snapshot: UsageSnapshot) {
        guard settings.autoStartEnabled(for: provider) else { return }

        if let resetAt = snapshot.primary?.resetAt {
            scheduleResetCheckIfNeeded(provider: provider, resetAt: resetAt)
        }

        checkGoldenHourMissed(provider: provider, snapshot: snapshot)

        guard !autoStartInFlight.contains(provider) else { return }

        let highConfidence = pendingHighConfidenceCheck.remove(provider) != nil
        let wasBroken = autoStarter.currentState(provider: provider).circuitBroken
        let decision = autoStarter.evaluate(provider: provider, snapshot: snapshot, now: Date(), highConfidence: highConfidence)
        let isBroken = autoStarter.currentState(provider: provider).circuitBroken

        // Log/notify on breaker *transitions* only — not on every poll.
        if isBroken, !wasBroken {
            logger.log(provider: provider, message: "auto-start: paused after repeated anchors that didn't start the window — re-arms in 24h or toggle off/on")
            notifyAutoStartPaused(provider: provider)
        } else if wasBroken, !isBroken {
            logger.log(provider: provider, message: "auto-start: re-armed")
        }

        guard case .start = decision else { return }

        // AI Golden Hour: a window that wouldn't end before the golden-hour
        // anchor time is held until then, so the reset lands on the golden
        // time. Windows that fit earlier run as usual.
        var goldenTarget: Date?
        if let golden = activeGoldenHours, let duration = snapshot.primary?.windowDuration {
            let now = Date()
            let plan = GoldenHourPlanner.nextReachable(golden, windowDuration: duration, from: now)
            switch GoldenHourPlanner.decide(golden: golden, windowDuration: duration, now: now) {
            case .holdUntil(let anchorAt):
                scheduleGoldenAnchor(provider: provider, at: anchorAt)
                if goldenHoldLogged[provider] != anchorAt {
                    goldenHoldLogged[provider] = anchorAt
                    logger.log(provider: provider, message: "golden hour: holding the anchor until \(Self.clock(anchorAt)) so the window resets at \(Self.clock(plan.reset))")
                }
                return
            case .anchorNow:
                // Before the anchor time this is an ordinary window that fits
                // in; a golden time already out of reach was reported.
                if now >= plan.anchor { goldenTarget = plan.reset }
            }
        }

        // Paranoid Mode is asked right before the CLI is launched: the anchor
        // is a real message to the provider. A held-back anchor isn't an
        // attempt — no cooldown, no daily-cap use, no backoff.
        let anchorTarget = goldenTarget
        autoStartInFlight.insert(provider)
        Task { [weak self] in
            let verdict = await ParanoidMode.gate.verify()
            await MainActor.run {
                guard let self else { return }
                guard verdict.permitsRequests else {
                    self.autoStartInFlight.remove(provider)
                    self.logger.log(provider: provider, message: "auto-start: held back by Paranoid Mode (\(verdict.check?.summary ?? "not confirmed"))")
                    return
                }
                self.launchAnchor(provider: provider, goldenTarget: anchorTarget)
            }
        }
    }

    private func launchAnchor(provider: ProviderID, goldenTarget: Date?) {
        autoStarter.recordAttempt(provider: provider, now: Date())
        if let goldenTarget {
            settings.setGoldenAnchoredFor(goldenTarget, for: provider)
            logger.log(provider: provider, message: "golden hour: anchoring now for a reset at \(Self.clock(goldenTarget))")
        } else {
            logger.log(provider: provider, message: "auto-start: window looks idle, sending anchor message")
        }

        Task { [weak self] in
            let result = await SessionAutoStartRunner.run(provider: provider)
            guard let self else { return }
            await MainActor.run {
                self.autoStartInFlight.remove(provider)
                switch result {
                case .success:
                    self.autoStarter.recordLaunchSucceeded(provider: provider)
                    self.logger.log(provider: provider, message: "auto-start: anchor message sent")
                case .failure(let error):
                    self.autoStarter.recordLaunchFailed(provider: provider, now: Date())
                    let retryIn = self.autoStarter.currentState(provider: provider).retryNotBefore
                        .map { max(1, Int(($0.timeIntervalSinceNow / 60).rounded())) }
                    let retryText = retryIn.map { ", retrying in ~\($0) min" } ?? ""
                    self.logger.log(provider: provider, message: "auto-start: anchor failed (\(error))\(retryText)")
                }
            }
        }
    }

    private func notifyAutoStartPaused(provider: ProviderID) {
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "ClaudexBar"
        content.body = "Auto-start for \(provider.displayName) is paused: anchor messages didn’t start the 5h window. It re-arms in 24 hours, or toggle it off and on."
        let request = UNNotificationRequest(identifier: "autostart-paused-\(provider.rawValue)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Arms a one-shot timer for shortly after a *known* reset boundary, so
    /// the very first check after the window actually resets happens within
    /// about a minute instead of waiting for the periodic poll cadence plus
    /// the multi-sample idle debounce to notice after the fact. Re-arming is
    /// skipped if a timer for this same boundary is already scheduled.
    private var activeGoldenHours: [GoldenHour]? {
        let hours = settings.goldenHours
        return settings.goldenHourEnabled && !hours.isEmpty ? hours : nil
    }

    /// "19:00", or "14:00 tomorrow" when it isn't today.
    private static func dayAndClock(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return clock(date) }
        if Calendar.current.isDateInTomorrow(date) { return "\(clock(date)) tomorrow" }
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM HH:mm"
        return formatter.string(from: date)
    }

    private static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    /// Wakes the auto-start check exactly at the golden-hour anchor time (the
    /// regular poll could be minutes late). During sleep it fires on wake.
    private func scheduleGoldenAnchor(provider: ProviderID, at anchorAt: Date) {
        if let existing = goldenAnchorTimers[provider], existing.at == anchorAt { return }
        goldenAnchorTimers[provider]?.timer.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: max(1, anchorAt.timeIntervalSinceNow + 2), repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.goldenAnchorTimers[provider] = nil
                self.performScheduledResetCheck(provider: provider)
            }
        }
        goldenAnchorTimers[provider] = (anchorAt, timer)
    }

    private func resetGoldenHourSchedule() {
        goldenAnchorTimers.values.forEach { $0.timer.invalidate() }
        goldenAnchorTimers = [:]
        goldenHoldLogged = [:]
        // A new schedule: an earlier gap isn't a miss of it.
        ProviderID.allCases.forEach { settings.setGoldenLastSeen(nil, for: $0) }
    }

    /// At the anchor time, a window that's already running (you were working,
    /// or it started earlier) won't reset at the golden time: say so once and
    /// carry on with the regular schedule until the next day.
    private func checkGoldenHourMissed(provider: ProviderID, snapshot: UsageSnapshot) {
        let now = Date()
        if let golden = activeGoldenHours, let duration = snapshot.primary?.windowDuration {
            checkGoldenHourSleptThrough(provider: provider, golden: golden, duration: duration, snapshot: snapshot, now: now)
            settings.setGoldenLastSeen(now, for: provider)
        }
        guard let golden = activeGoldenHours,
              let window = snapshot.primary,
              let duration = window.windowDuration,
              let reset = window.resetAt,
              UsageFormatter.hasStarted(window, now: now) else { return }
        let plan = GoldenHourPlanner.anchorTime(golden, windowDuration: duration, after: now)
        guard now >= plan.anchor, settings.goldenAnchoredFor(provider) != plan.reset else { return }
        if abs(reset.timeIntervalSince(plan.reset)) <= 10 * 60 {
            // Already running and resetting on time anyway: counts as met.
            settings.setGoldenAnchoredFor(plan.reset, for: provider)
            return
        }
        guard settings.goldenMissNotifiedFor(provider) != plan.reset,
              GoldenHourPlanner.isMissed(golden: golden, windowDuration: duration, runningWindowResetsAt: reset, now: now) else { return }
        settings.setGoldenMissNotifiedFor(plan.reset, for: provider)
        logger.log(provider: provider, message: "golden hour: \(Self.clock(plan.reset)) not reachable — the running window resets at \(Self.clock(reset))")
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "AI Golden Hour"
        let next = GoldenHourPlanner.nextReachable(golden, windowDuration: duration, from: reset)
        content.body = "\(provider.displayName) can’t reset at \(Self.clock(plan.reset)): a window is already running and resets at \(Self.clock(reset)). Next golden hour: \(Self.dayAndClock(next.reset))."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "golden-miss-\(provider.rawValue)", content: content, trigger: nil))
    }

    /// The Mac was asleep (or the app not running) at the anchor time, so
    /// the window couldn't be started on time: say so once, then carry on
    /// with the regular schedule.
    private func checkGoldenHourSleptThrough(provider: ProviderID, golden: [GoldenHour], duration: TimeInterval, snapshot: UsageSnapshot, now: Date) {
        guard let target = GoldenHourPlanner.sleptThroughAnchor(golden: golden, windowDuration: duration, lastSeen: settings.goldenLastSeen(provider), now: now),
              settings.goldenAnchoredFor(provider) != target.reset,
              settings.goldenMissNotifiedFor(provider) != target.reset else { return }
        // A window that was running anyway and resets on time is not a miss.
        if let window = snapshot.primary, let reset = window.resetAt,
           UsageFormatter.hasStarted(window, now: now), abs(reset.timeIntervalSince(target.reset)) <= 10 * 60 {
            settings.setGoldenAnchoredFor(target.reset, for: provider)
            return
        }
        settings.setGoldenMissNotifiedFor(target.reset, for: provider)
        let passed = now >= target.reset
        logger.log(provider: provider, message: "golden hour: asleep at the anchor time \(Self.clock(target.anchor)) — \(Self.clock(target.reset)) \(passed ? "was missed" : "can't be reached")")
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "AI Golden Hour"
        let running = snapshot.primary.flatMap { UsageFormatter.hasStarted($0, now: now) ? $0.resetAt : nil }
        let next = GoldenHourPlanner.nextReachable(golden, windowDuration: duration, from: max(now, running ?? now))
        content.body = passed
            ? "\(provider.displayName) missed the \(Self.clock(target.reset)) reset: the Mac was asleep at \(Self.clock(target.anchor)), when the window had to start. Next golden hour: \(Self.dayAndClock(next.reset))."
            : "\(provider.displayName) won’t reset at \(Self.clock(target.reset)): the Mac was asleep at \(Self.clock(target.anchor)), when the window had to start. Next golden hour: \(Self.dayAndClock(next.reset))."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "golden-miss-\(provider.rawValue)", content: content, trigger: nil))
    }

    private func scheduleResetCheckIfNeeded(provider: ProviderID, resetAt: Date) {
        if let already = scheduledResetCheckFor[provider], abs(already.timeIntervalSince(resetAt)) < 5 {
            return
        }
        scheduledResetCheckTimers[provider]?.invalidate()
        scheduledResetCheckFor[provider] = resetAt

        let fireAt = resetAt.addingTimeInterval(65)
        let delay = max(1, fireAt.timeIntervalSinceNow)
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.performScheduledResetCheck(provider: provider) }
        }
        scheduledResetCheckTimers[provider] = timer
        logger.log(provider: provider, message: "auto-start: scheduled idle check ~1min after \(resetAt)")
    }

    /// Fired by the scheduled timer above: an immediate, out-of-cadence
    /// refresh whose auto-start evaluation is high-confidence (a single idle
    /// observation is trusted, since this check was deliberately timed to
    /// land right after a known boundary rather than an arbitrary poll).
    private func performScheduledResetCheck(provider: ProviderID) {
        scheduledResetCheckTimers[provider] = nil
        guard settings.autoStartEnabled(for: provider) else { return }
        pendingHighConfidenceCheck.insert(provider)
        refresh(provider: provider, notify: false)
    }

    private func updateImage() {
        guard let button = statusItem.button else { return }
        button.toolTip = nil
        button.appearsDisabled = false
        guard !providerSelection.enabledProviders.isEmpty else {
            button.image = StatusPillRenderer.pausedImage()
            return
        }

        // A status override (e.g. "login" during re-auth) always wins.
        if let override = statusOverrides[activeProvider] {
            button.image = StatusPillRenderer.image(provider: activeProvider, status: override)
            return
        }

        // Keep showing the last good usage on transient errors (rate limit /
        // network blip); only fall back to a status word when there is no
        // snapshot yet, or the error needs the user's attention (auth, parse).
        // Shown dimmed while it isn't confirmed: the service can't be reached
        // right now (network, rate limit, server hiccup), or nothing has
        // answered since launch yet. Full opacity returns with fresh data.
        let error = errors[activeProvider]
        // Paranoid Mode is holding requests back: say so in the tray ("geo")
        // from the first held-back poll, rather than showing figures that
        // can't be refreshed; the last known figures move to the tooltip.
        if case .geoBlocked(let summary)? = error {
            button.image = StatusPillRenderer.image(provider: activeProvider, status: "geo")
            var tip = "\(activeProvider.displayName): Paranoid Mode is holding requests — \(summary)"
            if let snapshot = snapshots[activeProvider] {
                let clock = DateFormatter()
                clock.dateFormat = "d MMM HH:mm"
                tip += "\nLast known data, as of \(clock.string(from: snapshot.fetchedAt)):\n" + tooltip(for: activeProvider, snapshot: snapshot, now: Date())
            }
            button.toolTip = tip
            return
        }
        if let snapshot = snapshots[activeProvider], error == nil || error!.isTransient {
            let now = Date()
            let stale = !isCurrent(activeProvider)
            button.image = StatusPillRenderer.image(
                provider: activeProvider,
                snapshot: snapshot,
                now: now,
                mode: settings.percentMode,
                sessionPaceWarning: settings.paceWarningSession,
                longPaceWarning: settings.paceWarningLong
            )
            button.appearsDisabled = stale
            var tip = tooltip(for: activeProvider, snapshot: snapshot, now: now)
            if stale {
                let clock = DateFormatter()
                clock.dateFormat = "d MMM HH:mm"
                let why = error.map { $0.sanitizedDescription } ?? "waiting for the first answer since launch"
                tip = "Last known data, as of \(clock.string(from: snapshot.fetchedAt)) — \(why)\n" + tip
            } else if error == .rateLimited {
                let clock = DateFormatter()
                clock.dateFormat = "HH:mm"
                tip = "As of \(clock.string(from: snapshot.fetchedAt)) — the usage endpoint is rate limiting, retrying later\n" + tip
            }
            button.toolTip = tip
            return
        }

        button.image = StatusPillRenderer.image(provider: activeProvider, status: error?.statusLabel ?? "wait")
        button.toolTip = error.map { "\(activeProvider.displayName): \($0.sanitizedDescription)" }
    }

    /// Hover text: what each figure means (so remaining vs used can't be
    /// misread) plus the pace projection behind any ▲ marker.
    private func tooltip(for provider: ProviderID, snapshot: UsageSnapshot, now: Date) -> String {
        let side = settings.percentMode == .used ? "used" : "left"
        var lines = [provider.displayName]
        let secondaryName = ["7d", "1w"].contains(snapshot.secondary?.windowLabel ?? "") ? "Weekly" : "Quota"
        let windows: [(String, UsageWindow?)] = [("Session", snapshot.primary), (secondaryName, snapshot.secondary)]
            + snapshot.extraWindows.map { ("", $0) }
        for (fallbackName, window) in windows {
            guard let window else { continue }
            let name = window.title ?? "\(fallbackName) (\(window.windowLabel))"
            // An availability state is described by its title, not as "% left".
            if !window.isQuantitative {
                lines.append(window.availabilityOnly && window.displayValue == nil ? name : "\(name) — \(window.displayValue ?? "")")
                continue
            }
            let percent = settings.percentMode == .used ? window.usedPercent : window.remainingPercent
            let reset = window.resetAt.map { " · resets in \(UsageFormatter.resetLabel(resetAt: $0, now: now))" } ?? ""
            lines.append("\(name): \(percent)% \(side)\(reset)")
            if let pace = UsageFormatter.pace(for: window, now: now) {
                lines.append("   " + UsageFormatter.paceSummary(pace, windowName: name, now: now))
            }
        }
        if let resets = snapshot.resets, resets.count > 0 {
            lines.append("Banked resets: " + UsageFormatter.resetsSummary(resets))
        }
        if let credit = snapshot.credit {
            lines.append("Included credit: " + UsageFormatter.creditSummary(credit))
        }
        return lines.joined(separator: "\n")
    }

    /// Announces each banked reset once when it appears, and once more a day
    /// before it expires. Runs for every provider, checked for the tray or not
    /// — a reset is worth knowing about either way.
    private func evaluateResetNotifications(provider: ProviderID, resets: BankedResets?, now: Date = Date()) {
        guard let resets, !resets.items.isEmpty else { return } // count without details: nothing dated to announce
        func key(_ reset: BankedReset) -> String {
            "\(provider.rawValue)|\(Int(reset.expiresAt?.timeIntervalSince1970 ?? 0))|\(reset.title ?? "")"
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM HH:mm"

        var notified = settings.resetNotifiedKeys
        let fresh = resets.items.filter { !notified.contains(key($0)) }
        if !fresh.isEmpty {
            fresh.forEach { notified.insert(key($0)) }
            let latest = fresh.compactMap(\.expiresAt).max().map { " Valid until \(formatter.string(from: $0))." } ?? ""
            let noun = resets.count == 1 ? "reset" : "resets"
            sendResetNotification(
                id: "reset-new-\(provider.rawValue)",
                title: "\(provider.displayName): rate-limit reset available",
                body: "You have \(resets.count) \(noun) to apply when you hit a limit.\(latest)"
            )
            logger.log(provider: provider, message: "banked resets: \(UsageFormatter.resetsSummary(resets))")
        }

        var warned = settings.resetExpiryWarnedKeys
        for reset in resets.items {
            guard let expiry = reset.expiresAt, expiry > now, expiry.timeIntervalSince(now) <= 24 * 60 * 60,
                  !warned.contains(key(reset)) else { continue }
            warned.insert(key(reset))
            let left = UsageFormatter.resetLabel(resetAt: expiry, now: now)
            sendResetNotification(
                id: "reset-expiry-\(key(reset))",
                title: "\(provider.displayName): a reset expires in \(left)",
                body: "It lapses \(formatter.string(from: expiry)) — apply it in \(provider.displayName) before then, or it's gone."
            )
        }

        // Forget keys of resets that have expired, so the lists don't grow.
        let live = Set(resets.items.map(key))
        let isLive: (String) -> Bool = { k in
            // Credit keys are managed by the credit notifier, not here.
            live.contains(k) || !k.hasPrefix("\(provider.rawValue)|") || k.contains("|credit|")
        }
        settings.resetNotifiedKeys = notified.filter(isLive)
        settings.resetExpiryWarnedKeys = warned.filter(isLive)
    }

    /// Same once-only rules as banked resets: when an included credit
    /// appears, and a day before it lapses while some of it is unspent.
    private func evaluateCreditNotifications(provider: ProviderID, credit: IncludedCredit?, now: Date = Date()) {
        guard let credit else { return }
        let key = "\(provider.rawValue)|credit|\(Int(credit.expiresAt?.timeIntervalSince1970 ?? 0))|\(Int(credit.total))"
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM HH:mm"
        let until = credit.expiresAt.map { " It lapses \(formatter.string(from: $0))." } ?? ""

        var notified = settings.resetNotifiedKeys
        if !notified.contains(key) {
            notified.insert(key)
            settings.resetNotifiedKeys = notified
            sendResetNotification(
                id: "credit-new-\(provider.rawValue)",
                title: "\(provider.displayName): included credit available",
                body: "\(UsageFormatter.creditSummary(credit)).\(until)"
            )
            logger.log(provider: provider, message: "included credit: \(UsageFormatter.creditSummary(credit))")
        }

        var warned = settings.resetExpiryWarnedKeys
        if let expiry = credit.expiresAt, expiry > now, expiry.timeIntervalSince(now) <= 24 * 60 * 60, !warned.contains(key) {
            warned.insert(key)
            settings.resetExpiryWarnedKeys = warned
            sendResetNotification(
                id: "credit-expiry-\(key)",
                title: "\(provider.displayName): included credit expires in \(UsageFormatter.resetLabel(resetAt: expiry, now: now))",
                body: "\(UsageFormatter.creditSummary(credit)) — anything unspent is gone after that."
            )
        }
    }

    private func sendResetNotification(id: String, title: String, body: String) {
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    private func showMenu() {
        let menu = NSMenu()
        if let update = availableUpdate, update.isNewer {
            let item = NSMenuItem(title: "", action: #selector(presentAvailableUpdate), keyEquivalent: "", target: self)
            item.attributedTitle = NSAttributedString(
                string: updateInstallInProgress ? "⬆  Installing \(update.latest)…" : "⬆  Update to \(update.latest)…",
                attributes: [.font: NSFont.systemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .semibold)]
            )
            item.isEnabled = !updateInstallInProgress
            menu.addItem(item)
            menu.addItem(.separator())
        }
        let shown = ProviderID.displayOrder.filter(isShownInMenu)
        let rows = shown.map { (label: providerRowLabel($0), version: providerVersionBadge($0), hint: providerStatusHint($0)) }
        let layout = ProviderRowLayout.make(rows: rows)
        shown.forEach { appendProviderRow(to: menu, provider: $0, layout: layout) }
        menu.addItem(.separator())

        // "Refresh All" by default; holding Option swaps it for "Open Logs…"
        // (native alternate item), keeping maintenance actions out of the way.
        menu.addItem(NSMenuItem(title: "Refresh All", action: #selector(refreshAllManually), keyEquivalent: "", target: self))
        let logs = NSMenuItem(title: "Open Logs…", action: #selector(openLogs), keyEquivalent: "", target: self)
        logs.isAlternate = true
        logs.keyEquivalentModifierMask = .option
        menu.addItem(logs)

        menu.addItem(toggleItem(title: "Smart Auto Switch", isOn: settings.smartSwitchEnabled, action: #selector(toggleSmartSwitch)))
        if isShownInMenu(.opencodeFree) {
            let check = toggleItem(title: "Check OpenCode Free Hourly", isOn: settings.opencodeFreeProbeEnabled, action: #selector(toggleOpencodeFreeProbe))
            if opencodeMajorVersion.map({ $0 >= 2 }) == true {
                check.isEnabled = false
                check.toolTip = "Not available for opencode 2.x yet."
            } else {
                check.toolTip = "While OpenCode Free isn't ready, ask one of its free models once an hour (through your opencode, in a separate clean profile) and show the answer."
            }
            menu.addItem(check)
        }
        menu.addItem(autoStartMenu())
        menu.addItem(paranoidMenu())
        menu.addItem(displayMenu())
        menu.addItem(toggleItem(title: "Launch at Login", isOn: LaunchAgentManager.isEnabled(), action: #selector(toggleLaunchAtLogin)))
        menu.addItem(refreshIntervalMenu())
        menu.addItem(notificationMenu())
        menu.addItem(.separator())
        menu.addItem(cliUpdateMenu())
        menu.addItem(NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "", target: self))
        // Hold Option to reveal a notification self-test in its place.
        let testNotif = NSMenuItem(title: "Send Test Notification", action: #selector(sendTestNotification), keyEquivalent: "", target: self)
        testNotif.isAlternate = true
        testNotif.keyEquivalentModifierMask = .option
        menu.addItem(testNotif)
        menu.addItem(NSMenuItem(title: "Copy Diagnostics", action: #selector(copyDiagnostics), keyEquivalent: "", target: self))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q", target: self))

        // Attach the menu to the status item and click it: macOS positions it
        // correctly under the pill (it also draws its standard selection
        // highlight, which is the expected menu-bar behavior).
        statusItem.menu = menu
        presentedMenu = menu
        statusItem.button?.performClick(nil)
        presentedMenu = nil
        statusItem.menu = nil
    }

    /// Provider row: a custom view that toggles the provider's enabled state
    /// **without closing the menu** (settings-checklist feel). Holding Option
    /// swaps it (native alternate item) for that provider's "Re-auth" action.
    private func appendProviderRow(to menu: NSMenu, provider: ProviderID, layout: ProviderRowLayout) {
        let row = NSMenuItem()
        row.view = ProviderToggleView(
            label: providerRowLabel(provider),
            version: providerVersionBadge(provider),
            hint: providerStatusHint(provider),
            layout: layout,
            isEnabled: { [weak self] in self?.providerSelection.enabledProviders.contains(provider) ?? false },
            onToggle: { [weak self] in self?.toggleProviderEnabled(provider) }
        )
        menu.addItem(row)

        let reauth = NSMenuItem(title: "Re-auth \(provider.displayName)", action: #selector(reauthProvider(_:)), keyEquivalent: "")
        reauth.target = self
        reauth.representedObject = provider.rawValue
        reauth.isAlternate = true
        reauth.keyEquivalentModifierMask = .option
        menu.addItem(reauth)

        if let credit = snapshots[provider]?.credit {
            let line = NSMenuItem(title: "＄ " + UsageFormatter.creditSummary(credit), action: nil, keyEquivalent: "")
            line.isEnabled = false
            line.indentationLevel = 1
            menu.addItem(line)
        }
        if let resets = snapshots[provider]?.resets, resets.count > 0 {
            let line = NSMenuItem(title: "↺ " + UsageFormatter.resetsSummary(resets), action: nil, keyEquivalent: "")
            line.isEnabled = false
            line.indentationLevel = 1
            line.toolTip = resets.items.compactMap(\.title).first
            menu.addItem(line)
        }
    }

    // MARK: OpenCode Free availability check

    private var opencodeMajorVersion: Int? {
        cliUpdateSnapshot?.installed[.opencodeFree].flatMap { $0.split(separator: ".").first.flatMap { Int($0) } }
    }

    private var opencodeFreeProvider: OpenCodeFreeProvider? {
        providers[.opencodeFree] as? OpenCodeFreeProvider
    }

    @objc private func toggleOpencodeFreeProbe() {
        settings.opencodeFreeProbeEnabled.toggle()
        logger.log(provider: .opencodeFree, message: "free-tier check: \(settings.opencodeFreeProbeEnabled ? "on" : "off")")
        refresh(provider: .opencodeFree)
    }

    private func nextOpencodeFreeCheck() -> Date {
        let current = opencodeFreeProvider?.currentModelRefusal()
        return OpencodeFreeProbe.nextCheck(
            lastRefusal: current?.refusal,
            lastCheck: settings.opencodeFreeProbeLastAt,
            lastAnswer: current?.lastAnswer,
            inconclusiveStreak: settings.opencodeFreeProbeStreak
        )
    }

    /// Shows when the next check runs ("chk 37m") instead of a bare "free".
    private func decorateWithNextCheck(_ snapshot: UsageSnapshot) -> UsageSnapshot {
        guard settings.opencodeFreeProbeEnabled, let window = snapshot.primary, window.displayValue != "ready" else { return snapshot }
        let label: String
        let note: String
        if opencodeFreeProbeInFlight {
            label = "chk…"
            note = "checking now"
        } else {
            let wait = max(0, nextOpencodeFreeCheck().timeIntervalSinceNow)
            let minutes = Int((wait / 60).rounded(.up))
            label = minutes <= 0 ? "chk…" : "chk \(minutes)m"
            note = minutes <= 0 ? "checking shortly" : "next check in \(minutes) min"
        }
        let decorated = UsageWindow(
            windowLabel: label,
            remainingPercent: window.remainingPercent,
            resetAt: window.resetAt,
            windowDuration: window.windowDuration,
            title: (window.title ?? "Free tier") + " · \(note)",
            displayValue: window.displayValue,
            availabilityOnly: window.availabilityOnly
        )
        return UsageSnapshot(primary: decorated, secondary: snapshot.secondary, fetchedAt: snapshot.fetchedAt,
                             extraWindows: snapshot.extraWindows, resets: snapshot.resets, credit: snapshot.credit, plan: snapshot.plan)
    }

    private func maybeCheckOpencodeFree(snapshot: UsageSnapshot) {
        // "ready" is checked too: it only means no refusal is known, and the
        // limit can run out without any (another app, another Mac behind the
        // same IP, a quiet daily reset that didn't happen).
        guard settings.opencodeFreeProbeEnabled, !opencodeFreeProbeInFlight else { return }
        guard opencodeMajorVersion.map({ $0 < 2 }) ?? true,
              Date() >= nextOpencodeFreeCheck(),
              let executable = CLIExecutableLocator.executable(for: .opencodeFree) else { return }

        opencodeFreeProbeInFlight = true
        settings.opencodeFreeProbeLastAt = Date()
        // The catalog is re-read daily; models the server said were gone get
        // another chance with each fresh catalog.
        let cached = (OpencodeFreeProbe.catalogAge().map { $0 < 24 * 3600 } ?? false) ? OpencodeFreeProbe.loadCatalog() : nil
        let unavailable = cached == nil ? [] : settings.opencodeFreeUnavailableModels
        // The user's current model first, then their other recent ones.
        let preferred = [opencodeFreeProvider?.currentModelRefusal().model].compactMap { $0 }
            + OpencodeFreeProbe.mostUsed(databaseURL: OpenCodeFreeProvider.defaultDatabaseURL, since: Date().addingTimeInterval(-7 * 24 * 3600))

        Task { [weak self] in
            let catalog: [String]
            if let models = cached {
                catalog = models
            } else {
                catalog = await OpencodeFreeProbeRunner.catalog(executable: executable)
            }
            let model = OpencodeFreeProbe.chooseModel(recent: preferred, catalog: catalog, unavailable: unavailable)
            let outcome: OpencodeFreeProbe.Outcome = if let model {
                await OpencodeFreeProbeRunner.probe(executable: executable, model: model)
            } else {
                .inconclusive
            }
            await MainActor.run {
                guard let self else { return }
                if cached == nil, !catalog.isEmpty {
                    self.settings.opencodeFreeUnavailableModels = []
                }
                switch outcome {
                case .ready, .blocked:
                    self.settings.opencodeFreeProbeStreak = 0
                case .modelMissing:
                    if let model { self.settings.opencodeFreeUnavailableModels.insert(model) }
                    self.settings.opencodeFreeProbeStreak += 1
                case .inconclusive:
                    self.settings.opencodeFreeProbeStreak += 1
                }
                self.logger.log(provider: .opencodeFree, message: "free-tier check with \(model ?? "no model"): \(outcome.rawValue)")
                self.opencodeFreeProbeInFlight = false
                self.refresh(provider: .opencodeFree)
            }
        }
    }

    /// "Claude Code Pro", "Codex Go": the name plus the subscription, when known.
    private func providerRowLabel(_ provider: ProviderID) -> String {
        guard let plan = snapshots[provider]?.plan, !plan.isEmpty else { return provider.displayName }
        return "\(provider.displayName) \(plan)"
    }

    /// An API-key provider with no key configured (e.g. OpenCode Go without a
    /// subscription) stays out of the menu until a key appears — it's still
    /// polled, so it shows up on its own once you add one.
    private func isShownInMenu(_ provider: ProviderID) -> Bool {
        guard !provider.isCodingCLI, snapshots[provider] == nil, case .missingAuth? = errors[provider] else { return true }
        return false
    }

    /// Inline status shown after the provider name: remaining percentages when
    /// usage is available, otherwise a status word (`login`/`auth`/`net`/`err`).
    private func providerStatusHint(_ provider: ProviderID) -> ProviderRowHint {
        if let override = statusOverrides[provider] {
            return .status(override)
        }
        // The menu tells it straight: an error shows its status word ("net");
        // the tray keeps showing the last numbers, dimmed.
        if case .geoBlocked? = errors[provider] {
            return .status("geo")
        }
        if let snapshot = snapshots[provider], errors[provider] == nil || isCurrent(provider) {
            let first = UsageFormatter.percentText(for: snapshot.primary, mode: settings.percentMode)
            if snapshot.secondary == nil, provider == .opencodeFree {
                return .figure(first) // a single window: no second column
            }
            return ProviderRowHint(primary: first, secondary: UsageFormatter.percentText(for: snapshot.secondary, mode: settings.percentMode))
        }
        if let error = errors[provider] {
            // An API-key provider with no key configured isn't an expired
            // login: say what's missing.
            if case .missingAuth = error, !provider.isCodingCLI {
                return .status(provider == .opencodeFree ? "no opencode" : "no key")
            }
            return .status(error.statusLabel)
        }
        return .status("wait")
    }

    private func providerVersionBadge(_ provider: ProviderID) -> ProviderVersionBadge? {
        guard let updateSnapshot = cliUpdateSnapshot,
              let installed = updateSnapshot.installed[provider] else {
            return nil
        }
        let state: ProviderVersionState
        if updateSnapshot.latest[provider] == nil {
            state = .unknown
        } else if updateSnapshot.hasUpdate(for: provider) {
            state = .outdated
        } else {
            state = .current
        }
        return ProviderVersionBadge(text: "v\(installed)", state: state)
    }

    private func refreshIntervalMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Refresh Interval", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        [60, 300, 600, 900].forEach { seconds in
            let title: String
            switch seconds {
            case 60: title = "1 minute"
            case 300: title = "5 minutes"
            case 600: title = "10 minutes"
            default: title = "15 minutes"
            }
            let item = NSMenuItem(title: title, action: #selector(selectRefreshInterval(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = seconds
            item.state = Int(settings.refreshInterval) == seconds ? .on : .off
            submenu.addItem(item)
        }
        parent.submenu = submenu
        return parent
    }

    private func autoStartMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Auto-start 5h Session", action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        ProviderID.displayOrder.filter(\.isCodingCLI).forEach { provider in
            let state = autoStarter.currentState(provider: provider)
            let enabled = settings.autoStartEnabled(for: provider)
            // The mechanism only ever targets the primary/short window (see
            // SessionAutoStarter): that's the genuinely time-sensitive one.
            // Some plans (e.g. Codex on ChatGPT Go) have no such window at
            // all — only a monthly quota — where "starting it a bit earlier"
            // saves nothing worth the automated message. Reflect that in the
            // menu instead of offering a toggle that would silently never fire.
            let hasPrimaryWindow = snapshots[provider]?.primary != nil
            let item = NSMenuItem(title: provider.displayName, action: #selector(toggleAutoStart(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = provider.rawValue

            if !hasPrimaryWindow, errors[provider] == nil {
                item.title = "\(provider.displayName) (no 5h window on this plan)"
                item.isEnabled = false
                item.state = .off
            } else {
                item.title = enabled && state.circuitBroken
                    ? "\(provider.displayName) (paused — re-arms within 24h)"
                    : provider.displayName
                item.state = enabled ? .on : .off
            }
            submenu.addItem(item)
        }

        submenu.addItem(.separator())
        submenu.addItem(toggleItem(title: "AI Golden Hour", isOn: settings.goldenHourEnabled, action: #selector(toggleGoldenHour)))
        submenu.addItem(NSMenuItem(
            title: settings.goldenHour.map { "Golden Hour: \($0.label)…" } ?? "Set Golden Hour…",
            action: #selector(chooseGoldenHour),
            keyEquivalent: "",
            target: self
        ))
        if settings.goldenHour != nil {
            submenu.addItem(NSMenuItem(
                title: settings.secondGoldenHour.map { "Second Golden Hour: \($0.label)…" } ?? "Add Second Golden Hour…",
                action: #selector(chooseSecondGoldenHour),
                keyEquivalent: "",
                target: self
            ))
            if settings.secondGoldenHour != nil {
                submenu.addItem(NSMenuItem(title: "Remove Second Golden Hour", action: #selector(removeSecondGoldenHour), keyEquivalent: "", target: self))
            }
        }
        if let golden = activeGoldenHours {
            for provider in ProviderID.displayOrder where settings.autoStartEnabled(for: provider) {
                guard let duration = snapshots[provider]?.primary?.windowDuration else { continue }
                for time in golden {
                    let plan = GoldenHourPlanner.anchorTime(time, windowDuration: duration, after: Date())
                    let line = NSMenuItem(title: "\(provider.displayName): anchor \(Self.clock(plan.anchor)) → 100% at \(Self.clock(plan.reset))", action: nil, keyEquivalent: "")
                    line.isEnabled = false
                    line.indentationLevel = 1
                    submenu.addItem(line)
                }
            }
        }

        submenu.addItem(.separator())
        let note = NSMenuItem(
            title: "Sends one CLI message when idle. Off by default.",
            action: nil,
            keyEquivalent: ""
        )
        note.isEnabled = false
        submenu.addItem(note)

        parent.submenu = submenu
        return parent
    }

    @objc private func toggleGoldenHour() {
        if !settings.goldenHourEnabled, settings.goldenHour == nil {
            chooseGoldenHour() // picking a time turns it on
            return
        }
        settings.goldenHourEnabled.toggle()
        if settings.goldenHourEnabled { enableAutoStartForGoldenHour() }
        resetGoldenHourSchedule()
        logger.log(provider: activeProvider, message: "golden hour: \(settings.goldenHourEnabled ? "on at \(settings.goldenHoursLabel)" : "off")")
        refreshAll()
    }

    @objc private func chooseGoldenHour() {
        // Suggest the earliest time that can shift the next reset: 5 h + 1 min.
        guard let time = pickGoldenHour(
            title: "AI Golden Hour",
            text: "Every day at this time, session limits come back to 100%.\n\n"
                + "A window resets a fixed time after it starts (5 h for Claude), so ClaudexBar anchors it that much earlier. "
                + "Windows that fit before then still run as usual; if this time is less than a window away, it starts working tomorrow.\n\n"
                + "Tip: a time on a 10-minute mark (14:00, 14:10) lands exactly; otherwise the reset comes a few minutes early.",
            suggestion: Date().addingTimeInterval(5 * 60 * 60 + 60),
            other: settings.secondGoldenHour
        ) else { return }
        settings.goldenHour = time
        goldenHoursChanged()
    }

    @objc private func chooseSecondGoldenHour() {
        guard let first = settings.goldenHour else { return }
        let length = goldenWindowDuration
        let suggested = settings.secondGoldenHour ?? GoldenHour(minutesSinceMidnight: first.minutesSinceMidnight + Int(length / 60))
        let hours = Self.hoursLabel(length)
        guard let time = pickGoldenHour(
            title: "Second Golden Hour",
            text: "Session limits also come back to 100% at this time, every day.\n\n"
                + "It has to be at least \(hours) from the first one (\(first.label)): that's how long a window runs.\n\n"
                + "Exactly \(hours) after it works best: the window that starts at one golden hour ends at the other. "
                + "With a longer gap, a window you start by working right after the first one can still be running when the second one's has to start.",
            suggestion: Calendar.current.date(bySettingHour: suggested.hour, minute: suggested.minute, second: 0, of: Date()) ?? Date(),
            other: first
        ) else { return }
        settings.secondGoldenHour = time
        goldenHoursChanged()
    }

    @objc private func removeSecondGoldenHour() {
        settings.secondGoldenHour = nil
        resetGoldenHourSchedule()
        logger.log(provider: activeProvider, message: "golden hour: second one removed, \(settings.goldenHourEnabled ? "on at \(settings.goldenHoursLabel)" : "off")")
        refreshAll()
    }

    /// Asks for a time of day; asks again while it's too close to `other`.
    private func pickGoldenHour(title: String, text: String, suggestion: Date, other: GoldenHour?) -> GoldenHour? {
        var date = suggestion
        while true {
            NSApp.activate(ignoringOtherApps: true)
            let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: 120, height: 26))
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = .hourMinute
            picker.dateValue = date

            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text
            alert.accessoryView = picker
            alert.addButton(withTitle: "Set")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }

            date = picker.dateValue
            let components = Calendar.current.dateComponents([.hour, .minute], from: date)
            let time = GoldenHour(hour: components.hour ?? 0, minute: components.minute ?? 0)
            let length = goldenWindowDuration
            guard let other, !time.isCompatible(with: other, windowDuration: length) else { return time }

            let step = Int(length / 60)
            let earliest = GoldenHour(minutesSinceMidnight: other.minutesSinceMidnight + step)
            let latest = GoldenHour(minutesSinceMidnight: other.minutesSinceMidnight - step)
            let error = NSAlert()
            error.messageText = "\(time.label) is too close to \(other.label)"
            error.informativeText = "A window runs \(Self.hoursLabel(length)), so the two golden hours must be at least that far apart. With one at \(other.label), the other can be any time from \(earliest.label) to \(latest.label)."
            error.addButton(withTitle: "OK")
            error.runModal()
        }
    }

    /// The longest session window among the providers golden hours drive.
    private var goldenWindowDuration: TimeInterval {
        let eligible = ProviderID.allCases.filter { $0.isCodingCLI || settings.autoStartEnabled(for: $0) }
        return eligible.compactMap { snapshots[$0]?.primary?.windowDuration }.max() ?? 5 * 60 * 60
    }

    private static func hoursLabel(_ duration: TimeInterval) -> String {
        let minutes = Int(duration / 60)
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    private func goldenHoursChanged() {
        settings.goldenHourEnabled = true
        enableAutoStartForGoldenHour()
        resetGoldenHourSchedule()
        logger.log(provider: activeProvider, message: "golden hour: on at \(settings.goldenHoursLabel)")
        refreshAll()
    }

    /// Golden Hour works through the auto-start anchor; if no provider has it
    /// on, turn it on for those with a session window.
    private func enableAutoStartForGoldenHour() {
        let eligible = ProviderID.allCases.filter { $0.isCodingCLI && snapshots[$0]?.primary?.windowDuration != nil }
        guard !eligible.contains(where: { settings.autoStartEnabled(for: $0) }) else { return }
        eligible.forEach { settings.setAutoStartEnabled(true, for: $0) }
    }

    @objc private func toggleAutoStart(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let provider = ProviderID(rawValue: raw) else { return }
        let newValue = !settings.autoStartEnabled(for: provider)
        settings.setAutoStartEnabled(newValue, for: provider)
        // Toggling off-then-on is the documented way to clear a tripped
        // circuit breaker and start detection fresh.
        autoStarter.resetCircuitBreaker(provider: provider)
        if !newValue {
            scheduledResetCheckTimers[provider]?.invalidate()
            scheduledResetCheckTimers[provider] = nil
            scheduledResetCheckFor[provider] = nil
            pendingHighConfidenceCheck.remove(provider)
        }
        logger.log(provider: provider, message: "auto-start: \(newValue ? "enabled" : "disabled")")
    }

    private func notificationMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Notify When Remaining", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        [
            ("20%", NotificationThreshold.twentyPercent),
            ("10%", NotificationThreshold.tenPercent),
            ("Off", NotificationThreshold.off)
        ].forEach { title, threshold in
            let item = NSMenuItem(title: title, action: #selector(selectNotificationThreshold(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = threshold.rawValue
            item.state = settings.notificationThreshold == threshold ? .on : .off
            submenu.addItem(item)
        }
        parent.submenu = submenu
        return parent
    }

    private func cliUpdateMenu() -> NSMenuItem {
        let title: String
        if cliUpdateInProgress {
            title = "CLI Updates · Updating…"
        } else if cliUpdateSnapshot?.hasAnyUpdate == true {
            title = "CLI Updates · Available"
        } else {
            title = "CLI Updates"
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()

        let automatic = toggleItem(
            title: "Daily Auto-update",
            isOn: settings.automaticCLIUpdatesEnabled,
            action: #selector(toggleAutomaticCLIUpdates)
        )
        submenu.addItem(automatic)
        submenu.addItem(.separator())

        // Which CLIs "Update Selected" and the daily auto-update may touch.
        let header = NSMenuItem(title: "Update these CLIs:", action: nil, keyEquivalent: "")
        header.isEnabled = false
        submenu.addItem(header)
        for provider in ProviderID.displayOrder where provider.hasCLI {
            let item = NSMenuItem(title: provider.cliName, action: #selector(toggleCLIUpdateAllowed(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = provider.rawValue
            item.state = settings.cliUpdateAllowed(for: provider) ? .on : .off
            item.indentationLevel = 1
            submenu.addItem(item)
        }
        submenu.addItem(.separator())

        let selected = settings.cliUpdateProviders
        let updateTitle = cliUpdateInProgress ? "Updating Selected CLIs…" : "Update Selected CLIs Now"
        let update = NSMenuItem(title: updateTitle, action: #selector(updateCLIsManually), keyEquivalent: "")
        update.target = self
        update.isEnabled = !cliUpdateInProgress
            && !cliUpdateCheckInProgress
            && !selected.isEmpty
            && selected.contains { cliUpdateSnapshot?.installed[$0] != nil }
        submenu.addItem(update)

        parent.submenu = submenu
        return parent
    }

    private func cliVersionLabel(_ provider: ProviderID) -> String {
        guard let snapshot = cliUpdateSnapshot else {
            return "\(provider.cliName) · checking…"
        }
        guard let installed = snapshot.installed[provider] else {
            return "\(provider.cliName) · not found"
        }
        guard let latest = snapshot.latest[provider] else {
            return "\(provider.cliName) \(installed) · check unavailable"
        }
        if snapshot.hasUpdate(for: provider) {
            return "\(provider.cliName) \(installed) → \(latest)"
        }
        return "\(provider.cliName) \(installed) · current"
    }

    private func toggleItem(title: String, isOn: Bool, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = isOn ? .on : .off
        return item
    }

    private func toggleProviderEnabled(_ provider: ProviderID) {
        let wasPaused = activeEnabledProvider == nil
        var selection = providerSelection
        selection.toggleEnabled(provider)
        providerSelection = selection
        if wasPaused, providerSelection.enabledProviders.contains(provider) {
            activeProvider = provider
        }
        if activeEnabledProvider != nil {
            smartSwitchEngine?.recordExternalSelection(activeProvider)
        }
        updateImage()
        scheduleTimers()
        if providerSelection.enabledProviders.contains(provider) {
            refresh(provider: provider)
        }
    }

    @objc private func selectRefreshInterval(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Int else { return }
        settings.refreshInterval = TimeInterval(seconds)
        scheduleTimers()
    }

    @objc private func selectNotificationThreshold(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let threshold = NotificationThreshold(rawValue: raw)
        else { return }
        settings.notificationThreshold = threshold
    }

    @objc private func reauthProvider(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let provider = ProviderID(rawValue: raw) else { return }
        switch provider {
        case .codex: withParanoidClearance(for: .codex) { $0.reauthCodex() }
        case .claude: withParanoidClearance(for: .claude) { $0.reauthClaude() }
        case .openrouter, .opencodeGo, .opencodeFree:
            // The key lives in opencode's auth store; `opencode auth login`
            // (re)adds it. The next poll picks it up.
            runInTerminal(providers[provider]?.reauthCommand())
        }
    }

    /// Runs a re-auth only if Paranoid Mode lets Claude/Codex traffic out
    /// right now; with the mode off it runs at once, as before.
    private func withParanoidClearance(for provider: ProviderID, _ action: @escaping (StatusBarController) -> Void) {
        guard settings.paranoidModeEnabled else {
            action(self)
            return
        }
        Task { [weak self] in
            let verdict = await ParanoidMode.gate.verify()
            await MainActor.run {
                guard let self else { return }
                self.updateLastGeoCheck()
                if verdict.permitsRequests {
                    action(self)
                    return
                }
                let summary = verdict.check?.summary ?? "country not confirmed"
                self.errors[provider] = .geoBlocked(summary)
                self.logger.log(provider: provider, message: "reauth held back by Paranoid Mode (\(summary))")
                self.updateImage()
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Paranoid Mode: \(provider.displayName) sign-in not started"
                alert.informativeText = "Requests to \(provider.displayName) are held back: \(summary). Allowed: \(self.settings.paranoidAllowedCountries.joined(separator: ", "))."
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    private func reauthCodex() {
        runCodexReauth()
    }

    private func runCodexReauth() {
        guard codexReauthProcess == nil else { return }
        guard let executableURL = codexExecutableURL() else {
            errors[.codex] = .authExpired
            notifyReauthFailed(provider: .codex, reason: "codex_not_found")
            updateImage()
            return
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["login"]
        process.environment = ProcessRunner.cliEnvironment.merging(
            ["CODEX_HOME": CodexHome.resolve().path]
        ) { _, new in new }
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let authURLOpener = CodexAuthURLOpener()
        outputPipe.fileHandleForReading.readabilityHandler = { handle in authURLOpener.handle(handle.availableData) }
        errorPipe.fileHandleForReading.readabilityHandler = { handle in authURLOpener.handle(handle.availableData) }

        codexReauthProcess = process
        statusOverrides[.codex] = "login"
        errors[.codex] = nil
        updateImage()

        process.terminationHandler = { [weak self] process in
            DispatchQueue.main.async {
                guard let self else { return }
                outputPipe.fileHandleForReading.readabilityHandler = nil
                errorPipe.fileHandleForReading.readabilityHandler = nil
                self.codexReauthProcess = nil
                self.statusOverrides[.codex] = nil
                if process.terminationStatus == 0 {
                    self.refresh(provider: .codex)
                } else {
                    self.errors[.codex] = .authExpired
                    self.notifyReauthFailed(provider: .codex, reason: "login_exit_\(process.terminationStatus)")
                    self.updateImage()
                }
            }
        }

        do {
            try process.run()
        } catch {
            codexReauthProcess = nil
            statusOverrides[.codex] = nil
            errors[.codex] = .authExpired
            notifyReauthFailed(provider: .codex, reason: "login_start_failed")
            updateImage()
        }
    }

    private func codexExecutableURL() -> URL? {
        CLIExecutableLocator.executable(for: .codex)
    }

    private func reauthClaude() {
        runClaudeReauth()
    }

    @objc private func toggleLaunchAtLogin() {
        LaunchAgentManager.setEnabled(!LaunchAgentManager.isEnabled())
    }

    @objc private func toggleSmartSwitch() {
        settings.smartSwitchEnabled.toggle()
        if settings.smartSwitchEnabled {
            smartSwitchEngine = SmartProviderSwitchEngine(activeProvider: activeProvider)
            evaluateSmartSwitch()
        }
        scheduleTimers()
    }

    private func configureCLIUpdates() {
        CLIUpdateScheduler.setEnabled(settings.automaticCLIUpdatesEnabled)
    }

    @objc private func toggleAutomaticCLIUpdates() {
        settings.automaticCLIUpdatesEnabled.toggle()
        CLIUpdateScheduler.setEnabled(settings.automaticCLIUpdatesEnabled)
    }

    private func checkCLIUpdatesQuietly() {
        guard !cliUpdateCheckInProgress, !cliUpdateInProgress else { return }
        cliUpdateCheckInProgress = true
        Task { [weak self] in
            let snapshot = await CLIUpdateManager.shared.snapshot()
            guard let self else { return }
            await MainActor.run {
                self.cliUpdateSnapshot = snapshot
                self.cliUpdateCheckInProgress = false
            }
        }
    }

    @objc private func toggleCLIUpdateAllowed(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let provider = ProviderID(rawValue: raw) else { return }
        settings.setCLIUpdateAllowed(!settings.cliUpdateAllowed(for: provider), for: provider)
    }

    @objc private func updateCLIsManually() {
        guard !cliUpdateInProgress, !cliUpdateCheckInProgress else { return }
        cliUpdateInProgress = true
        let selected = settings.cliUpdateProviders
        Task { [weak self] in
            let results = await CLIUpdateManager.shared.updateAll(providers: selected)
            CLIUpdateManager.refreshClaudeCodeIdentity()
            let snapshot = await CLIUpdateManager.shared.snapshot()
            guard let self else { return }
            await MainActor.run {
                self.cliUpdateInProgress = false
                self.cliUpdateSnapshot = snapshot
                self.showCLIUpdateResult(results)
            }
        }
    }

    private func showCLIUpdateResult(_ results: [CLICommandResult]) {
        NSApp.activate(ignoringOtherApps: true)
        let failures = results.filter { !$0.succeeded }
        let alert = NSAlert()
        alert.messageText = failures.isEmpty ? "CLI update complete" : "Some CLI updates failed"
        alert.informativeText = results.map { result in
            let outcome = result.succeeded ? "updated" : "failed"
            return "\(result.provider.cliName): \(outcome)\n\(cliVersionLabel(result.provider))"
        }.joined(separator: "\n\n")
        alert.alertStyle = failures.isEmpty ? .informational : .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: Paranoid Mode

    private func updateLastGeoCheck() {
        Task { [weak self] in
            let check = await ParanoidMode.gate.lastCheck
            await MainActor.run {
                guard let self else { return }
                self.lastGeoCheck = check
                if let check { self.reportGeoQuotaIfExhausted(check) }
            }
        }
    }

    /// A GeoIP service's request quota ran out: Paranoid Mode keeps holding
    /// requests (fail-closed), so say why — once a day in the log and as a
    /// notification, every time in the menu and tooltip.
    private func reportGeoQuotaIfExhausted(_ check: GeoCheck) {
        let sources = check.quotaExhaustedSources
        guard settings.paranoidModeEnabled, !sources.isEmpty else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        let today = formatter.string(from: Date())
        guard settings.paranoidQuotaNotifiedDay != today else { return }
        settings.paranoidQuotaNotifiedDay = today

        let names = sources.joined(separator: ", ")
        let hint = sources.contains("ipinfo.io") && !ParanoidMode.ipinfoToken.isSet
            ? " Add a free IPinfo Lite token under Paranoid Mode to remove the limit."
            : ""
        logger.log(provider: activeProvider, message: "paranoid mode: GeoIP quota exhausted at \(names) — holding Claude/Codex requests until it resets")
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "Paranoid Mode: GeoIP limit reached"
        content.body = "\(names) stopped answering (request limit). Claude and Codex requests are on hold until it resets.\(hint)"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "paranoid-quota-\(today)", content: content, trigger: nil))
    }

    private func paranoidMenu() -> NSMenuItem {
        let enabled = settings.paranoidModeEnabled
        let allowed = settings.paranoidAllowedCountries
        let parent = NSMenuItem(title: enabled ? "Paranoid Mode (\(allowed.joined(separator: ", ")))" : "Paranoid Mode", action: nil, keyEquivalent: "")
        parent.state = enabled ? .on : .off
        let submenu = NSMenu()

        let toggle = toggleItem(title: "Only Send Claude / Codex Requests From Allowed Countries", isOn: enabled, action: #selector(toggleParanoidMode))
        toggle.toolTip = "Before every Claude and Codex request (usage, token refresh, sign-in, auto-start anchor), ClaudexBar looks up its exit IP's country with three GeoIP services (Cloudflare 1.1.1.1, ipinfo.io, GeoJS). Nothing is sent unless at least two of them report an allowed country, or see one of your trusted exit IPs."
        submenu.addItem(toggle)

        let status = NSMenuItem(title: paranoidStatusLine(enabled: enabled), action: nil, keyEquivalent: "")
        status.isEnabled = false
        submenu.addItem(status)
        submenu.addItem(.separator())

        let header = NSMenuItem(title: "Allowed Countries:", action: nil, keyEquivalent: "")
        header.isEnabled = false
        submenu.addItem(header)
        let custom = allowed.filter { !AppSettings.paranoidPresetCountries.contains($0) }
        for code in AppSettings.paranoidPresetCountries + custom {
            let item = NSMenuItem(title: "\(code) — \(CountryCode.displayName(code))", action: #selector(toggleParanoidCountry(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = code
            item.state = allowed.contains(code) ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(NSMenuItem(title: "Add Country Code…", action: #selector(addParanoidCountry), keyEquivalent: "", target: self))
        submenu.addItem(.separator())

        let trustedHeader = NSMenuItem(title: "Trusted Exit IPs (pass whatever country GeoIP says):", action: nil, keyEquivalent: "")
        trustedHeader.isEnabled = false
        submenu.addItem(trustedHeader)
        for ip in settings.paranoidTrustedIPs {
            let item = NSMenuItem(title: ip, action: #selector(removeTrustedIP(_:)), keyEquivalent: "", target: self)
            item.state = .on
            item.representedObject = ip
            item.toolTip = "Click to stop trusting \(ip)."
            submenu.addItem(item)
        }
        if let current = lastGeoCheck?.consensusIP, !settings.paranoidTrustedIPs.contains(current) {
            let trustCurrent = NSMenuItem(title: "Trust Current Exit IP (\(current))", action: #selector(trustCurrentIP(_:)), keyEquivalent: "", target: self)
            trustCurrent.representedObject = current
            trustCurrent.toolTip = "Most GeoIP sources see this IP now. Trust it only if it's your VPN's exit address."
            submenu.addItem(trustCurrent)
        }
        submenu.addItem(NSMenuItem(title: "Add Trusted Exit IP…", action: #selector(addTrustedIP), keyEquivalent: "", target: self))
        submenu.addItem(.separator())

        let hasToken = ParanoidMode.ipinfoToken.isSet
        let tokenStatus = NSMenuItem(title: hasToken ? "IPinfo token: set — no daily limit" : "IPinfo token: not set — 1,000 checks/day, shared per IP", action: nil, keyEquivalent: "")
        tokenStatus.isEnabled = false
        submenu.addItem(tokenStatus)
        submenu.addItem(NSMenuItem(title: hasToken ? "Change IPinfo Token…" : "Set IPinfo Token…", action: #selector(setIPInfoToken), keyEquivalent: "", target: self))
        if hasToken {
            submenu.addItem(NSMenuItem(title: "Remove IPinfo Token", action: #selector(removeIPInfoToken), keyEquivalent: "", target: self))
        }
        submenu.addItem(.separator())
        let check = NSMenuItem(title: "Check Exit IP Now…", action: #selector(checkParanoidNow), keyEquivalent: "", target: self)
        check.toolTip = "Ask both GeoIP services now and show what they see — works with Paranoid Mode off too."
        submenu.addItem(check)

        parent.submenu = submenu
        return parent
    }

    private func paranoidStatusLine(enabled: Bool) -> String {
        guard enabled else { return "Off — requests go out unchecked" }
        guard let check = lastGeoCheck else { return "Not checked yet" }
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        let mark = check.permitsRequests ? "✓ sending" : "✗ holding requests"
        return "\(check.summary.prefix(1).uppercased() + check.summary.dropFirst()) — \(mark) (\(clock.string(from: check.checkedAt)))"
    }

    /// Settings changed: drop the cached answer, start the streaks over and
    /// poll again so the tray reflects the new rule right away.
    @objc private func removeTrustedIP(_ sender: NSMenuItem) {
        guard let ip = sender.representedObject as? String else { return }
        settings.paranoidTrustedIPs = settings.paranoidTrustedIPs.filter { $0 != ip }
        logger.log(provider: activeProvider, message: "paranoid mode: trusted exit IPs now \(settings.paranoidTrustedIPs.count)")
        paranoidSettingsChanged()
    }

    @objc private func trustCurrentIP(_ sender: NSMenuItem) {
        guard let ip = sender.representedObject as? String else { return }
        addTrusted(ip)
    }

    @objc private func addTrustedIP() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Trust an exit IP"
        alert.informativeText = "Requests to Claude and Codex go out whenever most GeoIP sources see this IP, whatever country they put it in. Add only your VPN's own exit address (IPv4 or IPv6)."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = lastGeoCheck?.consensusIP ?? "e.g. 203.0.113.7"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let input = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ip = IPAddressText.normalize(input) else {
            let error = NSAlert()
            error.messageText = "“\(input)” isn't an IP address"
            error.informativeText = "Enter one IPv4 (203.0.113.7) or IPv6 (2001:db8::1) address."
            error.addButton(withTitle: "OK")
            error.runModal()
            return
        }
        addTrusted(ip)
    }

    private func addTrusted(_ ip: String) {
        guard !settings.paranoidTrustedIPs.contains(ip) else { return }
        settings.paranoidTrustedIPs = settings.paranoidTrustedIPs + [ip]
        // The address itself isn't logged: the log may be shared.
        logger.log(provider: activeProvider, message: "paranoid mode: trusted exit IPs now \(settings.paranoidTrustedIPs.count)")
        paranoidSettingsChanged()
    }

    private func paranoidSettingsChanged() {
        Task { [weak self] in
            await ParanoidMode.gate.invalidate()
            await MainActor.run {
                guard let self else { return }
                if !self.settings.paranoidModeEnabled { self.lastGeoCheck = nil }
                self.refresh(provider: .claude)
                self.refresh(provider: .codex)
            }
        }
    }

    @objc private func toggleParanoidMode() {
        settings.paranoidModeEnabled.toggle()
        logger.log(provider: activeProvider, message: "paranoid mode \(settings.paranoidModeEnabled ? "on" : "off"), allowed \(settings.paranoidAllowedCountries.joined(separator: ","))")
        paranoidSettingsChanged()
    }

    @objc private func toggleParanoidCountry(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        var allowed = settings.paranoidAllowedCountries
        if let index = allowed.firstIndex(of: code) {
            // Keep at least one: an empty list would silently block everything.
            guard allowed.count > 1 else {
                NSSound.beep()
                return
            }
            allowed.remove(at: index)
        } else {
            allowed.append(code)
        }
        settings.paranoidAllowedCountries = allowed
        logger.log(provider: activeProvider, message: "paranoid mode allowed countries: \(settings.paranoidAllowedCountries.joined(separator: ","))")
        paranoidSettingsChanged()
    }

    @objc private func addParanoidCountry() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Allow another country"
        alert.informativeText = "Enter a two-letter ISO 3166-1 country code (for example BE, SE, CH)."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.placeholderString = "e.g. BE"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let input = field.stringValue
        guard let code = CountryCode.normalize(input), CountryCode.isKnownRegion(code) else {
            let error = NSAlert()
            error.messageText = "“\(input.trimmingCharacters(in: .whitespacesAndNewlines))” isn't a country code"
            error.informativeText = "Use a two-letter ISO 3166-1 alpha-2 code, like NL or DE."
            error.addButton(withTitle: "OK")
            error.runModal()
            return
        }
        guard !settings.paranoidAllowedCountries.contains(code) else { return }
        settings.paranoidAllowedCountries = settings.paranoidAllowedCountries + [code]
        logger.log(provider: activeProvider, message: "paranoid mode allowed countries: \(settings.paranoidAllowedCountries.joined(separator: ","))")
        paranoidSettingsChanged()
    }

    @objc private func setIPInfoToken() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "IPinfo Lite token"
        alert.informativeText = "A free IPinfo Lite token (ipinfo.io → Dashboard → Lite) removes the 1,000-a-day limit on country checks. It is kept in your Keychain and sent only to api.ipinfo.io."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "Token"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let token = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
            NSSound.beep()
            return
        }
        do {
            try ParanoidMode.ipinfoToken.set(token)
            logger.log(provider: activeProvider, message: "paranoid mode: IPinfo token saved")
        } catch {
            logger.log(provider: activeProvider, message: "paranoid mode: couldn't save the IPinfo token to the Keychain")
            return
        }
        checkParanoidNow()
    }

    @objc private func removeIPInfoToken() {
        ParanoidMode.ipinfoToken.clear()
        logger.log(provider: activeProvider, message: "paranoid mode: IPinfo token removed")
        checkParanoidNow()
    }

    /// Looks the exit IP up right now and shows the answer in a dialog —
    /// also with the mode off, to see what it would decide before enabling.
    @objc private func checkParanoidNow() {
        let allowed = Set(settings.paranoidAllowedCountries)
        let trusted = Set(settings.paranoidTrustedIPs)
        Task { [weak self] in
            let check = await ParanoidMode.gate.probe(allowedCountries: allowed, trustedIPs: trusted)
            await MainActor.run {
                guard let self else { return }
                let enabled = self.settings.paranoidModeEnabled
                if enabled {
                    self.lastGeoCheck = check
                    self.reportGeoQuotaIfExhausted(check)
                    // Let a provider that was held back try again at once.
                    self.refresh(provider: .claude)
                    self.refresh(provider: .codex)
                }
                self.logger.log(provider: self.activeProvider, message: "paranoid mode check: \(check.summary) — \(check.permitsRequests ? "allowed" : "not allowed")")
                self.showGeoCheckResult(check, enabled: enabled)
            }
        }
    }

    private func showGeoCheckResult(_ check: GeoCheck, enabled: Bool) {
        let allowedText = check.allowedCountries.sorted().joined(separator: ", ")
        let alert = NSAlert()
        alert.alertStyle = check.permitsRequests ? .informational : .warning
        let shown = check.permitsRequests ? check.observedCountries.filter(check.allowedCountries.contains) : check.observedCountries
        let where_: String
        if check.permittedByTrustedIP, let ip = check.trustedExitIP {
            where_ = "Trusted exit IP \(ip)"
        } else if shown.isEmpty {
            where_ = "Exit country unknown"
        } else {
            where_ = "Exit IP in \(shown.map { "\($0) (\(CountryCode.displayName($0)))" }.joined(separator: " / "))"
        }
        switch (enabled, check.permitsRequests) {
        case (true, true): alert.messageText = "✓ \(where_) — Claude and Codex requests are sent"
        case (true, false): alert.messageText = "✗ \(where_) — Claude and Codex requests are on hold"
        case (false, true): alert.messageText = "\(where_) — would be allowed"
        case (false, false): alert.messageText = "\(where_) — would be held back"
        }

        var lines: [String] = []
        for observation in check.observations {
            let label: String
            if observation.source == "ipinfo.io" {
                label = ParanoidMode.ipinfoToken.isSet ? "ipinfo.io (Lite token)" : "ipinfo.io (no token — 1,000/day per IP)"
            } else if observation.source == "1.1.1.1" {
                label = "Cloudflare 1.1.1.1"
            } else if observation.source == "geojs.io" {
                label = "GeoJS"
            } else {
                label = observation.source
            }
            let answer = observation.country.map { "\($0) — \(CountryCode.displayName($0))" } ?? "✗ \(observation.failure ?? "no answer")"
            let seenIP = observation.ip.map { "  [\($0)]" } ?? ""
            lines.append("\(label): \(answer)\(seenIP)")
        }
        lines.append("")
        lines.append("Allowed: \(allowedText.isEmpty ? "none" : allowedText)")
        if !check.trustedIPs.isEmpty {
            lines.append("Trusted exit IPs: \(check.trustedIPs.sorted().joined(separator: ", "))")
        }
        lines.append("Rule: \(check.majority) of \(check.observations.count) sources must confirm an allowed country (or see a trusted exit IP)")
        if check.permitsRequests, check.allowedVotes < check.observations.count || check.permittedByTrustedIP {
            lines.append("Passed: \(check.summary)")
        }
        if !check.permitsRequests {
            lines.append("Why: \(check.summary)")
        }
        if !enabled {
            lines.append("")
            lines.append("Paranoid Mode is off: requests currently go out unchecked.")
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func displayMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Display", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.addItem(toggleItem(title: "Show Used % (like Claude / ChatGPT)", isOn: settings.percentMode == .used, action: #selector(togglePercentMode)))
        submenu.addItem(toggleItem(title: "Pace Warning \(StatusPillRenderer.paceMarker): Session (5h)", isOn: settings.paceWarningSession, action: #selector(toggleSessionPaceWarning)))
        submenu.addItem(toggleItem(title: "Pace Warning \(StatusPillRenderer.paceMarker): Weekly / Monthly", isOn: settings.paceWarningLong, action: #selector(toggleLongPaceWarning)))
        submenu.addItem(.separator())
        let note = NSMenuItem(title: "\(StatusPillRenderer.paceMarker) = at this rate, runs out before reset", action: nil, keyEquivalent: "")
        note.isEnabled = false
        submenu.addItem(note)
        parent.submenu = submenu
        return parent
    }

    @objc private func togglePercentMode() {
        settings.percentMode = settings.percentMode == .used ? .remaining : .used
        updateImage()
    }

    @objc private func toggleSessionPaceWarning() {
        settings.paceWarningSession.toggle()
        updateImage()
    }

    @objc private func toggleLongPaceWarning() {
        settings.paceWarningLong.toggle()
        updateImage()
    }

    @objc private func copyDiagnostics() {
        let report = DiagnosticsReport.make(
            settings: settings,
            snapshots: snapshots,
            errors: errors,
            activeProvider: activeProvider,
            autoStarter: autoStarter
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        logger.log(provider: activeProvider, message: "diagnostics copied to clipboard")
    }

    @objc private func openLogs() {
        NSWorkspace.shared.open(AppPaths.logs)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func runInTerminal(_ command: ShellCommand?) {
        guard let command else { return }
        let script = """
        tell application "Terminal"
          activate
          do script "\(command.terminalCommand.replacingOccurrences(of: "\"", with: "\\\""))"
        end tell
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
    }

    /// Runs Claude's OAuth Authorization-Code + PKCE flow. ClaudexBar opens the
    /// browser to Claude's sign-in page; after the user approves, Claude's
    /// callback page shows a `code#state` string. The user pastes it into a
    /// ClaudexBar dialog, and ClaudexBar exchanges it for an independent
    /// access+refresh credential (full scopes) stored only in the Keychain.
    /// Claude's OAuth client does not accept a localhost redirect, so this
    /// one paste is required; the code and tokens are never logged.
    private func runClaudeReauth() {
        guard !claudeReauthInProgress else { return }

        let flow = ClaudeOAuthFlow(gate: ParanoidMode.gate)
        NSWorkspace.shared.open(flow.authorizeURL())
        logger.log(provider: .claude, message: "reauth started")

        guard let pasted = promptForClaudeCode() else {
            logger.log(provider: .claude, message: "reauth cancelled")
            return
        }

        claudeReauthInProgress = true
        statusOverrides[.claude] = "login"
        errors[.claude] = nil
        updateImage()

        Task { [weak self] in
            let result = await flow.submitCode(pasted)
            guard let self else { return }
            await MainActor.run {
                self.claudeReauthInProgress = false
                self.statusOverrides[.claude] = nil
                switch result {
                case .success:
                    self.logger.log(provider: .claude, message: "reauth ok")
                    self.refresh(provider: .claude)
                case .failure(let error):
                    self.errors[.claude] = .authExpired
                    let reason = Self.reasonLabel(error)
                    self.logger.log(provider: .claude, message: "reauth failed: \(reason)")
                    self.notifyReauthFailed(provider: .claude, reason: reason)
                    self.updateImage()
                }
            }
        }
    }

    /// Shows a modal dialog for the user to paste the `code#state` shown on
    /// Claude's callback page. Pre-fills from the clipboard when it looks like
    /// a code so the common case is one click.
    private func promptForClaudeCode() -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Finish Claude Code sign-in"
        alert.informativeText = "Your browser opened the Claude sign-in page. Approve access, copy the code shown on the page, and paste it here."
        alert.addButton(withTitle: "Submit")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "Paste the code"
        if let clip = NSPasteboard.general.string(forType: .string),
           clip.contains("#"), !clip.contains(" "), clip.count < 200 {
            field.stringValue = clip.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let code = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty ? nil : code
    }

    private static func reasonLabel(_ error: ClaudeOAuthFlow.FlowError) -> String {
        switch error {
        case .emptyCode: return "empty_code"
        case .stateMismatch: return "state_mismatch"
        case .network: return "network"
        case .exchange(let status): return "exchange_http_\(status)"
        case .parse: return "parse"
        case .keychain: return "keychain"
        case .geoBlocked: return "paranoid_mode"
        }
    }

    private func evaluateNotifications() {
        guard notificationsAvailable else { return }
        guard activeEnabledProvider != nil else { return }
        let evaluator = NotificationEvaluator(threshold: settings.notificationThreshold)
        let decisions = evaluator.decisions(
            activeProvider: activeProvider,
            snapshots: snapshots,
            store: &notificationStore,
            now: Date()
        )
        decisions.forEach(sendNotification)
        let recoveryDecisions = evaluator.recoveryDecisions(
            sources: recoveryNotificationSources(),
            store: &notificationStore,
            now: Date()
        )
        recoveryDecisions.forEach(sendRecoveryNotification)

        if let error = errors[activeProvider], error.statusLabel == "auth" {
            sendAuthNotification(provider: activeProvider)
        }
    }

    private func sendNotification(_ decision: NotificationDecision) {
        let content = UNMutableNotificationContent()
        content.title = "ClaudexBar"
        let reset = UsageFormatter.resetLabel(resetAt: decision.window.resetAt, fallback: decision.window.windowLabel)
        let windowName = decision.windowKind == .primary ? "5h" : "weekly"
        var body = "\(decision.provider.displayName) \(windowName): \(decision.window.remainingPercent)% left, resets in \(reset)."
        if let hint = decision.inactiveProviderHint {
            body += " \(hint.provider.displayName): \(hint.remainingPercent)% left."
        }
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func sendRecoveryNotification(_ decision: RecoveryNotificationDecision) {
        let content = UNMutableNotificationContent()
        content.title = "ClaudexBar"
        let windowName = decision.windowKind == .primary ? "5h" : "weekly"
        content.body = "\(decision.provider.displayName) \(windowName) limit is back. You have \(decision.window.remainingPercent)% available."
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        logger.log(provider: decision.provider, message: "recovery notification sent \(windowName) \(decision.window.remainingPercent)%")
    }

    private func recoveryNotificationSources() -> [NotificationSourceSnapshot] {
        providerSelection.enabledProviders.compactMap { provider in
            snapshots[provider].map { NotificationSourceSnapshot(provider: provider, snapshot: $0) }
        }
    }

    private func sendAuthNotification(provider: ProviderID) {
        let now = Date()
        if let last = lastAuthNotificationAt[provider],
           now.timeIntervalSince(last) < NotificationEvaluator.defaultUsageNotificationInterval {
            return
        }
        lastAuthNotificationAt[provider] = now

        let content = UNMutableNotificationContent()
        content.title = "ClaudexBar"
        content.body = "\(provider.displayName) auth expired. Run Re-auth \(provider.displayName)."
        let request = UNNotificationRequest(identifier: "auth-\(provider.rawValue)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Notify the user that a re-auth attempt they just made did not complete,
    /// including the sanitized reason. `reason` is a short status token (e.g.
    /// `exchange_http_400`) and never contains secrets.
    private func notifyReauthFailed(provider: ProviderID, reason: String) {
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "ClaudexBar"
        content.body = "\(provider.displayName) re-auth didn’t complete (\(reason)). Try Re-auth \(provider.displayName) again."
        let request = UNNotificationRequest(identifier: "reauth-fail-\(provider.rawValue)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Updates

    @objc private func checkForUpdates() {
        let version = appVersion
        Task { [weak self] in
            let update = await UpdateChecker().latestRelease(currentVersion: version)
            guard let self else { return }
            await MainActor.run {
                if let update {
                    self.settings.lastUpdateCheck = Date()
                    self.availableUpdate = update.isNewer ? update : nil
                }
                if let update, update.isNewer {
                    self.presentUpdate(update)
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = "ClaudexBar"
                    alert.informativeText = (update == nil)
                        ? "Couldn’t check for updates right now. You have \(version)."
                        : "You’re up to date (\(version))."
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
            }
        }
    }

    /// Daily background check: at launch, after wake, and on an hourly tick,
    /// but only when the last successful check is a day old.
    private func checkForUpdatesIfDue() {
        if let last = settings.lastUpdateCheck, Date().timeIntervalSince(last) < 24 * 60 * 60 { return }
        let version = appVersion
        Task { [weak self] in
            guard let update = await UpdateChecker().latestRelease(currentVersion: version) else { return }
            guard let self else { return }
            await MainActor.run {
                self.settings.lastUpdateCheck = Date()
                guard update.isNewer, update.latest != self.settings.skippedUpdateVersion else {
                    self.availableUpdate = nil
                    return
                }
                self.availableUpdate = update
                self.logger.log(provider: self.activeProvider, message: "update: \(update.latest) available (have \(update.current))")
                if self.settings.notifiedUpdateVersion != update.latest {
                    self.settings.notifiedUpdateVersion = update.latest
                    self.sendUpdateNotification(update)
                }
            }
        }
    }

    @objc private func presentAvailableUpdate() {
        guard let update = availableUpdate else { return }
        presentUpdate(update)
    }

    private func presentUpdate(_ update: UpdateChecker.Update) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "ClaudexBar \(update.latest) is available"
        var text = "You have \(update.current)."
        let notes = update.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            text += "\n\n" + (notes.count > 1200 ? String(notes.prefix(1200)) + "…" : notes)
        }
        if update.canInstallInPlace {
            text += "\n\nAfter the update macOS asks once for Keychain access — choose “Always Allow”."
            alert.addButton(withTitle: "Install and Relaunch")
        }
        alert.informativeText = text
        alert.addButton(withTitle: "Release Page")
        alert.addButton(withTitle: "Skip This Version")
        alert.addButton(withTitle: "Later")

        var response = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if !update.canInstallInPlace { response += 1 } // no install button: shift indices
        switch response {
        case 0:
            installUpdate(update)
        case 1:
            if let url = update.releaseURL { NSWorkspace.shared.open(url) }
        case 2:
            settings.skippedUpdateVersion = update.latest
            availableUpdate = nil
        default:
            break
        }
    }

    private func installUpdate(_ update: UpdateChecker.Update) {
        guard !updateInstallInProgress else { return }
        updateInstallInProgress = true
        logger.log(provider: activeProvider, message: "update: installing \(update.latest)")
        Task { [weak self] in
            guard let self else { return }
            let failure = await AppUpdater.install(update, logger: self.logger)
            // Only reached on failure — success relaunches and terminates.
            await MainActor.run {
                self.updateInstallInProgress = false
                guard let failure else { return }
                self.logger.log(provider: self.activeProvider, message: "update: failed — \(failure)")
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Couldn’t install ClaudexBar \(update.latest)"
                alert.informativeText = "The update stopped safely before changing anything: \(failure).\n\nYou can install it manually from the release page."
                alert.addButton(withTitle: "Release Page")
                alert.addButton(withTitle: "Close")
                if alert.runModal() == .alertFirstButtonReturn, let url = update.releaseURL {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private func sendUpdateNotification(_ update: UpdateChecker.Update) {
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "ClaudexBar \(update.latest) is available"
        content.body = "You have \(update.current). Open the ClaudexBar menu and choose “Update to \(update.latest)…”."
        let request = UNNotificationRequest(identifier: "update-\(update.latest)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// One-click notification self-test: prompts for permission if undecided,
    /// directs to System Settings if denied, otherwise posts a test banner.
    @objc private func sendTestNotification() {
        guard notificationsAvailable else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch status {
                case .notDetermined:
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                        if granted { DispatchQueue.main.async { self.postTestNotification() } }
                    }
                case .denied:
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = "Notifications are turned off"
                    alert.informativeText = "Enable them in System Settings → Notifications → ClaudexBar, then try again."
                    alert.addButton(withTitle: "Open System Settings")
                    alert.addButton(withTitle: "Close")
                    if alert.runModal() == .alertFirstButtonReturn,
                       let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
                        NSWorkspace.shared.open(url)
                    }
                default:
                    self.postTestNotification()
                }
            }
        }
    }

    private func postTestNotification() {
        let content = UNMutableNotificationContent()
        content.title = "ClaudexBar"
        content.body = "Test notification — notifications are working."
        let request = UNNotificationRequest(identifier: "test-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private var notificationsAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private func requestNotificationAuthorizationIfAvailable() {
        guard notificationsAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}

private final class CodexAuthURLOpener: @unchecked Sendable {
    private let lock = NSLock()
    private var didOpen = false

    func handle(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8),
              let url = Self.authURL(in: text)
        else {
            return
        }

        lock.lock()
        if didOpen {
            lock.unlock()
            return
        }
        didOpen = true
        lock.unlock()

        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }

    private static func authURL(in text: String) -> URL? {
        let pattern = #"https://auth\.openai\.com/oauth/authorize\?[^\s]+"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return URL(string: String(text[range]))
    }
}

private extension NSMenuItem {
    convenience init(title: String, action: Selector?, keyEquivalent: String, target: AnyObject?) {
        self.init(title: title, action: action, keyEquivalent: keyEquivalent)
        self.target = target
    }
}
