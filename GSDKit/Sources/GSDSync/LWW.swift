import Foundation
import GSDModel
import GSDWire

/// Last-write-wins resolution keyed on `client_updated_at` (milliseconds) — product spec §7.3.
/// Guards both push and pull. Compares millisecond integers to match the web app exactly, so a
/// sub-millisecond difference that lands in the same bucket is a no-op (never an overwrite).
enum LWW {
    enum Decision: Equatable { case takeRemote, keepLocal, noOp }

    static func resolve(localUpdatedAt local: Date?, remoteClientUpdatedAt remote: Date?) -> Decision {
        guard let remote else { return .noOp }        // unparseable / missing remote timestamp
        guard let local else { return .takeRemote }   // no local task → take remote
        let l = ms(local), r = ms(remote)
        if r > l { return .takeRemote }
        if l > r { return .keepLocal }
        return .noOp                                   // equal ms → don't overwrite
    }

    /// Whether a remote stamp may overrule a queued write or a tombstone (web `isRemoteNewer`,
    /// `isRemoteNewerThanArchive`). An untrusted stamp is never newer. Comparing the time it stands
    /// for here would resurrect tombstones and block the local edit that heals the record.
    static func isRemoteNewer(_ remote: RemoteStamp, than local: Date) -> Bool {
        remote.isTrusted && ms(remote.at) > ms(local)
    }

    /// The `client_updated_at` a guarded write sends. The server rejects a write whose stamp equals the
    /// stored one (400), so an equal stamp goes out one millisecond later. Equality is the server's
    /// string comparison; a listed stamp in another spelling already differs. `expected` is parseable
    /// here because push only writes over a remote whose version parsed.
    static func guardedVersion(outgoing: String, expected: String) -> String {
        guard outgoing == expected, let stamp = WireDate.parse(expected) else { return outgoing }
        return WireDate.format(stamp.addingTimeInterval(0.001))
    }

    // Rounds, as GRDB's .datetime, the queue's JSON, and `WireDate` do. A stored stamp can read back a hair
    // below its millisecond, and truncating it would compare that row as a millisecond older.
    fileprivate static func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }
}

/// A remote copy's `client_updated_at`, checked against the time the server saved that copy.
///
/// The stamp comes from the writing device's clock. One more than 5 minutes past the server's `updated`
/// can't be trusted, and must not win every comparison from then on, so the copy counts as an edit made
/// when the server saved it. `updated` is the same for every device and doesn't move as time passes, so
/// they all store the same stamp, and the next edit beats it everywhere. This device's own clock would
/// give each device a different one.
struct RemoteStamp: Equatable {
    /// The stamp to compare and to store. Never store an untrusted `client_updated_at` as it came.
    let at: Date
    /// False when the writing device's clock ran too far ahead. Exactly 5 minutes is still trusted.
    let isTrusted: Bool

    /// Nil when there is no usable `client_updated_at`. Without a usable `updated`, the stamp is checked
    /// against this device's clock and comes down to 5 minutes past it (web `clampClientTimestamp`).
    init?(clientUpdatedAt: Date?, serverUpdated: Date?, now: Date) {
        guard let clientUpdatedAt else { return nil }
        let limit = (serverUpdated ?? now).addingTimeInterval(EditStamp.maxClockSkew)
        isTrusted = LWW.ms(clientUpdatedAt) <= LWW.ms(limit)
        at = isTrusted ? clientUpdatedAt : serverUpdated ?? limit
    }
}
