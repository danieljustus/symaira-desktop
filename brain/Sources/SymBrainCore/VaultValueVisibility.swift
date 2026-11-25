// VaultValueVisibility — the one in-memory display window for a released
// value (design §7.4 D3/D5). This type is deliberately not Codable and has no
// description/DEBUG rendering: a value can be shown by the UI, never emitted.

#if os(macOS)
import Foundation

public struct VaultValueVisibility: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case revealed
        case totp
    }

    public let kind: Kind
    public let field: String
    /// Display-only text: a revealed value or a TOTP code.
    public let text: String
    public let issuedAt: Date
    public let expiresAt: Date
    /// TOTP only; the local countdown never triggers another CLI call.
    public let period: Int?
    public let remaining: Int?

    public init(
        kind: Kind,
        field: String,
        text: String,
        issuedAt: Date,
        expiresAt: Date,
        period: Int? = nil,
        remaining: Int? = nil
    ) {
        self.kind = kind
        self.field = field
        self.text = text
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.period = period
        self.remaining = remaining
    }

    /// Whole seconds left in the display window (never negative).
    public func remainingSeconds(at now: Date) -> Int {
        max(0, Int((expiresAt.timeIntervalSince(now)).rounded(.up)))
    }

    public func isExpired(at now: Date) -> Bool { now >= expiresAt }

    /// TOTP additionally expires with its own code period. Reveal is capped at
    /// the fixed 30 s window; both use the earlier deadline.
    public static func deadline(
        now: Date,
        visibilityWindow: Double,
        period: Int?,
        remaining: Int?
    ) -> Date {
        var deadline = now.addingTimeInterval(visibilityWindow)
        if let period, let remaining, period > 0, remaining > 0 {
            let codeDeadline = now.addingTimeInterval(Double(min(remaining, period)))
            if codeDeadline < deadline { deadline = codeDeadline }
        }
        return deadline
    }
}
#endif
