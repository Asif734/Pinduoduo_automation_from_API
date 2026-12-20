import XCTest
@testable import PDDAXReader

final class TaskFailurePolicyTests: XCTestCase {
    func testFirstUIFailureRequeuesAtTail() {
        XCTAssertEqual(TaskFailurePolicy.uiDecision(previousFailures: 0), .requeueAtTail)
        XCTAssertEqual(TaskFailurePolicy.firstRetryDelay, 5)
    }

    func testFifthUIFailureParksOnlyThatRevision() {
        XCTAssertEqual(TaskFailurePolicy.uiDecision(previousFailures: 1), .requeueAtTail)
        XCTAssertEqual(TaskFailurePolicy.uiDecision(previousFailures: 3), .requeueAtTail)
        XCTAssertEqual(TaskFailurePolicy.uiDecision(previousFailures: 4), .parkRevision)
        XCTAssertEqual((1...5).map(TaskFailurePolicy.retryDelay(forFailureCount:)), [5, 15, 30, 60, 120])
    }
}
