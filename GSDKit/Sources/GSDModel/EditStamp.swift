import Foundation

/// The `updatedAt` a local edit carries.
public enum EditStamp {
    /// How far ahead of a clock a stamp may run and still be trusted. Matches the web's
    /// `SYNC_CONFIG.MAX_CLIENT_CLOCK_SKEW_MS`.
    public static let maxClockSkew: TimeInterval = 5 * 60

    /// The clock's time, or one millisecond after the copy the edit replaces when that copy is stamped
    /// later. Last-write-wins drops an edit stamped before the copy it was made on, so a device whose
    /// clock is behind would lose it. A copy stamped past the skew limit isn't trusted, and following
    /// it would keep a bad stamp alive, so the edit takes the clock's time.
    public static func next(after replaced: Date?, clock: Date) -> Date {
        guard let replaced, replaced <= clock.addingTimeInterval(maxClockSkew) else { return clock }
        return max(clock, replaced.addingTimeInterval(0.001))
    }
}
