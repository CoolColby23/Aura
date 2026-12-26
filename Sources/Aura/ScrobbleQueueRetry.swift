import Foundation

/// Deterministic capped exponential backoff for scrobble retries. There is no
/// attempt limit: a long outage must never turn a good play into a failed one.
@MainActor
final class ScrobbleRetryPolicy {
    static let shared = ScrobbleRetryPolicy()

    private init() {}

    func nextDelaySeconds(attempt: Int) -> TimeInterval {
        min(IntegrationPolicy.scrobbleRetryMaximum, pow(2, Double(min(max(attempt, 1), 11))) * 5)
    }
}
