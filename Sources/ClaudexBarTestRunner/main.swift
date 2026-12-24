import Foundation
import ClaudexBarCore

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func expect(_ condition: @autoclosure () -> Bool, _ description: String) throws {
    if !condition() {
        throw TestFailure(description: description)
    }
}

func expectNonNil<T>(_ value: T?, _ description: String) throws -> T {
    guard let value else { throw TestFailure(description: description) }
    return value
}

func fixtureData(_ name: String) throws -> Data {
    guard let url = Bundle.module.url(forResource: name, withExtension: "json") else {
        throw TestFailure(description: "Missing fixture \(name).json")
    }
    return try Data(contentsOf: url)
}

func testAutoStartDetectsPinnedWindow() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60, pinTolerance: 10, minIntervalBetweenAttempts: 60 * 60, maxAttemptsPerDay: 2)
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let fullWindow: TimeInterval = 5 * 60 * 60

    // Three polls, 3 minutes apart, each reporting resetAt = now + full window
    // (unstarted: the horizon slides forward in lockstep with wall-clock time).
    var lastDecision: AutoStartDecision = .skip(reason: .insufficientSamples)
    for i in 0..<3 {
        let now = base.addingTimeInterval(TimeInterval(i) * 180)
        let snapshot = UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(fullWindow)),
            secondary: nil,
            fetchedAt: now
        )
        lastDecision = starter.evaluate(provider: .claude, snapshot: snapshot, now: now)
    }
    try expect(lastDecision == .start, "pinned window across 3 samples spanning >4min should trigger start")
}

func testAutoStartDoesNotFireOnTickingWindow() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60, pinTolerance: 10)
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    // Started window: resetAt is a FIXED point in time across polls.
    let fixedResetAt = base.addingTimeInterval(3 * 60 * 60)

    var lastDecision: AutoStartDecision = .start
    for i in 0..<3 {
        let now = base.addingTimeInterval(TimeInterval(i) * 180)
        let snapshot = UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 60, resetAt: fixedResetAt),
            secondary: nil,
            fetchedAt: now
        )
        lastDecision = starter.evaluate(provider: .claude, snapshot: snapshot, now: now)
    }
    try expect(lastDecision == .skip(reason: .windowAlreadyTicking), "a resetAt that stays fixed across polls means the window already started")
}

func testAutoStartRequiresMinimumSpanNotJustSampleCount() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60, pinTolerance: 10)
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let fullWindow: TimeInterval = 5 * 60 * 60

    // 3 samples, but only 10 seconds apart each — real elapsed time is too
    // short to trust the "pinned" pattern (could just be rapid re-polling).
    var lastDecision: AutoStartDecision = .start
    for i in 0..<3 {
        let now = base.addingTimeInterval(TimeInterval(i) * 10)
        let snapshot = UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(fullWindow)),
            secondary: nil,
            fetchedAt: now
        )
        lastDecision = starter.evaluate(provider: .claude, snapshot: snapshot, now: now)
    }
    try expect(lastDecision == .skip(reason: .insufficientSpan), "3 samples 10s apart don't span enough real time to trust the pattern")
}

func testAutoStartRespectsCooldownAndDailyCap() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60, pinTolerance: 10, minIntervalBetweenAttempts: 60 * 60, maxAttemptsPerDay: 1)
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let fullWindow: TimeInterval = 5 * 60 * 60

    func pin(atOffsetMinutes offsets: [Int], from anchor: Date) -> AutoStartDecision {
        var decision: AutoStartDecision = .start
        for m in offsets {
            let now = anchor.addingTimeInterval(TimeInterval(m) * 60)
            let snapshot = UsageSnapshot(
                primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(fullWindow)),
                secondary: nil,
                fetchedAt: now
            )
            decision = starter.evaluate(provider: .codex, snapshot: snapshot, now: now)
        }
        return decision
    }

    let first = pin(atOffsetMinutes: [0, 3, 6], from: base)
    try expect(first == .start, "first pinned run should trigger")
    starter.recordAttempt(provider: .codex, now: base.addingTimeInterval(6 * 60))

    // Immediately after, still pinned: cooldown should block a second attempt.
    let second = pin(atOffsetMinutes: [7, 10, 13], from: base)
    try expect(second == .skip(reason: .cooldown), "an attempt within the cooldown window must not fire again")
}

func testAutoStartCircuitBreaksAfterRepeatedUnconfirmedAttempts() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(
        minSamples: 3,
        minSpan: 4 * 60,
        pinTolerance: 10,
        minIntervalBetweenAttempts: 1, // effectively no cooldown, to isolate circuit-breaker behavior
        maxAttemptsPerDay: 10,
        confirmationGracePeriod: 5 * 60,
        maxUnconfirmedBeforeCircuitBreak: 2
    )
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let fullWindow: TimeInterval = 5 * 60 * 60

    func stillPinnedSnapshot(now: Date) -> UsageSnapshot {
        UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(fullWindow)),
            secondary: nil,
            fetchedAt: now
        )
    }

    // Round 1: pin detected, attempt recorded, but the window never actually
    // starts (still pinned) past the confirmation grace period -> failure #1.
    var t = base
    for m in [0, 3, 6] {
        t = base.addingTimeInterval(TimeInterval(m) * 60)
        _ = starter.evaluate(provider: .claude, snapshot: stillPinnedSnapshot(now: t), now: t)
    }
    starter.recordAttempt(provider: .claude, now: t)
    t = t.addingTimeInterval(20 * 60) // past confirmationGracePeriod, still pinned
    _ = starter.evaluate(provider: .claude, snapshot: stillPinnedSnapshot(now: t), now: t)
    try expect(!starter.currentState(provider: .claude).circuitBroken, "one failed anchor should not trip the breaker yet")

    // Round 2: same story again -> failure #2 trips the breaker.
    for m in 1...3 {
        t = t.addingTimeInterval(TimeInterval(m) * 3 * 60)
        _ = starter.evaluate(provider: .claude, snapshot: stillPinnedSnapshot(now: t), now: t)
    }
    starter.recordAttempt(provider: .claude, now: t)
    t = t.addingTimeInterval(20 * 60)
    let finalDecision = starter.evaluate(provider: .claude, snapshot: stillPinnedSnapshot(now: t), now: t)
    try expect(starter.currentState(provider: .claude).circuitBroken, "two failed anchors in a row should trip the circuit breaker")
    try expect(finalDecision == .skip(reason: .circuitBroken), "a tripped breaker must block further evaluation")

    starter.resetCircuitBreaker(provider: .claude)
    try expect(!starter.currentState(provider: .claude).circuitBroken, "resetCircuitBreaker should clear the tripped state")
}

func testAutoStartDetectsExplicitNilResetAtSignal() throws {
    // Reproduces the real captured timeline: Claude reports resets_at as
    // null (not "now + 5h") for a genuinely fresh, never-used window.
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60)
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    var lastDecision: AutoStartDecision = .skip(reason: .insufficientSamples)
    for offsetMinutes in [0, 3, 6] {
        let now = base.addingTimeInterval(TimeInterval(offsetMinutes) * 60)
        let snapshot = UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil),
            secondary: nil,
            fetchedAt: now
        )
        lastDecision = starter.evaluate(provider: .claude, snapshot: snapshot, now: now)
    }
    try expect(lastDecision == .start, "resetAt=nil at 100% remaining, sustained for 3 polls over 6 minutes, must trigger start")
}

func testAutoStartDoesNotFireOnSingleNilResetBlip() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60)
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let snapshot = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil),
        secondary: nil,
        fetchedAt: base
    )
    let decision = starter.evaluate(provider: .claude, snapshot: snapshot, now: base)
    try expect(decision != .start, "a single nil-resetAt observation must not fire on its own")
}

func testAutoStartConfirmsAnchorWhenNilResetBecomesReal() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60, confirmationGracePeriod: 15 * 60, maxUnconfirmedBeforeCircuitBreak: 2)
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    for offsetMinutes in [0, 3, 6] {
        let now = base.addingTimeInterval(TimeInterval(offsetMinutes) * 60)
        let snapshot = UsageSnapshot(primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil), secondary: nil, fetchedAt: now)
        _ = starter.evaluate(provider: .claude, snapshot: snapshot, now: now)
    }
    let attemptTime = base.addingTimeInterval(6 * 60)
    starter.recordAttempt(provider: .claude, now: attemptTime)

    // Next poll: the window actually started (real resetAt, usage > 0%).
    let confirmTime = attemptTime.addingTimeInterval(60)
    let startedSnapshot = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 98, resetAt: confirmTime.addingTimeInterval(5 * 60 * 60)),
        secondary: nil,
        fetchedAt: confirmTime
    )
    _ = starter.evaluate(provider: .claude, snapshot: startedSnapshot, now: confirmTime)

    try expect(starter.currentState(provider: .claude).consecutiveUnconfirmed == 0, "seeing a real resetAt after the nil-signal anchor should confirm success")
    try expect(!starter.currentState(provider: .claude).circuitBroken, "a confirmed anchor must not trip the breaker")
}

func testAutoStartHighConfidenceFiresOnSingleObservation() throws {
    // Simulates a check deliberately scheduled for right after a *known*
    // resetAt boundary: a single "explicitly unstarted" read should be
    // enough, no multi-sample wait needed.
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60)
    let starter = SessionAutoStarter(store: store, config: config)
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    let snapshot = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil),
        secondary: nil,
        fetchedAt: now
    )
    let decision = starter.evaluate(provider: .claude, snapshot: snapshot, now: now, highConfidence: true)
    try expect(decision == .start, "a high-confidence scheduled check should fire on the very first idle observation")
}

func testAutoStartHighConfidenceStillRespectsCooldown() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60, minIntervalBetweenAttempts: 60 * 60)
    let starter = SessionAutoStarter(store: store, config: config)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    starter.recordAttempt(provider: .claude, now: now)

    let snapshot = UsageSnapshot(primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil), secondary: nil, fetchedAt: now)
    let decision = starter.evaluate(provider: .claude, snapshot: snapshot, now: now.addingTimeInterval(30), highConfidence: true)
    try expect(decision == .skip(reason: .cooldown), "high confidence bypasses the sample wait, not the cooldown/safety caps")
}

func testAutoStartResetsHistoryAcrossAnOrganicWindowResetGap() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(minSamples: 3, minSpan: 4 * 60, pinTolerance: 25)
    let starter = SessionAutoStarter(store: store, config: config)
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let fullWindow: TimeInterval = 5 * 60 * 60

    // Evening: window is actively ticking (fixed resetAt), two observations
    // close together — mirrors "22:00" and "22:02" from a real session.
    let tickingResetAt = base.addingTimeInterval(70 * 60) // fixed point in time
    for offset in [0, 120] {
        let now = base.addingTimeInterval(TimeInterval(offset))
        let snapshot = UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 38, resetAt: tickingResetAt),
            secondary: nil,
            fetchedAt: now
        )
        _ = starter.evaluate(provider: .claude, snapshot: snapshot, now: now)
    }

    // Mac sleeps for ~6.5 hours. The window naturally resets on its own
    // partway through (nobody sent a message), so by the time the network
    // comes back it's freshly unstarted — a different epoch than the two
    // samples above, which described the old, already-ticking window.
    let wakeBase = base.addingTimeInterval(6.5 * 60 * 60)
    var lastDecision: AutoStartDecision = .skip(reason: .insufficientSamples)
    for offsetSeconds in stride(from: 0, through: 5 * 60, by: 60) {
        let now = wakeBase.addingTimeInterval(TimeInterval(offsetSeconds))
        let snapshot = UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(fullWindow)),
            secondary: nil,
            fetchedAt: now
        )
        lastDecision = starter.evaluate(provider: .claude, snapshot: snapshot, now: now)
    }

    try expect(
        lastDecision == .start,
        "a freshly-unstarted window after wake must not be blocked by stale pre-sleep samples from the window's previous epoch"
    )
}

// MARK: - v0.2.1: launch failures, breaker recovery, persistence, Codex headers

private func idleClaudeSnapshot(_ now: Date) -> UsageSnapshot {
    UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil),
        secondary: nil,
        fetchedAt: now
    )
}

func testAutoStartLaunchFailureRollsBackAndBacksOff() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(launchRetryBaseDelay: 5 * 60, launchRetryMaxDelay: 60 * 60)
    let starter = SessionAutoStarter(store: store, config: config)
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    starter.recordAttempt(provider: .claude, now: t0)
    starter.recordLaunchFailed(provider: .claude, now: t0)
    let state = starter.currentState(provider: .claude)
    try expect(state.attemptsInLast24h.isEmpty, "a failed launch must not count toward the daily cap")
    try expect(state.lastAttemptAt == nil, "a failed launch must not start the multi-hour cooldown")
    try expect(state.pendingConfirmationSince == nil, "a failed launch must not await confirmation")

    let during = starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(t0.addingTimeInterval(60)), now: t0.addingTimeInterval(60), highConfidence: true)
    try expect(during == .skip(reason: .launchBackoff), "within the backoff window a retry must wait")

    let after = t0.addingTimeInterval(6 * 60)
    let retry = starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(after), now: after, highConfidence: true)
    try expect(retry == .start, "once the short backoff passes, it retries — not 5 hours later")
}

func testAutoStartLaunchFailuresNeverTripBreakerAndBackoffCaps() throws {
    let store = InMemoryAutoStartStore()
    let config = AutoStartConfig(confirmationGracePeriod: 60, launchRetryBaseDelay: 5 * 60, launchRetryMaxDelay: 60 * 60)
    let starter = SessionAutoStarter(store: store, config: config)
    var now = Date(timeIntervalSince1970: 1_700_000_000)

    var delays: [TimeInterval] = []
    for _ in 0..<8 {
        starter.recordAttempt(provider: .claude, now: now)
        starter.recordLaunchFailed(provider: .claude, now: now)
        let retryAt = try expectNonNil(starter.currentState(provider: .claude).retryNotBefore, "backoff scheduled")
        delays.append(retryAt.timeIntervalSince(now))
        now = retryAt.addingTimeInterval(1)
        _ = starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(now), now: now)
    }
    try expect(!starter.currentState(provider: .claude).circuitBroken, "network/CLI failures must never trip the breaker")
    try expect(delays.prefix(4) == [300, 600, 1200, 2400], "backoff doubles from 5 minutes: \(delays)")
    try expect(delays.last == 3600, "backoff is capped at 1 hour: \(delays)")

    starter.recordAttempt(provider: .claude, now: now)
    starter.recordLaunchSucceeded(provider: .claude)
    let state = starter.currentState(provider: .claude)
    try expect(state.consecutiveLaunchFailures == 0 && state.retryNotBefore == nil, "a successful launch clears the backoff")
}

func testAutoStartBreakerAutoResetsAfterCoolingOff() throws {
    let store = InMemoryAutoStartStore()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    store.setState(AutoStartState(circuitBroken: true, circuitBrokenAt: t0), for: .claude)
    let starter = SessionAutoStarter(store: store, config: AutoStartConfig(circuitBreakerAutoReset: 24 * 60 * 60))

    let early = t0.addingTimeInterval(23 * 60 * 60)
    try expect(
        starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(early), now: early) == .skip(reason: .circuitBroken),
        "the breaker holds during the cooling-off period"
    )
    let later = t0.addingTimeInterval(24 * 60 * 60 + 1)
    _ = starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(later), now: later)
    try expect(!starter.currentState(provider: .claude).circuitBroken, "the breaker re-arms by itself after 24h")
}

func testAutoStartClearsBreakerTrippedByLegacyVersion() throws {
    // v0.2.0 persisted `circuitBroken: true` without a timestamp, and tripped
    // it on network-level launch failures. Such state must not stay stuck.
    let store = InMemoryAutoStartStore()
    store.setState(AutoStartState(circuitBroken: true, circuitBrokenAt: nil), for: .claude)
    let starter = SessionAutoStarter(store: store)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    _ = starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(now), now: now)
    try expect(!starter.currentState(provider: .claude).circuitBroken, "a legacy (timestamp-less) trip is cleared on upgrade")
}

func testAutoStartStateDecodesOlderPersistedShape() throws {
    // Exactly the keys v0.2.0 wrote — none of the v0.2.1 additions.
    let legacyJSON = #"""
    {"samples":[],"nilResetObservationCount":2,"attemptsInLast24h":[700000000],
     "lastAttemptAt":700000000,"consecutiveUnconfirmed":1,"circuitBroken":false}
    """#
    let state = try JSONDecoder().decode(AutoStartState.self, from: Data(legacyJSON.utf8))
    try expect(state.attemptsInLast24h.count == 1, "older state keeps its daily-cap history")
    try expect(state.lastAttemptAt != nil, "older state keeps its cooldown")
    try expect(state.consecutiveUnconfirmed == 1 && state.nilResetObservationCount == 2, "older counters survive")
    try expect(state.consecutiveLaunchFailures == 0 && state.retryNotBefore == nil, "new fields default cleanly")
}

private struct StubCodexAuth: CodexAuthReading {
    let accountID: String?
    func readAccessToken() throws -> String { "test-token" }
    func readAccountID() -> String? { accountID }
}

private final class CapturingHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var captured: URLRequest?
    private let body: Data

    init(body: Data) { self.body = body }

    var lastRequest: URLRequest? {
        lock.lock(); defer { lock.unlock() }
        return captured
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        lock.withLock { captured = request }
        return HTTPResponse(data: body, statusCode: 200)
    }
}

private func runBlocking<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task.detached {
        box.value = await operation()
        semaphore.signal()
    }
    semaphore.wait()
    return box.value!
}

private final class ResultBox<T>: @unchecked Sendable {
    var value: T?
}

func testCodexSendsAccountIDHeaderWhenKnown() throws {
    let body = try fixtureData("codex_usage")
    let withID = CapturingHTTPClient(body: body)
    _ = runBlocking { await CodexProvider(authReader: StubCodexAuth(accountID: "acct-123"), httpClient: withID).fetchUsage() }
    try expect(withID.lastRequest?.value(forHTTPHeaderField: "chatgpt-account-id") == "acct-123", "account id is forwarded")

    let withoutID = CapturingHTTPClient(body: body)
    _ = runBlocking { await CodexProvider(authReader: StubCodexAuth(accountID: nil), httpClient: withoutID).fetchUsage() }
    try expect(withoutID.lastRequest != nil, "request was made")
    try expect(withoutID.lastRequest?.value(forHTTPHeaderField: "chatgpt-account-id") == nil, "no header when unknown")
}

func testCodexAuthReaderReadsAccountID() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claudexbar-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let withID = dir.appendingPathComponent("with.json")
    try Data(#"{"tokens":{"access_token":"t","account_id":" db451ad8 "}}"#.utf8).write(to: withID)
    try expect(CodexAuthReader(authURL: withID).readAccountID() == "db451ad8", "account_id is read and trimmed")

    let blank = dir.appendingPathComponent("blank.json")
    try Data(#"{"tokens":{"access_token":"t","account_id":""}}"#.utf8).write(to: blank)
    try expect(CodexAuthReader(authURL: blank).readAccountID() == nil, "an empty account_id is treated as unknown")
}

func testClaudeTokenRefreshBodyEscapesReservedCharacters() throws {
    let body = String(decoding: ClaudeOAuthFlow.formBody(["refresh_token": "a+b&c=d"]), as: UTF8.self)
    try expect(body == "refresh_token=a%2Bb%26c%3Dd", "+, & and = are escaped in form bodies: \(body)")
}

// MARK: - v0.3.0: percent mode, pace, window durations, ProcessRunner

func testPercentModeShowsUsedOrRemaining() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let window = UsageWindow(windowLabel: "5h", remainingPercent: 28, resetAt: now.addingTimeInterval(3600))
    try expect(UsageFormatter.percentText(for: window) == "28%", "remaining is the default")
    try expect(UsageFormatter.percentText(for: window, mode: .used) == "72%", "used = 100 - remaining")
    try expect(UsageFormatter.metricDisplay(for: window, unavailableLabel: "5h", now: now, mode: .used).value == "72%", "tray value follows mode")
    let full = UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil)
    try expect(UsageFormatter.metricDisplay(for: full, unavailableLabel: "5h", now: now, mode: .used).value == "0%", "a fresh window reads 0% used")
    try expect(UsageFormatter.percentText(for: nil, mode: .used) == "∞", "a missing window stays ∞")
}

func testPaceProjectsExhaustionBeforeReset() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let duration: TimeInterval = 5 * 3600
    // 1h into a 5h window, 50% used: 50%/h => the rest lasts 1h, reset is 4h away.
    let window = UsageWindow(windowLabel: "5h", remainingPercent: 50, resetAt: now.addingTimeInterval(4 * 3600), windowDuration: duration)
    let pace = try expectNonNil(UsageFormatter.pace(for: window, now: now), "pace is computed")
    try expect(abs(pace.elapsedFraction - 0.2) < 0.001, "20% of the window elapsed")
    try expect(abs(pace.projectedExhaustion.timeIntervalSince(now) - 3600) < 1, "runs out in ~1h")
    try expect(pace.runsOutBeforeReset, "1h to exhaustion < 4h to reset")
    try expect(UsageFormatter.paceSummary(pace, windowName: "Session", now: now).contains("runs out in ~1h"), "summary explains it")
}

func testPaceOnTrackAndInsufficientEvidence() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let duration: TimeInterval = 5 * 3600
    // 4h in, 50% used: rest lasts 4h, reset is 1h away => fine.
    let fine = UsageWindow(windowLabel: "5h", remainingPercent: 50, resetAt: now.addingTimeInterval(3600), windowDuration: duration)
    try expect(UsageFormatter.pace(for: fine, now: now)?.runsOutBeforeReset == false, "slow burn is on pace")
    // 10 minutes in (3% of window): too early to judge.
    let early = UsageWindow(windowLabel: "5h", remainingPercent: 70, resetAt: now.addingTimeInterval(duration - 600), windowDuration: duration)
    try expect(UsageFormatter.pace(for: early, now: now) == nil, "no projection before 10% of the window elapsed")
    // Barely used.
    let light = UsageWindow(windowLabel: "5h", remainingPercent: 95, resetAt: now.addingTimeInterval(3600), windowDuration: duration)
    try expect(UsageFormatter.pace(for: light, now: now) == nil, "no projection under 10% used")
    // Exhausted, unstarted, or no duration.
    try expect(UsageFormatter.pace(for: UsageWindow(windowLabel: "5h", remainingPercent: 0, resetAt: now.addingTimeInterval(3600), windowDuration: duration), now: now) == nil, "already exhausted")
    try expect(UsageFormatter.pace(for: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil, windowDuration: duration), now: now) == nil, "unstarted")
    try expect(UsageFormatter.pace(for: UsageWindow(windowLabel: "5h", remainingPercent: 50, resetAt: now.addingTimeInterval(3600)), now: now) == nil, "unknown duration")
}

func testProvidersReportWindowDurations() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let claude = try ClaudeProvider.parseUsageResponse(try fixtureData("claude_usage"), fetchedAt: now)
    try expect(claude.primary?.windowDuration == 5 * 3600, "Claude session is 5h")
    try expect(claude.secondary?.windowDuration == 7 * 24 * 3600, "Claude weekly is 7d")
    let go = try CodexProvider.parseUsageResponse(try fixtureData("codex_usage_go_plan_check"), fetchedAt: now)
    try expect(go.secondary?.windowDuration == 2_592_000, "Codex Go window duration comes from limit_window_seconds")
    let legacy = try CodexProvider.parseUsageResponse(try fixtureData("codex_usage"), fetchedAt: now)
    try expect(legacy.primary?.windowDuration == 5 * 3600 && legacy.secondary?.windowDuration == 7 * 24 * 3600, "legacy Codex shape falls back to 5h/7d")
}

func testProcessRunnerCapturesExitCodeAndStreams() throws {
    let result = runBlocking {
        await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo out; echo err >&2; exit 3"], timeout: 10)
    }
    try expect(result.exitCode == 3 && !result.succeeded, "exit code is reported: \(result.exitCode)")
    try expect(result.stdout.contains("out") && result.stderr.contains("err"), "both streams captured")
    try expect(result.diagnosticExcerpt() == "err", "excerpt prefers stderr: \(result.diagnosticExcerpt())")
}

func testProcessRunnerDrainsLargeOutputWithoutDeadlock() throws {
    // ~1 MB on stdout: far beyond the 64 KB pipe buffer. If output weren't
    // drained while the child runs, this would block until the timeout.
    let started = Date()
    let result = runBlocking {
        await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "yes x | head -c 1048576; echo tail-marker"],
            timeout: 20,
            outputLimit: 4096
        )
    }
    try expect(result.succeeded && !result.timedOut, "large output completes: exit \(result.exitCode) timedOut \(result.timedOut)")
    try expect(Date().timeIntervalSince(started) < 10, "no pipe-buffer stall")
    try expect(result.stdout.utf8.count <= 4096 && result.stdout.contains("tail-marker"), "only the tail is kept")
}

func testProcessRunnerTimesOutAndReportsLaunchFailure() throws {
    let started = Date()
    let slow = runBlocking {
        await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: 0.5)
    }
    try expect(slow.timedOut && !slow.succeeded, "a hung child is timed out")
    try expect(Date().timeIntervalSince(started) < 8, "timeout actually fires")

    let missing = runBlocking {
        await ProcessRunner.run(executable: URL(fileURLWithPath: "/nonexistent/claudexbar-test"), arguments: [], timeout: 5)
    }
    try expect(missing.launchFailed && !missing.succeeded, "a missing executable is a launch failure, not a hang")
}

func testProcessRunnerExcerptIsSingleLineAndRedacted() throws {
    let result = runBlocking {
        await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo 'line one' >&2; echo 'token sk-ant-api03-SECRETSECRETSECRET' >&2; exit 1"],
            timeout: 10
        )
    }
    let excerpt = result.diagnosticExcerpt()
    try expect(!excerpt.contains("\n") && excerpt.contains("line one | token"), "multi-line stderr is joined: \(excerpt)")
    try expect(!excerpt.contains("SECRETSECRETSECRET"), "secrets are redacted: \(excerpt)")
}

// MARK: - v0.3.1: act on the first observation after a known boundary

func testAutoStartActsOnFirstObservationAfterSleepingThroughReset() throws {
    // Reproduces the night of 2026-09-27: the window ran until 01:40Z, the Mac
    // slept, and only woke for ~45 s about once an hour.
    let store = InMemoryAutoStartStore()
    let starter = SessionAutoStarter(store: store)
    let reset = Date(timeIntervalSince1970: 1_790_476_800) // the running window's end
    let evening = reset.addingTimeInterval(-3 * 3600)

    let running = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 60, resetAt: reset, windowDuration: 5 * 3600),
        secondary: nil,
        fetchedAt: evening
    )
    _ = starter.evaluate(provider: .claude, snapshot: running, now: evening)
    try expect(starter.currentState(provider: .claude).lastKnownResetAt == reset, "a running window's end is remembered")

    // First DarkWake two hours after the reset: one observation, fresh window.
    let dawn = reset.addingTimeInterval(2 * 3600)
    let decision = starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(dawn), now: dawn)
    try expect(decision == .start, "the first fresh observation after a passed boundary anchors immediately: \(decision)")
}

func testAutoStartWithoutPassedBoundaryStillNeedsSeveralSamples() throws {
    let store = InMemoryAutoStartStore()
    let starter = SessionAutoStarter(store: store)
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    // No history at all (fresh install): keep the conservative multi-sample rule.
    try expect(starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(now), now: now) == .skip(reason: .insufficientSamples), "no known boundary -> no shortcut")
    // A known boundary that is still in the future doesn't count either.
    store.setState(AutoStartState(lastKnownResetAt: now.addingTimeInterval(3600)), for: .claude)
    try expect(starter.evaluate(provider: .claude, snapshot: idleClaudeSnapshot(now), now: now) == .skip(reason: .insufficientSamples), "future boundary -> no shortcut")
}

func testAutoStartSlidingProviderUsesPassedBoundaryButNeverStoresSlidingReset() throws {
    let store = InMemoryAutoStartStore()
    let starter = SessionAutoStarter(store: store)
    let boundary = Date(timeIntervalSince1970: 1_790_000_000)
    store.setState(AutoStartState(lastKnownResetAt: boundary), for: .codex)
    let now = boundary.addingTimeInterval(3600)
    let duration: TimeInterval = 5 * 3600
    let fresh = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(duration), windowDuration: duration),
        secondary: nil,
        fetchedAt: now
    )
    try expect(starter.evaluate(provider: .codex, snapshot: fresh, now: now) == .start, "Codex-style fresh window after a passed boundary anchors at once")
    try expect(starter.currentState(provider: .codex).lastKnownResetAt == boundary, "a sliding 'now + length' reset is never stored as a boundary")
}

func testAutoStartStateKeepsLastKnownResetAcrossDecoding() throws {
    let state = AutoStartState(lastKnownResetAt: Date(timeIntervalSince1970: 1_790_000_000))
    let decoded = try JSONDecoder().decode(AutoStartState.self, from: try JSONEncoder().encode(state))
    try expect(decoded.lastKnownResetAt == state.lastKnownResetAt, "boundary survives a relaunch")
}

// MARK: - v0.3.2: a started window at 100% shows its countdown

func testFullButStartedWindowShowsCountdown() throws {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let duration: TimeInterval = 5 * 3600
    // An anchor rounded to 0% used, clock running: 4h51m to go.
    let anchored = UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(4 * 3600 + 51 * 60), windowDuration: duration)
    let shown = UsageFormatter.display(for: anchored, now: now)
    try expect(shown.label == "4h51m" && shown.remainingPercent == 100, "started window shows its countdown: \(shown.label)")
}

func testUnstartedWindowShapesStillShowWindowName() throws {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let duration: TimeInterval = 5 * 3600
    let claudeIdle = UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: nil, windowDuration: duration)
    try expect(UsageFormatter.display(for: claudeIdle, now: now).label == "5h", "Claude idle (null reset) shows the window name")
    let codexIdle = UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(duration - 30), windowDuration: duration)
    try expect(UsageFormatter.display(for: codexIdle, now: now).label == "5h", "Codex idle (reset = now + length) shows the window name")
    let unknownLength = UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(3600))
    try expect(UsageFormatter.display(for: unknownLength, now: now).label == "5h", "unknown duration keeps the old behaviour")
    let partial = UsageWindow(windowLabel: "5h", remainingPercent: 99, resetAt: now.addingTimeInterval(3600), windowDuration: duration)
    try expect(UsageFormatter.display(for: partial, now: now).label == "1h", "partial usage still shows the countdown")
}

// MARK: - v0.3.3: Claude credential sources

private final class StubClaudeReader: ClaudeCredentialReading, @unchecked Sendable {
    private let lock = NSLock()
    private var candidates: [ClaudeCredentialCandidate]
    private(set) var discardCount = 0

    init(_ candidates: [ClaudeCredentialCandidate]) { self.candidates = candidates }

    func readCredentials() throws -> ClaudeCredentials {
        guard let first = credentialCandidates().first else { throw UsageError.missingAuth }
        return first.credentials
    }

    func credentialCandidates() -> [ClaudeCredentialCandidate] {
        lock.withLock { candidates }
    }

    func discardOwnedCredentials() {
        lock.withLock {
            discardCount += 1
            candidates.removeAll { $0.source == .claudexbar }
        }
    }
}

/// Answers by URL path: the token endpoint and the usage endpoint get
/// separate canned responses; every request is recorded.
private final class RoutingHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requests: [URLRequest] = []
    private let refreshStatus: Int
    private let usageStatusByToken: [String: Int]
    private let usageBody: Data

    init(refreshStatus: Int, usageStatusByToken: [String: Int], usageBody: Data) {
        self.refreshStatus = refreshStatus
        self.usageStatusByToken = usageStatusByToken
        self.usageBody = usageBody
    }

    var refreshRequestCount: Int {
        lock.withLock { requests.filter { $0.httpMethod == "POST" }.count }
    }

    var usageTokens: [String] {
        lock.withLock {
            // Usage requests only: a successful read is followed by a profile
            // request (the plan label) with the same credential.
            requests.filter { $0.httpMethod != "POST" && $0.url?.path.hasSuffix("/usage") == true }
                .compactMap { $0.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") }
        }
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        lock.withLock { requests.append(request) }
        if request.httpMethod == "POST" {
            return HTTPResponse(data: Data(#"{"error":"invalid_grant"}"#.utf8), statusCode: refreshStatus)
        }
        if request.url?.path.hasSuffix("/profile") == true {
            return HTTPResponse(data: Data(#"{"organization":{"organization_type":"claude_pro"}}"#.utf8), statusCode: 200)
        }
        let token = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let status = usageStatusByToken[token] ?? 401
        return HTTPResponse(data: status == 200 ? usageBody : Data(), statusCode: status)
    }
}

private let pastMillis = 1_000          // expired long ago
private let futureMillis = Int.max / 2  // far in the future

func testDeadOwnSessionFallsBackToFreshClaudeCodeLogin() throws {
    // Exactly the 2026-10-28 situation: ClaudexBar's own session is expired
    // and its refresh token is rejected, while Claude Code was just re-logged.
    let reader = StubClaudeReader([
        ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "own-old", refreshToken: "own-dead-rt", expiresAt: pastMillis), source: .claudexbar),
        ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "cc-fresh", refreshToken: "cc-rt", expiresAt: futureMillis), source: .claudeCode)
    ])
    let http = RoutingHTTPClient(refreshStatus: 400, usageStatusByToken: ["cc-fresh": 200], usageBody: try fixtureData("claude_usage"))
    let persisted = ResultBox<Int>(); persisted.value = 0
    let provider = ClaudeProvider(credentialReader: reader, httpClient: http, persistRefreshed: { _ in persisted.value! += 1 })

    let result = runBlocking { await provider.fetchUsage() }
    guard case .success = result else { throw TestFailure(description: "expected success via Claude Code login, got \(result)") }
    try expect(http.usageTokens == ["cc-fresh"], "usage was read with Claude Code's fresh token: \(http.usageTokens)")
    try expect(reader.discardCount == 1, "the definitively rejected own session is discarded")
    try expect(persisted.value == 0, "nothing was persisted")

    // Next poll goes straight to Claude Code — no repeated failing refresh.
    _ = runBlocking { await provider.fetchUsage() }
    try expect(http.refreshRequestCount == 1, "the dead refresh token isn't retried every minute")
}

func testClaudeCodeCredentialIsNeverRefreshed() throws {
    // An expired Claude Code token must not be refreshed by ClaudexBar:
    // refreshing rotates the refresh token and logs Claude Code out.
    let reader = StubClaudeReader([
        ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "cc-old", refreshToken: "cc-rt", expiresAt: pastMillis), source: .claudeCode)
    ])
    let http = RoutingHTTPClient(refreshStatus: 200, usageStatusByToken: [:], usageBody: Data())
    let provider = ClaudeProvider(credentialReader: reader, httpClient: http, persistRefreshed: { _ in })
    let result = runBlocking { await provider.fetchUsage() }
    guard case .failure(.authExpired) = result else { throw TestFailure(description: "expected authExpired, got \(result)") }
    try expect(http.refreshRequestCount == 0, "no refresh request is ever made with Claude Code's refresh token")
    try expect(http.requests.isEmpty, "an expired foreign token isn't even sent")
}

func testClaudeCode401DoesNotTriggerRefresh() throws {
    let reader = StubClaudeReader([
        ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "cc-revoked", refreshToken: "cc-rt", expiresAt: futureMillis), source: .claudeCode)
    ])
    let http = RoutingHTTPClient(refreshStatus: 200, usageStatusByToken: ["cc-revoked": 401], usageBody: Data())
    let provider = ClaudeProvider(credentialReader: reader, httpClient: http, persistRefreshed: { _ in })
    let result = runBlocking { await provider.fetchUsage() }
    guard case .failure(.authExpired) = result else { throw TestFailure(description: "expected authExpired, got \(result)") }
    try expect(http.refreshRequestCount == 0, "a 401 on Claude Code's token doesn't refresh it either")
}

// MARK: - v0.4.0: in-app updates

func testUpdateCheckerTargetsTheFork() throws {
    // Upstream's releases lack this fork's patches; offering them as an
    // "update" would silently downgrade users.
    try expect(UpdateChecker.repoSlug == "l0bz1k/claudexbar", "update checks must come from the fork: \(UpdateChecker.repoSlug)")
}

func testUpdateCheckerParsesReleaseWithAssets() throws {
    let json = #"""
    {"tag_name":"v0.4.0","html_url":"https://github.com/l0bz1k/claudexbar/releases/tag/v0.4.0","body":"### Added\n- things",
     "assets":[
      {"name":"ClaudexBar.zip.sha256","browser_download_url":"https://example.com/ClaudexBar.zip.sha256"},
      {"name":"ClaudexBar.zip","browser_download_url":"https://example.com/ClaudexBar.zip"}]}
    """#
    let update = try expectNonNil(UpdateChecker.parseRelease(Data(json.utf8), currentVersion: "0.3.3"), "release parses")
    try expect(update.latest == "0.4.0" && update.isNewer, "v-prefix stripped and newer than 0.3.3")
    try expect(update.zipURL?.absoluteString == "https://example.com/ClaudexBar.zip", "zip asset found by name")
    try expect(update.checksumURL?.absoluteString == "https://example.com/ClaudexBar.zip.sha256", "checksum asset found by name")
    try expect(update.canInstallInPlace && update.notes.contains("things"), "installable, notes kept")

    let bare = #"{"tag_name":"v0.4.0","html_url":"https://x/y"}"#
    let noAssets = try expectNonNil(UpdateChecker.parseRelease(Data(bare.utf8), currentVersion: "0.4.0"), "assetless release parses")
    try expect(!noAssets.canInstallInPlace && !noAssets.isNewer, "no assets -> release page only; same version is not newer")
}

func testUpdateChecksumVerification() throws {
    let data = Data("ClaudexBar archive".utf8)
    // shasum -a 256 of the bytes above
    let digest = "1d6ba51c8b1b2f2c35bdf0cc3cd0f7abf3b3d8db30b7ad91e2b3da8e5ee9e8c4"
    let actual = UpdateCheckerDigest.hex(data)
    try expect(UpdateChecker.matchesSHA256(data, checksumText: "\(actual)  ClaudexBar.zip\n"), "shasum format matches")
    try expect(UpdateChecker.matchesSHA256(data, checksumText: actual.uppercased()), "bare, case-insensitive digest matches")
    try expect(!UpdateChecker.matchesSHA256(data, checksumText: "\(digest)  ClaudexBar.zip"), "a different digest is rejected")
    try expect(!UpdateChecker.matchesSHA256(data, checksumText: "not-a-hash"), "garbage is rejected")
    try expect(!UpdateChecker.matchesSHA256(data, checksumText: ""), "empty is rejected")
}

import CryptoKit
enum UpdateCheckerDigest {
    static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

// MARK: - v0.4.1: CDN block recognition

private let cloudflareBlockPage = Data("""
<html>
  <head>
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <style global>body{font-family:Arial,Helvetica,sans-serif}</style>
  </head>
  <body><h1>Unable to load site</h1><p>Please try again later. If you are using a VPN, try turning it off.</p>
  <p>Check the status page for information on outages.</p><p>[IP:45.141.79.41 | Ray ID:a5191cfb5ea596dd]</p></body>
</html>
""".utf8)

private struct StaticHTTPClient: HTTPClient {
    let status: Int
    let body: Data
    func data(for request: URLRequest) async throws -> HTTPResponse { HTTPResponse(data: body, statusCode: status) }
}

func testEdgeBlockIsRecognisedWithIP() throws {
    let error = try expectNonNil(EdgeBlockDetector.blockError(statusCode: 403, body: cloudflareBlockPage), "block page recognised")
    try expect(error == .blockedByEdge(ip: "45.141.79.41"), "exit IP extracted: \(error)")
    try expect(error.statusLabel == "vpn" && !error.isTransient, "shown as 'vpn', not masked by stale data")
    try expect(error.sanitizedDescription.contains("45.141.79.41"), "log line names the IP")
}

func testEdgeBlockDetectionIsNarrow() throws {
    let json403 = Data(#"{"detail":"Forbidden"}"#.utf8)
    try expect(EdgeBlockDetector.blockError(statusCode: 403, body: json403) == nil, "an API's own JSON 403 is not a CDN block")
    try expect(EdgeBlockDetector.blockError(statusCode: 503, body: cloudflareBlockPage) == nil, "Cloudflare 5xx outage pages are not a block")
    try expect(EdgeBlockDetector.blockError(statusCode: 403, body: Data("<html><body>Forbidden</body></html>".utf8)) == nil, "generic HTML 403 without Cloudflare markers is not a block")
}

func testProvidersReportEdgeBlock() throws {
    let codex = CodexProvider(authReader: StubCodexAuth(accountID: "a"), httpClient: StaticHTTPClient(status: 403, body: cloudflareBlockPage))
    let codexResult = runBlocking { await codex.fetchUsage() }
    guard case .failure(.blockedByEdge(ip: "45.141.79.41")) = codexResult else { throw TestFailure(description: "Codex: expected blockedByEdge, got \(codexResult)") }

    let reader = StubClaudeReader([
        ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "t", refreshToken: nil, expiresAt: futureMillis), source: .claudeCode)
    ])
    let claude = ClaudeProvider(credentialReader: reader, httpClient: StaticHTTPClient(status: 403, body: cloudflareBlockPage), persistRefreshed: { _ in })
    let claudeResult = runBlocking { await claude.fetchUsage() }
    guard case .failure(.blockedByEdge) = claudeResult else { throw TestFailure(description: "Claude: expected blockedByEdge, got \(claudeResult)") }

    let plain = CodexProvider(authReader: StubCodexAuth(accountID: "a"), httpClient: StaticHTTPClient(status: 403, body: Data(#"{"detail":"x"}"#.utf8)))
    let plainResult = runBlocking { await plain.fetchUsage() }
    guard case .failure(.server(statusCode: 403)) = plainResult else { throw TestFailure(description: "plain 403 stays a server error, got \(plainResult)") }
}

// MARK: - v0.4.3: credential sources are read lazily

private final class CountingClaudeReader: ClaudeCredentialReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _claudeCodeReads = 0
    var claudeCodeReads: Int { lock.withLock { _claudeCodeReads } }
    let own: ClaudeCredentials?
    let claudeCode: ClaudeCredentials

    init(own: ClaudeCredentials?, claudeCode: ClaudeCredentials) {
        self.own = own
        self.claudeCode = claudeCode
    }

    func readCredentials() throws -> ClaudeCredentials { throw UsageError.missingAuth }

    func credentialLoaders() -> [ClaudeCredentialLoader] {
        [
            ClaudeCredentialLoader(source: .claudexbar) { [own] in own },
            ClaudeCredentialLoader(source: .claudeCode) { [self] in
                lock.withLock { _claudeCodeReads += 1 }
                return claudeCode
            }
        ]
    }
}

func testWorkingOwnSessionNeverReadsClaudeCodeKeychain() throws {
    // Each read of Claude Code's Keychain item can cost a password prompt
    // (Claude Code rewriting the item resets its access list).
    let reader = CountingClaudeReader(
        own: ClaudeCredentials(accessToken: "own", refreshToken: "rt", expiresAt: futureMillis),
        claudeCode: ClaudeCredentials(accessToken: "cc", refreshToken: nil, expiresAt: futureMillis)
    )
    let http = RoutingHTTPClient(refreshStatus: 200, usageStatusByToken: ["own": 200], usageBody: try fixtureData("claude_usage"))
    let provider = ClaudeProvider(credentialReader: reader, httpClient: http, persistRefreshed: { _ in })
    for _ in 0..<5 {
        guard case .success = runBlocking({ await provider.fetchUsage() }) else { throw TestFailure(description: "own session should succeed") }
    }
    try expect(reader.claudeCodeReads == 0, "Claude Code's credential is never read while the own session works: \(reader.claudeCodeReads)")
}

func testDeadOwnSessionStillFallsBackLazily() throws {
    let reader = CountingClaudeReader(
        own: nil,
        claudeCode: ClaudeCredentials(accessToken: "cc", refreshToken: nil, expiresAt: futureMillis)
    )
    let http = RoutingHTTPClient(refreshStatus: 200, usageStatusByToken: ["cc": 200], usageBody: try fixtureData("claude_usage"))
    let provider = ClaudeProvider(credentialReader: reader, httpClient: http, persistRefreshed: { _ in })
    guard case .success = runBlocking({ await provider.fetchUsage() }) else { throw TestFailure(description: "fallback to Claude Code should succeed") }
    try expect(reader.claudeCodeReads == 1, "Claude Code's credential is read when it's actually needed")
}

// MARK: - v0.5.0: OpenRouter and OpenCode Go

func testOpenRouterParsesQuotaAndCredits() throws {
    // Shape of a real /api/v1/key + /api/v1/credits response (2026-10-30).
    let key = Data(#"{"data":{"limit":null,"limit_remaining":null,"usage":0.0009255,"is_free_tier":false,"free_model_daily_requests":{"used":0,"limit":1000,"remaining":1000}}}"#.utf8)
    let credits = Data(#"{"data":{"total_credits":10,"total_usage":0.0009255}}"#.utf8)
    let now = ISO8601DateFormatter().date(from: "2026-10-30T20:00:00Z")!
    let snapshot = try OpenRouterProvider.parseUsage(key: key, credits: credits, now: now)
    let quota = try expectNonNil(snapshot.primary, "free-model quota window")
    try expect(quota.remainingPercent == 100 && quota.windowLabel == "1d", "1000/1000 free requests left")
    try expect(quota.resetAt == ISO8601DateFormatter().date(from: "2026-10-31T00:00:00Z"), "free quota resets at 00:00 UTC")
    let balance = try expectNonNil(snapshot.secondary, "credit balance window")
    try expect(balance.windowLabel == "$10.00" && balance.remainingPercent == 99, "balance label and share: \(balance.windowLabel) \(balance.remainingPercent)")
}

func testOpenRouterPrefersKeyLimitAndPartialQuota() throws {
    let key = Data(#"{"data":{"limit":20,"limit_remaining":5,"usage":15,"free_model_daily_requests":{"used":30,"limit":50,"remaining":20}}}"#.utf8)
    let snapshot = try OpenRouterProvider.parseUsage(key: key, credits: nil, now: Date())
    try expect(snapshot.primary?.remainingPercent == 40, "20 of 50 free requests left")
    try expect(snapshot.secondary?.remainingPercent == 25 && snapshot.secondary?.windowLabel == "$5.00", "a key spending limit wins over the account balance")
    try expect((try? OpenRouterProvider.parseUsage(key: Data("{}".utf8), credits: nil, now: Date())) == nil, "garbage is a decoding error")
}

func testOpenCodeGoParsesDocumentedShape() throws {
    let body = Data(#"""
    {"usage":{"rolling":{"percent":12,"resetsAt":"2026-10-30T22:00:00Z"},
              "weekly":{"percent":8,"resetsAt":null},
              "monthly":{"percent":35,"resetsAt":"2026-11-01T00:00:00Z"}}}
    """#.utf8)
    let snapshot = try OpenCodeGoProvider.parseUsage(body, now: Date())
    try expect(snapshot.primary?.remainingPercent == 88 && snapshot.primary?.windowLabel == "5h", "rolling 5h window, percent is the share used")
    try expect(snapshot.secondary?.windowLabel == "30d" && snapshot.secondary?.remainingPercent == 65, "the tighter of weekly/monthly takes the second column")
    try expect(snapshot.extraWindows.map(\.windowLabel) == ["7d"], "the other long window goes to the tooltip")
    try expect(snapshot.primary?.resetAt == ISO8601DateFormatter().date(from: "2026-10-30T22:00:00Z"), "reset parsed")
}

func testOpenCodeGoToleratesAlternateShapes() throws {
    let capitalised = Data(#"{"Usage":{"rolling":{"percent":50,"resetsAt":null},"weekly":{"percent":10,"resetsAt":null}}}"#.utf8)
    let a = try OpenCodeGoProvider.parseUsage(capitalised, now: Date())
    try expect(a.primary?.remainingPercent == 50 && a.secondary?.windowLabel == "7d", "capitalised root key")

    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let flat = Data(#"{"rollingUsage":{"percent":20,"resetInSec":3600},"monthlyUsage":{"usagePercent":4}}"#.utf8)
    let b = try OpenCodeGoProvider.parseUsage(flat, now: now)
    try expect(b.primary?.resetAt == now.addingTimeInterval(3600), "second-based reset field")
    try expect(b.secondary?.remainingPercent == 96 && b.secondary?.windowLabel == "30d", "flat *Usage keys")
    try expect((try? OpenCodeGoProvider.parseUsage(Data(#"{"usage":{}}"#.utf8), now: now)) == nil, "no windows is a decoding error")
}

func testOpencodeKeyReaderAndDefaults() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claudexbar-oc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let auth = dir.appendingPathComponent("auth.json")
    try Data(#"{"openrouter":{"type":"api","key":" sk-or-file "}}"#.utf8).write(to: auth)

    let fromFile = OpencodeKeyReader(authURL: auth, environment: [:])
    try expect(fromFile.key(provider: "openrouter", environmentVariable: "OPENROUTER_API_KEY") == "sk-or-file", "key read from opencode's auth.json, trimmed")
    try expect(fromFile.key(provider: "opencode-go", environmentVariable: "OPENCODE_API_KEY") == nil, "absent provider -> nil")
    let fromEnv = OpencodeKeyReader(authURL: auth, environment: ["OPENROUTER_API_KEY": "sk-or-env"])
    try expect(fromEnv.key(provider: "openrouter", environmentVariable: "OPENROUTER_API_KEY") == "sk-or-env", "environment variable wins")

    try expect(!ProviderID.openrouter.enabledByDefault && !ProviderID.opencodeGo.enabledByDefault, "API-key providers are opt-in")
    try expect(ProviderID(rawValue: "opencode-go") == .opencodeGo, "stable raw value for settings")
}

func testOpenCodeGoHTTPOutcomes() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claudexbar-oc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let auth = dir.appendingPathComponent("auth.json")
    try Data(#"{"opencode-go":{"type":"api","key":"sk-go"}}"#.utf8).write(to: auth)
    let reader = OpencodeKeyReader(authURL: auth, environment: [:])

    let unauthorized = OpenCodeGoProvider(keyReader: reader, httpClient: StaticHTTPClient(status: 401, body: Data()))
    guard case .failure(.authExpired) = runBlocking({ await unauthorized.fetchUsage() }) else { throw TestFailure(description: "401 -> authExpired") }

    let noKey = OpenCodeGoProvider(keyReader: OpencodeKeyReader(authURL: dir.appendingPathComponent("none.json"), environment: [:]), httpClient: StaticHTTPClient(status: 200, body: Data()))
    guard case .failure(.missingAuth) = runBlocking({ await noKey.fetchUsage() }) else { throw TestFailure(description: "no key -> missingAuth") }
}

// MARK: - v0.5.1: OpenCode Free, opencode version, aligned menu

/// The real refusal opencode stored on 2026-10-30 (trimmed).
private let realFreeTierRefusal = #"""
{"role":"assistant","providerID":"opencode","modelID":"flint-40b-free","time":{"created":1793365969598,"completed":1793366137246},
 "error":{"name":"APIError","data":{"message":"Free usage limit reached. Free models work in OpenCode (https://opencode.ai); subscribe to OpenCode Go to keep going: https://opencode.ai/go",
  "statusCode":429,"isRetryable":true,"responseHeaders":{"date":"Fri, 30 Oct 2026 13:15:37 GMT","retry-after":"42127"}}}}
"""#

func testOpencodeCLIVersionAndCapabilities() throws {
    try expect(ProviderID.opencodeFree.hasCLI && !ProviderID.opencodeFree.isCodingCLI, "opencode shows a version but gets no auto-start/auto-update")
    try expect(!ProviderID.openrouter.hasCLI && !ProviderID.opencodeFree.enabledByDefault, "API rows carry no CLI; OpenCode Free is opt-in")
    let release = Data(#"{"tag_name":"v2.2.3"}"#.utf8)
    try expect(CLIVersionParser.latestVersion(provider: .opencodeFree, from: release) == "2.2.3", "opencode latest version from its GitHub release")
}

// MARK: - v0.6.1: CLI update selection

func testCLIUpdateSelectionDefaults() throws {
    let cliProviders = ProviderID.allCases.filter(\.hasCLI)
    try expect(cliProviders == [.codex, .claude, .opencodeFree], "three CLIs can be updated: \(cliProviders)")
    // Defaults: Codex and Claude Code on, opencode off (major-version jumps).
    let defaultsOn = cliProviders.filter(\.isCodingCLI)
    try expect(defaultsOn == [.codex, .claude], "auto-update defaults to Codex and Claude Code only")
    try expect(ProviderID.opencodeFree.cliName == "opencode" && ProviderID.claude.cliName == "Claude Code", "CLI names in the menu")
}

// MARK: - v0.7.0: AI Golden Hour

private var moscow: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Europe/Moscow")!
    return c
}

private func msk(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    moscow.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
}

func testGoldenHourDecisions() throws {
    let golden = GoldenHour(hour: 14, minute: 0)
    let five: TimeInterval = 5 * 3600
    func decide(_ now: Date) -> GoldenHourPlanner.Decision {
        GoldenHourPlanner.decide(golden: golden, windowDuration: five, now: now, calendar: moscow)
    }
    try expect(decide(msk(2, 3)) == .anchorNow, "03:00 window ends 08:00, before the 09:00 anchor: runs as usual")
    try expect(decide(msk(2, 7, 30)) == .holdUntil(msk(2, 9)), "07:30 window would still run at 09:00: hold until 09:00")
    try expect(decide(msk(2, 8)) == .holdUntil(msk(2, 9)), "08:00 would end 13:00, past 09:00: hold")
    try expect(decide(msk(2, 9, 1)) == .anchorNow, "at the anchor time: anchor")
    try expect(decide(msk(2, 11)) == .anchorNow, "late (Mac slept through 09:00): anchor right away")
    let plan = GoldenHourPlanner.anchorTime(golden, windowDuration: five, after: msk(2, 9, 1), calendar: moscow)
    try expect(plan.anchor == msk(2, 9) && plan.reset == msk(2, 14), "anchor 09:00 → reset 14:00")
    try expect(GoldenHourPlanner.nextGoldenTime(GoldenHour(hour: 0, minute: 30), after: msk(2, 23), calendar: moscow) == msk(3, 0, 30), "golden time across midnight")
}

/// Greedy chain of windows from an evening until the next golden time: every
/// window that fits runs as usual, and the last one resets exactly at golden.
private func simulateChain(golden: GoldenHour, window: TimeInterval, from start: Date) -> (resets: [Date], holds: Int) {
    var now = start
    var resets: [Date] = []
    var holds = 0
    let target = GoldenHourPlanner.nextGoldenTime(golden, after: start.addingTimeInterval(window), calendar: moscow)
    while now < target {
        switch GoldenHourPlanner.decide(golden: golden, windowDuration: window, now: now, calendar: moscow) {
        case .anchorNow:
            now = now.addingTimeInterval(window) // the window runs, then resets
            resets.append(now)
        case .holdUntil(let anchor):
            holds += 1
            now = anchor
        }
    }
    return (resets, holds)
}

func testGoldenHourChainHitsTargetWithoutSkippingWindows() throws {
    let golden = GoldenHour(hour: 14, minute: 0)
    let five = simulateChain(golden: golden, window: 5 * 3600, from: msk(1, 15))
    try expect(five.resets.last == msk(2, 14), "5 h windows: last reset lands on 14:00: \(five.resets)")
    try expect(five.resets.count == 4 && five.holds == 1, "resets 20→01→06, one hold until 09:00, then 14:00 (\(five.resets.count) resets, \(five.holds) hold)")

    // A future provider with 3-hour windows gets the same treatment.
    let three = simulateChain(golden: golden, window: 3 * 3600, from: msk(1, 15))
    try expect(three.resets.last == msk(2, 14), "3 h windows: last reset lands on 14:00: \(three.resets)")
    try expect(three.holds == 1, "only the window that can't fit is held")
}

func testGoldenHourMissDetection() throws {
    let golden = GoldenHour(hour: 14, minute: 0)
    let five: TimeInterval = 5 * 3600
    try expect(GoldenHourPlanner.isMissed(golden: golden, windowDuration: five, runningWindowResetsAt: msk(2, 12, 30), now: msk(2, 9, 30), calendar: moscow), "window running at 09:30 resetting 12:30: today is missed")
    try expect(!GoldenHourPlanner.isMissed(golden: golden, windowDuration: five, runningWindowResetsAt: msk(2, 14, 5), now: msk(2, 9, 30), calendar: moscow), "resetting within 10 min of 14:00 counts as on target")
    try expect(!GoldenHourPlanner.isMissed(golden: golden, windowDuration: five, runningWindowResetsAt: msk(2, 12, 30), now: msk(2, 8), calendar: moscow), "before the anchor time nothing is missed yet")
    try expect(GoldenHour(minutesSinceMidnight: 14 * 60 + 5).label == "14:05" && GoldenHour(minutesSinceMidnight: -10).label == "23:50", "time-of-day storage")
}

func testAutoStartCapsFollowWindowLength() throws {
    func starter(lastAttempt: Date) -> SessionAutoStarter {
        let store = InMemoryAutoStartStore()
        store.setState(AutoStartState(lastAttemptAt: lastAttempt, attemptsInLast24h: [lastAttempt]), for: .claude)
        return SessionAutoStarter(store: store)
    }
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    let now = t0.addingTimeInterval(2 * 3600 + 55 * 60)
    func idle(_ duration: TimeInterval) -> UsageSnapshot {
        UsageSnapshot(primary: UsageWindow(windowLabel: "w", remainingPercent: 100, resetAt: nil, windowDuration: duration), secondary: nil, fetchedAt: now)
    }
    try expect(starter(lastAttempt: t0).evaluate(provider: .claude, snapshot: idle(3 * 3600), now: now, highConfidence: true) == .start, "3 h window: the next one may start ~3 h later")
    try expect(starter(lastAttempt: t0).evaluate(provider: .claude, snapshot: idle(5 * 3600), now: now, highConfidence: true) == .skip(reason: .cooldown), "5 h window keeps its ~5 h cooldown")
}

func testProvidersListAlphabetically() throws {
    try expect(ProviderID.displayOrder == [.claude, .codex, .opencodeFree, .opencodeGo, .openrouter],
               "menus list providers alphabetically: \(ProviderID.displayOrder.map(\.displayName))")
}

// MARK: - v0.7.3: OpenCode Free blocks seen in opencode's log

private let realOpencodeLogTail = """
timestamp=2026-10-31T14:23:31.331Z level=INFO run=835078d2 message=stream providerID=opencode modelID=deepseek-v4.1-flash-free session.id=ses_x small=false agent=build mode=primary
timestamp=2026-10-31T14:23:32.208Z level=ERROR run=835078d2 message="stream error" providerID=opencode modelID=deepseek-v4.1-flash-free session.id=ses_x small=false agent=build mode=primary error.error="AI_APICallError: Free usage limit reached. Free models work in OpenCode
timestamp=2026-10-31T14:23:38.965Z level=ERROR run=835078d2 message="stream error" providerID=opencode modelID=deepseek-v4.1-flash-free session.id=ses_x small=true agent=title mode=primary error.error="AI_RetryError: Failed after 3 attempts. Last error: Free usage limit reac
timestamp=2026-10-31T14:30:00.000Z level=ERROR run=1 message="stream error" providerID=openrouter modelID=x error.error="Free usage limit reached elsewhere"
timestamp=2026-10-31T14:31:00.000Z level=INFO run=1 message="unrelated"
"""

// MARK: - v0.8.0: banked rate-limit resets

/// The real Codex responses captured on 2026-11-01 (identifiers removed).
private let realCodexUsageWithResets = Data(#"""
{"plan_type":"go","rate_limit":{"allowed":true,"limit_reached":false,
 "primary_window":{"used_percent":0,"limit_window_seconds":2592000,"reset_after_seconds":2592000,"reset_at":1796146731},
 "secondary_window":null},
 "rate_limit_reset_credits":{"available_count":2,"applicable_available_count":0}}
"""#.utf8)

private let realCodexResetDetails = Data(#"""
{"credits":[
  {"reset_type":"codex_rate_limits","is_supported_by_plan":true,"status":"available",
   "granted_at":"2026-10-07T20:44:02.587718Z","expires_at":"2026-11-06T20:44:02.587718Z",
   "title":"Full reset (Monthly)","description":"Thanks for using Codex!"},
  {"reset_type":"codex_rate_limits","is_supported_by_plan":true,"status":"redeemed",
   "expires_at":"2026-10-20T00:00:00Z","title":"Used one"},
  {"reset_type":"codex_rate_limits","is_supported_by_plan":true,"status":"available",
   "granted_at":"2026-10-31T17:53:09.490520Z","expires_at":"2026-11-30T17:53:09.490520Z",
   "title":"Full reset (Monthly)"}],
 "available_count":2,"total_earned_count":0}
"""#.utf8)

func testCodexBankedResetParsing() throws {
    try expect(BankedResetParser.codexCount(realCodexUsageWithResets) == 2, "count from the usage response")
    let items = try expectNonNil(BankedResetParser.codexDetails(realCodexResetDetails), "details parse")
    try expect(items.count == 2, "only available resets, redeemed one dropped")
    let first = try expectNonNil(items[0].expiresAt, "microsecond expiry parses")
    try expect(abs(first.timeIntervalSince(ISO8601DateFormatter().date(from: "2026-11-06T20:44:02Z")!) - 0.587718) < 0.001, "exact expiry: \(first)")
    try expect(items[0].title == "Full reset (Monthly)", "title kept")
    let summary = UsageFormatter.resetsSummary(BankedResets(count: 2, items: items), timeZone: TimeZone(identifier: "UTC")!)
    try expect(summary == "2 resets · until 6 Nov 20:44, 30 Nov 17:53", "menu line: \(summary)")
    try expect(BankedResetParser.codexCount(Data(#"{"plan_type":"go"}"#.utf8)) == nil, "no block -> nothing")
}

func testClaudeBankedResetParsing() throws {
    let launch = Data(#"""
    {"five_hour":{"utilization":2,"resets_at":"2026-09-24T17:49:59Z"},
     "cedar_ember":{"eligible":true,"ineligible_reason":null,"grants":[
       {"id":"a-redemption-handle","label":"Claude Opus 5.5 launch: one usage-limit reset","resets_total":1,"resets_left":1,
        "starts_at":"2026-09-22T16:00:00+00:00","ends_at":"2026-10-22T16:00:00+00:00","paused":false,"usable_now":true},
       {"id":"x","label":"paused","resets_left":1,"paused":true,"usable_now":true},
       {"id":"y","label":"spent","resets_left":0,"paused":false,"usable_now":true}]}}
    """#.utf8)
    let resets = try expectNonNil(BankedResetParser.claude(launch), "cedar_ember parses")
    try expect(resets.count == 1 && resets.items.count == 1, "paused and spent grants don't count")
    try expect(resets.nextExpiry == ISO8601DateFormatter().date(from: "2026-10-22T16:00:00Z"), "+00:00 expiry parses")
    try expect(resets.items[0].usableNow == true, "usable flag kept")
    try expect(BankedResetParser.claude(Data(#"{"cedar_ember":{"eligible":false,"ineligible_reason":"surface","grants":[{"resets_left":1,"ends_at":"2026-10-22T16:00:00Z"}]}}"#.utf8)) == nil, "ineligible -> nothing")
    try expect(BankedResetParser.claude(Data(#"{"cedar_ember":null}"#.utf8)) == nil, "null -> nothing")
}

/// Routes by URL path and counts requests per path.
private final class PathRoutingHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private let routes: [String: Data]
    private(set) var hits: [String: Int] = [:]
    private(set) var urls: [URL] = []
    init(_ routes: [String: Data]) { self.routes = routes }
    func count(_ path: String) -> Int { lock.withLock { hits[path, default: 0] } }
    var allURLs: [URL] { lock.withLock { urls } }
    func data(for request: URLRequest) async throws -> HTTPResponse {
        let url = request.url!
        lock.withLock { hits[url.path, default: 0] += 1; urls.append(url) }
        guard let body = routes[url.path] else { return HTTPResponse(data: Data(), statusCode: 404) }
        return HTTPResponse(data: body, statusCode: 200)
    }
}

func testCodexProviderAttachesResetsAndCachesDetails() throws {
    let http = PathRoutingHTTPClient([
        "/backend-api/wham/usage": realCodexUsageWithResets,
        "/backend-api/wham/rate-limit-reset-credits": realCodexResetDetails
    ])
    let provider = CodexProvider(authReader: StubCodexAuth(accountID: "a"), httpClient: http)
    guard case .success(let first) = runBlocking({ await provider.fetchUsage() }) else { throw TestFailure(description: "first fetch") }
    try expect(first.resets?.count == 2 && first.resets?.items.count == 2, "resets attached to the snapshot")
    try expect(first.primary?.windowLabel == "30d" || first.secondary?.windowLabel == "30d", "usage itself unchanged")
    _ = runBlocking { await provider.fetchUsage() }
    try expect(http.count("/backend-api/wham/rate-limit-reset-credits") == 1, "details are cached, not re-fetched every poll")
    try expect(http.count("/backend-api/wham/usage") == 2, "usage still polled each time")
}

func testClaudeRequestAsksForBankedResets() throws {
    let usage = Data(#"{"five_hour":{"utilization":10,"resets_at":"2026-11-01T20:00:00Z"},"seven_day":{"utilization":5,"resets_at":"2026-11-05T20:00:00Z"},"cedar_ember":{"eligible":true,"grants":[{"label":"g","resets_left":2,"ends_at":"2026-11-20T00:00:00Z","usable_now":true,"paused":false}]}}"#.utf8)
    let http = PathRoutingHTTPClient(["/api/oauth/usage": usage])
    let reader = StubClaudeReader([ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "t", refreshToken: nil, expiresAt: futureMillis), source: .claudeCode)])
    let provider = ClaudeProvider(credentialReader: reader, httpClient: http, persistRefreshed: { _ in })
    guard case .success(let snapshot) = runBlocking({ await provider.fetchUsage() }) else { throw TestFailure(description: "claude fetch") }
    try expect(http.allURLs.first?.query == "cedar_ember=1", "usage request asks for banked resets: \(String(describing: http.allURLs.first))")
    try expect(snapshot.resets?.count == 2, "two resets from one grant")
    try expect(snapshot.primary != nil, "usage itself unchanged")
}

// MARK: - v0.8.1: Claude included credit, opencode same-major updates

func testClaudeIncludedCreditFromRealResponse() throws {
    // Block as the API returned it on 2026-11-01 ("Included credit $100, expires Nov 5 10:59 GMT+3").
    let usage = Data(#"""
    {"five_hour":{"utilization":3,"resets_at":"2026-11-01T22:00:00+00:00"},
     "iguana_necktie":{"utilization":0.0,"resets_at":"2026-11-05T07:59:00+00:00","limit_dollars":100,"used_dollars":0.0,"remaining_dollars":100.0,"locked_reason":null},
     "cedar_ember":{"eligible":false,"ineligible_reason":"surface","grants":[]}}
    """#.utf8)
    let credit = try expectNonNil(BankedResetParser.claudeIncludedCredit(usage), "credit parses")
    try expect(credit.remaining == 100 && credit.total == 100, "amounts")
    try expect(credit.expiresAt == ISO8601DateFormatter().date(from: "2026-11-05T07:59:00Z"), "expiry = 10:59 Moscow")
    let utc = TimeZone(identifier: "UTC")!
    try expect(UsageFormatter.creditSummary(credit, timeZone: utc) == "$100 credit · until 5 Nov 07:59", UsageFormatter.creditSummary(credit, timeZone: utc))
    try expect(UsageFormatter.creditSummary(IncludedCredit(remaining: 62.5, total: 100, expiresAt: nil)) == "$62.50 of $100 credit", "partly spent")
    try expect(BankedResetParser.claude(usage) == nil, "ineligible banked-reset block shows nothing")

    let spent = Data(#"{"iguana_necktie":{"limit_dollars":100,"used_dollars":100,"remaining_dollars":0,"resets_at":"2026-11-05T07:59:00Z"}}"#.utf8)
    try expect(BankedResetParser.claudeIncludedCredit(spent) == nil, "fully spent credit is not shown")
    let locked = Data(#"{"iguana_necktie":{"limit_dollars":100,"remaining_dollars":100,"locked_reason":"plan"}}"#.utf8)
    try expect(BankedResetParser.claudeIncludedCredit(locked) == nil, "a locked credit is not shown")
    try expect(BankedResetParser.claudeIncludedCredit(Data("{}".utf8)) == nil, "absent block -> nothing")
}

func testOpencodeUpdatesStayInInstalledMajor() throws {
    let releases = Data(#"""
    [{"tag_name":"v2.2.5"},{"tag_name":"v2.2.4"},{"tag_name":"process-daemon-v0.4.0"},
     {"tag_name":"v1.20.0-beta.1","prerelease":true},{"tag_name":"v1.19.9","draft":true},
     {"tag_name":"v1.19.5"},{"tag_name":"v2.2.0"},{"tag_name":"v1.19.4"}]
    """#.utf8)
    try expect(CLIVersionParser.newestRelease(from: releases, sameMajorAs: "1.19.4") == "1.19.5", "a 1.x install compares against 1.x only")
    try expect(CLIVersionParser.newestRelease(from: releases, sameMajorAs: "1.19.5") == "1.19.5", "1.19.5 is current on the 1.x line")
    try expect(CLIVersionParser.newestRelease(from: releases, sameMajorAs: "2.2.3") == "2.2.5", "a 2.x install compares against 2.x")
    try expect(CLIVersionParser.newestRelease(from: releases, sameMajorAs: nil) == "2.2.5", "unknown install: newest overall")
    let snapshot = CLIUpdateSnapshot(installed: [.opencodeFree: "1.19.5"], latest: [.opencodeFree: "1.19.5"])
    try expect(!snapshot.hasUpdate(for: .opencodeFree), "badge stays green on the newest 1.x")
}

// MARK: - v0.8.2: plan labels, hidden key-less providers

func testPlanLabels() throws {
    try expect(PlanLabels.codex(fromUsage: realCodexUsageWithResets) == "Go", "Codex plan_type go -> Go")
    try expect(PlanLabels.codex("prolite") == "Pro Lite" && PlanLabels.codex("plus") == "Plus" && PlanLabels.codex("unknown") == nil, "Codex labels")
    try expect(PlanLabels.claude(organizationType: "claude_pro", rateLimitTier: "default_claude_ai") == "Pro", "Claude Pro")
    try expect(PlanLabels.claude(organizationType: "claude_max", rateLimitTier: "default_claude_max_5x") == "Max 5x", "Max 5x")
    try expect(PlanLabels.claude(organizationType: "claude_max", rateLimitTier: "default_claude_max_20x") == "Max 20x", "Max 20x")
    try expect(PlanLabels.claude(organizationType: nil, rateLimitTier: nil, hasPro: true) == "Pro", "account flags as fallback")
    let profile = Data(#"{"account":{"uuid":"a","has_claude_pro":true,"has_claude_max":false},"organization":{"uuid":"o","organization_type":"claude_pro","rate_limit_tier":"default_claude_ai","billing_type":"stripe_subscription"}}"#.utf8)
    try expect(PlanLabels.claude(fromProfile: profile) == "Pro", "profile response")
}

func testProvidersCarryPlanLabels() throws {
    let codexHTTP = PathRoutingHTTPClient(["/backend-api/wham/usage": realCodexUsageWithResets, "/backend-api/wham/rate-limit-reset-credits": realCodexResetDetails])
    guard case .success(let codex) = runBlocking({ await CodexProvider(authReader: StubCodexAuth(accountID: "a"), httpClient: codexHTTP).fetchUsage() }) else { throw TestFailure(description: "codex") }
    try expect(codex.plan == "Go", "Codex snapshot carries its plan")

    let usage = Data(#"{"five_hour":{"utilization":10,"resets_at":"2026-11-02T20:00:00Z"},"seven_day":{"utilization":5,"resets_at":"2026-11-05T20:00:00Z"}}"#.utf8)
    let profile = Data(#"{"organization":{"organization_type":"claude_max","rate_limit_tier":"default_claude_max_5x"}}"#.utf8)
    let http = PathRoutingHTTPClient(["/api/oauth/usage": usage, "/api/oauth/profile": profile])
    let reader = StubClaudeReader([ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "t", refreshToken: nil, expiresAt: futureMillis), source: .claudeCode)])
    let claude = ClaudeProvider(credentialReader: reader, httpClient: http, persistRefreshed: { _ in })
    guard case .success(let first) = runBlocking({ await claude.fetchUsage() }) else { throw TestFailure(description: "claude") }
    try expect(first.plan == "Max 5x", "Claude plan from the profile: \(String(describing: first.plan))")
    _ = runBlocking { await claude.fetchUsage() }
    try expect(http.count("/api/oauth/profile") == 1, "profile is cached, not fetched every poll")
}

// MARK: - v0.9.0: OpenCode Free availability check

private let realFreeCatalog = """
opencode/beam-free
opencode/claude-sonnet-5-5
opencode/crouton-alpha-free
opencode/deepseek-v4.1-flash-free
opencode/flint-40b-free
some warning line
opencode/glm-5.3-flash-free
"""

func testProbeCatalogAndModelChoice() throws {
    let catalog = OpencodeFreeProbe.freeModels(fromCatalog: realFreeCatalog)
    try expect(catalog == ["beam-free", "crouton-alpha-free", "deepseek-v4.1-flash-free", "flint-40b-free", "glm-5.3-flash-free"], "only free models of the opencode provider: \(catalog)")
    try expect(OpencodeFreeProbe.chooseModel(recent: ["flint-40b-free"], catalog: catalog, unavailable: []) == "flint-40b-free", "the user's own recent model first")
    try expect(OpencodeFreeProbe.chooseModel(recent: ["gone-free", "deepseek-v4.1-flash-free"], catalog: catalog, unavailable: []) == "deepseek-v4.1-flash-free", "a model no longer in the catalog is skipped")
    try expect(OpencodeFreeProbe.chooseModel(recent: ["flint-40b-free"], catalog: catalog, unavailable: ["flint-40b-free"]) == "beam-free", "a model the server said is gone is skipped for the catalog's first")
    try expect(OpencodeFreeProbe.chooseModel(recent: [], catalog: catalog, unavailable: []) == "beam-free", "no history: any free model from the catalog")
    try expect(OpencodeFreeProbe.chooseModel(recent: ["flint-40b-free"], catalog: [], unavailable: []) == "flint-40b-free", "no catalog available: the user's recent model")
    try expect(OpencodeFreeProbe.chooseModel(recent: [], catalog: [], unavailable: []) == nil, "nothing to ask")
}

func testProbeOutcomeClassification() throws {
    // The probe's own log line from 2026-11-04 (truncated by opencode).
    let refused = #"timestamp=2026-11-04T07:11:26.410Z level=ERROR run=0bdb46fd message="stream error" providerID=opencode modelID=deepseek-v4.1-flash-free session.id=ses_x small=false agent=build mode=primary error.error="AI_APICallError: Free usage limi"#
    try expect(OpencodeFreeProbe.logHasVerdict(refused), "a refusal in the log stops opencode's retries")
    try expect(OpencodeFreeProbe.classify(newLog: refused, stdout: "", exitCode: 15) == .blocked, "refused -> blocked")
    try expect(OpencodeFreeProbe.classify(newLog: "error ProviderModelNotFoundError: x", stdout: "", exitCode: 1) == .modelMissing, "model gone")
    try expect(OpencodeFreeProbe.classify(newLog: "message=stream ...", stdout: "ready\n", exitCode: 0) == .ready, "answered -> ready")
    try expect(OpencodeFreeProbe.classify(newLog: "", stdout: "", exitCode: 15) == .inconclusive, "timeout / network -> can't tell")
}

func testProbeSchedule() throws {
    let t = Date(timeIntervalSince1970: 1_793_000_000)
    try expect(OpencodeFreeProbe.nextCheck(lastRefusal: t, lastCheck: nil, inconclusiveStreak: 0) == t.addingTimeInterval(3600), "an hour after the latest refusal")
    try expect(OpencodeFreeProbe.nextCheck(lastRefusal: t, lastCheck: t.addingTimeInterval(600), inconclusiveStreak: 0) == t.addingTimeInterval(4200), "an hour after the latest of refusal/check")
    try expect(OpencodeFreeProbe.nextCheck(lastRefusal: nil, lastCheck: t, inconclusiveStreak: 1) == t.addingTimeInterval(900), "couldn't tell: again in 15 min")
    try expect(OpencodeFreeProbe.nextCheck(lastRefusal: nil, lastCheck: t, inconclusiveStreak: 0) == t.addingTimeInterval(3 * 3600), "ready: confirmed every 3 hours (a successful check costs quota)")
    try expect(OpencodeFreeProbe.nextCheck(lastRefusal: t, lastCheck: t, inconclusiveStreak: 3) == t.addingTimeInterval(3600), "backoff capped at an hour while refused")
    try expect(OpencodeFreeProbe.nextCheck(lastRefusal: nil, lastCheck: nil, inconclusiveStreak: 0) < t, "never checked: due now")
    try expect(OpencodeFreeProbe.nextCheck(lastRefusal: nil, lastCheck: t, lastAnswer: t.addingTimeInterval(1800), inconclusiveStreak: 0) == t.addingTimeInterval(1800 + 3 * 3600), "your own answer postpones the check: nothing sent while in use")
    try expect(OpencodeFreeProbe.nextCheck(lastRefusal: nil, lastCheck: t.addingTimeInterval(-11000), lastAnswer: t.addingTimeInterval(-11000), inconclusiveStreak: 0) < t, "a 'ready' older than 3 hours is due for a check")
}

func testProcessRunnerStopsOnCondition() throws {
    let flag = FileManager.default.temporaryDirectory.appendingPathComponent("cxb-stop-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: flag) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 1) { FileManager.default.createFile(atPath: flag.path, contents: Data()) }
    let started = Date()
    let path = flag.path
    let result = runBlocking {
        await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: 60,
                                stopWhen: { FileManager.default.fileExists(atPath: path) })
    }
    try expect(Date().timeIntervalSince(started) < 10, "stopped as soon as the condition held")
    try expect(!result.timedOut, "stopping early is not a timeout")
}

// MARK: - v0.9.1: OpenCode Free per model

private func iso(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

func testOpenCodeFreeResetFromRealRefusal() throws {
    let reset = try expectNonNil(OpenCodeFreeProvider.resetDate(fromRefusal: realFreeTierRefusal), "reset computed")
    try expect(reset == iso("2026-10-31T00:57:44Z"), "Date header + Retry-After: \(reset)")
    let entry = OpenCodeFreeProvider.ModelEvidence(lastRefusal: iso("2026-10-30T13:12:49Z"), resetAt: reset)
    let during = OpenCodeFreeProvider.snapshot(evidence: .init(currentModel: "flint-40b-free", models: ["flint-40b-free": entry]), now: iso("2026-10-30T20:21:00Z"))
    try expect(during.primary?.remainingPercent == 0 && during.primary?.resetAt == reset, "blocked: 0% with a countdown")
    try expect(UsageFormatter.metricDisplay(for: during.primary, unavailableLabel: "free", now: iso("2026-10-30T20:21:00Z")).label == "4h36m", "tray counts down to the reset")
    let after = OpenCodeFreeProvider.snapshot(evidence: .init(currentModel: "flint-40b-free", models: ["flint-40b-free": entry]), now: iso("2026-10-31T01:00:00Z"))
    try expect(after.primary?.displayValue == "ready", "after the server's reset time: ready")
    try expect(OpenCodeFreeProvider.snapshot(evidence: .init(currentModel: nil, models: [:]), now: Date()).primary?.displayValue == "ready", "never refused: ready")
}

func testOpenCodeFreeLimitsArePerModel() throws {
    // 2026-11-04: deepseek refused at 10:11 MSK, flint answered at 10:25 with nothing in between.
    let models: [String: OpenCodeFreeProvider.ModelEvidence] = [
        "deepseek-v4.1-flash-free": .init(lastRefusal: iso("2026-11-04T07:11:26Z")),
        "flint-40b-free": .init(lastRefusal: iso("2026-11-04T00:48:05Z"), lastAnswer: iso("2026-11-04T07:25:20Z")),
    ]
    let now = iso("2026-11-04T07:30:00Z")
    let onFlint = OpenCodeFreeProvider.snapshot(evidence: .init(currentModel: "flint-40b-free", models: models), now: now)
    try expect(onFlint.primary?.displayValue == "ready", "flint answered after its own refusal: ready")
    try expect(onFlint.extraWindows.count == 1 && onFlint.extraWindows[0].displayValue == "blocked"
               && onFlint.extraWindows[0].title?.hasPrefix("deepseek-v4.1-flash-free") == true, "deepseek's block goes to the tooltip")
    let onDeepseek = OpenCodeFreeProvider.snapshot(evidence: .init(currentModel: "deepseek-v4.1-flash-free", models: models), now: now)
    try expect(onDeepseek.primary?.remainingPercent == 0 && onDeepseek.primary?.displayValue == nil, "flint's answer doesn't clear deepseek's refusal")
}

func testOpenCodeFreeStateAges() throws {
    let refused = iso("2026-11-04T00:48:05Z")
    let entry = OpenCodeFreeProvider.ModelEvidence(lastRefusal: refused)
    try expect(OpenCodeFreeProvider.state(of: entry, now: refused.addingTimeInterval(600)) == .blocked(since: refused, until: nil), "fresh refusal: blocked")
    try expect(OpenCodeFreeProvider.state(of: entry, now: refused.addingTimeInterval(2 * 3600)) == .unknown(since: refused), "hours old, nothing tried since: unknown")
    try expect(OpenCodeFreeProvider.state(of: entry, now: refused.addingTimeInterval(25 * 3600)) == .ready, "a day old: assumed reset")
}

func testOpenCodeFreeReadsFilesPerModel() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cxb-ocpm-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("opencode.log"), db = dir.appendingPathComponent("opencode.db"), catalog = dir.appendingPathComponent("free.txt")
    OpencodeFreeProbe.saveCatalog(["flint-40b-free", "deepseek-v4.1-flash-free", "big-pickle"], to: catalog)
    let lines = [
        #"timestamp=2026-11-04T07:00:00.000Z level=ERROR run=1 message="stream error" providerID=opencode modelID=big-pickle session.id=s small=false error.error="AI_APICallError: Free usage limi"#,
        #"timestamp=2026-11-04T07:11:25.829Z level=INFO run=2 message=stream providerID=opencode modelID=deepseek-v4.1-flash-free session.id=s small=false agent=build"#,
        #"timestamp=2026-11-04T07:11:26.410Z level=ERROR run=2 message="stream error" providerID=opencode modelID=deepseek-v4.1-flash-free session.id=s small=false error.error="AI_APICallError: Free usage limi"#,
        #"timestamp=2026-11-04T07:12:00.000Z level=ERROR run=3 message="stream error" providerID=openrouter modelID=x-free error.error="Free usage limit reached elsewhere""#,
        #"timestamp=2026-11-04T07:25:18.000Z level=INFO run=4 message=stream providerID=opencode modelID=flint-40b-free session.id=s small=false agent=build"#,
    ]
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: log)
    func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
    let flintAnswer = #"{"role":"assistant","providerID":"opencode","modelID":"flint-40b-free","time":{"created":1,"completed":2},"tokens":{"output":3}}"#
    let paidAnswer = #"{"role":"assistant","providerID":"opencode","modelID":"claude-sonnet-5-5","time":{"created":1,"completed":2},"tokens":{"output":9}}"#
    let ms = { (d: Date) in Int64(d.timeIntervalSince1970 * 1000) }
    let sql = """
    CREATE TABLE message (id text primary key, session_id text, time_created integer, time_updated integer, data text);
    INSERT INTO message VALUES ('a','s',\(ms(iso("2026-11-04T07:25:20Z"))),0,\(q(flintAnswer)));
    INSERT INTO message VALUES ('b','s',\(ms(iso("2026-11-04T07:20:00Z"))),0,\(q(paidAnswer)));
    """
    let created = runBlocking { await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/sqlite3"), arguments: [db.path, sql], timeout: 20) }
    try expect(created.succeeded, "test database created")
    let provider = OpenCodeFreeProvider(databaseURL: db, logURL: log, extraLogURLs: [], extraDatabaseURLs: [], catalogURL: catalog,
                                        now: { iso("2026-11-04T07:30:00Z") })
    let evidence = provider.evidence()
    try expect(evidence.currentModel == "flint-40b-free", "current model = the user's latest free-tier request")
    try expect(evidence.models["deepseek-v4.1-flash-free"]?.isBlocked == true, "a paid model's answer doesn't clear a free model's refusal")
    try expect(evidence.models["big-pickle"]?.lastRefusal != nil, "free by catalog price, not name: big-pickle counts")
    try expect(evidence.models["x-free"] == nil, "another provider's refusal is ignored")
    try expect(evidence.models["flint-40b-free"]?.isBlocked != true, "flint is fine")
    guard case .success(let snapshot) = runBlocking({ await provider.fetchUsage() }) else { throw TestFailure(description: "fetch") }
    try expect(snapshot.primary?.displayValue == "ready" && snapshot.extraWindows.count == 2, "headline ready; deepseek and big-pickle in the tooltip")
}

func testFreeCatalogFromVerboseOutput() throws {
    let verbose = """
    opencode/beam-free
    {
      "id": "beam-free",
      "cost": { "input": 0, "output": 0, "cache": { "read": 0, "write": 0 } },
      "status": "active"
    }
    opencode/big-pickle
    {
      "id": "big-pickle",
      "cost": { "input": 0, "output": 0 },
      "status": "active"
    }
    opencode/claude-sonnet-5-5
    {
      "id": "claude-sonnet-5-5",
      "cost": { "input": 3, "output": 15 },
      "status": "active"
    }
    opencode/old-free
    {
      "id": "old-free",
      "cost": { "input": 0, "output": 0 },
      "status": "deprecated"
    }
    """
    try expect(OpencodeFreeProbe.freeModels(fromCatalog: verbose) == ["beam-free", "big-pickle"], "free = zero cost and not deprecated: \(OpencodeFreeProbe.freeModels(fromCatalog: verbose))")
    let env = OpencodeFreeProbe.environment(base: ["OPENCODE_CONFIG": "/u/c.json", "OPENCODE_CONFIG_CONTENT": "{}", "HTTPS_PROXY": "http://p", "PATH": "/bin"])
    try expect(env["OPENCODE_CONFIG"] == nil && env["OPENCODE_CONFIG_CONTENT"] == nil, "the user's opencode overrides don't reach the clean profile")
    try expect(env["OPENCODE_DISABLE_CLAUDE_CODE"] == "1" && env["OPENCODE_DISABLE_EXTERNAL_SKILLS"] == "1", "no ~/.claude prompt or skills in the check")
    try expect(env["HTTPS_PROXY"] == "http://p" && env["XDG_CONFIG_HOME"]?.contains("opencode-probe") == true, "proxy kept, profile isolated")
}

func testOpenCodeFreeScansTruncatedLogLines() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cxb-oclog-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("opencode.log")
    try Data(realOpencodeLogTail.utf8).write(to: log)
    let scan = OpenCodeFreeProvider.scanLog(log)
    let at = try expectNonNil(scan.refusals["deepseek-v4.1-flash-free"], "refusal found despite truncated line")
    try expect(abs(at.timeIntervalSince(iso("2026-10-31T14:23:38Z")) - 0.965) < 0.01, "newest refusal of that model: \(at)")
    try expect(scan.refusals.count == 1, "other providers ignored")
}

// MARK: - v0.9.1: review fixes

func testAvailabilityStatesAreNotPercentages() throws {
    let blocked = UsageWindow(windowLabel: "free", remainingPercent: 0, resetAt: nil, availabilityOnly: true)
    let ready = UsageWindow(windowLabel: "free", remainingPercent: 100, resetAt: nil, displayValue: "ready", availabilityOnly: true)
    try expect(!blocked.isQuantitative && !ready.isQuantitative, "OpenCode Free states aren't quota shares")
    let evaluator = NotificationEvaluator(threshold: .tenPercent)
    var store = NotificationCycleStore()
    let now = Date()
    let low = evaluator.decisions(activeProvider: .opencodeFree, snapshots: [.opencodeFree: UsageSnapshot(primary: blocked, secondary: nil, fetchedAt: now)], store: &store, now: now)
    try expect(low.isEmpty, "a refusal isn't a 'below 10% left' notification")
    let back = evaluator.recoveryDecisions(activeProvider: .opencodeFree, snapshots: [.opencodeFree: UsageSnapshot(primary: ready, secondary: nil, fetchedAt: now)], store: &store, now: now)
    try expect(back.isEmpty, "'ready' isn't announced as '100% available'")
    var tracker = UsageDeltaTracker()
    tracker.record(provider: .opencodeFree, snapshot: UsageSnapshot(primary: ready, secondary: nil, fetchedAt: now))
    tracker.record(provider: .opencodeFree, snapshot: UsageSnapshot(primary: blocked, secondary: nil, fetchedAt: now))
    try expect(tracker.dominantProvider() == nil, "ready → blocked isn't usage for Smart Auto Switch")
}

/// Refresh answers with rotated tokens; usage refuses every access token.
private final class RotatingRefreshClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var refreshTokensSent: [String] = []
    var refreshes: [String] { lock.withLock { refreshTokensSent } }
    func data(for request: URLRequest) async throws -> HTTPResponse {
        if request.httpMethod == "POST" {
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            let sent = body.components(separatedBy: "&").first { $0.hasPrefix("refresh_token=") }?.dropFirst("refresh_token=".count) ?? ""
            lock.withLock { refreshTokensSent.append(String(sent)) }
            return HTTPResponse(data: Data(#"{"access_token":"new-access","refresh_token":"rt-2","expires_in":3600}"#.utf8), statusCode: 200)
        }
        return HTTPResponse(data: Data(), statusCode: 401)
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    var get: T { lock.withLock { value } }
    func set(_ new: T) { lock.withLock { value = new } }
}

func testPreemptiveRefreshNeverReusesTheSpentToken() throws {
    let reader = StubClaudeReader([ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "old", refreshToken: "rt-1", expiresAt: pastMillis), source: .claudexbar)])
    let http = RotatingRefreshClient()
    let saved = Box<ClaudeCredentials?>(nil)
    let provider = ClaudeProvider(credentialReader: reader, httpClient: http, persistRefreshed: { saved.set($0) })
    let result = runBlocking { await provider.fetchUsage() }
    guard case .failure(.authExpired) = result else { throw TestFailure(description: "expected authExpired, got \(result)") }
    try expect(http.refreshes == ["rt-1"], "one refresh with the stored token, never a second with the spent one: \(http.refreshes)")
    try expect(saved.get?.refreshToken == "rt-2", "the rotated token is saved")
    try expect(reader.discardCount == 0, "the freshly saved session isn't thrown away")
}

func testClaudeWithoutWeeklyWindowHasNoFakeZero() throws {
    let body = Data(#"{"five_hour":{"utilization":20,"resets_at":"2026-11-04T12:00:00Z"}}"#.utf8)
    let snapshot = try ClaudeProvider.parseUsageResponse(body, fetchedAt: Date())
    try expect(snapshot.primary?.remainingPercent == 80, "session parsed")
    try expect(snapshot.secondary == nil, "no weekly field: no weekly window, not 0%")
}

func testExecutableResolverFindsNonStandardInstalls() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cxb-res-\(UUID().uuidString)")
    let bin = dir.appendingPathComponent(".nvm/versions/node/v24.1.0/bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let tool = bin.appendingPathComponent("cxb-test-cli")
    try Data("#!/bin/sh\n".utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    let dirs = ExecutableResolver.searchDirectories(home: dir.path, inheritedPath: "/usr/bin", loginShell: [])
    try expect(ExecutableResolver.find("cxb-test-cli", directories: dirs)?.path == tool.path, "found under nvm")
    try expect(!dirs.contains { $0.contains("ipang") }, "no hard-coded foreign home")
    try expect(ExecutableResolver.find("no-such-cli-xyz", directories: dirs) == nil, "missing tool -> nil")
}

func testProcessRunnerStopsChildrenToo() throws {
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("cxb-tree-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: marker) }
    // A shell that starts a long-running child and records its pid.
    let script = "sleep 60 & echo $! > \(marker.path); wait"
    let result = runBlocking {
        await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: 2)
    }
    try expect(result.timedOut, "timed out as set")
    Thread.sleep(forTimeInterval: 4)
    let childPid = Int32((try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
    try expect(childPid > 0, "child pid recorded")
    try expect(kill(childPid, 0) != 0, "the child was stopped with its parent")
}

func testResetLabelsUseAbsoluteResetDates() throws {
    let now = Date(timeIntervalSince1970: 1_000)
    try expect(UsageFormatter.resetLabel(resetAt: now.addingTimeInterval(42 * 60), now: now) == "42m", "42 minute label")
    try expect(UsageFormatter.resetLabel(resetAt: now.addingTimeInterval(4 * 60 * 60), now: now) == "4h", "4 hour label")
    try expect(UsageFormatter.resetLabel(resetAt: now.addingTimeInterval(4 * 60 * 60 + 35 * 60), now: now) == "4h35m", "4h35m label keeps the minute remainder instead of rounding down to 4h")
    try expect(UsageFormatter.resetLabel(resetAt: now.addingTimeInterval(59 * 60), now: now) == "59m", "59 minute label stays under the hour boundary")
    try expect(UsageFormatter.resetLabel(resetAt: now.addingTimeInterval(60 * 60), now: now) == "1h", "exact hour boundary has no dangling '0m'")
    try expect(UsageFormatter.resetLabel(resetAt: now.addingTimeInterval(23 * 60 * 60 + 59 * 60), now: now) == "23h59m", "just under the day boundary keeps the minute remainder")
    try expect(UsageFormatter.resetLabel(resetAt: now.addingTimeInterval(4 * 24 * 60 * 60), now: now) == "4d", "4 day label")
}

func testCountdownChangesWhenNowChangesWithoutNewFetch() throws {
    let resetAt = Date(timeIntervalSince1970: 10_000)
    let fetched = Date(timeIntervalSince1970: 8_000)
    let later = fetched.addingTimeInterval(600)
    let window = UsageWindow(windowLabel: "5h", remainingPercent: 45, resetAt: resetAt)

    try expect(UsageFormatter.display(for: window, now: fetched).label == "33m", "initial countdown label")
    try expect(UsageFormatter.display(for: window, now: later).label == "23m", "later countdown label")
}

func testFullWindowUsesWindowLabelButPartialShowsExactPercent() throws {
    let now = Date(timeIntervalSince1970: 1_000)

    // Genuinely full: window label + 100%.
    let full = UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: now.addingTimeInterval(45 * 60))
    let fullDisplay = UsageFormatter.display(for: full, now: now)
    try expect(fullDisplay.label == "5h", "full window label")
    try expect(fullDisplay.remainingPercent == 100, "full window percent")

    // 1% used: shown precisely (99%) with a reset countdown, not clamped to 100.
    let partial = UsageWindow(windowLabel: "5h", remainingPercent: 99, resetAt: now.addingTimeInterval(45 * 60))
    let partialDisplay = UsageFormatter.display(for: partial, now: now)
    try expect(partialDisplay.remainingPercent == 99, "99% shown exactly, not clamped")
    try expect(partialDisplay.label == "45m", "99% uses a reset countdown")
}

func testMissingWindowFormatsAsUnlimitedFiveHourWindow() throws {
    let display = UsageFormatter.metricDisplay(for: nil, unavailableLabel: "5h")
    try expect(display.label == "5h", "missing 5h window keeps its label")
    try expect(display.value == "∞", "missing 5h window shows unlimited")
    try expect(UsageFormatter.percentText(for: nil) == "∞", "missing menu percentage shows unlimited")
}

func testCodexUsageResponseParsing() throws {
    let data = try fixtureData("codex_usage")
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let snapshot = try CodexProvider.parseUsageResponse(data, fetchedAt: now)
    let primary = try expectNonNil(snapshot.primary, "Codex primary window")
    let secondary = try expectNonNil(snapshot.secondary, "Codex secondary window")

    try expect(primary.windowLabel == "5h", "Codex primary label")
    try expect(primary.remainingPercent == 93, "Codex primary remaining")
    try expect(primary.resetAt == now.addingTimeInterval(2_100), "Codex primary reset")
    try expect(secondary.windowLabel == "1w", "Codex secondary label")
    try expect(secondary.remainingPercent == 70, "Codex secondary remaining")
    try expect(secondary.resetAt == now.addingTimeInterval(395_000), "Codex secondary reset")
}

func testCodexUsageResponseParsingSupportsWeeklyOnlyWindow() throws {
    let data = try fixtureData("codex_usage_weekly_only")
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let snapshot = try CodexProvider.parseUsageResponse(data, fetchedAt: now)

    try expect(snapshot.primary == nil, "Codex missing 5h window stays unavailable")
    let weekly = try expectNonNil(snapshot.secondary, "Codex weekly window remains available")
    try expect(weekly.windowLabel == "1w", "Codex weekly label")
    try expect(weekly.remainingPercent == 70, "Codex weekly remaining")
    try expect(weekly.resetAt == now.addingTimeInterval(566_340), "Codex weekly reset")

    let restored = try CodexProvider.parseUsageResponse(try fixtureData("codex_usage"), fetchedAt: now)
    try expect(restored.primary != nil, "Codex 5h window restores when it returns")
}

func testCodexUsageResponseParsingSupportsGoPlanMonthlyWindow() throws {
    let data = try fixtureData("codex_usage_go_plan_check")
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let snapshot = try CodexProvider.parseUsageResponse(data, fetchedAt: now)

    try expect(snapshot.primary == nil, "Go plan has no 5h window")
    let monthly = try expectNonNil(snapshot.secondary, "Go plan monthly window surfaces")
    try expect(monthly.windowLabel == "30d", "Go plan window label reflects 30-day duration")
    try expect(monthly.remainingPercent == 43, "Go plan remaining percent (100 - 57)")
}

func testClaudeUsageResponseParsingUsesSevenDayFallback() throws {
    let data = try fixtureData("claude_usage")
    let snapshot = try ClaudeProvider.parseUsageResponse(data, fetchedAt: Date(timeIntervalSince1970: 1_700_000_000))
    let primary = try expectNonNil(snapshot.primary, "Claude primary window")
    let secondary = try expectNonNil(snapshot.secondary, "Claude secondary window")

    try expect(primary.windowLabel == "5h", "Claude primary label")
    try expect(primary.remainingPercent == 88, "Claude primary remaining")
    try expect(primary.resetAt == ISO8601DateFormatter.parseClaudexDate("2026-06-03T19:00:00Z"), "Claude primary reset")
    try expect(secondary.windowLabel == "7d", "Claude secondary label")
    try expect(secondary.remainingPercent == 64, "Claude secondary remaining")
    try expect(secondary.resetAt == ISO8601DateFormatter.parseClaudexDate("2026-06-08T02:28:55Z"), "Claude secondary reset")
}

func testClaudeCredentialReaderAcceptsOAuthEnvironmentToken() throws {
    let credentials = try ClaudeCredentialReader.credentialsFromEnvironment([
        "CLAUDE_CODE_OAUTH_TOKEN": "Bearer sk-ant-oat01-test-token"
    ])

    try expect(credentials.accessToken == "sk-ant-oat01-test-token", "env token stripped")
    try expect(credentials.refreshToken == nil, "env token has no refresh token")
    try expect(credentials.expiresAt == nil, "env token has no local expiry")
}

func testPKCEChallengeMatchesRFC7636Vector() throws {
    // RFC 7636 Appendix B reference vector.
    let pkce = PKCEChallenge(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    try expect(pkce.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", "S256 challenge matches RFC vector")
}

func testPastedCodeSplitSeparatesCodeAndState() throws {
    let split = ClaudeOAuthFlow.splitPastedCode("  AbC123def#st-9-XYZ \n")
    try expect(split.code == "AbC123def", "code parsed before #")
    try expect(split.state == "st-9-XYZ", "state parsed after #")

    let bare = ClaudeOAuthFlow.splitPastedCode("justacode")
    try expect(bare.code == "justacode", "bare code parsed")
    try expect(bare.state == nil, "bare code has no state")
}

func testAuthorizeURLUsesPlatformFlowAndProvenScopes() throws {
    let url = ClaudeOAuthFlow().authorizeURL()
    let components = try expectNonNil(URLComponents(url: url, resolvingAgainstBaseURL: false), "authorize url parses")
    let items = components.queryItems ?? []
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

    try expect(url.host == "claude.com" && url.path == "/cai/oauth/authorize", "authorize endpoint is claude.com/cai")
    try expect(value("redirect_uri") == "https://platform.claude.com/oauth/code/callback", "platform-code redirect, not localhost")
    try expect(value("code_challenge_method") == "S256", "uses S256 PKCE")
    let scope = value("scope") ?? ""
    try expect(scope.contains("user:profile") && scope.contains("user:inference"), "requests usage-required scopes")
    try expect(!scope.contains("org:create_api_key"), "omits org:create_api_key (breaks the authorize request)")
}

func testTokenResponseParsingBuildsCredentialWithExpiry() throws {
    let now = Date(timeIntervalSince1970: 1_000)
    let json = Data(#"{"access_token":"sk-ant-oat01-abc","refresh_token":"sk-ant-ort01-def","expires_in":28800,"token_type":"Bearer"}"#.utf8)
    let credential = try expectNonNil(ClaudeOAuthFlow.parseTokenResponse(json, now: now), "token response parses")

    try expect(credential.accessToken == "sk-ant-oat01-abc", "access token parsed")
    try expect(credential.refreshToken == "sk-ant-ort01-def", "refresh token parsed")
    try expect(credential.expiresAt == 1_000_000 + 28_800_000, "expiry computed from expires_in")

    // The stored JSON shape must round-trip back through the credential reader.
    var oauth: [String: Any] = ["accessToken": credential.accessToken]
    oauth["refreshToken"] = credential.refreshToken
    oauth["expiresAt"] = credential.expiresAt
    let storedData = try JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
    let reread = try expectNonNil(ClaudeCredentialReader.decodeCredentials(data: storedData), "stored credential re-reads")
    try expect(reread == credential, "stored credential round-trips")
}

func testRefreshResponseParsingRotatesRefreshTokenAndFallsBack() throws {
    let now = Date(timeIntervalSince1970: 2_000)
    let rotated = ClaudeProvider.parseRefreshResponse(
        Data(#"{"access_token":"sk-ant-oat01-new","refresh_token":"sk-ant-ort01-new","expires_in":28800}"#.utf8),
        fallbackRefreshToken: "sk-ant-ort01-old",
        now: now
    )
    try expect(rotated?.refreshToken == "sk-ant-ort01-new", "rotated refresh token kept")

    let noRotation = ClaudeProvider.parseRefreshResponse(
        Data(#"{"access_token":"sk-ant-oat01-new"}"#.utf8),
        fallbackRefreshToken: "sk-ant-ort01-old",
        now: now
    )
    try expect(noRotation?.refreshToken == "sk-ant-ort01-old", "falls back to existing refresh token when none returned")
}

func testUsageErrorTransientClassification() throws {
    try expect(UsageError.rateLimited.isTransient, "rate limit is transient")
    try expect(UsageError.network.isTransient, "network is transient")
    try expect(UsageError.server(statusCode: 503).isTransient, "server error is transient")
    try expect(!UsageError.authExpired.isTransient, "auth expired needs attention")
    try expect(!UsageError.missingAuth.isTransient, "missing auth needs attention")
    try expect(!UsageError.decoding.isTransient, "decoding error is not transient")
}

func testUpdateCheckerVersionComparison() throws {
    try expect(UpdateChecker.isVersion("0.2.0", newerThan: "0.1.0"), "0.2.0 > 0.1.0")
    try expect(UpdateChecker.isVersion("0.10.0", newerThan: "0.9.0"), "0.10.0 > 0.9.0 (numeric, not lexical)")
    try expect(UpdateChecker.isVersion("1.0.0", newerThan: "0.99.99"), "major beats minor/patch")
    try expect(!UpdateChecker.isVersion("0.1.0", newerThan: "0.1.0"), "equal is not newer")
    try expect(!UpdateChecker.isVersion("0.1.0", newerThan: "0.2.0"), "older is not newer")
}

func testCLIVersionParsingAndAvailability() throws {
    try expect(
        CLIVersionParser.semanticVersion(in: "2.1.218 (Claude Code)") == "2.1.218",
        "Claude installed version parses"
    )
    try expect(
        CLIVersionParser.semanticVersion(in: "codex-cli 0.145.0") == "0.145.0",
        "Codex installed version parses"
    )
    try expect(
        CLIVersionParser.latestVersion(
            provider: .claude,
            from: Data(#"{"tag_name":"v2.1.219"}"#.utf8)
        ) == "2.1.219",
        "Claude GitHub release parses"
    )
    try expect(
        CLIVersionParser.latestVersion(
            provider: .codex,
            from: Data(#"{"version":"0.146.0"}"#.utf8)
        ) == "0.146.0",
        "Codex npm release parses"
    )

    let snapshot = CLIUpdateSnapshot(
        installed: [.claude: "2.1.218", .codex: "0.145.0"],
        latest: [.claude: "2.1.219", .codex: "0.145.0"]
    )
    try expect(snapshot.hasUpdate(for: .claude), "Claude update detected")
    try expect(!snapshot.hasUpdate(for: .codex), "equal Codex version is current")
    try expect(snapshot.hasAnyUpdate, "aggregate update state detected")
}

func testSecretScannerRedactsTokenShapedStringsFromLogMessages() throws {
    let leaky = "reauth produced sk-ant-oat01-AbCdEf012345_token.value and a jwt eyJhbGciOiJIUzI1.AAAABBBBCCCCDDDD"
    let redacted = SecretScanner.redact(leaky)

    try expect(SecretScanner.containsSecret(leaky), "scanner flags token-shaped input")
    try expect(!redacted.contains("sk-ant-oat01"), "redaction removes Claude token")
    try expect(redacted.range(of: "sk-ant-[A-Za-z0-9._-]{8,}", options: .regularExpression) == nil, "no token-shaped substring remains")
    try expect(!SecretScanner.containsSecret(redacted), "redacted output has no secrets")
    try expect(redacted.contains("[REDACTED]"), "redaction marks removed secrets")

    let benign = "usage ok"
    try expect(!SecretScanner.containsSecret(benign), "status strings are not flagged")
    try expect(SecretScanner.redact(benign) == benign, "status strings pass through untouched")
}

func testProviderSelectionCyclesOnlyEnabledProviders() throws {
    var selection = ProviderSelection(activeProvider: .codex, enabledProviders: [.codex, .claude])

    selection.toggleEnabled(.claude)
    try expect(selection.enabledProviders == [.codex], "Claude can be disabled")
    try expect(selection.nextProvider() == .codex, "single enabled provider does not cycle")

    selection.toggleEnabled(.claude)
    selection.activeProvider = .codex
    try expect(selection.nextProvider() == .claude, "cycles to next enabled provider")
}

func testProviderSelectionCanBeEmptyForPausedMode() throws {
    var selection = ProviderSelection(activeProvider: .claude, enabledProviders: [.claude])

    selection.toggleEnabled(.claude)

    try expect(selection.enabledProviders.isEmpty, "last provider can be disabled for paused mode")
    try expect(selection.activeProvider == .claude, "active provider remains stable while paused")
    try expect(selection.nextProvider() == .claude, "empty selection has no cycle target")
}

func makeSnapshot(remaining: Int, at fetchedAt: Date = Date(timeIntervalSince1970: 0)) -> UsageSnapshot {
    let window = UsageWindow(windowLabel: "5h", remainingPercent: remaining, resetAt: nil)
    return UsageSnapshot(primary: window, secondary: window, fetchedAt: fetchedAt)
}

func testUsageDeltaTrackerFindsSingleActiveProvider() throws {
    var tracker = UsageDeltaTracker()
    tracker.record(provider: .claude, snapshot: makeSnapshot(remaining: 90))
    tracker.record(provider: .codex, snapshot: makeSnapshot(remaining: 80))
    try expect(tracker.dominantProvider() == nil, "first snapshots produce no delta")

    tracker.record(provider: .claude, snapshot: makeSnapshot(remaining: 85))
    tracker.record(provider: .codex, snapshot: makeSnapshot(remaining: 80))
    try expect(tracker.dominantProvider() == .claude, "only Claude consumed usage")
}

func testUsageDeltaTrackerLargerDeltaWinsAndTiesDoNothing() throws {
    var tracker = UsageDeltaTracker()
    tracker.record(provider: .claude, snapshot: makeSnapshot(remaining: 90))
    tracker.record(provider: .codex, snapshot: makeSnapshot(remaining: 90))

    tracker.record(provider: .claude, snapshot: makeSnapshot(remaining: 80))
    tracker.record(provider: .codex, snapshot: makeSnapshot(remaining: 88))
    try expect(tracker.dominantProvider() == .claude, "larger delta wins when both increase")

    tracker.record(provider: .claude, snapshot: makeSnapshot(remaining: 75))
    tracker.record(provider: .codex, snapshot: makeSnapshot(remaining: 83))
    try expect(tracker.dominantProvider() == nil, "equal deltas produce no candidate")
}

func testUsageDeltaTrackerIgnoresWindowResets() throws {
    var tracker = UsageDeltaTracker()
    tracker.record(provider: .codex, snapshot: makeSnapshot(remaining: 5))
    tracker.record(provider: .codex, snapshot: makeSnapshot(remaining: 100))
    try expect(tracker.dominantProvider() == nil, "remaining going up (window reset) is not usage")
}

func testUsageDeltaTrackerIgnoresMissingPrimaryAndRebaselinesOnRestore() throws {
    let resetAt = Date(timeIntervalSince1970: 20_000)
    var tracker = UsageDeltaTracker()
    tracker.record(
        provider: .codex,
        snapshot: UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 80, resetAt: resetAt),
            secondary: nil,
            fetchedAt: Date()
        )
    )
    tracker.record(
        provider: .codex,
        snapshot: UsageSnapshot(
            primary: nil,
            secondary: UsageWindow(windowLabel: "1w", remainingPercent: 70, resetAt: resetAt),
            fetchedAt: Date()
        )
    )
    tracker.record(
        provider: .codex,
        snapshot: UsageSnapshot(
            primary: UsageWindow(windowLabel: "5h", remainingPercent: 60, resetAt: resetAt),
            secondary: nil,
            fetchedAt: Date()
        )
    )

    try expect(tracker.dominantProvider() == nil, "restored primary window starts a new delta baseline")
}

func testSmartSwitchForegroundNeedsStabilityThenSwitches() throws {
    let start = Date(timeIntervalSince1970: 1_000)
    var engine = SmartProviderSwitchEngine(activeProvider: .codex)

    let first = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: .claude, usageDeltaProvider: nil),
        now: start
    )
    try expect(first == nil, "foreground candidate does not switch immediately")

    let flicker = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: nil, usageDeltaProvider: nil),
        now: start.addingTimeInterval(5)
    )
    try expect(flicker == nil, "losing foreground resets the debounce")

    _ = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: .claude, usageDeltaProvider: nil),
        now: start.addingTimeInterval(10)
    )
    let stable = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: .claude, usageDeltaProvider: nil),
        now: start.addingTimeInterval(21)
    )
    try expect(stable == .claude, "stable foreground switches after the debounce")
    try expect(engine.activeProvider == .claude, "engine tracks the new active provider")
}

func testSmartSwitchForegroundBeatsUsageDelta() throws {
    let start = Date(timeIntervalSince1970: 1_000)
    var engine = SmartProviderSwitchEngine(activeProvider: .codex)

    _ = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: .claude, usageDeltaProvider: .codex),
        now: start
    )
    let stable = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: .claude, usageDeltaProvider: .codex),
        now: start.addingTimeInterval(11)
    )
    try expect(stable == .claude, "foreground wins over a conflicting usage delta")
}

func testSmartSwitchUsageDeltaSwitchesWithoutForeground() throws {
    let start = Date(timeIntervalSince1970: 1_000)
    var engine = SmartProviderSwitchEngine(activeProvider: .codex)

    let switched = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: nil, usageDeltaProvider: .claude),
        now: start
    )
    try expect(switched == .claude, "usage delta alone switches (it is already refresh-interval slow)")

    let idle = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: nil, usageDeltaProvider: nil),
        now: start.addingTimeInterval(60)
    )
    try expect(idle == nil, "no candidate keeps the last selection")
    try expect(engine.activeProvider == .claude, "idle does not fall back anywhere")
}

func testSmartSwitchManualPinBlocksAutoSwitchTemporarily() throws {
    let start = Date(timeIntervalSince1970: 1_000)
    var engine = SmartProviderSwitchEngine(activeProvider: .claude)

    engine.recordManualSelection(.codex, now: start)

    let blocked = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: .claude, usageDeltaProvider: nil),
        now: start.addingTimeInterval(599)
    )
    try expect(blocked == nil, "manual pin blocks auto-switch for 10 minutes")

    _ = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: .claude, usageDeltaProvider: nil),
        now: start.addingTimeInterval(601)
    )
    let afterPin = engine.evaluate(
        signals: SmartProviderSignals(foregroundProvider: .claude, usageDeltaProvider: nil),
        now: start.addingTimeInterval(612)
    )
    try expect(afterPin == .claude, "auto-switch resumes after the pin expires")
}

func testSmartProviderTextMatcherDoesNotTreatClaudexBarAsClaude() throws {
    try expect(SmartProviderTextMatcher.provider(in: ["ClaudexBar"]) == nil, "app name is not a provider")
    try expect(SmartProviderTextMatcher.provider(in: ["Claude Code"]) == .claude, "Claude Code text maps to Claude")
    try expect(SmartProviderTextMatcher.provider(in: ["/usr/local/bin/codex"]) == .codex, "codex executable maps to Codex")
}

func testThresholdCreatesOneUsageNotificationPerCooldown() throws {
    var store = NotificationCycleStore()
    let resetAt = Date(timeIntervalSince1970: 2_000)
    let window = UsageWindow(windowLabel: "5h", remainingPercent: 18, resetAt: resetAt)
    let snapshot = UsageSnapshot(primary: window, secondary: window, fetchedAt: Date())
    let evaluator = NotificationEvaluator(threshold: .twentyPercent, minimumUsageNotificationInterval: 30 * 60)

    let first = evaluator.decisions(activeProvider: .codex, snapshots: [.codex: snapshot], store: &store, now: Date(timeIntervalSince1970: 1_000))
    let soonAfter = evaluator.decisions(activeProvider: .codex, snapshots: [.codex: snapshot], store: &store, now: Date(timeIntervalSince1970: 1_100))
    let afterCooldown = evaluator.decisions(activeProvider: .codex, snapshots: [.codex: snapshot], store: &store, now: Date(timeIntervalSince1970: 2_901))

    try expect(first.count == 1, "only one threshold notification is delivered at once")
    try expect(first.first?.windowKind == .primary, "primary window is delivered first")
    try expect(soonAfter.isEmpty, "usage notifications are rate limited")
    try expect(afterCooldown.count == 1, "second window can notify after cooldown")
    try expect(afterCooldown.first?.windowKind == .secondary, "secondary window was delayed, not discarded")
}

func testMissingPrimaryWindowDoesNotNotify() throws {
    let weekly = UsageWindow(
        windowLabel: "1w",
        remainingPercent: 70,
        resetAt: Date(timeIntervalSince1970: 20_000)
    )
    let snapshot = UsageSnapshot(
        primary: nil,
        secondary: weekly,
        fetchedAt: Date(timeIntervalSince1970: 1_000)
    )
    let evaluator = NotificationEvaluator(threshold: .twentyPercent)
    var store = NotificationCycleStore()

    let decisions = evaluator.decisions(
        activeProvider: .codex,
        snapshots: [.codex: snapshot],
        store: &store,
        now: Date(timeIntervalSince1970: 1_000)
    )
    try expect(decisions.isEmpty, "missing primary window does not notify")
}

func testNotificationCooldownStartsOnlyWhenNotificationIsDelivered() throws {
    var store = NotificationCycleStore()
    let resetAt = Date(timeIntervalSince1970: 4_000)
    let healthy = UsageWindow(windowLabel: "5h", remainingPercent: 60, resetAt: resetAt)
    let low = UsageWindow(windowLabel: "5h", remainingPercent: 18, resetAt: resetAt)
    let evaluator = NotificationEvaluator(threshold: .twentyPercent, minimumUsageNotificationInterval: 30 * 60)

    let none = evaluator.decisions(
        activeProvider: .codex,
        snapshots: [.codex: UsageSnapshot(primary: healthy, secondary: healthy, fetchedAt: Date())],
        store: &store,
        now: Date(timeIntervalSince1970: 1_000)
    )
    let firstLow = evaluator.decisions(
        activeProvider: .codex,
        snapshots: [.codex: UsageSnapshot(primary: low, secondary: healthy, fetchedAt: Date())],
        store: &store,
        now: Date(timeIntervalSince1970: 1_100)
    )

    try expect(none.isEmpty, "healthy usage does not notify")
    try expect(firstLow.count == 1, "first low usage is not suppressed by a healthy refresh")
}

func testDefaultUsageNotificationCooldownIsThreeHours() throws {
    var store = NotificationCycleStore()
    let resetAt = Date(timeIntervalSince1970: 20_000)
    let primary = UsageWindow(windowLabel: "5h", remainingPercent: 18, resetAt: resetAt)
    let firstSnapshot = UsageSnapshot(primary: primary, secondary: UsageWindow(windowLabel: "7d", remainingPercent: 80, resetAt: resetAt), fetchedAt: Date())
    let secondSnapshot = UsageSnapshot(primary: primary, secondary: UsageWindow(windowLabel: "7d", remainingPercent: 12, resetAt: resetAt), fetchedAt: Date())
    let evaluator = NotificationEvaluator(threshold: .twentyPercent)

    let first = evaluator.decisions(
        activeProvider: .codex,
        snapshots: [.codex: firstSnapshot],
        store: &store,
        now: Date(timeIntervalSince1970: 1_000)
    )
    let beforeThreeHours = evaluator.decisions(
        activeProvider: .codex,
        snapshots: [.codex: secondSnapshot],
        store: &store,
        now: Date(timeIntervalSince1970: 1_000 + (3 * 60 * 60) - 1)
    )
    let afterThreeHours = evaluator.decisions(
        activeProvider: .codex,
        snapshots: [.codex: secondSnapshot],
        store: &store,
        now: Date(timeIntervalSince1970: 1_000 + (3 * 60 * 60))
    )

    try expect(first.count == 1, "first low usage notifies")
    try expect(beforeThreeHours.isEmpty, "default cooldown blocks notifications before three hours")
    try expect(afterThreeHours.count == 1, "default cooldown allows notifications after three hours")
}

func testCrossProviderHintRequiresTwentyFivePointAdvantage() throws {
    var store = NotificationCycleStore()
    let now = Date(timeIntervalSince1970: 1_000)
    let resetAt = Date(timeIntervalSince1970: 3_000)
    let low = UsageWindow(windowLabel: "5h", remainingPercent: 18, resetAt: resetAt)
    let high = UsageWindow(windowLabel: "5h", remainingPercent: 70, resetAt: resetAt)
    let codex = UsageSnapshot(primary: low, secondary: high, fetchedAt: now)
    let claude = UsageSnapshot(primary: high, secondary: high, fetchedAt: now)

    let decisions = NotificationEvaluator(threshold: .twentyPercent).decisions(
        activeProvider: .codex,
        snapshots: [.codex: codex, .claude: claude],
        store: &store,
        now: now
    )

    try expect(decisions.first?.inactiveProviderHint?.provider == .claude, "cross-provider hint provider")
    try expect(decisions.first?.inactiveProviderHint?.remainingPercent == 70, "cross-provider hint remaining")
}

func testRecoveryNotificationFiresOnceAfterDepletedWindowRestores() throws {
    var store = NotificationCycleStore()
    let evaluator = NotificationEvaluator(threshold: .twentyPercent)
    let depletedReset = Date(timeIntervalSince1970: 2_000)
    let restoredReset = Date(timeIntervalSince1970: 20_000)
    let depleted = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 0, resetAt: depletedReset),
        secondary: UsageWindow(windowLabel: "7d", remainingPercent: 80, resetAt: restoredReset),
        fetchedAt: Date(timeIntervalSince1970: 1_000)
    )
    let restored = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: restoredReset),
        secondary: UsageWindow(windowLabel: "7d", remainingPercent: 80, resetAt: restoredReset),
        fetchedAt: Date(timeIntervalSince1970: 2_100)
    )

    let beforeReset = evaluator.recoveryDecisions(
        activeProvider: .codex,
        snapshots: [.codex: depleted],
        store: &store,
        now: Date(timeIntervalSince1970: 1_000)
    )
    let afterReset = evaluator.recoveryDecisions(
        activeProvider: .codex,
        snapshots: [.codex: restored],
        store: &store,
        now: Date(timeIntervalSince1970: 2_100)
    )
    let duplicateRefresh = evaluator.recoveryDecisions(
        activeProvider: .codex,
        snapshots: [.codex: restored],
        store: &store,
        now: Date(timeIntervalSince1970: 2_200)
    )

    try expect(beforeReset.isEmpty, "depleted window only arms recovery")
    try expect(afterReset.count == 1, "restored window notifies once")
    try expect(afterReset.first?.provider == .codex, "recovery provider")
    try expect(afterReset.first?.windowKind == .primary, "recovery window kind")
    try expect(afterReset.first?.window.remainingPercent == 100, "recovery remaining percent")
    try expect(duplicateRefresh.isEmpty, "recovery is deduped for the restored cycle")
}

func testRecoveryNotificationRespectsNotificationOffSetting() throws {
    var store = NotificationCycleStore()
    let evaluator = NotificationEvaluator(threshold: .off)
    let depleted = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 0, resetAt: Date(timeIntervalSince1970: 2_000)),
        secondary: UsageWindow(windowLabel: "7d", remainingPercent: 80, resetAt: Date(timeIntervalSince1970: 20_000)),
        fetchedAt: Date(timeIntervalSince1970: 1_000)
    )
    let restored = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: Date(timeIntervalSince1970: 20_000)),
        secondary: UsageWindow(windowLabel: "7d", remainingPercent: 80, resetAt: Date(timeIntervalSince1970: 20_000)),
        fetchedAt: Date(timeIntervalSince1970: 2_100)
    )

    _ = evaluator.recoveryDecisions(
        activeProvider: .codex,
        snapshots: [.codex: depleted],
        store: &store,
        now: Date(timeIntervalSince1970: 1_000)
    )
    let afterReset = evaluator.recoveryDecisions(
        activeProvider: .codex,
        snapshots: [.codex: restored],
        store: &store,
        now: Date(timeIntervalSince1970: 2_100)
    )

    try expect(afterReset.isEmpty, "notification off suppresses recovery")
}

func testRecoveryNotificationEvaluatesAllEnabledSources() throws {
    var store = NotificationCycleStore()
    let evaluator = NotificationEvaluator(threshold: .twentyPercent)
    let depleted = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 0, resetAt: Date(timeIntervalSince1970: 2_000)),
        secondary: UsageWindow(windowLabel: "7d", remainingPercent: 80, resetAt: Date(timeIntervalSince1970: 20_000)),
        fetchedAt: Date(timeIntervalSince1970: 1_000)
    )
    let restored = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 100, resetAt: Date(timeIntervalSince1970: 20_000)),
        secondary: UsageWindow(windowLabel: "7d", remainingPercent: 80, resetAt: Date(timeIntervalSince1970: 20_000)),
        fetchedAt: Date(timeIntervalSince1970: 2_100)
    )
    let healthyCodex = UsageSnapshot(
        primary: UsageWindow(windowLabel: "5h", remainingPercent: 60, resetAt: Date(timeIntervalSince1970: 8_000)),
        secondary: UsageWindow(windowLabel: "7d", remainingPercent: 70, resetAt: Date(timeIntervalSince1970: 20_000)),
        fetchedAt: Date(timeIntervalSince1970: 2_100)
    )

    _ = evaluator.recoveryDecisions(
        sources: [
            NotificationSourceSnapshot(provider: .claude, snapshot: depleted)
        ],
        store: &store,
        now: Date(timeIntervalSince1970: 1_000)
    )
    let decisions = evaluator.recoveryDecisions(
        sources: [
            NotificationSourceSnapshot(provider: .codex, snapshot: healthyCodex),
            NotificationSourceSnapshot(provider: .claude, snapshot: restored)
        ],
        store: &store,
        now: Date(timeIntervalSince1970: 2_100)
    )

    try expect(decisions.count == 1, "recovery evaluates inactive provider source")
    try expect(decisions.first?.provider == .claude, "inactive Claude recovery provider")
}


// MARK: - v0.10.1: Golden Hour on wake, CODEX_HOME, per-account caches

func testGoldenHourLateAnchorAndSleptThrough() throws {
    let golden = GoldenHour(hour: 14, minute: 0)
    let five: TimeInterval = 5 * 3600
    try expect(!GoldenHourPlanner.isLateAnchor(golden: golden, windowDuration: five, now: msk(2, 9, 5), calendar: moscow), "5 min after the anchor is still on time")
    try expect(GoldenHourPlanner.isLateAnchor(golden: golden, windowDuration: five, now: msk(2, 11), calendar: moscow), "2 h after the anchor is late")
    try expect(!GoldenHourPlanner.isLateAnchor(golden: golden, windowDuration: five, now: msk(2, 8), calendar: moscow), "before the anchor is not late")
    // Asleep 07:00 -> 11:00: the 09:00 anchor fell in the gap.
    let slept = GoldenHourPlanner.sleptThroughAnchor(golden: golden, windowDuration: five, lastSeen: msk(2, 7), now: msk(2, 11), calendar: moscow)
    try expect(slept?.anchor == msk(2, 9) && slept?.reset == msk(2, 14), "gap over the anchor is reported: \(String(describing: slept))")
    // Asleep through the golden time itself: still that day's target.
    let missed = GoldenHourPlanner.sleptThroughAnchor(golden: golden, windowDuration: five, lastSeen: msk(2, 7), now: msk(2, 16), calendar: moscow)
    try expect(missed?.reset == msk(2, 14), "slept through 14:00 too: that target was missed")
    try expect(GoldenHourPlanner.sleptThroughAnchor(golden: golden, windowDuration: five, lastSeen: msk(2, 9, 2), now: msk(2, 11), calendar: moscow) == nil, "awake at the anchor: nothing to report")
    try expect(GoldenHourPlanner.sleptThroughAnchor(golden: golden, windowDuration: five, lastSeen: msk(2, 8, 58), now: msk(2, 9, 5), calendar: moscow) == nil, "a short gap within the tolerance is fine")
    try expect(GoldenHourPlanner.sleptThroughAnchor(golden: golden, windowDuration: five, lastSeen: nil, now: msk(2, 11), calendar: moscow) == nil, "first look: nothing to compare")
    try expect(GoldenHourPlanner.sleptThroughAnchor(golden: golden, windowDuration: five, lastSeen: msk(1, 3), now: msk(3, 11), calendar: moscow) == nil, "days off: not a nap")
    // Overnight Mac sleep with an early golden hour (anchor the evening before).
    let early = GoldenHour(hour: 2, minute: 0)
    let night = GoldenHourPlanner.sleptThroughAnchor(golden: early, windowDuration: five, lastSeen: msk(1, 20), now: msk(2, 8), calendar: moscow)
    try expect(night?.anchor == msk(1, 21) && night?.reset == msk(2, 2), "anchor at 21:00 the day before: \(String(describing: night))")
}

func testCodexHomeResolution() throws {
    let home = URL(fileURLWithPath: "/Users/someone")
    try expect(CodexHome.resolve(environment: [:], loginShell: nil, home: home).path == "/Users/someone/.codex", "default ~/.codex")
    try expect(CodexHome.resolve(environment: ["CODEX_HOME": "/data/codex"], loginShell: "/other", home: home).path == "/data/codex", "app environment wins")
    try expect(CodexHome.resolve(environment: [:], loginShell: "~/work/.codex", home: home).path == "/Users/someone/work/.codex", "login shell value, ~ expanded")
    try expect(CodexHome.resolve(environment: ["CODEX_HOME": "  "], loginShell: nil, home: home).path == "/Users/someone/.codex", "blank is ignored")

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codexhome-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try expect(CodexHome.credentialStore(home: dir) == nil, "no config: default file store")
    try "model = \"gpt\"\ncli_auth_credentials_store = \"keyring\"\n\n[profiles.x]\ncli_auth_credentials_store = \"file\"\n".write(to: dir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    try expect(CodexHome.credentialStore(home: dir) == "keyring", "top-level store read, table keys ignored")
    try "[profiles.x]\ncli_auth_credentials_store = \"keyring\"\n".write(to: dir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
    try expect(CodexHome.credentialStore(home: dir) == nil, "a key inside a table isn't the top-level setting")

    let reader = CodexAuthReader(authURL: dir.appendingPathComponent("auth.json"))
    do { _ = try reader.readAccessToken(); try expect(false, "missing auth.json must throw") }
    catch let error as UsageError { try expect(error == .missingAuth, "fixed path without file -> missingAuth") }
    try expect(UsageError.unsupportedCredentialStore("x").statusLabel == "auth" && !UsageError.unsupportedCredentialStore("x").isTransient, "keyring store reads as an auth problem")
}

func testPlanCacheIsPerCredential() throws {
    let cache = PlanCache()
    let a = PlanCache.tag("token-a"), b = PlanCache.tag("token-b")
    try expect(a != b && a == PlanCache.tag("token-a"), "tags are stable and distinct")
    cache.store("Pro", key: a)
    try expect(cache.fresh(key: a) == .some("Pro"), "same credential: cached")
    try expect(cache.fresh(key: b) == nil, "another credential: fetch again")
    cache.store(nil, key: b) // the other account's profile fetch failed
    try expect(cache.last(key: b) == nil, "no carry-over of the first account's plan")
    cache.store(nil, key: b)
    try expect(cache.last(key: b) == nil && cache.last(key: a) == nil, "old account forgotten")
}


// MARK: - v0.10.5: Claude banked resets need Claude Code's identity

func testClaudeIdentityAndResetsStatus() throws {
    try expect(ClaudeCodeIdentity.userAgent(version: "2.1.400") == "claude-cli/2.1.400 (external, cli)", "Claude Code's user agent format")
    try expect(ClaudeCodeIdentity.userAgent(version: nil).hasPrefix("claude-cli/\(ClaudeCodeIdentity.fallbackVersion) "), "fallback version without Claude Code installed")
    let ineligible = Data(#"{"five_hour":null,"cedar_ember":{"eligible":false,"ineligible_reason":"surface"}}"#.utf8)
    try expect(BankedResetParser.claudeResetsStatus(ineligible) == "banked resets unavailable: surface", "ineligible reason is reported")
    try expect(BankedResetParser.claude(ineligible) == nil, "no resets when ineligible")
    let two = Data(#"{"cedar_ember":{"eligible":true,"grants":[{"id":"g1","label":"Limit reset","resets_total":2,"resets_left":2,"ends_at":"2026-12-01T00:00:00Z","paused":false,"usable_now":true,"clears":["five_hour"]}]}}"#.utf8)
    try expect(BankedResetParser.claudeResetsStatus(two) == "banked resets: 2", "count reported")
    try expect(BankedResetParser.claude(two)?.count == 2, "two resets parsed")
    try expect(BankedResetParser.claudeResetsStatus(Data("{}".utf8)) == nil, "no block, nothing to say")
}


// MARK: - v0.10.6: honour Retry-After

private struct RateLimitedHTTPClient: HTTPClient {
    let retryAfter: TimeInterval?
    func data(for request: URLRequest) async throws -> HTTPResponse {
        HTTPResponse(data: Data("{}".utf8), statusCode: 429, retryAfter: retryAfter)
    }
}

func testRetryAfterIsParsedAndKept() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    try expect(RetryAfter.parse("120", now: now) == 120, "delay-seconds")
    try expect(RetryAfter.parse(" 0 ", now: now) == 0, "zero allowed")
    try expect(RetryAfter.parse(nil, now: now) == nil && RetryAfter.parse("soon", now: now) == nil && RetryAfter.parse("-5", now: now) == nil, "absent or junk -> nil")
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    let httpDate = formatter.string(from: now.addingTimeInterval(1800))
    try expect(RetryAfter.parse(httpDate, now: now) == 1800, "HTTP date: \(httpDate) -> \(String(describing: RetryAfter.parse(httpDate, now: now)))")

    let codex = CodexProvider(authReader: StubCodexAuth(accountID: "a"), httpClient: RateLimitedHTTPClient(retryAfter: 900))
    let result = runBlocking { await codex.fetchUsage() }
    guard case .failure(.rateLimited) = result else { throw TestFailure(description: "429 -> rateLimited: \(result)") }
    try expect(codex.rateLimitRetryAfter() == 900, "Codex keeps the server's Retry-After")
    let silent = CodexProvider(authReader: StubCodexAuth(accountID: "a"), httpClient: RateLimitedHTTPClient(retryAfter: nil))
    _ = runBlocking { await silent.fetchUsage() }
    try expect(silent.rateLimitRetryAfter() == nil, "no header, no hint")
    try expect(OpenRouterProvider().rateLimitRetryAfter() == nil, "providers without it default to nil")
}


// MARK: - v0.11.0: Paranoid Mode

/// Canned GeoIP answers by host; counts lookups per host.
private final class GeoStubHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: (status: Int, body: String)?]
    private(set) var calls: [String: Int] = [:]

    init(_ answers: [String: (status: Int, body: String)?]) { self.answers = answers }

    func set(_ host: String, _ answer: (status: Int, body: String)?) { lock.withLock { answers[host] = answer } }
    func count(_ host: String) -> Int { lock.withLock { calls[host] ?? 0 } }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        let host = request.url?.host ?? ""
        let answer: (status: Int, body: String)?? = lock.withLock {
            calls[host, default: 0] += 1
            return answers[host]
        }
        guard let configured = answer, let reply = configured else { throw URLError(.cannotConnectToHost) }
        return HTTPResponse(data: Data(reply.body.utf8), statusCode: reply.status)
    }
}

/// Records every request; must never be reached when the gate blocks.
private final class CountingHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var requestCount: Int { lock.withLock { count } }
    func data(for request: URLRequest) async throws -> HTTPResponse {
        lock.withLock { count += 1 }
        return HTTPResponse(data: Data("{}".utf8), statusCode: 200)
    }
}

private func trace(_ loc: String) -> (status: Int, body: String) {
    (200, "fl=123\nh=1.1.1.1\nip=203.0.113.7\nts=1.0\nvisit_scheme=https\nloc=\(loc)\ntls=TLSv1.3\n")
}

private func makeGate(_ geo: GeoStubHTTPClient, allowed: Set<String>?) -> GeoGate {
    GeoGate(configuration: { allowed.map { ParanoidConfiguration(allowedCountries: $0) } },
            sources: [CloudflareTraceGeoSource(), IPInfoGeoSource()], httpClient: geo, cacheTTL: 60)
}

func testCountryCodeNormalization() throws {
    try expect(CountryCode.normalize(" nl\n") == "NL", "trimmed and uppercased")
    try expect(CountryCode.normalize("XX") == nil, "Cloudflare unknown is not a country")
    try expect(CountryCode.normalize("T1") == nil, "Tor marker is not a country")
    try expect(CountryCode.normalize("NLD") == nil && CountryCode.normalize("") == nil && CountryCode.normalize(nil) == nil, "only alpha-2")
    try expect(CountryCode.normalize("<html>") == nil, "junk rejected")
    try expect(CountryCode.isKnownRegion("lv") && !CountryCode.isKnownRegion("QQ"), "known regions only")
    try expect(ParanoidConfiguration(allowedCountries: ["nl", "de", "bogus"]).allowedCountries == ["NL", "DE"], "configuration normalizes")
}

func testGeoSourcesParseTheirAnswers() throws {
    try expect(CloudflareTraceGeoSource().parseCountry(Data(trace("NL").body.utf8)) == "NL", "trace loc=")
    try expect(CloudflareTraceGeoSource().parseCountry(Data("ip=1.2.3.4\n".utf8)) == nil, "no loc line")
    try expect(CloudflareTraceGeoSource().parseCountry(Data(trace("XX").body.utf8)) == nil, "unknown loc")
    try expect(IPInfoGeoSource().parseCountry(Data("NL\n".utf8)) == "NL", "ipinfo bare code")
    try expect(IPInfoGeoSource().parseCountry(Data(#"{"error":"rate limit"}"#.utf8)) == nil, "ipinfo error body")
}

func testGeoCheckNeedsEveryAllowedAnswer() throws {
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    func check(_ a: String?, _ b: String?, allowed: Set<String> = ["NL"]) -> GeoCheck {
        GeoCheck(observations: [
            GeoObservation(source: "1.1.1.1", country: a, failure: a == nil ? "timed out" : nil),
            GeoObservation(source: "ipinfo.io", country: b, failure: b == nil ? "HTTP 429" : nil)
        ], allowedCountries: allowed, checkedAt: at)
    }
    try expect(check("NL", "NL").permitsRequests, "both NL")
    try expect(check("NL", "NL").summary == "exit IP in NL", check("NL", "NL").summary)
    try expect(!check("DE", "DE").permitsRequests && check("DE", "DE").summary == "exit IP in DE", "both DE")
    try expect(!check("NL", "DE").permitsRequests, "disagreement blocks")
    try expect(check("NL", "DE").summary == "GeoIP sources disagree (NL / DE)", check("NL", "DE").summary)
    try expect(check("NL", "DE", allowed: ["NL", "DE"]).permitsRequests, "two allowed countries both pass")
    try expect(!check("NL", nil).permitsRequests, "a failed source blocks (fail-closed)")
    try expect(check("NL", nil).summary == "GeoIP lookup failed (ipinfo.io: HTTP 429)", check("NL", nil).summary)
    try expect(!GeoCheck(observations: [], allowedCountries: ["NL"], checkedAt: at).permitsRequests, "no observations blocks")
}

func testGeoGateOffSendsNothing() throws {
    let geo = GeoStubHTTPClient(["1.1.1.1": trace("DE"), "ipinfo.io": (200, "DE")])
    let gate = makeGate(geo, allowed: nil)
    let verdict = runBlocking { await gate.verify() }
    try expect(verdict == .disabled && verdict.permitsRequests, "off: pass-through")
    try expect(geo.count("1.1.1.1") == 0 && geo.count("ipinfo.io") == 0, "off: no GeoIP lookups either")
}

func testGeoGateBlocksAndAllows() throws {
    let geo = GeoStubHTTPClient(["1.1.1.1": trace("NL"), "ipinfo.io": (200, "NL\n")])
    let gate = makeGate(geo, allowed: ["NL"])
    try expect(runBlocking { await gate.verify() }.permitsRequests, "NL allowed")

    geo.set("ipinfo.io", (200, "DE"))
    try expect(runBlocking { await gate.verify() }.permitsRequests, "cached within TTL")
    try expect(geo.count("ipinfo.io") == 1, "one lookup covers a poll's calls")

    runBlocking { await gate.invalidate() }
    let afterChange = runBlocking { await gate.verify() }
    try expect(!afterChange.permitsRequests, "network change re-checks and blocks on DE")
    try expect(geo.count("ipinfo.io") == 2 && geo.count("1.1.1.1") == 2, "both sources asked again")

    geo.set("ipinfo.io", nil) // unreachable
    runBlocking { await gate.invalidate() }
    let unreachable = runBlocking { await gate.verify() }
    try expect(!unreachable.permitsRequests, "unreachable source blocks")
    try expect(unreachable.check?.summary == "GeoIP lookup failed (ipinfo.io: unreachable)", unreachable.check?.summary ?? "nil")

    let empty = makeGate(geo, allowed: [])
    try expect(!runBlocking { await empty.verify() }.permitsRequests, "no allowed countries: nothing goes out")
}

func testGeoGatedClientNeverSendsWhenBlocked() throws {
    let geo = GeoStubHTTPClient(["1.1.1.1": trace("DE"), "ipinfo.io": (200, "DE")])
    let base = CountingHTTPClient()
    let client = GeoGatedHTTPClient(base: base, gate: makeGate(geo, allowed: ["NL"]))
    let request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
    let outcome: String = runBlocking {
        do { _ = try await client.data(for: request); return "sent" }
        catch UsageError.geoBlocked(let summary) { return summary }
        catch { return "other: \(error)" }
    }
    try expect(outcome == "exit IP in DE", "blocked with summary: \(outcome)")
    try expect(base.requestCount == 0, "the provider request was never sent")

    let geoNL = GeoStubHTTPClient(["1.1.1.1": trace("NL"), "ipinfo.io": (200, "NL")])
    let allowedClient = GeoGatedHTTPClient(base: base, gate: makeGate(geoNL, allowed: ["NL"]))
    _ = runBlocking { try? await allowedClient.data(for: request) }
    try expect(base.requestCount == 1, "allowed: sent once")
}

func testProvidersReportGeoBlockWithoutSending() throws {
    let geo = GeoStubHTTPClient(["1.1.1.1": trace("DE"), "ipinfo.io": (200, "DE")])
    let gate = makeGate(geo, allowed: ["NL"])

    let codexBase = CountingHTTPClient()
    let codex = CodexProvider(authReader: StubCodexAuth(accountID: "a"), httpClient: GeoGatedHTTPClient(base: codexBase, gate: gate))
    let codexResult = runBlocking { await codex.fetchUsage() }
    guard case .failure(.geoBlocked) = codexResult else { throw TestFailure(description: "Codex: expected geoBlocked, got \(codexResult)") }
    try expect(codexBase.requestCount == 0, "Codex sent nothing")

    // An expired own credential would be refreshed: the refresh must not go
    // out either, and the login must not be reported as expired.
    let reader = StubClaudeReader([
        ClaudeCredentialCandidate(credentials: ClaudeCredentials(accessToken: "own-old", refreshToken: "own-rt", expiresAt: pastMillis), source: .claudexbar)
    ])
    let claudeBase = RoutingHTTPClient(refreshStatus: 200, usageStatusByToken: [:], usageBody: Data())
    let claude = ClaudeProvider(credentialReader: reader, httpClient: GeoGatedHTTPClient(base: claudeBase, gate: gate), persistRefreshed: { _ in })
    let claudeResult = runBlocking { await claude.fetchUsage() }
    guard case .failure(.geoBlocked) = claudeResult else { throw TestFailure(description: "Claude: expected geoBlocked, got \(claudeResult)") }
    try expect(claudeBase.requests.isEmpty, "Claude sent nothing, not even the token refresh")
    try expect(reader.discardCount == 0, "the own session is kept")
}

func testGeoBlockedErrorIsTransientWithGeoLabel() throws {
    let error = UsageError.geoBlocked("exit IP in DE")
    try expect(error.statusLabel == "geo", "menu shows geo")
    try expect(error.isTransient, "last numbers stay on screen")
    try expect(error.sanitizedDescription == "Blocked by Paranoid Mode: exit IP in DE", error.sanitizedDescription)
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
}

func testIPInfoUsesLiteWithTokenInHeaderOnly() throws {
    let anonymous = IPInfoGeoSource().makeRequest(timeout: 5)
    try expect(anonymous.url == IPInfoGeoSource.publicURL && anonymous.value(forHTTPHeaderField: "Authorization") == nil, "no token: public endpoint")
    let lite = IPInfoGeoSource(token: { " abc123 " }).makeRequest(timeout: 5)
    try expect(lite.url == IPInfoGeoSource.liteURL, "token: Lite endpoint")
    try expect(lite.value(forHTTPHeaderField: "Authorization") == "Bearer abc123", "token in the header, trimmed")
    try expect(lite.url?.query == nil && !(lite.url?.absoluteString.contains("abc123") ?? true), "token never in the URL")
    let json = Data(#"{"ip":"203.0.113.7","asn":"AS1","as_name":"x","as_domain":"x.nl","country_code":"NL","country":"Netherlands","continent_code":"EU","continent":"Europe"}"#.utf8)
    try expect(IPInfoGeoSource().parseCountry(json) == "NL", "Lite JSON country_code")
    try expect(IPInfoGeoSource().parseCountry(Data(#"{"error":{"title":"Unknown token"}}"#.utf8)) == nil, "error JSON")
}

func testGeoQuotaAndTokenFailuresAreNamed() throws {
    let geo = GeoStubHTTPClient(["1.1.1.1": trace("NL"), "ipinfo.io": (429, "You've hit the daily limit")])
    let anonymous = makeGate(geo, allowed: ["NL"])
    let check = try expectNonNil(runBlocking { await anonymous.verify() }.check, "checked")
    try expect(!check.permitsRequests, "quota exhausted blocks (fail-closed)")
    try expect(check.quotaExhaustedSources == ["ipinfo.io"], "quota source named: \(check.quotaExhaustedSources)")
    try expect(check.summary.contains("ipinfo.io: daily limit reached"), check.summary)

    let geoLite = GeoStubHTTPClient(["1.1.1.1": trace("NL"), "api.ipinfo.io": (403, #"{"error":"bad"}"#)])
    let withToken = GeoGate(configuration: { ParanoidConfiguration(allowedCountries: ["NL"]) },
                            sources: GeoGate.defaultSources(ipinfoToken: { "bad-token" }), httpClient: geoLite)
    let rejected = try expectNonNil(runBlocking { await withToken.verify() }.check, "checked")
    try expect(!rejected.permitsRequests && rejected.quotaExhaustedSources.isEmpty, "a rejected token is not a quota")
    try expect(rejected.summary.contains("token rejected (HTTP 403)"), rejected.summary)
    try expect(geoLite.count("ipinfo.io") == 0 && geoLite.count("api.ipinfo.io") == 1, "with a token only the Lite endpoint is used")
}

func testBlockedVerdictIsNotRecheckedEveryPoll() throws {
    let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
    let geo = GeoStubHTTPClient(["1.1.1.1": trace("DE"), "ipinfo.io": (200, "DE")])
    let gate = GeoGate(configuration: { ParanoidConfiguration(allowedCountries: ["NL"]) }, httpClient: geo,
                       cacheTTL: 20, blockedRecheckInterval: 300, now: { clock.now })
    try expect(!runBlocking { await gate.verify() }.permitsRequests, "DE blocks")
    for _ in 0..<4 {
        clock.advance(60) // one-minute polls
        try expect(!runBlocking { await gate.verify() }.permitsRequests, "still blocked")
    }
    try expect(geo.count("ipinfo.io") == 1, "no new lookups while held back: \(geo.count("ipinfo.io"))")
    clock.advance(61)
    _ = runBlocking { await gate.verify() }
    try expect(geo.count("ipinfo.io") == 2, "asked again after 5 min")

    geo.set("1.1.1.1", trace("NL")); geo.set("ipinfo.io", (200, "NL"))
    runBlocking { await gate.invalidate() } // network change
    try expect(runBlocking { await gate.verify() }.permitsRequests, "a network change re-checks at once")
    clock.advance(30)
    try expect(runBlocking { await gate.verify() }.permitsRequests, "allowed")
    try expect(geo.count("ipinfo.io") == 4, "allowed answers are re-checked each poll (20 s cache)")
}

func testGeoProbeWorksWithModeOff() throws {
    let geo = GeoStubHTTPClient(["1.1.1.1": trace("NL"), "ipinfo.io": (200, "NL")])
    let gate = makeGate(geo, allowed: nil) // mode off
    let check = runBlocking { await gate.probe(allowedCountries: ["nl"]) }
    try expect(check.permitsRequests && check.observedCountries == ["NL"], "probe looks up even with the mode off: \(check.summary)")
    try expect(geo.count("ipinfo.io") == 1, "one fresh lookup")
    try expect(runBlocking { await gate.lastCheck } == nil, "with the mode off it doesn't become the gate's answer")
    try expect(runBlocking { await gate.verify() } == .disabled, "mode still off")
    let blocked = runBlocking { await gate.probe(allowedCountries: ["DE"]) }
    try expect(!blocked.permitsRequests && geo.count("ipinfo.io") == 2, "probe always asks again")
}

private func geojs(_ cc: String, ip: String = "38.117.87.94") -> (status: Int, body: String) {
    (200, #"{"organization_name":"Nextremum s.r.o.","country_code":"\#(cc)","ip":"\#(ip)","city":"Amsterdam","country":"Netherlands"}"#)
}

private func traceIP(_ loc: String, ip: String) -> (status: Int, body: String) {
    (200, "fl=1\nh=1.1.1.1\nip=\(ip)\nts=1.0\nloc=\(loc)\n")
}

private func threeSourceGate(_ geo: GeoStubHTTPClient, allowed: Set<String>, trusted: Set<String> = []) -> GeoGate {
    GeoGate(configuration: { ParanoidConfiguration(allowedCountries: allowed, trustedIPs: trusted) }, httpClient: geo, cacheTTL: 60)
}

func testIPAddressNormalization() throws {
    try expect(IPAddressText.normalize(" 38.117.87.94\n") == "38.117.87.94", "IPv4")
    try expect(IPAddressText.normalize("2001:DB8:0:0::1") == "2001:db8::1", "IPv6 canonical: \(IPAddressText.normalize("2001:DB8:0:0::1") ?? "nil")")
    try expect(IPAddressText.normalize("[2001:db8::1]") == "2001:db8::1", "bracketed IPv6")
    try expect(IPAddressText.normalize("38.117.87") == nil && IPAddressText.normalize("example.com") == nil && IPAddressText.normalize("") == nil, "junk rejected")
    try expect(ParanoidConfiguration(allowedCountries: [], trustedIPs: ["nope", "38.117.87.94"]).trustedIPs == ["38.117.87.94"], "config normalizes IPs")
}

func testGeoSourcesReportTheExitIP() throws {
    try expect(CloudflareTraceGeoSource().parseIP(Data(traceIP("DE", ip: "38.117.87.94").body.utf8)) == "38.117.87.94", "trace ip=")
    let lite = Data(#"{"ip":"38.117.87.94","country_code":"NL"}"#.utf8)
    try expect(IPInfoGeoSource().parseIP(lite) == "38.117.87.94", "ipinfo ip")
    let publicJSON = Data(#"{"ip":"38.117.87.94","city":"Amsterdam","country":"NL","org":"AS208962"}"#.utf8)
    try expect(IPInfoGeoSource().parseCountry(publicJSON) == "NL", "public /json country")
    try expect(GeoJSGeoSource().parseCountry(Data(geojs("NL").body.utf8)) == "NL", "geojs country_code")
    try expect(GeoJSGeoSource().parseIP(Data(geojs("NL").body.utf8)) == "38.117.87.94", "geojs ip")
    try expect(GeoJSGeoSource().parseCountry(Data("<html>".utf8)) == nil, "geojs junk")
}

func testTwoOfThreeSourcesDecide() throws {
    // The real case: Cloudflare's database still says DE, IPinfo and GeoJS say NL.
    let geo = GeoStubHTTPClient(["1.1.1.1": trace("DE"), "ipinfo.io": (200, #"{"ip":"38.117.87.94","country":"NL"}"#), "get.geojs.io": geojs("NL")])
    let check = try expectNonNil(runBlocking { await threeSourceGate(geo, allowed: ["NL"]).verify() }.check, "checked")
    try expect(check.majority == 2 && check.allowedVotes == 2, "2 of 3")
    try expect(check.permitsRequests, "a majority of sources confirm NL: \(check.summary)")
    try expect(check.summary == "exit IP in NL (2 of 3 sources; 1.1.1.1 says DE)", check.summary)

    // One source down, the other two disagree: blocked.
    let split = GeoStubHTTPClient(["1.1.1.1": trace("DE"), "ipinfo.io": (429, "limit"), "get.geojs.io": geojs("NL")])
    let blocked = try expectNonNil(runBlocking { await threeSourceGate(split, allowed: ["NL"]).verify() }.check, "checked")
    try expect(!blocked.permitsRequests, "1 of 3 isn't enough")
    try expect(blocked.summary.contains("1 of 3 confirm an allowed country, 2 needed"), blocked.summary)
    try expect(blocked.quotaExhaustedSources == ["ipinfo.io"], "quota still named")

    // One source down, the other two agree on NL: allowed.
    let down = GeoStubHTTPClient(["1.1.1.1": trace("NL"), "get.geojs.io": geojs("NL")])
    try expect(runBlocking { await threeSourceGate(down, allowed: ["NL"]).verify() }.permitsRequests, "2 of 3 with one unreachable")

    // Majority elsewhere: blocked.
    let de = GeoStubHTTPClient(["1.1.1.1": trace("DE"), "ipinfo.io": (200, #"{"country":"DE"}"#), "get.geojs.io": geojs("NL")])
    try expect(!runBlocking { await threeSourceGate(de, allowed: ["NL"]).verify() }.permitsRequests, "2 of 3 say DE")
}

func testTrustedExitIPPassesWhateverTheCountry() throws {
    let ip = "38.117.87.94"
    let allDE = GeoStubHTTPClient(["1.1.1.1": traceIP("DE", ip: ip), "ipinfo.io": (200, #"{"ip":"38.117.87.94","country":"DE"}"#), "get.geojs.io": geojs("DE")])
    try expect(!runBlocking { await threeSourceGate(allDE, allowed: ["NL"]).verify() }.permitsRequests, "untrusted DE blocks")
    let trusted = try expectNonNil(runBlocking { await threeSourceGate(allDE, allowed: ["NL"], trusted: [ip]).verify() }.check, "checked")
    try expect(trusted.permitsRequests && trusted.permittedByTrustedIP && trusted.trustedExitIP == ip, "trusted IP passes")
    try expect(trusted.summary == "exit IP 38.117.87.94 is trusted (sources say DE)", trusted.summary)

    // Most sources see another IP (VPN switched node): the trust doesn't apply.
    let moved = GeoStubHTTPClient(["1.1.1.1": traceIP("DE", ip: "198.51.100.9"), "ipinfo.io": (200, #"{"ip":"198.51.100.9","country":"DE"}"#), "get.geojs.io": geojs("DE", ip: ip)])
    try expect(!runBlocking { await threeSourceGate(moved, allowed: ["NL"], trusted: [ip]).verify() }.permitsRequests, "only 1 of 3 sees the trusted IP")

    // Trusted IPs alone (no countries) still mean a lookup, not "nothing allowed".
    let onlyTrusted = try expectNonNil(runBlocking { await threeSourceGate(allDE, allowed: [], trusted: [ip]).verify() }.check, "checked")
    try expect(onlyTrusted.permitsRequests, "trusted IP with no countries: \(onlyTrusted.summary)")
    try expect(onlyTrusted.consensusIP == ip, "consensus IP for 'Trust Current Exit IP'")
}

// MARK: - v0.13.0: second golden hour

func testTwoGoldenHoursSpacing() throws {
    let five: TimeInterval = 5 * 3600
    let two = GoldenHour(hour: 14, minute: 0)
    try expect(two.isCompatible(with: GoldenHour(hour: 19, minute: 0), windowDuration: five), "exactly one window apart")
    try expect(!two.isCompatible(with: GoldenHour(hour: 18, minute: 59), windowDuration: five), "a minute short")
    try expect(!GoldenHour(hour: 23, minute: 0).isCompatible(with: GoldenHour(hour: 3, minute: 0), windowDuration: five), "4 h across midnight")
    try expect(GoldenHour(hour: 22, minute: 0).isCompatible(with: GoldenHour(hour: 3, minute: 0), windowDuration: five), "5 h across midnight")
    try expect(!two.isCompatible(with: two, windowDuration: five), "the same time twice")
}

func testTwoGoldenHoursBothHitEveryDay() throws {
    let five: TimeInterval = 5 * 3600
    for (a, b) in [(14, 19), (12, 20), (9, 21), (2, 21)] {
        let golden = [GoldenHour(hour: a, minute: 0), GoldenHour(hour: b, minute: 0)]
        var now = msk(1, 0)
        var resets: Set<Date> = []
        while now < msk(6, 0) {
            switch GoldenHourPlanner.decide(golden: golden, windowDuration: five, now: now, calendar: moscow) {
            case .anchorNow: now = now.addingTimeInterval(five); resets.insert(now)
            case .holdUntil(let at): now = at
            }
        }
        for day in 2...5 {
            try expect(resets.contains(msk(day, a)) && resets.contains(msk(day, b)), "\(a):00 and \(b):00 both hit on day \(day)")
        }
    }
}

func testTwoGoldenHoursHandoverAndLateness() throws {
    let five: TimeInterval = 5 * 3600
    let golden = [GoldenHour(hour: 14, minute: 0), GoldenHour(hour: 19, minute: 0)]
    func missed(reset: Date, now: Date) -> Bool {
        GoldenHourPlanner.isMissed(golden: golden, windowDuration: five, runningWindowResetsAt: reset, now: now, calendar: moscow)
    }
    // 14:00 is both the first reset and the second one's anchor time.
    try expect(!missed(reset: msk(2, 14, 3), now: msk(2, 14, 1)), "the first window ending a few minutes late doesn't cost 19:00")
    try expect(missed(reset: msk(2, 16), now: msk(2, 14, 1)), "a window running until 16:00 does")

    // Overslept 09:00: starting at 11:00 would run to 16:00 and cost 19:00 too.
    try expect(GoldenHourPlanner.decide(golden: golden, windowDuration: five, now: msk(2, 11), calendar: moscow) == .holdUntil(msk(2, 14)), "late for 14:00: aim for 19:00")
    let far = [GoldenHour(hour: 14, minute: 0), GoldenHour(hour: 22, minute: 0)]
    try expect(GoldenHourPlanner.decide(golden: far, windowDuration: five, now: msk(2, 11), calendar: moscow) == .anchorNow, "11:00–16:00 fits before the 17:00 anchor")

    // What the "can't make it" notification names as next.
    try expect(GoldenHourPlanner.nextReachable(golden, windowDuration: five, from: msk(2, 12), calendar: moscow).reset == msk(2, 19), "window over at 12:00: 19:00 today")
    try expect(GoldenHourPlanner.nextReachable(golden, windowDuration: five, from: msk(2, 16), calendar: moscow).reset == msk(3, 14), "window over at 16:00: tomorrow 14:00")
    try expect(GoldenHourPlanner.nextReachable(golden, windowDuration: five, from: msk(2, 14, 10), calendar: moscow).reset == msk(2, 19), "exactly at the tolerance still counts")
    let slept = GoldenHourPlanner.sleptThroughAnchor(golden: golden, windowDuration: five, lastSeen: msk(2, 7), now: msk(2, 15), calendar: moscow)
    try expect(slept?.reset == msk(2, 19), "slept through both anchors: one report, for the latest")
}

let tests: [(String, () throws -> Void)] = [
    ("two golden hours: spacing", testTwoGoldenHoursSpacing),
    ("two golden hours both hit every day", testTwoGoldenHoursBothHitEveryDay),
    ("two golden hours: hand-over and lateness", testTwoGoldenHoursHandoverAndLateness),
    ("IP address normalization", testIPAddressNormalization),
    ("GeoIP sources report the exit IP", testGeoSourcesReportTheExitIP),
    ("two of three sources decide", testTwoOfThreeSourcesDecide),
    ("trusted exit IP passes whatever the country", testTrustedExitIPPassesWhateverTheCountry),
    ("geo probe works with the mode off", testGeoProbeWorksWithModeOff),
    ("IPinfo Lite with token in header only", testIPInfoUsesLiteWithTokenInHeaderOnly),
    ("GeoIP quota and token failures named", testGeoQuotaAndTokenFailuresAreNamed),
    ("blocked verdict not re-checked every poll", testBlockedVerdictIsNotRecheckedEveryPoll),
    ("country code normalization", testCountryCodeNormalization),
    ("GeoIP sources parse answers", testGeoSourcesParseTheirAnswers),
    ("geo check needs every answer allowed", testGeoCheckNeedsEveryAllowedAnswer),
    ("geo gate off sends nothing", testGeoGateOffSendsNothing),
    ("geo gate blocks, allows, caches, re-checks", testGeoGateBlocksAndAllows),
    ("gated client never sends when blocked", testGeoGatedClientNeverSendsWhenBlocked),
    ("providers report geo block without sending", testProvidersReportGeoBlockWithoutSending),
    ("geoBlocked is transient with geo label", testGeoBlockedErrorIsTransientWithGeoLabel),
    ("Retry-After parsed and kept", testRetryAfterIsParsedAndKept),
    ("Claude identity and banked-resets status", testClaudeIdentityAndResetsStatus),
    ("golden hour late anchor and slept-through", testGoldenHourLateAnchorAndSleptThrough),
    ("CODEX_HOME resolution and keyring store", testCodexHomeResolution),
    ("plan cache is per credential", testPlanCacheIsPerCredential),
    ("availability states are not percentages", testAvailabilityStatesAreNotPercentages),
    ("preemptive refresh never reuses the spent token", testPreemptiveRefreshNeverReusesTheSpentToken),
    ("Claude without weekly window has no fake zero", testClaudeWithoutWeeklyWindowHasNoFakeZero),
    ("executable resolver finds non-standard installs", testExecutableResolverFindsNonStandardInstalls),
    ("process runner stops children too", testProcessRunnerStopsChildrenToo),
    ("OpenCode Free reset from real refusal", testOpenCodeFreeResetFromRealRefusal),
    ("OpenCode Free limits are per model", testOpenCodeFreeLimitsArePerModel),
    ("OpenCode Free state ages", testOpenCodeFreeStateAges),
    ("OpenCode Free reads files per model", testOpenCodeFreeReadsFilesPerModel),
    ("free catalog from verbose output; clean env", testFreeCatalogFromVerboseOutput),
    ("OpenCode Free scans truncated log lines", testOpenCodeFreeScansTruncatedLogLines),
    ("probe catalog and model choice", testProbeCatalogAndModelChoice),
    ("probe outcome classification", testProbeOutcomeClassification),
    ("probe schedule", testProbeSchedule),
    ("process runner stops on condition", testProcessRunnerStopsOnCondition),
    ("plan labels", testPlanLabels),
    ("providers carry plan labels", testProvidersCarryPlanLabels),
    ("Claude included credit from real response", testClaudeIncludedCreditFromRealResponse),
    ("opencode updates stay in installed major", testOpencodeUpdatesStayInInstalledMajor),
    ("Codex banked reset parsing", testCodexBankedResetParsing),
    ("Claude banked reset parsing", testClaudeBankedResetParsing),
    ("Codex provider attaches resets and caches details", testCodexProviderAttachesResetsAndCachesDetails),
    ("Claude request asks for banked resets", testClaudeRequestAsksForBankedResets),
    ("providers list alphabetically", testProvidersListAlphabetically),
    ("golden hour decisions", testGoldenHourDecisions),
    ("golden hour chain hits target without skipping windows", testGoldenHourChainHitsTargetWithoutSkippingWindows),
    ("golden hour miss detection", testGoldenHourMissDetection),
    ("auto-start caps follow window length", testAutoStartCapsFollowWindowLength),
    ("CLI update selection defaults", testCLIUpdateSelectionDefaults),
    ("opencode CLI version and capabilities", testOpencodeCLIVersionAndCapabilities),
    ("OpenRouter parses quota and credits", testOpenRouterParsesQuotaAndCredits),
    ("OpenRouter prefers key limit; partial quota", testOpenRouterPrefersKeyLimitAndPartialQuota),
    ("OpenCode Go parses documented shape", testOpenCodeGoParsesDocumentedShape),
    ("OpenCode Go tolerates alternate shapes", testOpenCodeGoToleratesAlternateShapes),
    ("opencode key reader and defaults", testOpencodeKeyReaderAndDefaults),
    ("OpenCode Go HTTP outcomes", testOpenCodeGoHTTPOutcomes),
    ("working own session never reads Claude Code keychain", testWorkingOwnSessionNeverReadsClaudeCodeKeychain),
    ("dead own session still falls back lazily", testDeadOwnSessionStillFallsBackLazily),
    ("edge block is recognised, with IP", testEdgeBlockIsRecognisedWithIP),
    ("edge block detection is narrow", testEdgeBlockDetectionIsNarrow),
    ("providers report edge block", testProvidersReportEdgeBlock),
    ("update checker targets the fork", testUpdateCheckerTargetsTheFork),
    ("update checker parses release with assets", testUpdateCheckerParsesReleaseWithAssets),
    ("update checksum verification", testUpdateChecksumVerification),
    ("dead own session falls back to fresh Claude Code login", testDeadOwnSessionFallsBackToFreshClaudeCodeLogin),
    ("Claude Code credential is never refreshed", testClaudeCodeCredentialIsNeverRefreshed),
    ("Claude Code 401 does not trigger refresh", testClaudeCode401DoesNotTriggerRefresh),
    ("full but started window shows countdown", testFullButStartedWindowShowsCountdown),
    ("unstarted window shapes still show window name", testUnstartedWindowShapesStillShowWindowName),
    ("auto-start acts on first observation after sleeping through a reset", testAutoStartActsOnFirstObservationAfterSleepingThroughReset),
    ("auto-start without a passed boundary still needs several samples", testAutoStartWithoutPassedBoundaryStillNeedsSeveralSamples),
    ("auto-start sliding provider uses passed boundary, never stores sliding reset", testAutoStartSlidingProviderUsesPassedBoundaryButNeverStoresSlidingReset),
    ("auto-start state keeps last known reset across decoding", testAutoStartStateKeepsLastKnownResetAcrossDecoding),
    ("percent mode shows used or remaining", testPercentModeShowsUsedOrRemaining),
    ("pace projects exhaustion before reset", testPaceProjectsExhaustionBeforeReset),
    ("pace: on track, and no projection without evidence", testPaceOnTrackAndInsufficientEvidence),
    ("providers report window durations", testProvidersReportWindowDurations),
    ("ProcessRunner captures exit code and streams", testProcessRunnerCapturesExitCodeAndStreams),
    ("ProcessRunner drains large output without deadlock", testProcessRunnerDrainsLargeOutputWithoutDeadlock),
    ("ProcessRunner times out and reports launch failure", testProcessRunnerTimesOutAndReportsLaunchFailure),
    ("ProcessRunner excerpt is single-line and redacted", testProcessRunnerExcerptIsSingleLineAndRedacted),
    ("auto-start launch failure rolls back and backs off", testAutoStartLaunchFailureRollsBackAndBacksOff),
    ("auto-start launch failures never trip breaker; backoff caps", testAutoStartLaunchFailuresNeverTripBreakerAndBackoffCaps),
    ("auto-start breaker auto-resets after cooling off", testAutoStartBreakerAutoResetsAfterCoolingOff),
    ("auto-start clears breaker tripped by legacy version", testAutoStartClearsBreakerTrippedByLegacyVersion),
    ("auto-start state decodes older persisted shape", testAutoStartStateDecodesOlderPersistedShape),
    ("Codex sends chatgpt-account-id when known", testCodexSendsAccountIDHeaderWhenKnown),
    ("Codex auth reader reads account_id", testCodexAuthReaderReadsAccountID),
    ("Claude refresh body escapes reserved characters", testClaudeTokenRefreshBodyEscapesReservedCharacters),
    ("auto-start detects pinned/unstarted window", testAutoStartDetectsPinnedWindow),
    ("auto-start ignores an already-ticking window", testAutoStartDoesNotFireOnTickingWindow),
    ("auto-start requires real elapsed time, not just sample count", testAutoStartRequiresMinimumSpanNotJustSampleCount),
    ("auto-start respects cooldown and daily cap", testAutoStartRespectsCooldownAndDailyCap),
    ("auto-start circuit-breaks after repeated unconfirmed attempts", testAutoStartCircuitBreaksAfterRepeatedUnconfirmedAttempts),
    ("auto-start clears stale history across a sleep/organic-reset gap", testAutoStartResetsHistoryAcrossAnOrganicWindowResetGap),
    ("auto-start detects explicit nil-resetAt signal (real Claude timeline)", testAutoStartDetectsExplicitNilResetAtSignal),
    ("auto-start does not fire on a single nil-resetAt blip", testAutoStartDoesNotFireOnSingleNilResetBlip),
    ("auto-start confirms anchor when nil-resetAt becomes real", testAutoStartConfirmsAnchorWhenNilResetBecomesReal),
    ("auto-start high-confidence fires on a single observation", testAutoStartHighConfidenceFiresOnSingleObservation),
    ("auto-start high-confidence still respects cooldown", testAutoStartHighConfidenceStillRespectsCooldown),
    ("reset labels use absolute reset dates", testResetLabelsUseAbsoluteResetDates),
    ("countdown changes without new fetch", testCountdownChangesWhenNowChangesWithoutNewFetch),
    ("full window label vs exact partial percent", testFullWindowUsesWindowLabelButPartialShowsExactPercent),
    ("missing window unlimited formatting", testMissingWindowFormatsAsUnlimitedFiveHourWindow),
    ("Codex usage response parsing", testCodexUsageResponseParsing),
    ("Codex weekly-only usage parsing", testCodexUsageResponseParsingSupportsWeeklyOnlyWindow),
    ("Codex Go-plan monthly window parsing", testCodexUsageResponseParsingSupportsGoPlanMonthlyWindow),
    ("Claude usage response parsing", testClaudeUsageResponseParsingUsesSevenDayFallback),
    ("Claude env OAuth token", testClaudeCredentialReaderAcceptsOAuthEnvironmentToken),
    ("PKCE S256 challenge", testPKCEChallengeMatchesRFC7636Vector),
    ("Pasted code split", testPastedCodeSplitSeparatesCodeAndState),
    ("Authorize URL platform flow", testAuthorizeURLUsesPlatformFlowAndProvenScopes),
    ("OAuth token response parsing", testTokenResponseParsingBuildsCredentialWithExpiry),
    ("OAuth refresh rotation", testRefreshResponseParsingRotatesRefreshTokenAndFallsBack),
    ("Usage error transient classification", testUsageErrorTransientClassification),
    ("Update version comparison", testUpdateCheckerVersionComparison),
    ("CLI version parsing and availability", testCLIVersionParsingAndAvailability),
    ("Secret scanner redaction", testSecretScannerRedactsTokenShapedStringsFromLogMessages),
    ("Provider selection model", testProviderSelectionCyclesOnlyEnabledProviders),
    ("Provider selection paused mode", testProviderSelectionCanBeEmptyForPausedMode),
    ("usage delta tracker single provider", testUsageDeltaTrackerFindsSingleActiveProvider),
    ("usage delta tracker ties and magnitude", testUsageDeltaTrackerLargerDeltaWinsAndTiesDoNothing),
    ("usage delta tracker window reset", testUsageDeltaTrackerIgnoresWindowResets),
    ("usage delta tracker missing primary", testUsageDeltaTrackerIgnoresMissingPrimaryAndRebaselinesOnRestore),
    ("smart switch foreground debounce", testSmartSwitchForegroundNeedsStabilityThenSwitches),
    ("smart switch foreground beats delta", testSmartSwitchForegroundBeatsUsageDelta),
    ("smart switch delta without foreground", testSmartSwitchUsageDeltaSwitchesWithoutForeground),
    ("smart switch manual pin", testSmartSwitchManualPinBlocksAutoSwitchTemporarily),
    ("Smart provider text matcher", testSmartProviderTextMatcherDoesNotTreatClaudexBarAsClaude),
    ("threshold notification dedupe", testThresholdCreatesOneUsageNotificationPerCooldown),
    ("missing primary window notification", testMissingPrimaryWindowDoesNotNotify),
    ("notification cooldown starts on delivery", testNotificationCooldownStartsOnlyWhenNotificationIsDelivered),
    ("default usage notification cooldown", testDefaultUsageNotificationCooldownIsThreeHours),
    ("cross-provider hint", testCrossProviderHintRequiresTwentyFivePointAdvantage),
    ("recovery notification fires once", testRecoveryNotificationFiresOnceAfterDepletedWindowRestores),
    ("recovery notification off setting", testRecoveryNotificationRespectsNotificationOffSetting),
    ("recovery notification all enabled sources", testRecoveryNotificationEvaluatesAllEnabledSources)
]

for (name, test) in tests {
    do {
        try test()
        print("PASS \(name)")
    } catch {
        print("FAIL \(name): \(error)")
        exit(1)
    }
}

print("PASS \(tests.count) ClaudexBar core tests")
