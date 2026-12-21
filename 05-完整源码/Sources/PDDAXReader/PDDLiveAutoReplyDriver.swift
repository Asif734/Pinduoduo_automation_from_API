import Foundation

@MainActor
protocol PDDLiveConversationDriving: AnyObject {
    func acknowledgeDiscoveryCapture(_ capture: AutoReplyCapture) throws
    func acknowledgeOmittedDiscovery(uid: String, messageIDs: Set<String>) throws
    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws
    func visibleConversationsSnapshot() -> [PDDConversationLocator]?
    func discover() async throws -> [AutoReplyDiscovery]
    func discoveryTimeoutHandoff() -> PDDDiscoveryTimeoutHandoff?
    var captureTimeoutNeedsReview: Bool { get }
    func openDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, afterSubmission: Bool) async throws -> PDDAXSemanticTree
    func matchesDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, in tree: PDDAXSemanticTree,
                                 afterSubmission: Bool) -> Bool
    func finishDiscoveryTimeoutHandoff(_ candidate: PDDDiscoveryTimeoutHandoff) throws
    func verifiedTextCaptureUIDs(after cursors: [String: AutoReplyCursor]) -> Set<String>
    func verifiedCapturePriorities(after cursors: [String: AutoReplyCursor]) -> [String: Date]
    func captureVerifiedInbox(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture?
    func captureMedia(_ capture: AutoReplyCapture, messageID: String, lease: UIOperationLease) async throws -> AutoReplyCapture
    func capture(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture
    func capture(
        uid: String, after cursor: AutoReplyCursor, lease: UIOperationLease
    ) async throws -> AutoReplyCapture
    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        onlyVideoMessageID: String?, lease: UIOperationLease
    ) async throws -> AutoReplyCapture
    func preflight(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture
    func preflight(
        uid: String, after cursor: AutoReplyCursor, lease: UIOperationLease
    ) async throws -> AutoReplyCapture
    func restoreConversationLocators(_ locators: [String: PDDConversationLocator])
    func restoreConversationCaptureState(
        baselinedUIDs: Set<String>,
        knownServiceMessageIDsByUID: [String: Set<String>]
    )
    func conversationLocatorsSnapshot() -> [String: PDDConversationLocator]?
    func takeConversationDiagnostics() -> [PDDConversationDiagnostic]
    func restoreProvisionalReceipts(_ receipts: [String: [PDDProvisionalReceipt]])
    func provisionalReceiptsSnapshot() -> [String: [PDDProvisionalReceipt]]
    func restoreMessageSourceSelectorStates(_ states: [String: PDDMessageSourceSelectorState])
    func messageSourceSelectorStatesSnapshot() -> [String: PDDMessageSourceSelectorState]
}

extension PDDLiveConversationDriving {
    func acknowledgeDiscoveryCapture(_ capture: AutoReplyCapture) throws {}
    func discoveryTimeoutHandoff() -> PDDDiscoveryTimeoutHandoff? { nil }
    var captureTimeoutNeedsReview: Bool { false }
    func openDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, afterSubmission: Bool) async throws -> PDDAXSemanticTree {
        throw PDDTransferPrecommitError(detail: "驱动无法核对捕获超时会话")
    }
    func matchesDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, in tree: PDDAXSemanticTree,
                                 afterSubmission: Bool) -> Bool { false }
    func finishDiscoveryTimeoutHandoff(_ candidate: PDDDiscoveryTimeoutHandoff) throws {}
    func acknowledgeOmittedDiscovery(uid: String, messageIDs: Set<String>) throws {}
    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws {}
    func visibleConversationsSnapshot() -> [PDDConversationLocator]? { nil }
    func verifiedTextCaptureUIDs(after cursors: [String: AutoReplyCursor]) -> Set<String> { [] }
    func verifiedCapturePriorities(after cursors: [String: AutoReplyCursor]) -> [String: Date] { [:] }
    func captureVerifiedInbox(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture? { nil }
    func captureMedia(_ capture: AutoReplyCapture, messageID: String, lease: UIOperationLease) async throws -> AutoReplyCapture { capture }
    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        onlyVideoMessageID: String?, lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await capture(uid: uid, after: cursor, lease: lease)
    }
}

extension PDDAXConversationDriver: PDDLiveConversationDriving {}

@MainActor
protocol PDDLiveReplySending: AnyObject {
    var supportsTextDeliveryTracking: Bool { get }
    func reconcileTextDelivery(uid: String, text: String, deliveryID: UUID,
        expectedCustomerMessageIDs: Set<String>) async throws -> AutoReplyDeliveryResult
    func send(uid: String, text: String, outgoingImages: [DatasetReplyImage], deliveryID: UUID,
              expectedCustomerCursor: AutoReplyCursor, expectedCustomerMessageIDs: Set<String>, lease: UIOperationLease?) async throws -> AutoReplyDeliveryResult
    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor
    ) async throws -> AutoReplyDeliveryResult
    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        expectedCustomerMessageIDs: Set<String>
    ) async throws -> AutoReplyDeliveryResult
}

extension PDDLiveReplySending {
    var supportsTextDeliveryTracking: Bool { false }
    func reconcileTextDelivery(uid: String, text: String, deliveryID: UUID,
        expectedCustomerMessageIDs: Set<String>) async throws -> AutoReplyDeliveryResult {
        .uncertain("发送器未提供发送凭据核对")
    }
    func send(uid: String, text: String, outgoingImages: [DatasetReplyImage], deliveryID: UUID,
              expectedCustomerCursor: AutoReplyCursor, expectedCustomerMessageIDs: Set<String>, lease: UIOperationLease?) async throws -> AutoReplyDeliveryResult {
        guard outgoingImages.isEmpty else { return .failedBeforeSend("发送器不支持图片") }
        return try await send(uid: uid, text: text, expectedCustomerCursor: expectedCustomerCursor,
            expectedCustomerMessageIDs: expectedCustomerMessageIDs)
    }
    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        expectedCustomerMessageIDs: Set<String>
    ) async throws -> AutoReplyDeliveryResult {
        try await send(
            uid: uid, text: text, expectedCustomerCursor: expectedCustomerCursor
        )
    }
}

extension PDDAXReplySender: PDDLiveReplySending {}

@MainActor
final class PDDLiveAutoReplyDriver: AutoReplyAutomationDriver {
    var supportsTextDeliveryTracking: Bool { sender.supportsTextDeliveryTracking }
    func reconcileTextDelivery(uid: String, text: String, deliveryID: UUID,
        expectedCustomerMessageIDs: Set<String>, lease: UIOperationLease) async throws -> AutoReplyDeliveryResult {
        try await withLease(lease) {
            try await sender.reconcileTextDelivery(uid: uid, text: text, deliveryID: deliveryID,
                expectedCustomerMessageIDs: expectedCustomerMessageIDs)
        }
    }
    func acknowledgeDiscoveryCapture(_ capture: AutoReplyCapture) throws {
        try conversationDriver.acknowledgeDiscoveryCapture(capture)
    }
    func acknowledgeOmittedDiscovery(uid: String, messageIDs: Set<String>) throws {
        try conversationDriver.acknowledgeOmittedDiscovery(uid: uid, messageIDs: messageIDs)
    }
    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws {
        try conversationDriver.reconcileVisibleIdentity(in: tree)
    }
    func visibleConversationsSnapshot() -> [PDDConversationLocator]? {
        conversationDriver.visibleConversationsSnapshot()
    }
    func send(uid: String, text: String, outgoingImages: [DatasetReplyImage], deliveryID: UUID,
              expectedCustomerCursor: AutoReplyCursor, expectedCustomerMessageIDs: Set<String>,
              lease: UIOperationLease) async throws -> AutoReplyDeliveryResult {
        try await withLease(lease) {
            try await sender.send(uid: uid, text: text, outgoingImages: outgoingImages, deliveryID: deliveryID,
                expectedCustomerCursor: expectedCustomerCursor, expectedCustomerMessageIDs: expectedCustomerMessageIDs, lease: lease)
        }
    }
    private let conversationDriver: any PDDLiveConversationDriving
    private let sender: any PDDLiveReplySending
    private let transferer: (any PDDLiveConversationTransferring)?
    private let leaseGate: PDDUIOperationLeaseGate?

    init(
        conversationDriver: any PDDLiveConversationDriving,
        sender: any PDDLiveReplySending,
        transferer: (any PDDLiveConversationTransferring)? = nil,
        leaseGate: PDDUIOperationLeaseGate? = nil
    ) {
        self.conversationDriver = conversationDriver
        self.sender = sender
        self.transferer = transferer
        self.leaseGate = leaseGate
    }

    func discover() async throws -> [AutoReplyDiscovery] {
        try await conversationDriver.discover()
    }

    func verifiedTextCaptureUIDs(after cursors: [String: AutoReplyCursor]) -> Set<String> {
        conversationDriver.verifiedTextCaptureUIDs(after: cursors)
    }

    func verifiedCapturePriorities(after cursors: [String: AutoReplyCursor]) -> [String: Date] {
        conversationDriver.verifiedCapturePriorities(after: cursors)
    }

    func captureVerifiedInbox(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture? {
        try await conversationDriver.captureVerifiedInbox(uid: uid, after: cursor)
    }

    func captureMedia(_ capture: AutoReplyCapture, messageID: String, lease: UIOperationLease) async throws -> AutoReplyCapture {
        try await withLease(lease) {
            try await conversationDriver.captureMedia(capture, messageID: messageID, lease: lease)
        }
    }

    func capture(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture {
        try await conversationDriver.capture(uid: uid, after: cursor)
    }

    func preflight(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture? {
        try await conversationDriver.preflight(uid: uid, after: cursor)
    }

    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor
    ) async throws -> AutoReplyDeliveryResult {
        try await sender.send(uid: uid, text: text, expectedCustomerCursor: expectedCustomerCursor)
    }

    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        expectedCustomerMessageIDs: Set<String>
    ) async throws -> AutoReplyDeliveryResult {
        try await sender.send(
            uid: uid,
            text: text,
            expectedCustomerCursor: expectedCustomerCursor,
            expectedCustomerMessageIDs: expectedCustomerMessageIDs
        )
    }

    func transferToAnyHuman(
        uid: String, lease: UIOperationLease
    ) async throws -> AutoReplyTransferResult {
        guard let transferer else { return .failed("当前驱动未配置转人工执行器") }
        return try await withLease(lease) {
            try await transferer.transferToAnyHuman(uid: uid, lease: lease)
        }
    }

    func transferReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>,
                                  excludedRecipients: Set<String>, transferReason: CodexTransferReason, lease: UIOperationLease,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        guard let transferer else { return .failed("当前驱动未配置转人工执行器") }
        return try await withLease(lease) {
            try await transferer.transferReplyThenHandoff(uid: uid, expectedCustomerMessageIDs: expectedCustomerMessageIDs,
                excludedRecipients: excludedRecipients, transferReason: transferReason, lease: lease, beforeSubmitting: beforeSubmitting)
        }
    }

    func verifyReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>,
                                attempt: PDDReplyThenTransferAttempt, lease: UIOperationLease
    ) async throws -> PDDReplyThenTransferResult {
        guard let transferer else { return .ambiguous("当前驱动无法核对转接结果") }
        return try await withLease(lease) {
            try await transferer.verifyReplyThenHandoff(uid: uid, expectedCustomerMessageIDs: expectedCustomerMessageIDs,
                attempt: attempt, lease: lease)
        }
    }

    func discoveryTimeoutHandoff() -> PDDDiscoveryTimeoutHandoff? {
        conversationDriver.discoveryTimeoutHandoff()
    }

    func transferOfficialEscalation(_ escalation: PDDOfficialEscalation, excludedRecipients: Set<String>,
                                    lease: UIOperationLease,
                                    beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        guard let transferer else { return .failed("当前驱动未配置转人工执行器") }
        return try await withLease(lease) {
            try await transferer.transferOfficialEscalation(escalation, excludedRecipients: excludedRecipients,
                lease: lease, beforeSubmitting: beforeSubmitting)
        }
    }

    func verifyOfficialEscalation(_ escalation: PDDOfficialEscalation, attempt: PDDReplyThenTransferAttempt,
                                  lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        guard let transferer else { return .ambiguous("当前驱动未配置转人工执行器") }
        return try await withLease(lease) {
            try await transferer.verifyOfficialEscalation(escalation, attempt: attempt, lease: lease)
        }
    }

    var captureTimeoutNeedsReview: Bool { conversationDriver.captureTimeoutNeedsReview }

    func transferDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, excludedRecipients: Set<String>,
                                  lease: UIOperationLease, beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        guard let transferer else { return .failed("当前驱动未配置转人工执行器") }
        return try await withLease(lease) {
            try await transferer.transferDiscoveryTimeout(uid: candidate.uid, excludedRecipients: excludedRecipients,
                lease: lease, open: {
                    try await self.conversationDriver.openDiscoveryTimeout(candidate, afterSubmission: false)
                }, matches: {
                    self.conversationDriver.matchesDiscoveryTimeout(candidate, in: $0, afterSubmission: false)
                }, confirmationMatches: {
                    self.conversationDriver.matchesDiscoveryTimeout(candidate, in: $0, afterSubmission: true)
                }, beforeSubmitting: beforeSubmitting)
        }
    }

    func verifyDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, attempt: PDDReplyThenTransferAttempt,
                                lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        guard let transferer else { return .ambiguous("当前驱动未配置转人工执行器") }
        return try await withLease(lease) {
            try await transferer.verifyDiscoveryTimeout(uid: candidate.uid, attempt: attempt, lease: lease, open: {
                try await self.conversationDriver.openDiscoveryTimeout(candidate, afterSubmission: true)
            }, matches: {
                self.conversationDriver.matchesDiscoveryTimeout(candidate, in: $0, afterSubmission: true)
            })
        }
    }

    func finishDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff) throws {
        try conversationDriver.finishDiscoveryTimeoutHandoff(candidate)
    }

    func discover(lease: UIOperationLease) async throws -> [AutoReplyDiscovery] {
        try await withLease(lease) { try await conversationDriver.discover() }
    }

    func transferHostedFailure(uid: String, expectedCustomerMessageIDs: Set<String>,
                               lease: UIOperationLease) async throws -> AutoReplyTransferResult {
        guard let transferer else { return .failed("当前驱动未配置转人工执行器") }
        return try await withLease(lease) {
            try await transferer.transferHostedFailure(uid: uid,
                expectedCustomerMessageIDs: expectedCustomerMessageIDs, lease: lease)
        }
    }

    func capture(
        uid: String, after cursor: AutoReplyCursor, lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await withLease(lease) {
            try await conversationDriver.capture(uid: uid, after: cursor, lease: lease)
        }
    }

    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        onlyVideoMessageID: String?, lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await withLease(lease) {
            try await conversationDriver.capture(
                uid: uid, after: cursor, includeImages: includeImages,
                onlyVideoMessageID: onlyVideoMessageID, lease: lease
            )
        }
    }

    func preflight(
        uid: String, after cursor: AutoReplyCursor, lease: UIOperationLease
    ) async throws -> AutoReplyCapture? {
        try await withLease(lease) {
            try await conversationDriver.preflight(uid: uid, after: cursor, lease: lease)
        }
    }

    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        lease: UIOperationLease
    ) async throws -> AutoReplyDeliveryResult {
        try await withLease(lease) {
            try await sender.send(
                uid: uid, text: text, expectedCustomerCursor: expectedCustomerCursor
            )
        }
    }


    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        expectedCustomerMessageIDs: Set<String>,
        lease: UIOperationLease
    ) async throws -> AutoReplyDeliveryResult {
        try await withLease(lease) {
            try await sender.send(
                uid: uid,
                text: text,
                expectedCustomerCursor: expectedCustomerCursor,
                expectedCustomerMessageIDs: expectedCustomerMessageIDs
            )
        }
    }

    func revokeCurrentUIOperation(operationID: UUID) async {
        leaseGate?.revoke(operationID: operationID)
    }

    func restoreConversationLocators(_ locators: [String: PDDConversationLocator]) {
        conversationDriver.restoreConversationLocators(locators)
    }

    func restoreConversationCaptureState(
        baselinedUIDs: Set<String>,
        knownServiceMessageIDsByUID: [String: Set<String>]
    ) {
        conversationDriver.restoreConversationCaptureState(
            baselinedUIDs: baselinedUIDs,
            knownServiceMessageIDsByUID: knownServiceMessageIDsByUID
        )
    }

    func conversationLocatorsSnapshot() -> [String: PDDConversationLocator]? {
        conversationDriver.conversationLocatorsSnapshot()
    }

    func takeConversationDiagnostics() -> [PDDConversationDiagnostic] {
        conversationDriver.takeConversationDiagnostics()
    }

    func restoreProvisionalReceipts(_ receipts: [String: [PDDProvisionalReceipt]]) {
        conversationDriver.restoreProvisionalReceipts(receipts)
    }

    func provisionalReceiptsSnapshot() -> [String: [PDDProvisionalReceipt]]? {
        conversationDriver.provisionalReceiptsSnapshot()
    }

    func restoreMessageSourceSelectorStates(
        _ states: [String: PDDMessageSourceSelectorState]
    ) {
        conversationDriver.restoreMessageSourceSelectorStates(states)
    }

    func messageSourceSelectorStatesSnapshot() -> [String: PDDMessageSourceSelectorState]? {
        conversationDriver.messageSourceSelectorStatesSnapshot()
    }

    private func withLease<Value: Sendable>(
        _ lease: UIOperationLease,
        operation: () async throws -> Value
    ) async throws -> Value {
        try lease.validate()
        leaseGate?.activate(lease)
        return try await PDDUIOperationContext.$lease.withValue(lease) {
            let result = try await operation()
            try lease.validate()
            return result
        }
    }
}
