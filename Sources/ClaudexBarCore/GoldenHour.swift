import Foundation

/// A local time of day (e.g. 14:00) at which a session window should reset
/// to 100%, every day.
public struct GoldenHour: Equatable, Sendable {
    public let hour: Int
    public let minute: Int

    public init(hour: Int, minute: Int) {
        self.hour = max(0, min(23, hour))
        self.minute = max(0, min(59, minute))
    }

    public init(minutesSinceMidnight: Int) {
        let m = ((minutesSinceMidnight % 1440) + 1440) % 1440
        self.init(hour: m / 60, minute: m % 60)
    }

    public var minutesSinceMidnight: Int { hour * 60 + minute }
    public var label: String { String(format: "%02d:%02d", hour, minute) }
}

/// One golden hour, or several a day: the planner takes either.
public protocol GoldenTimes {
    var goldenTimes: [GoldenHour] { get }
}

extension GoldenHour: GoldenTimes {
    public var goldenTimes: [GoldenHour] { [self] }

    /// Minutes between two daily times, the shorter way round the clock.
    public func minutesApart(from other: GoldenHour) -> Int {
        let gap = abs(minutesSinceMidnight - other.minutesSinceMidnight)
        return min(gap, 1440 - gap)
    }

    /// Two daily golden hours both work only if a whole window fits between
    /// them in either direction, midnight included.
    public func isCompatible(with other: GoldenHour, windowDuration: TimeInterval) -> Bool {
        TimeInterval(minutesApart(from: other) * 60) >= windowDuration
    }
}

extension Array: GoldenTimes where Element == GoldenHour {
    public var goldenTimes: [GoldenHour] { self }
}

/// Plans anchors so that a session window resets at the golden hour(s).
///
/// A window starts with the first message and resets `duration` later, so a
/// reset at golden time G needs an anchor at A = G − duration. (Anthropic
/// rounds a window's start *down* to 10 minutes, which can only move the reset
/// slightly earlier — at G the limit is still back to 100%.)
///
/// For an idle window at time `now`, with G the next golden time that can
/// still be met (one whose anchor time went by is skipped):
/// - a window started now that would end by A fits: anchor now, as usual —
///   earlier resets are never skipped;
/// - one that would still be running at A doesn't fit: hold until A (the only
///   case where the app deliberately waits — anchoring now would push the
///   next window past G);
/// - at A, or within the tolerance after it: anchor now.
public enum GoldenHourPlanner {
    public enum Decision: Equatable, Sendable {
        case anchorNow
        case holdUntil(Date)
    }

    /// The next golden time strictly after `now`, in local time (DST-aware).
    public static func nextGoldenTime(_ golden: some GoldenTimes, after now: Date, calendar: Calendar = .current) -> Date {
        golden.goldenTimes.compactMap { time in
            calendar.nextDate(
                after: now,
                matching: DateComponents(hour: time.hour, minute: time.minute, second: 0),
                matchingPolicy: .nextTime
            )
        }.min() ?? now.addingTimeInterval(24 * 60 * 60)
    }

    /// When to anchor so the window resets at the next golden time.
    public static func anchorTime(_ golden: some GoldenTimes, windowDuration: TimeInterval, after now: Date, calendar: Calendar = .current) -> (anchor: Date, reset: Date) {
        let reset = nextGoldenTime(golden, after: now, calendar: calendar)
        return (reset.addingTimeInterval(-windowDuration), reset)
    }

    /// The first golden time a window started at `now` or later can still
    /// hit: its anchor time is ahead, or passed by no more than `tolerance`.
    public static func nextReachable(_ golden: some GoldenTimes, windowDuration: TimeInterval, from now: Date, tolerance: TimeInterval = 10 * 60, calendar: Calendar = .current) -> (anchor: Date, reset: Date) {
        // "Strictly after", so step back a second to include the boundary.
        let reset = nextGoldenTime(golden, after: now.addingTimeInterval(windowDuration - tolerance - 1), calendar: calendar)
        return (reset.addingTimeInterval(-windowDuration), reset)
    }

    public static func decide(golden: some GoldenTimes, windowDuration: TimeInterval, now: Date, calendar: Calendar = .current) -> Decision {
        let (anchor, _) = nextReachable(golden, windowDuration: windowDuration, from: now, calendar: calendar)
        if now >= anchor { return .anchorNow }
        // Conservative: assume no rounding, i.e. the window ends a full
        // duration from now.
        if now.addingTimeInterval(windowDuration) <= anchor { return .anchorNow }
        return .holdUntil(anchor)
    }

    /// An anchor sent more than `tolerance` after the planned anchor time
    /// (the Mac slept through it) resets that much past the golden time, so
    /// it no longer counts as hitting it.
    public static func isLateAnchor(golden: some GoldenTimes, windowDuration: TimeInterval, now: Date, tolerance: TimeInterval = 10 * 60, calendar: Calendar = .current) -> Bool {
        let (anchor, _) = anchorTime(golden, windowDuration: windowDuration, after: now, calendar: calendar)
        return now > anchor.addingTimeInterval(tolerance)
    }

    /// The most recent golden time whose anchor moment (anchor + tolerance)
    /// has already passed by `now`.
    public static func latestPassedTarget(_ golden: some GoldenTimes, windowDuration: TimeInterval, now: Date, tolerance: TimeInterval = 10 * 60, calendar: Calendar = .current) -> (anchor: Date, reset: Date)? {
        var candidate = nextGoldenTime(golden, after: now.addingTimeInterval(-3 * 24 * 60 * 60), calendar: calendar)
        var latest: (Date, Date)?
        for _ in 0..<16 {
            let anchor = candidate.addingTimeInterval(-windowDuration)
            guard anchor.addingTimeInterval(tolerance) <= now else { break }
            latest = (anchor, candidate)
            candidate = nextGoldenTime(golden, after: candidate, calendar: calendar)
        }
        return latest
    }

    /// When ClaudexBar last checked at `lastSeen` and the next check is
    /// `now`, did an anchor moment fall in between (Mac asleep, app not
    /// running)? Returns that target, which then couldn't be met on time.
    public static func sleptThroughAnchor(golden: some GoldenTimes, windowDuration: TimeInterval, lastSeen: Date?, now: Date, tolerance: TimeInterval = 10 * 60, calendar: Calendar = .current) -> (anchor: Date, reset: Date)? {
        // A gap longer than a day and a half is the app having been off or
        // the feature unused, not a nap — nothing to report.
        guard let lastSeen, now.timeIntervalSince(lastSeen) < 36 * 60 * 60,
              let target = latestPassedTarget(golden, windowDuration: windowDuration, now: now, tolerance: tolerance, calendar: calendar),
              lastSeen < target.anchor else { return nil }
        return target
    }

    /// True when a window that is already running at the anchor time won't
    /// reset at (or within `tolerance` of) the golden time — today's golden
    /// hour can't be reached. One that ends by the anchor time (+ tolerance)
    /// is no obstacle: the next window still starts on time. That's the
    /// normal hand-over between two golden hours one window apart.
    public static func isMissed(golden: some GoldenTimes, windowDuration: TimeInterval, runningWindowResetsAt reset: Date, now: Date, tolerance: TimeInterval = 10 * 60, calendar: Calendar = .current) -> Bool {
        let (anchor, goldenTime) = anchorTime(golden, windowDuration: windowDuration, after: now, calendar: calendar)
        guard now >= anchor, reset > anchor.addingTimeInterval(tolerance) else { return false }
        return abs(reset.timeIntervalSince(goldenTime)) > tolerance
    }
}
