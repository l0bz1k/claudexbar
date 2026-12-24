import Foundation
import ClaudexBarCore

final class AppSettings {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    func removeLegacyCodexAccountSettings() {
        [
            "activeCodexAccountID",
            "enabledCodexAccountIDs",
            "hiddenCodexAccountIDs"
        ].forEach(defaults.removeObject(forKey:))
    }

    var activeProvider: ProviderID {
        get {
            ProviderID(rawValue: defaults.string(forKey: "activeProvider") ?? "") ?? .codex
        }
        set {
            defaults.set(newValue.rawValue, forKey: "activeProvider")
        }
    }

    var enabledProviders: [ProviderID] {
        get {
            guard let rawValues = defaults.array(forKey: "enabledProviders") as? [String] else {
                return ProviderID.allCases.filter(\.enabledByDefault)
            }
            let providers = rawValues.compactMap(ProviderID.init(rawValue:))
            return ProviderID.allCases.filter { providers.contains($0) }
        }
        set {
            defaults.set(newValue.map(\.rawValue), forKey: "enabledProviders")
        }
    }

    var refreshInterval: TimeInterval {
        get {
            let value = defaults.double(forKey: "refreshInterval")
            return value > 0 ? value : 300
        }
        set {
            defaults.set(newValue, forKey: "refreshInterval")
        }
    }

    var notificationThreshold: NotificationThreshold {
        get {
            NotificationThreshold(rawValue: defaults.integer(forKey: "notificationThreshold")) ?? .twentyPercent
        }
        set {
            defaults.set(newValue.rawValue, forKey: "notificationThreshold")
        }
    }

    var smartSwitchEnabled: Bool {
        get {
            if defaults.object(forKey: "smartSwitchEnabled") == nil {
                return true
            }
            return defaults.bool(forKey: "smartSwitchEnabled")
        }
        set {
            defaults.set(newValue, forKey: "smartSwitchEnabled")
        }
    }

    var automaticCLIUpdatesEnabled: Bool {
        get {
            if defaults.object(forKey: "automaticCLIUpdatesEnabled") == nil {
                return true
            }
            return defaults.bool(forKey: "automaticCLIUpdatesEnabled")
        }
        set {
            defaults.set(newValue, forKey: "automaticCLIUpdatesEnabled")
        }
    }

    /// Opt-in, off by default: sends one trivial message through the real
    /// `claude`/`codex` CLI when that provider's 5-hour (or monthly) window
    /// looks idle/unstarted, so idle time before your first prompt isn't
    /// wasted. See SessionAutoStarter for the detection/safety logic.
    var autoStartClaudeEnabled: Bool {
        get { defaults.bool(forKey: "autoStartClaudeEnabled") }
        set { defaults.set(newValue, forKey: "autoStartClaudeEnabled") }
    }

    var autoStartCodexEnabled: Bool {
        get { defaults.bool(forKey: "autoStartCodexEnabled") }
        set { defaults.set(newValue, forKey: "autoStartCodexEnabled") }
    }

    /// Remaining (historical default) or used — the latter matches what the
    /// Claude and ChatGPT apps themselves show.
    var percentMode: PercentMode {
        get { PercentMode(rawValue: defaults.string(forKey: "percentMode") ?? "") ?? .remaining }
        set { defaults.set(newValue.rawValue, forKey: "percentMode") }
    }

    /// Pace warning (▲ next to a window's countdown when, at the current rate,
    /// the limit runs out before that window resets), per window, since they
    /// matter to different people: the short session window, and the long one
    /// (weekly for Claude, monthly on the Codex Go plan). Both default to the
    /// single 0.3.0 setting, which itself defaulted to on.
    var paceWarningSession: Bool {
        get { bool(forKey: "paceWarningSession", fallback: legacyPaceWarning) }
        set { defaults.set(newValue, forKey: "paceWarningSession") }
    }

    var paceWarningLong: Bool {
        get { bool(forKey: "paceWarningLong", fallback: legacyPaceWarning) }
        set { defaults.set(newValue, forKey: "paceWarningLong") }
    }

    private var legacyPaceWarning: Bool {
        bool(forKey: "paceWarningEnabled", fallback: true)
    }

    private func bool(forKey key: String, fallback: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    // MARK: Update checks

    var lastUpdateCheck: Date? {
        get { defaults.object(forKey: "lastUpdateCheck") as? Date }
        set { defaults.set(newValue, forKey: "lastUpdateCheck") }
    }

    /// A version the user chose "Skip This Version" for: no menu item or
    /// notification for it (a manual "Check for Updates…" still shows it).
    var skippedUpdateVersion: String? {
        get { defaults.string(forKey: "skippedUpdateVersion") }
        set { defaults.set(newValue, forKey: "skippedUpdateVersion") }
    }

    /// Last version a notification was posted for, so the daily check
    /// notifies once per release rather than once per day.
    var notifiedUpdateVersion: String? {
        get { defaults.string(forKey: "notifiedUpdateVersion") }
        set { defaults.set(newValue, forKey: "notifiedUpdateVersion") }
    }

    // MARK: AI Golden Hour

    var goldenHourEnabled: Bool {
        get { defaults.bool(forKey: "goldenHourEnabled") }
        set { defaults.set(newValue, forKey: "goldenHourEnabled") }
    }

    var goldenHour: GoldenHour? {
        get {
            guard defaults.object(forKey: "goldenHourMinutes") != nil else { return nil }
            return GoldenHour(minutesSinceMidnight: defaults.integer(forKey: "goldenHourMinutes"))
        }
        set {
            if let newValue {
                defaults.set(newValue.minutesSinceMidnight, forKey: "goldenHourMinutes")
            } else {
                defaults.removeObject(forKey: "goldenHourMinutes")
            }
        }
    }

    /// An optional second time of day; only used together with the first.
    var secondGoldenHour: GoldenHour? {
        get {
            guard defaults.object(forKey: "secondGoldenHourMinutes") != nil else { return nil }
            return GoldenHour(minutesSinceMidnight: defaults.integer(forKey: "secondGoldenHourMinutes"))
        }
        set {
            if let newValue {
                defaults.set(newValue.minutesSinceMidnight, forKey: "secondGoldenHourMinutes")
            } else {
                defaults.removeObject(forKey: "secondGoldenHourMinutes")
            }
        }
    }

    /// Every golden hour that is set, earliest in the day first.
    var goldenHours: [GoldenHour] {
        guard let first = goldenHour else { return [] }
        return [first, secondGoldenHour].compactMap { $0 }
            .sorted { $0.minutesSinceMidnight < $1.minutesSinceMidnight }
    }

    var goldenHoursLabel: String {
        goldenHours.isEmpty ? "—" : goldenHours.map(\.label).joined(separator: " and ")
    }

    /// The golden time a provider's window was last anchored for — so a window
    /// we started on purpose isn't reported as a miss.
    func goldenAnchoredFor(_ provider: ProviderID) -> Date? {
        defaults.object(forKey: "goldenAnchoredFor.\(provider.rawValue)") as? Date
    }

    func setGoldenAnchoredFor(_ date: Date?, for provider: ProviderID) {
        defaults.set(date, forKey: "goldenAnchoredFor.\(provider.rawValue)")
    }

    /// When golden-hour planning last looked at this provider — a gap that
    /// covers an anchor time means the Mac slept through it.
    func goldenLastSeen(_ provider: ProviderID) -> Date? {
        defaults.object(forKey: "goldenLastSeen.\(provider.rawValue)") as? Date
    }

    func setGoldenLastSeen(_ date: Date?, for provider: ProviderID) {
        defaults.set(date, forKey: "goldenLastSeen.\(provider.rawValue)")
    }

    /// The golden time a "can't make it today" notification was last sent for.
    func goldenMissNotifiedFor(_ provider: ProviderID) -> Date? {
        defaults.object(forKey: "goldenMissNotifiedFor.\(provider.rawValue)") as? Date
    }

    func setGoldenMissNotifiedFor(_ date: Date?, for provider: ProviderID) {
        defaults.set(date, forKey: "goldenMissNotifiedFor.\(provider.rawValue)")
    }

    // MARK: OpenCode Free availability check

    var opencodeFreeProbeEnabled: Bool {
        get { defaults.bool(forKey: "opencodeFreeProbeEnabled") }
        set { defaults.set(newValue, forKey: "opencodeFreeProbeEnabled") }
    }

    var opencodeFreeProbeLastAt: Date? {
        get { defaults.object(forKey: "opencodeFreeProbeLastAt") as? Date }
        set { defaults.set(newValue, forKey: "opencodeFreeProbeLastAt") }
    }

    /// Consecutive checks that couldn't tell (network, timeout): the next one
    /// comes sooner.
    var opencodeFreeProbeStreak: Int {
        get { defaults.integer(forKey: "opencodeFreeProbeStreak") }
        set { defaults.set(newValue, forKey: "opencodeFreeProbeStreak") }
    }

    /// The free-model catalog from the last `opencode models opencode`, and
    /// models the server said no longer exist — both renewed daily.
    var opencodeFreeCatalog: (models: [String], at: Date)? {
        get {
            guard let at = defaults.object(forKey: "opencodeFreeCatalogAt") as? Date else { return nil }
            return (defaults.stringArray(forKey: "opencodeFreeCatalog") ?? [], at)
        }
        set {
            defaults.set(newValue?.models, forKey: "opencodeFreeCatalog")
            defaults.set(newValue?.at, forKey: "opencodeFreeCatalogAt")
        }
    }

    var opencodeFreeUnavailableModels: Set<String> {
        get { Set(defaults.stringArray(forKey: "opencodeFreeUnavailableModels") ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: "opencodeFreeUnavailableModels") }
    }

    // MARK: Banked resets

    /// Resets a "new reset available" notification was already sent for, and
    /// those already warned about before expiring — so each is announced once.
    var resetNotifiedKeys: Set<String> {
        get { Set(defaults.stringArray(forKey: "resetNotifiedKeys") ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: "resetNotifiedKeys") }
    }

    var resetExpiryWarnedKeys: Set<String> {
        get { Set(defaults.stringArray(forKey: "resetExpiryWarnedKeys") ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: "resetExpiryWarnedKeys") }
    }

    // MARK: CLI updates

    /// Whether "Update Selected CLIs" and the daily auto-update may update this
    /// provider's CLI. On by default for Codex and Claude Code; off for
    /// opencode, whose releases include major-version jumps.
    func cliUpdateAllowed(for provider: ProviderID) -> Bool {
        guard provider.hasCLI else { return false }
        let key = "cliUpdate.\(provider.rawValue)"
        return defaults.object(forKey: key) == nil ? provider.isCodingCLI : defaults.bool(forKey: key)
    }

    func setCLIUpdateAllowed(_ allowed: Bool, for provider: ProviderID) {
        defaults.set(allowed, forKey: "cliUpdate.\(provider.rawValue)")
    }

    var cliUpdateProviders: [ProviderID] {
        ProviderID.allCases.filter { cliUpdateAllowed(for: $0) }
    }

    func autoStartEnabled(for provider: ProviderID) -> Bool {
        switch provider {
        case .claude: return autoStartClaudeEnabled
        case .codex: return autoStartCodexEnabled
        case .openrouter, .opencodeGo, .opencodeFree: return false // no session window to anchor
        }
    }

    func setAutoStartEnabled(_ enabled: Bool, for provider: ProviderID) {
        switch provider {
        case .claude: autoStartClaudeEnabled = enabled
        case .codex: autoStartCodexEnabled = enabled
        case .openrouter, .opencodeGo, .opencodeFree: break
        }
    }

    // MARK: Paranoid Mode

    /// Countries offered with a checkbox; any other ISO code can be added.
    static let paranoidPresetCountries = ["NL", "DE", "LV", "FR", "GB", "FI", "NO", "DK", "PL", "ES", "IT", "US"]
    static let paranoidDefaultCountries = ["NL"]

    private static let paranoidEnabledKey = "paranoidModeEnabled"
    private static let paranoidCountriesKey = "paranoidAllowedCountries"

    var paranoidModeEnabled: Bool {
        get { defaults.bool(forKey: Self.paranoidEnabledKey) }
        set { defaults.set(newValue, forKey: Self.paranoidEnabledKey) }
    }

    /// Normalized, de-duplicated, sorted ISO codes.
    var paranoidAllowedCountries: [String] {
        get { Self.readAllowedCountries(defaults) }
        set {
            let codes = Set(newValue.compactMap(CountryCode.normalize))
            defaults.set(codes.sorted(), forKey: Self.paranoidCountriesKey)
        }
    }

    /// Read straight from UserDefaults (thread-safe), off the main thread,
    /// by the gate before every Claude/Codex request. nil = mode off.
    static func paranoidConfiguration(_ defaults: UserDefaults = .standard) -> ParanoidConfiguration? {
        guard defaults.bool(forKey: paranoidEnabledKey) else { return nil }
        return ParanoidConfiguration(allowedCountries: Set(readAllowedCountries(defaults)), trustedIPs: Set(readTrustedIPs(defaults)))
    }

    private static let paranoidTrustedIPsKey = "paranoidTrustedIPs"

    /// Exit IPs that pass whatever country GeoIP puts them in. Canonical, sorted.
    var paranoidTrustedIPs: [String] {
        get { Self.readTrustedIPs(defaults) }
        set { defaults.set(Set(newValue.compactMap(IPAddressText.normalize)).sorted(), forKey: Self.paranoidTrustedIPsKey) }
    }

    private static func readTrustedIPs(_ defaults: UserDefaults) -> [String] {
        let stored = defaults.array(forKey: paranoidTrustedIPsKey) as? [String] ?? []
        return Set(stored.compactMap(IPAddressText.normalize)).sorted()
    }

    /// UTC day ("2026-11-18") of the last "GeoIP quota ran out" notification.
    var paranoidQuotaNotifiedDay: String? {
        get { defaults.string(forKey: "paranoidQuotaNotifiedDay") }
        set { defaults.set(newValue, forKey: "paranoidQuotaNotifiedDay") }
    }

    private static func readAllowedCountries(_ defaults: UserDefaults) -> [String] {
        guard let stored = defaults.array(forKey: paranoidCountriesKey) as? [String] else {
            return paranoidDefaultCountries
        }
        return Set(stored.compactMap(CountryCode.normalize)).sorted()
    }
}
