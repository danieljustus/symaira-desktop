// One expiring in-memory value. No Codable, logging or persistence surface.
#if os(macOS)
import Foundation

public struct VaultValueVisibility: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case revealed, totp }

    public let kind: Kind
    public let field: String
    public let text: String
    let expiresAt: ContinuousClock.Instant
    let forEditing: Bool

    func remainingSeconds(at now: ContinuousClock.Instant) -> Int {
        let parts = now.duration(to: expiresAt).components
        return max(0, Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0))
    }

    static func deadline(
        now: ContinuousClock.Instant, visibilityWindow: Double, period: Int?, remaining: Int?
    ) -> ContinuousClock.Instant {
        let window = min(30, max(0, visibilityWindow))
        guard let period, let remaining, period > 0, remaining > 0 else {
            return now + .seconds(window)
        }
        // The CLI returns whole remaining seconds; the code deadline is the
        // earlier elapsed-time bound and ticking never invokes another child.
        return now + .seconds(min(window, Double(min(remaining, period))))
    }
}
#endif