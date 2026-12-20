import Foundation

enum TaskFailureDecision: Equatable, Sendable {
    case requeueAtTail
    case parkRevision
}

enum TaskFailurePolicy {
    static let firstRetryDelay: TimeInterval = 5
    static let retryDelays: [TimeInterval] = [5, 15, 30, 60, 120]

    static func retryDelay(forFailureCount failures: Int) -> TimeInterval {
        retryDelays[min(max(0, failures - 1), retryDelays.count - 1)]
    }

    static func uiDecision(previousFailures: Int) -> TaskFailureDecision {
        previousFailures < retryDelays.count - 1 ? .requeueAtTail : .parkRevision
    }
}
