import CryptoKit
import Foundation

struct AutoReplyDiscovery: Equatable, Sendable {
    let uid: String
    let hasUnreadEvidence: Bool
    var hasUncapturedCustomerMessages = false
    var verifiedMessageIDs: Set<String> = []
    var freshVerifiedMessageIDs: Set<String> = []
    var officialEscalation: PDDOfficialEscalation? = nil
}

enum AutoReplyDeliveryResult: Equatable, Sendable {
    case sent(serviceMessageID: String)
    case failedBeforeSend(String)
    case discardedBeforeSend(String)
    case wordingRejected
    case uncertain(String)
}

enum AutoReplyTransferResult: Equatable, Sendable {
    case transferred(agentLabel: String)
    case failed(String)
}

enum PDDReplyThenTransferResult: Equatable, Sendable {
    case confirmed(agentLabel: String)
    case explicitRejection(String)
    case ambiguous(String)
    case failed(String)
}

enum AutoReplyJobDeletionError: LocalizedError {
    case unavailable
    var errorDescription: String? {
        "任务正在发送、转接或发送结果尚未核对，暂不能删除 / Task is sending, transferring, or awaiting delivery verification"
    }
}

@MainActor
protocol AutoReplyAutomationDriver: AnyObject {
    var supportsTextDeliveryTracking: Bool { get }
    func reconcileTextDelivery(uid: String, text: String, deliveryID: UUID,
        expectedCustomerMessageIDs: Set<String>, lease: UIOperationLease) async throws -> AutoReplyDeliveryResult
    func acknowledgeDiscoveryCapture(_ capture: AutoReplyCapture) throws
    func acknowledgeOmittedDiscovery(uid: String, messageIDs: Set<String>) throws
    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws
    func visibleConversationsSnapshot() -> [PDDConversationLocator]?
    func send(uid: String, text: String, outgoingImages: [DatasetReplyImage], deliveryID: UUID,
              expectedCustomerCursor: AutoReplyCursor, expectedCustomerMessageIDs: Set<String>,
              lease: UIOperationLease) async throws -> AutoReplyDeliveryResult
    func discover() async throws -> [AutoReplyDiscovery]
    func verifiedTextCaptureUIDs(after cursors: [String: AutoReplyCursor]) -> Set<String>
    func verifiedCapturePriorities(after cursors: [String: AutoReplyCursor]) -> [String: Date]
    func captureVerifiedInbox(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture?
    func captureMedia(_ capture: AutoReplyCapture, messageID: String, lease: UIOperationLease) async throws -> AutoReplyCapture
    func capture(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture
    func preflight(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture?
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
    func transferToAnyHuman(
        uid: String, lease: UIOperationLease
    ) async throws -> AutoReplyTransferResult
    func transferReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>,
                                  excludedRecipients: Set<String>, transferReason: CodexTransferReason, lease: UIOperationLease,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult
    func verifyReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>,
                                attempt: PDDReplyThenTransferAttempt, lease: UIOperationLease
    ) async throws -> PDDReplyThenTransferResult
    func transferOfficialEscalation(_ escalation: PDDOfficialEscalation, excludedRecipients: Set<String>,
                                    lease: UIOperationLease,
                                    beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult
    func verifyOfficialEscalation(_ escalation: PDDOfficialEscalation, attempt: PDDReplyThenTransferAttempt,
                                  lease: UIOperationLease) async throws -> PDDReplyThenTransferResult
    func discoveryTimeoutHandoff() -> PDDDiscoveryTimeoutHandoff?
    var captureTimeoutNeedsReview: Bool { get }
    func transferDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, excludedRecipients: Set<String>,
                                  lease: UIOperationLease, beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult
    func verifyDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, attempt: PDDReplyThenTransferAttempt,
                                lease: UIOperationLease) async throws -> PDDReplyThenTransferResult
    func finishDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff) throws
    func transferHostedFailure(uid: String, expectedCustomerMessageIDs: Set<String>,
                               lease: UIOperationLease) async throws -> AutoReplyTransferResult
    func discover(lease: UIOperationLease) async throws -> [AutoReplyDiscovery]
    func capture(
        uid: String, after cursor: AutoReplyCursor, lease: UIOperationLease
    ) async throws -> AutoReplyCapture
    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        lease: UIOperationLease
    ) async throws -> AutoReplyCapture
    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        onlyVideoMessageID: String?, lease: UIOperationLease
    ) async throws -> AutoReplyCapture
    func preflight(
        uid: String, after cursor: AutoReplyCursor, lease: UIOperationLease
    ) async throws -> AutoReplyCapture?
    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        lease: UIOperationLease
    ) async throws -> AutoReplyDeliveryResult
    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        expectedCustomerMessageIDs: Set<String>,
        lease: UIOperationLease
    ) async throws -> AutoReplyDeliveryResult
    func revokeCurrentUIOperation(operationID: UUID) async
    func restoreConversationLocators(_ locators: [String: PDDConversationLocator])
    func restoreConversationCaptureState(
        baselinedUIDs: Set<String>,
        knownServiceMessageIDsByUID: [String: Set<String>]
    )
    func conversationLocatorsSnapshot() -> [String: PDDConversationLocator]?
    func takeConversationDiagnostics() -> [PDDConversationDiagnostic]
    func restoreProvisionalReceipts(_ receipts: [String: [PDDProvisionalReceipt]])
    func provisionalReceiptsSnapshot() -> [String: [PDDProvisionalReceipt]]?
    func restoreMessageSourceSelectorStates(_ states: [String: PDDMessageSourceSelectorState])
    func messageSourceSelectorStatesSnapshot() -> [String: PDDMessageSourceSelectorState]?
}

extension AutoReplyAutomationDriver {
    func transferOfficialEscalation(_ escalation: PDDOfficialEscalation, excludedRecipients: Set<String>,
                                    lease: UIOperationLease,
                                    beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        .failed("驱动无法转移平台客服协助会话")
    }

    func verifyOfficialEscalation(_ escalation: PDDOfficialEscalation, attempt: PDDReplyThenTransferAttempt,
                                  lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        .ambiguous("驱动无法核对平台客服协助转移结果")
    }

    func transferReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>,
                                  excludedRecipients: Set<String>, transferReason: CodexTransferReason, lease: UIOperationLease,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        switch try await transferToAnyHuman(uid: uid, lease: lease) {
        case .transferred(let agentLabel): .confirmed(agentLabel: agentLabel)
        case .failed(let detail): .failed(detail)
        }
    }

    func verifyReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>,
                                attempt: PDDReplyThenTransferAttempt, lease: UIOperationLease
    ) async throws -> PDDReplyThenTransferResult {
        .ambiguous("当前驱动无法核对转接结果")
    }

    func discoveryTimeoutHandoff() -> PDDDiscoveryTimeoutHandoff? { nil }
    var captureTimeoutNeedsReview: Bool { false }
    func transferDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, excludedRecipients: Set<String>,
                                  lease: UIOperationLease, beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        .failed("驱动未配置捕获超时转接")
    }
    func verifyDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, attempt: PDDReplyThenTransferAttempt,
                                lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        .ambiguous("驱动未配置捕获超时转接核对")
    }
    func finishDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff) throws {}

    func transferHostedFailure(uid: String, expectedCustomerMessageIDs: Set<String>,
                               lease: UIOperationLease) async throws -> AutoReplyTransferResult {
        .failed("驱动无法核对托管失败批次的转接目标")
    }
    var supportsTextDeliveryTracking: Bool { false }
    func reconcileTextDelivery(uid: String, text: String, deliveryID: UUID,
        expectedCustomerMessageIDs: Set<String>, lease: UIOperationLease) async throws -> AutoReplyDeliveryResult {
        .uncertain("驱动未提供发送凭据核对")
    }
    func acknowledgeDiscoveryCapture(_ capture: AutoReplyCapture) throws {}
    func acknowledgeOmittedDiscovery(uid: String, messageIDs: Set<String>) throws {}
    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws {}
    func visibleConversationsSnapshot() -> [PDDConversationLocator]? { nil }
    func verifiedTextCaptureUIDs(after cursors: [String: AutoReplyCursor]) -> Set<String> { [] }
    func verifiedCapturePriorities(after cursors: [String: AutoReplyCursor]) -> [String: Date] { [:] }
    func captureVerifiedInbox(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture? { nil }
    func captureMedia(_ capture: AutoReplyCapture, messageID: String, lease: UIOperationLease) async throws -> AutoReplyCapture { capture }
    func send(uid: String, text: String, outgoingImages: [DatasetReplyImage], deliveryID: UUID,
              expectedCustomerCursor: AutoReplyCursor, expectedCustomerMessageIDs: Set<String>,
              lease: UIOperationLease) async throws -> AutoReplyDeliveryResult {
        guard outgoingImages.isEmpty else { return .failedBeforeSend("驱动不支持发送图片") }
        return try await send(uid: uid, text: text, expectedCustomerCursor: expectedCustomerCursor,
            expectedCustomerMessageIDs: expectedCustomerMessageIDs, lease: lease)
    }
    func transferToAnyHuman(
        uid: String, lease: UIOperationLease
    ) async throws -> AutoReplyTransferResult {
        try lease.validate()
        return .failed("当前驱动未配置转人工执行器")
    }

    func discover(lease: UIOperationLease) async throws -> [AutoReplyDiscovery] {
        try lease.validate()
        let value = try await discover()
        try lease.validate()
        return value
    }

    func capture(
        uid: String, after cursor: AutoReplyCursor, lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try lease.validate()
        let value = try await capture(uid: uid, after: cursor)
        try lease.validate()
        return value
    }

    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await capture(uid: uid, after: cursor, lease: lease)
    }

    func capture(
        uid: String, after cursor: AutoReplyCursor, includeImages: Bool,
        onlyVideoMessageID: String?, lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await capture(
            uid: uid, after: cursor, includeImages: includeImages, lease: lease
        )
    }

    func preflight(
        uid: String, after cursor: AutoReplyCursor, lease: UIOperationLease
    ) async throws -> AutoReplyCapture? {
        try lease.validate()
        let value = try await preflight(uid: uid, after: cursor)
        try lease.validate()
        return value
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

    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        lease: UIOperationLease
    ) async throws -> AutoReplyDeliveryResult {
        try lease.validate()
        let value = try await send(
            uid: uid, text: text, expectedCustomerCursor: expectedCustomerCursor
        )
        try lease.validate()
        return value
    }

    func send(
        uid: String,
        text: String,
        expectedCustomerCursor: AutoReplyCursor,
        expectedCustomerMessageIDs: Set<String>,
        lease: UIOperationLease
    ) async throws -> AutoReplyDeliveryResult {
        try lease.validate()
        let value = try await send(
            uid: uid,
            text: text,
            expectedCustomerCursor: expectedCustomerCursor,
            expectedCustomerMessageIDs: expectedCustomerMessageIDs
        )
        try lease.validate()
        return value
    }

    func revokeCurrentUIOperation(operationID: UUID) async {}
    func restoreConversationLocators(_ locators: [String: PDDConversationLocator]) {}
    func restoreConversationCaptureState(
        baselinedUIDs: Set<String>,
        knownServiceMessageIDsByUID: [String: Set<String>]
    ) {}
    func conversationLocatorsSnapshot() -> [String: PDDConversationLocator]? { nil }
    func takeConversationDiagnostics() -> [PDDConversationDiagnostic] { [] }
    func restoreProvisionalReceipts(_ receipts: [String: [PDDProvisionalReceipt]]) {}
    func provisionalReceiptsSnapshot() -> [String: [PDDProvisionalReceipt]]? { nil }
    func restoreMessageSourceSelectorStates(_ states: [String: PDDMessageSourceSelectorState]) {}
    func messageSourceSelectorStatesSnapshot() -> [String: PDDMessageSourceSelectorState]? { nil }
}

protocol AutoReplyGenerating: Sendable {
    func generate(_ capture: AutoReplyCapture) async throws -> CodexReplyResult
}

protocol DurableJobAutoReplyGenerating: AutoReplyGenerating {
    func generate(jobID: UUID, capture: AutoReplyCapture) async throws -> CodexReplyResult
}

protocol AutoReplyGenerationPolicyProviding: Sendable {
    var serializesGenerationBehindActiveDelivery: Bool { get }
}

@MainActor
final class AutoReplyScheduler: ObservableObject {
    var onStateChange: (@MainActor () -> Void)?
    @Published private(set) var jobs: [AutoReplyJob]
    @Published private(set) var isRunning = false
    @Published private(set) var currentUIOwner: String? {
        didSet { onStateChange?() }
    }
    @Published private(set) var deliveryEnabled = true
    @Published private(set) var latestCapture: AutoReplyCapture?
    @Published private(set) var lastAXWakeAt: Date?
    @Published private(set) var latestResourceSnapshot: RuntimeResourceSnapshot?
    @Published private(set) var lastRuntimeIssue: String?
    @Published private(set) var latestVideoStatus: PDDVideoProgressStatus?
    private var officialDiscoveryNeedsReviewUntil: Date?
    var officialEscalationNeedsReview: Bool {
        (officialDiscoveryNeedsReviewUntil ?? .distantPast) > now()
            || state.transferTasks.contains { task in
                task.officialEscalation != nil && task.state == .pending
                    && (task.verificationRequiredAt != nil || (task.precommitFailures ?? 0) > 0)
            }
    }
    var captureTimeoutNeedsReview: Bool {
        driver.captureTimeoutNeedsReview || state.transferTasks.contains {
            $0.discoveryTimeout != nil && $0.state == .pending && $0.verificationRequiredAt != nil
        }
    }
    @Published private(set) var realDeliveryPausedForPersistence = false

    var liveGenerationCount: Int { liveGenerationJobIDs.count }
    let codexExecutablePath: String?
    var latestKnowledgeDiagnostic: KnowledgeRetrievalDiagnostic? {
        jobs.sorted { $0.sequence > $1.sequence }
            .compactMap { $0.generationDiagnostic?.knowledge }
            .first
    }

    private let driver: any AutoReplyAutomationDriver
    private let generator: any AutoReplyGenerating
    private let hostedDeliveryRecorder: (any PinduoduoV2DeliveryRecording)?
    private let store: AutoReplyStore
    private let transactionalStore: AutoReplyTransactionalStore
    private let concurrencyPolicy: AdaptiveConcurrencyPolicy
    private let retryPolicy = AutoReplyRetryPolicy()
    private let configuredMaximumConcurrentGenerations: Int?
    private let availableMemoryBytes: @Sendable () -> UInt64
    private let now: @Sendable () -> Date
    private let resourceMonitor: any RuntimeResourceMonitoring
    private let uiOperationTimeoutOverride: Duration?
    private let generationTimeout: Duration
    private var backgroundLifecycleHandler: @Sendable (Int, Bool) async -> Void
    private var backgroundLifecycleRevision = 0
    private let uiLeaseRegistry = UIOperationLeaseRegistry()
    private var state: AutoReplyPersistentState
    private var checkpointToken: AutoReplyCheckpointToken?
    private var liveGenerationJobIDs: Set<UUID> = []
    private var generationAttempts: [UUID: UUID] = [:]
    private var generationTasks: [UUID: Task<Void, Never>] = [:]
    private var workTurnsSinceDiscovery = 0
    private var nextWorkLane = 0
    private var lastTurnWasTail = false
    private var lastTurnWasVerifiedCapture = false
    private var consecutiveSendTurns = 0
    private var lastDiscoveryAt = Date.distantPast
    private var lastDeliveryReconciliationAt = Date.distantPast
    private var pendingFastDiscoveryAttempts = 0
    private var ordinaryCaptureAuthorizations = Set<String>()
    private var verifiedSubmissionPrefixes: [String: (cursor: AutoReplyCursor, messageIDs: Set<String>)] = [:]
    private var pumping = false
    private var identityRecoveryBlockedUIDs = Set<String>()
    private var identityRecoveryRetryAt: [String: Date] = [:]
    private var activeUIOperationID: UUID?


    init(
        driver: any AutoReplyAutomationDriver,
        generator: any AutoReplyGenerating,
        hostedDeliveryRecorder: (any PinduoduoV2DeliveryRecording)? = nil,
        store: AutoReplyStore,
        configuredMaximumConcurrentGenerations: Int? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        availableMemoryBytes: @escaping @Sendable () -> UInt64 = {
            ProcessInfo.processInfo.physicalMemory
        },
        resourceMonitor: (any RuntimeResourceMonitoring)? = nil,
        codexExecutablePath: String? = nil,
        uiOperationTimeout: Duration? = nil,
        generationTimeout: Duration = .seconds(210),
        backgroundStopHandler: @escaping @Sendable () async -> Void = {},
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.driver = driver
        self.generator = generator
        self.hostedDeliveryRecorder = hostedDeliveryRecorder
        self.store = store
        self.transactionalStore = AutoReplyTransactionalStore(rootDirectory: store.rootDirectory)
        self.configuredMaximumConcurrentGenerations = configuredMaximumConcurrentGenerations
        self.availableMemoryBytes = availableMemoryBytes
        self.now = now
        self.resourceMonitor = resourceMonitor ?? RuntimeResourceMonitor(
            availableMemoryBytes: availableMemoryBytes,
            now: now
        )
        self.codexExecutablePath = codexExecutablePath
        self.uiOperationTimeoutOverride = uiOperationTimeout
        self.generationTimeout = generationTimeout
        self.backgroundLifecycleHandler = { _, enabled in
            if !enabled { await backgroundStopHandler() }
        }
        concurrencyPolicy = AdaptiveConcurrencyPolicy(physicalMemoryBytes: physicalMemoryBytes)
        state = try store.loadRecoveringInterruptedWork(now: now())
        var migratedDeliveryParking = false
        for index in state.jobs.indices where state.jobs[index].state == .ready
            && state.jobs[index].stageAttempt >= TaskFailurePolicy.retryDelays.count
            && state.jobs[index].deliveryFailureStreak == nil {
            state.jobs[index].deliveryFailureStreak = state.jobs[index].stageAttempt
            state.jobs[index].deliveryParkedAt = now()
            migratedDeliveryParking = true
        }
        var activeReceiptIDs: [String: Set<String>] = [:]
        for job in state.jobs where [.queued, .generating, .ready, .sending].contains(job.state) {
            activeReceiptIDs[job.uid, default: []].formUnion(job.capture.batch?.customerMessageIDs ?? [])
        }
        for pending in state.pendingVideoBatches {
            activeReceiptIDs[pending.uid, default: []].formUnion(pending.expectedMessageIDs)
        }
        _ = try CustomerMessageReceipts(root: store.rootDirectory)
            .reconcileLegacyVideoSkips(excluding: activeReceiptIDs, at: now())
        ordinaryCaptureAuthorizations = Set(state.pendingCaptureRequests.filter { $0.kind == .ordinary }.map(\.uid))
        driver.restoreConversationLocators(state.conversationLocatorsByUID)
        driver.restoreConversationCaptureState(
            baselinedUIDs: state.axFirstBaselinedUIDs,
            knownServiceMessageIDsByUID: state.knownServiceMessageIDsByUID
        )
        driver.restoreProvisionalReceipts(state.provisionalReceiptsByUID)
        driver.restoreMessageSourceSelectorStates(state.messageSourceSelectorStatesByUID)
        var migratedBlockingState = PDDConversationIdentityRecovery.retireSupersededHandoffs(
            in: &state, root: store.rootDirectory, at: now())
        migratedBlockingState = migratedBlockingState || migratedDeliveryParking
        if try PDDVideoFallbackRecovery.settleSentFallbacks(in: &state, root: store.rootDirectory, at: now()) {
            migratedBlockingState = true
        }
        for index in state.jobs.indices {
            guard state.jobs[index].state == .completed,
                  state.jobs[index].deliveryOutcome == .uncertain,
                  state.jobs[index].lastError == "写入前 UID 不匹配",
                  let batch = state.jobs[index].capture.batch,
                  state.answeredCursors[state.jobs[index].uid] == batch.endCursor
            else { continue }
            state.jobs[index].state = .ready
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].lastError = "旧版误把写入前 UID 不匹配标为发送不确定；已恢复重试"
            state.jobs[index].nextAttemptAt = nil
            state.jobs[index].durableAttemptOperationID = nil
            state.jobs[index].sendWasInvoked = false
            state.answeredCursors[state.jobs[index].uid] = batch.startCursor
            migratedBlockingState = true
        }
        if let latestJob = state.jobs.max(by: { $0.sequence < $1.sequence }),
           latestJob.state == .quarantined,
           latestJob.lastError == "发送前检测到未确认的人工客服消息",
           let batch = latestJob.capture.batch,
           (state.answeredCursors[latestJob.uid]?.count ?? 0) > batch.endCursor.count {
            state.answeredCursors[latestJob.uid] = batch.endCursor
        }
        let hostedOutbox = PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory)
        let mediaBindingCode = PinduoduoV2GenerationOutboxRecord.invalidMediaBindingCode
        for index in state.jobs.indices where [.queued, .quarantined].contains(state.jobs[index].state) {
            let job = state.jobs[index]
            guard var record = try? hostedOutbox.load(job.id), record.customerUid == job.uid,
                  record.localJobID == job.id else { continue }
            if record.hostedJobID == nil, record.phase == .frozen, record.hasInvalidMediaBindings {
                record.markInvalidMediaBindings()
                try hostedOutbox.save(record)
            }
            if record.phase == .failed, record.lastErrorCode == mediaBindingCode {
                if job.state != .quarantined || job.lastError?.contains(mediaBindingCode) != true {
                    state.jobs[index].state = .quarantined
                    state.jobs[index].deliveryOutcome = .notSent
                    state.jobs[index].nextAttemptAt = nil
                    state.jobs[index].lastError = "\(mediaBindingCode) · 原始请求图片绑定无效，已保留等待人工核对"
                    migratedBlockingState = true
                }
            } else if job.state == .queued, job.lastError == nil,
                      record.phase == .recoveryRequired {
                state.jobs[index].lastError = PinduoduoV2ClientError.recoveryPending.errorDescription
                migratedBlockingState = true
            }
        }
        var hostedRecoveryWinners = Set<UUID>()
        var hostedRecoveryDuplicates = Set<UUID>()
        var hostedTerminalFailures = Set<UUID>()
        var hostedRecoverySignatures = Set<String>()
        for job in state.jobs.sorted(by: { $0.sequence < $1.sequence }) {
            guard job.state == .quarantined,
                  job.deliveryOutcome != .sent,
                  let record = try? hostedOutbox.load(job.id),
                  record.customerUid == job.uid,
                  record.localJobID == job.id else { continue }
            switch record.phase {
            case .failed, .expired:
                // These are unresolved unsent messages, not answered cursors.
                // Keep the actual hosted error visible instead of applying the
                // legacy migration that silently skips a customer's batch.
                hostedTerminalFailures.insert(job.id)
                continue
            case .frozen, .accepted, .completed, .recoveryRequired:
                break
            }
            let targets = job.capture.batch?.customerMessageIDs.sorted() ?? []
            let signature = ([job.uid] + targets).joined(separator: "\u{1f}")
            if hostedRecoverySignatures.insert(signature).inserted {
                hostedRecoveryWinners.insert(job.id)
            } else {
                hostedRecoveryDuplicates.insert(job.id)
            }
        }
        for index in state.jobs.indices where hostedRecoveryWinners.contains(state.jobs[index].id) {
            state.jobs[index].state = .queued
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].reply = nil
            state.jobs[index].outgoingImages = []
            state.jobs[index].retries = 0
            state.jobs[index].nextAttemptAt = nil
            state.jobs[index].lastError = "已使用原始冻结请求与幂等键恢复托管生成"
            migratedBlockingState = true
        }
        for index in state.jobs.indices where hostedRecoveryDuplicates.contains(state.jobs[index].id) {
            state.jobs[index].state = .failed
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].nextAttemptAt = nil
            state.jobs[index].lastError = "相同客户批次已由更早的冻结幂等请求恢复；本地重复任务不会发送"
            if state.jobs[index].pendingSupplement != nil {
                _ = state.advanceSourceAndPromoteSupplement(at: index, advanceCursor: false)
            }
            migratedBlockingState = true
        }
        for index in state.jobs.indices
        where [.uncertain, .quarantined].contains(state.jobs[index].state)
            && !hostedRecoveryWinners.contains(state.jobs[index].id)
            && !hostedRecoveryDuplicates.contains(state.jobs[index].id)
            && !hostedTerminalFailures.contains(state.jobs[index].id)
            && !Self.isLocalHistoryConflict(state.jobs[index]) {
            state.jobs[index].state = .failed
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].lastError = "旧阻塞状态已解除；已跳过当前批次并继续"
            state.jobs[index].nextAttemptAt = nil
            _ = state.advanceSourceAndPromoteSupplement(at: index)
            migratedBlockingState = true
        }
        if let latestJob = state.jobs.max(by: { $0.sequence < $1.sequence }),
           latestJob.state == .failed,
           latestJob.lastError?.hasPrefix("输入区存在未知草稿") == true,
           let batch = latestJob.capture.batch,
           state.answeredCursors[latestJob.uid] == batch.endCursor {
            state.answeredCursors[latestJob.uid] = batch.startCursor
            migratedBlockingState = true
        }
        if let latestJob = state.jobs.max(by: { $0.sequence < $1.sequence }),
           latestJob.state == .failed,
           latestJob.lastError == "客户消息前缀已变化",
           let batch = latestJob.capture.batch,
           (state.answeredCursors[latestJob.uid]?.count ?? 0) >= batch.endCursor.count {
            state.answeredCursors[latestJob.uid] = batch.startCursor
            migratedBlockingState = true
        }
        // Recover the latest known-unsent lookup failure from older builds.
        // Sent/uncertain deliveries and superseded jobs are never replayed.
        for index in state.jobs.indices {
            let job = state.jobs[index]
            guard job.state == .failed, job.deliveryOutcome == .notSent,
                  !job.sendWasInvoked, job.outgoingImages.isEmpty, job.replyAction == .reply,
                  job.lastError?.contains("目标消息") == true,
                  let batch = job.capture.batch,
                  !state.jobs.contains(where: { $0.uid == job.uid && $0.sequence > job.sequence })
            else { continue }
            state.nextSequence = max(state.nextSequence, state.jobs.map(\.sequence).max() ?? 0) + 1
            let recovered = AutoReplyJob(id: UUID(), uid: job.uid, sequence: state.nextSequence,
                state: job.reply == nil ? .queued : .ready, capture: job.capture, reply: job.reply,
                generationDiagnostic: job.generationDiagnostic, deliveryOutcome: .notSent,
                confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
                lastError: "旧版目标消息定位失败；已恢复未发送回复，等待重试",
                customerRevision: job.customerRevision + 1,
                imageAttachments: job.imageAttachments, videoAttachments: job.videoAttachments,
                imageCaptureAttempted: job.imageCaptureAttempted)
            state.jobs.append(recovered)
            if state.answeredCursors[job.uid] == batch.endCursor {
                state.answeredCursors[job.uid] = batch.startCursor
            }
            state.events.append(.init(id: UUID(), timestamp: now(), uid: job.uid,
                kind: "unsent-lookup-recovered", detail: "source=\(job.id) retry=\(recovered.id) sequence=\(recovered.sequence)"))
            AutomationStepLog.record(root: store.rootDirectory, uid: job.uid,
                step: "unsent-lookup-recovered", detail: "source=\(job.id) retry=\(recovered.id) sequence=\(recovered.sequence)")
            migratedBlockingState = true
        }
        jobs = state.jobs
        if recoverHostedTimestampConflicts() { migratedBlockingState = true }
        if restoreHostedFailureTransfers() { migratedBlockingState = true }
        if migratedBlockingState { try store.save(state) }
        checkpointToken = try transactionalStore.loadCheckpoint().token
        jobs = state.jobs
        if releaseTerminalVideoWaits() {
            syncJobs()
            try persist()
        }
        // Recover the narrow crash window between persisting an omission and
        // archiving it. An archive problem stays local to that historical job.
        for job in state.jobs where job.omittedAt != nil && job.reply != nil {
            let record = store.rootDirectory.appendingPathComponent("archive/records/\(job.id.uuidString).json")
            if !FileManager.default.fileExists(atPath: record.path) {
                do { try transactionalStore.archiveTerminal(job) }
                catch {
                    AutomationStepLog.record(root: store.rootDirectory, uid: job.uid,
                        step: "omitted-reply-archive-failed", detail: error.localizedDescription)
                }
            }
        }
    }

    func setBackgroundLifecycleHandler(
        _ handler: @escaping @Sendable (Int, Bool) async -> Void
    ) {
        backgroundLifecycleHandler = handler
    }

    func start() {
        guard !isRunning else { return }
        AutomationStepLog.record(root: store.rootDirectory, uid: nil, step: "automation-started")
        isRunning = true
        backgroundLifecycleRevision += 1
        let revision = backgroundLifecycleRevision
        Task { await backgroundLifecycleHandler(revision, true) }
    }

    func stop() {
        AutomationStepLog.record(root: store.rootDirectory, uid: nil, step: "automation-stopped")
        isRunning = false
        backgroundLifecycleRevision += 1
        let revision = backgroundLifecycleRevision
        let operationID = activeUIOperationID
        uiLeaseRegistry.revokeAll()
        for index in state.jobs.indices where generationAttempts[state.jobs[index].id] != nil {
            if state.jobs[index].state == .generating {
                state.jobs[index].state = .queued
                state.jobs[index].nextAttemptAt = nil
            }
        }
        generationAttempts.removeAll()
        liveGenerationJobIDs.removeAll()
        generationTasks.values.forEach { $0.cancel() }
        generationTasks.removeAll()
        syncJobs()
        try? persist()
        if let operationID {
            Task { [driver] in
                await driver.revokeCurrentUIOperation(operationID: operationID)
            }
        }
        Task { await backgroundLifecycleHandler(revision, false) }
    }

    func setDeliveryEnabled(_ enabled: Bool) { deliveryEnabled = enabled }

    func canDeleteJob(_ id: UUID) -> Bool {
        guard let job = state.jobs.first(where: { $0.id == id }),
              job.state != .sending, job.state != .uncertain,
              job.deliveryOutcome != .uncertain,
              !job.sendWasInvoked || job.deliveryOutcome == .sent,
              currentUIOwner == nil, !pumping,
              job.outgoingImages.isEmpty || job.stageAttempt == 0 || job.deliveryOutcome == .sent
        else { return false }
        do {
            let checkpoint = try PDDTextDeliveryAttemptStore(root: store.rootDirectory).load(id)
            return checkpoint?.mayHaveSent != true || job.deliveryOutcome == .sent
        } catch { return false }
    }

    /// Archives queue work only. Chat history and delivery evidence are retained.
    func deleteJob(_ id: UUID) throws {
        guard canDeleteJob(id), let selected = state.jobs.first(where: { $0.id == id }) else {
            throw AutoReplyJobDeletionError.unavailable
        }
        guard try transactionalStore.loadCheckpoint().token == checkpointToken else {
            throw AutoReplyTransactionalStoreError.checkpointChanged
        }
        let registry = PDDConversationIdentityStore(root: store.rootDirectory)
        let canonical = try registry.canonicalUID(selected.uid)
        let aliases = try registry.aliases()
        let relatedUIDs = Set(aliases.filter { $0.value == canonical }.map(\.key)).union([canonical, selected.uid])
        func targetIDs(_ job: AutoReplyJob) -> Set<String> {
            var ids = Set(job.imageAttachments.map(\.messageID)).union(job.videoAttachments.map(\.messageID))
            for capture in [job.capture] + (job.pendingSupplement.map { [$0] } ?? []) {
                ids.formUnion(capture.batch?.events.map(\.messageID) ?? [])
                ids.formUnion(capture.imageAttachments.map(\.messageID))
                ids.formUnion(capture.videoAttachments.map(\.messageID))
                ids.formUnion(capture.pendingVideoMessageIDs)
            }
            return ids
        }
        let selectedIDs = targetIDs(selected)
        var stillOwned = Set<String>()
        for job in state.jobs where job.id != id {
            guard try registry.canonicalUID(job.uid) == canonical,
                  [.discovered, .capturing, .queued, .generating, .ready, .sending, .uncertain].contains(job.state)
                    || job.deliveryOutcome == .uncertain else { continue }
            stillOwned.formUnion(targetIDs(job))
        }
        let dismissed = selectedIDs.subtracting(stillOwned)
        let directory = store.rootDirectory.appendingPathComponent("archive/manual-deletions", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let archive = directory.appendingPathComponent("\(id.uuidString).json")
        if !FileManager.default.fileExists(atPath: archive.path) {
            try JSONEncoder().encode(selected).write(to: archive, options: .atomic)
        }
        let before = state
        state.jobs.removeAll { $0.id == id }
        state.manuallyDeletedMessageIDsByUID[canonical, default: []].formUnion(dismissed)
        state.pendingCaptureRequests.removeAll {
            $0.sourceJobID == id || ($0.uid == selected.uid && $0.kind == .tail
                && $0.baseCursor == selected.capture.batch?.endCursor && stillOwned.isEmpty)
                || (relatedUIDs.contains($0.uid) && $0.videoMessageID.map { dismissed.contains($0) } == true)
        }
        for index in state.transferTasks.indices where state.transferTasks[index].sourceJobID == id
            && state.transferTasks[index].state == .pending {
            state.transferTasks[index].state = .failed
        }
        state.pendingVideoBatches = state.pendingVideoBatches.compactMap { pending in
            guard relatedUIDs.contains(pending.uid) else { return pending }
            guard let remaining = captureByRemovingMessages(pending.capture, messageIDs: dismissed) else { return nil }
            return PDDPendingVideoBatch(id: pending.id, uid: pending.uid, capture: remaining,
                expectedMessageIDs: pending.expectedMessageIDs.filter { !dismissed.contains($0) },
                completedAttachmentsByMessageID: pending.completedAttachmentsByMessageID.filter { !dismissed.contains($0.key) },
                failedMessageIDs: pending.failedMessageIDs.subtracting(dismissed),
                duplicateMessageIDs: pending.duplicateMessageIDs.subtracting(dismissed),
                allowsIndependentText: pending.allowsIndependentText, createdAt: pending.createdAt)
        }
        state.deferredVideoTransferEvents.removeAll { relatedUIDs.contains($0.uid) && dismissed.contains($0.messageID) }
        for index in state.videoHoldingNotices.indices where relatedUIDs.contains(state.videoHoldingNotices[index].uid)
            && state.videoHoldingNotices[index].attemptedAt == nil {
            state.videoHoldingNotices[index].messageIDs.subtract(dismissed)
        }
        state.videoHoldingNotices.removeAll { $0.messageIDs.isEmpty && $0.attemptedAt == nil }
        appendEvent(uid: selected.uid, kind: "queue-task-manually-deleted",
            detail: "job=\(id) sequence=\(selected.sequence); archived; no delivery receipt created")
        do { try persist(sendCritical: true) }
        catch { state = before; syncJobs(); throw error }
        generationAttempts.removeValue(forKey: id)
        liveGenerationJobIDs.remove(id)
        generationTasks.removeValue(forKey: id)?.cancel()
        identityRecoveryRetryAt.removeAll()
        identityRecoveryBlockedUIDs.removeAll()
        syncJobs()
        onStateChange?()
    }

    private func manuallyDeletedMessageIDs(uid: String) -> Set<String> {
        let registry = PDDConversationIdentityStore(root: store.rootDirectory)
        let canonical = (try? registry.canonicalUID(uid)) ?? uid
        return state.manuallyDeletedMessageIDsByUID.reduce(into: Set<String>()) { ids, entry in
            if ((try? registry.canonicalUID(entry.key)) ?? entry.key) == canonical { ids.formUnion(entry.value) }
        }
    }

    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws {
        guard !isRunning, !pumping else { return }
        guard try transactionalStore.loadCheckpoint().token == checkpointToken else {
            throw AutoReplyTransactionalStoreError.checkpointChanged
        }
        try driver.reconcileVisibleIdentity(in: tree)
        identityRecoveryRetryAt.removeAll()
        try reconcileConversationIdentities()
        syncJobs(); try persist()
    }

    func requestAXRefresh() {
        lastAXWakeAt = now()
        if pendingFastDiscoveryAttempts == 0 {
            pendingFastDiscoveryAttempts = 3
            appendEvent(uid: nil, kind: "ax-notification", detail: "收到拼多多 AX 变化通知")
            lastDiscoveryAt = .distantPast
        }
    }

    func answeredCursor(_ uid: String) -> AutoReplyCursor {
        state.answeredCursors[uid] ?? .empty
    }

    var pendingVideoBatchesSnapshot: [PDDPendingVideoBatch] { state.pendingVideoBatches }

    func requestVideoRecovery(uid: String, messageID: String) {
        guard !manuallyDeletedMessageIDs(uid: uid).contains(messageID) else { return }
        guard !state.jobs.contains(where: { job in
            job.uid == uid && job.omittedAt != nil
                && (job.capture.batch?.events.contains { $0.messageID == messageID } ?? false)
        }) else { return }
        let pendingCapture = state.pendingVideoBatches.first(where: {
            $0.uid == uid && $0.expectedMessageIDs.contains(messageID)
        })?.capture
        let archivedCapture = state.jobs.reversed().first(where: {
            $0.uid == uid && ($0.capture.batch?.events.contains {
                $0.messageID == messageID
            } ?? false)
        })?.capture
        guard let start = (pendingCapture ?? archivedCapture)?.batch?.startCursor else { return }
        let duplicate = state.pendingCaptureRequests.contains {
            $0.uid == uid && $0.kind == .videoRecovery
                && $0.baseCursor == start && $0.videoMessageID == messageID
        }
        guard !duplicate else { return }
        state.pendingCaptureRequests.append(AutoReplyCaptureRequest(
            uid: uid, kind: .videoRecovery, baseCursor: start,
            videoMessageID: messageID
        ))
        try? persist()
    }

    func receiveVideoTransferEvent(_ event: PDDVideoTransferEvent) async {
        guard !manuallyDeletedMessageIDs(uid: event.uid).contains(event.messageID) else { return }
        if let closed = try? await CustomerTransferPolicyStore.shared.closedMessageIDs(root: store.rootDirectory, uid: event.uid),
           closed.contains(event.messageID) {
            appendEvent(uid: event.uid, kind: "video-closed-message-ignored", detail: event.messageID)
            try? persist()
            return
        }
        guard !manuallyDeletedMessageIDs(uid: event.uid).contains(event.messageID) else { return }
        latestVideoStatus = PDDVideoProgressStatus(event: event)
        onStateChange?()
        appendEvent(
            uid: event.uid,
            kind: "video-\(event.phase.rawValue)",
            detail: [event.messageID, event.diagnostic].compactMap { $0 }.joined(separator: " · ")
        )
        let matchingIndices = state.pendingVideoBatches.indices.filter {
            let pending = state.pendingVideoBatches[$0]
            return pending.uid == event.uid && pending.expectedMessageIDs.contains(event.messageID)
        }
        guard !matchingIndices.isEmpty else {
            let belongsToStagedCapture = state.pendingCaptureRequests.contains {
                $0.uid == event.uid && ($0.stagedCapture?.batch?.customerMessageIDs.contains(event.messageID) == true
                    || $0.verifiedMessageIDs?.contains(event.messageID) == true)
            }
            if !belongsToStagedCapture, event.phase == .readyForGeneration, event.recovered == true,
               let attachment = event.attachment {
                admitRecoveredVideo(uid: event.uid, attachment: attachment)
                syncJobs()
                try? persist()
                return
            }
            if event.phase == .readyForGeneration || event.phase == .duplicate
                || event.phase == .failed
                || event.phase == .waitingForRetry {
                state.deferredVideoTransferEvents.removeAll {
                    $0.uid == event.uid && $0.messageID == event.messageID
                }
                state.deferredVideoTransferEvents.append(event)
            }
            try? persist()
            return
        }

        // One video can appear in multiple durable captures after a cursor changes.
        // Resolve every reference before promoting/removing any pending batch.
        for index in matchingIndices {
            switch event.phase {
            case .readyForGeneration:
                guard let attachment = event.attachment,
                      state.pendingVideoBatches[index]
                        .completedAttachmentsByMessageID[event.messageID] == nil,
                      !state.pendingVideoBatches[index].failedMessageIDs.contains(event.messageID),
                      !state.pendingVideoBatches[index].duplicateMessageIDs.contains(event.messageID)
                else {
                    continue
                }
                state.pendingVideoBatches[index]
                    .completedAttachmentsByMessageID[event.messageID] = attachment
            case .waitingForRetry:
                releaseTextFromRetryingVideoBatch(at: index)
            case .fallbackRequired:
                continue
            case .failed:
                guard state.pendingVideoBatches[index]
                    .completedAttachmentsByMessageID[event.messageID] == nil,
                      !state.pendingVideoBatches[index].duplicateMessageIDs.contains(event.messageID)
                else {
                    continue
                }
                state.pendingVideoBatches[index].failedMessageIDs.insert(event.messageID)
            case .duplicate:
                guard state.pendingVideoBatches[index]
                    .completedAttachmentsByMessageID[event.messageID] == nil,
                      !state.pendingVideoBatches[index].failedMessageIDs.contains(event.messageID)
                else {
                    continue
                }
                state.pendingVideoBatches[index].duplicateMessageIDs.insert(event.messageID)
                do {
                    try CustomerMessageReceipts(root: store.rootDirectory).closeUnsubmitted(uid: event.uid,
                        messageIDs: [event.messageID], reason: "legacy-video-content-duplicate", at: now())
                } catch {
                    appendEvent(uid: event.uid, kind: "message-receipt-closure-failed", detail: error.localizedDescription)
                }
            default:
                try? persist()
                return
            }

        }
        let completedBatchIDs = matchingIndices.compactMap { index -> UUID? in
            let pending = state.pendingVideoBatches[index]
            let terminal = Set(pending.completedAttachmentsByMessageID.keys)
                .union(pending.failedMessageIDs).union(pending.duplicateMessageIDs)
            return Set(pending.expectedMessageIDs).isSubset(of: terminal) ? pending.id : nil
        }
        for id in completedBatchIDs {
            if let index = state.pendingVideoBatches.firstIndex(where: { $0.id == id }) {
                promotePendingVideoBatch(at: index)
            }
        }
        syncJobs()
        do {
            try persist()
        } catch {
            recordPersistenceFailure(error, sendCritical: false)
        }
    }

    func tick() async {
        guard isRunning, !pumping else { return }
        pumping = true
        defer {
            pumping = false
            latestResourceSnapshot = resourceMonitor.snapshot(
                activeCLI: liveGenerationJobIDs.count,
                queueDepth: state.jobs.filter { [.queued, .generating, .ready, .sending].contains($0.state) }.count,
                lastLatencyMilliseconds: state.jobs.compactMap { $0.generationDiagnostic?.codexDurationMilliseconds }.last
            )
        }

        do {
            try reconcileConversationIdentities()
            if releaseTerminalVideoWaits() {
                syncJobs()
                try persist()
            }
            await drainDeferredVideoTransferEvents()
            _ = launchQueuedGenerations()

            if state.consecutiveDeliveryCount >= 3 || workTurnsSinceDiscovery >= 3
                || (workTurnsSinceDiscovery > 0 && now().timeIntervalSince(lastDiscoveryAt) >= 5) {
                workTurnsSinceDiscovery = 0
                state.consecutiveDeliveryCount = 0
                consecutiveSendTurns = 0
                try await performDiscovery()
                try persist()
                return
            }

            if let index = nextPendingTransferTaskIndex(discoveryOnly: true) {
                consecutiveSendTurns = 0
                workTurnsSinceDiscovery += 1
                try await executeTransferTask(at: index)
                return
            }

            if (!lastTurnWasVerifiedCapture || nextReadyJobIndex() == nil),
               let request = nextVerifiedCaptureRequest() {
                lastTurnWasVerifiedCapture = true
                consecutiveSendTurns = 0
                workTurnsSinceDiscovery += 1
                try await capture(request: request)
                return
            }
            lastTurnWasVerifiedCapture = false

            // Ready answers precede routine tail/reconciliation/capture work.
            // After two send attempts, yield one maintenance turn when available.
            if consecutiveSendTurns < 2, let index = nextReadyJobIndex() {
                try await deliverPriorityReply(at: index)
                return
            }

            let stagedUIDs = Set(state.pendingCaptureRequests.compactMap { $0.stagedCapture?.uid })
            if consecutiveSendTurns >= 2 {
                if now().timeIntervalSince(lastDeliveryReconciliationAt) >= 10, let index = nextDeliveryReconciliationIndex() {
                    consecutiveSendTurns = 0
                    workTurnsSinceDiscovery += 1
                    try await reconcileDelivery(at: index)
                    return
                }
                if let index = nextPendingTransferTaskIndex() {
                    consecutiveSendTurns = 0
                    workTurnsSinceDiscovery += 1
                    try await executeTransferTask(at: index)
                    return
                }
                if let index = state.pendingCaptureRequests.firstIndex(where: {
                    $0.kind == .ordinary && !stagedUIDs.contains($0.uid) && ordinaryCaptureAuthorizations.contains($0.uid)
                        && !hasActiveJob(uid: $0.uid)
                        && !PDDConversationIdentityStore.isSharedVisitorUID($0.uid)
                        && $0.isDue(at: now())
                }) {
                    let request = state.pendingCaptureRequests.remove(at: index)
                    ordinaryCaptureAuthorizations.remove(request.uid)
                    consecutiveSendTurns = 0
                    workTurnsSinceDiscovery += 1
                    try await capture(request: request)
                    return
                }
            }

            if !lastTurnWasTail, let index = state.pendingCaptureRequests.firstIndex(where: {
                $0.kind == .tail && !stagedUIDs.contains($0.uid) && !PDDConversationIdentityStore.isSharedVisitorUID($0.uid)
                    && $0.isDue(at: now())
            }) {
                lastTurnWasTail = true
                consecutiveSendTurns = 0
                workTurnsSinceDiscovery += 1
                let request = state.pendingCaptureRequests.remove(at: index)
                try await capture(request: request)
                return
            }
            lastTurnWasTail = false
            // Rotate sends, transfers and captures. Failed attempts consume a
            // turn too, so a backlog of broken jobs cannot starve discovery.
            for offset in 0..<3 {
                let lane = (nextWorkLane + offset) % 3
                if lane == 0, let readyIndex = nextReadyJobIndex() {
                    try await deliverPriorityReply(at: readyIndex)
                    return
                }
                if lane == 1, let transferIndex = nextPendingTransferTaskIndex() {
                    nextWorkLane = 2
                    consecutiveSendTurns = 0
                    workTurnsSinceDiscovery += 1
                    try await executeTransferTask(at: transferIndex)
                    return
                }
                if lane == 2, let request = nextSupplementCaptureRequest(excluding: stagedUIDs) ?? nextCaptureRequest(excluding: stagedUIDs) {
                    nextWorkLane = 0
                    consecutiveSendTurns = 0
                    workTurnsSinceDiscovery += 1
                    try await capture(request: request)
                    return
                }
            }

            let discoveryInterval = pendingFastDiscoveryAttempts > 0 ? 0.2 : 1.0
            if now().timeIntervalSince(lastDiscoveryAt) >= discoveryInterval {
                try await performDiscovery()
            } else if let index = nextDeliveryReconciliationIndex() {
                // Checking an old receipt should not delay new conversation work.
                try await reconcileDelivery(at: index)
            }
            lastRuntimeIssue = nil
        } catch {
            lastRuntimeIssue = error.localizedDescription
            appendEvent(uid: nil, kind: "scheduler-error", detail: error.localizedDescription)
            if !isRunning, realDeliveryPausedForPersistence { return }
            do {
                try persist()
            } catch {
                recordPersistenceFailure(error, sendCritical: false)
            }
        }
    }

    /// A server-confirmed timestamp rejection permits one corrected task.
    /// Pending/uncertain requests retain their original keys and are excluded.
    @discardableResult
    private func recoverHostedTimestampConflicts() -> Bool {
        var changed = false
        for index in state.jobs.indices {
            let source = state.jobs[index]
            guard source.state == .quarantined else { continue }
            do {
                let targets = source.capture.batch?.customerMessageIDs ?? []
                let identities = PDDConversationIdentityStore(root: store.rootDirectory)
                let canonical = try identities.canonicalUID(source.uid)
                let receipts = CustomerMessageReceipts(root: store.rootDirectory)
                var alreadyHandled = Set<String>()
                for uid in Set([source.uid, canonical]) {
                    alreadyHandled.formUnion(try receipts.receipts(uid: uid).filter {
                        $0.value.replySentAt != nil || $0.value.closedAt != nil
                    }.map(\.key))
                }
                guard !targets.isEmpty, targets.isDisjoint(with: alreadyHandled) else { continue }
                let overlapping = try state.jobs.contains { other in
                    guard other.id != source.id, try identities.canonicalUID(other.uid) == canonical else { return false }
                    let ids = (other.capture.batch?.customerMessageIDs ?? [])
                        .union(other.pendingSupplement?.batch?.customerMessageIDs ?? [])
                    guard !ids.isDisjoint(with: targets) else { return false }
                    return [.queued, .generating, .ready, .sending, .quarantined, .uncertain].contains(other.state)
                        || other.deliveryOutcome == .sent || other.deliveryOutcome == .uncertain
                }
                guard !overlapping else { continue }
                guard let id = try PinduoduoV2TimestampRepair.replacement(for: source, root: store.rootDirectory) else { continue }
                if !state.jobs.contains(where: { $0.id == id }) {
                    state.nextSequence += 1
                    state.jobs.append(.init(id: id, uid: source.uid, sequence: state.nextSequence, state: .queued,
                        capture: source.capture, reply: nil, deliveryOutcome: .notSent,
                        confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil, lastError: nil))
                }
                state.jobs[index].state = .failed
                state.jobs[index].supersededByJobID = id
                state.jobs[index].nextAttemptAt = nil
                state.jobs[index].lastError = "时间戳冲突已依据已同步消息修复；已排队纠正任务，原任务未发送"
                AutomationStepLog.record(root: store.rootDirectory, uid: source.uid, step: "hosted-timestamp-conflict-repaired",
                    detail: "source=\(source.id) replacement=\(id); exact synchronized content; no send receipt")
                changed = true
            } catch {
                AutomationStepLog.record(root: store.rootDirectory, uid: source.uid, step: "hosted-timestamp-repair-deferred",
                    detail: "source=\(source.id); original task retained")
            }
        }
        return recoverLocalHistoryConflicts() || changed
    }

    private static func isLocalHistoryConflict(_ job: AutoReplyJob) -> Bool {
        job.lastError?.hasPrefix("Message ID ") == true
            && job.lastError?.hasSuffix(" changed after synchronization") == true
    }

    /// Local validation never submitted these jobs. Revalidate their exact
    /// combined image/text input before retiring any duplicate work.
    private func recoverLocalHistoryConflicts() -> Bool {
        let groups = Dictionary(grouping: state.jobs.filter {
            $0.state == .quarantined && Self.isLocalHistoryConflict($0) && !$0.sendWasInvoked
                && $0.deliveryOutcome == .notSent && $0.supersededByJobID == nil
                && $0.outgoingImages.isEmpty && $0.hostedGeneration == nil
        }, by: \.uid)
        let outbox = PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory)
        let identities = PDDConversationIdentityStore(root: store.rootDirectory)
        let receipts = CustomerMessageReceipts(root: store.rootDirectory)
        var changed = false
        for (uid, sources) in groups {
            do {
                let captures = sources.flatMap { [$0.capture] + ($0.pendingSupplement.map { [$0] } ?? []) }
                guard !sources.contains(where: \.supplementCapturePending),
                      try sources.allSatisfy({ try outbox.load($0.id) == nil }),
                      let capture = PDDVideoReplyBatch.joining(captures),
                      let batch = capture.batch, !batch.customerMessageIDs.isEmpty else { continue }
                let targets = batch.customerMessageIDs
                let canonical = try identities.canonicalUID(uid)
                var covered = manuallyDeletedMessageIDs(uid: uid)
                var confirmedSent = Set<String>()
                for owner in Set([uid, canonical]) {
                    let ownerReceipts = try receipts.receipts(uid: owner)
                    confirmedSent.formUnion(ownerReceipts.filter { $0.value.replySentAt != nil }.map(\.key))
                    covered.formUnion(ownerReceipts.filter {
                        $0.value.replySentAt != nil || $0.value.closedAt != nil
                    }.map(\.key))
                }
                if targets.isSubset(of: confirmedSent),
                   try sources.allSatisfy({ try PDDTextDeliveryAttemptStore(root: store.rootDirectory).load($0.id)?.mayHaveSent != true }),
                   let sent = try state.jobs.first(where: { other in
                       guard other.state == .completed, other.deliveryOutcome == .sent, other.sendWasInvoked,
                             other.confirmedServiceMessageID != nil,
                             sources.allSatisfy({ $0.sequence < other.sequence }),
                             targets.isSubset(of: other.capture.batch?.customerMessageIDs ?? []) else { return false }
                       return try identities.canonicalUID(other.uid) == canonical
                   }) {
                    let sourceIDs = Set(sources.map(\.id))
                    for index in state.jobs.indices where sourceIDs.contains(state.jobs[index].id) {
                        state.jobs[index].state = .failed
                        state.jobs[index].supersededByJobID = sent.id
                        state.jobs[index].nextAttemptAt = nil
                        state.jobs[index].pendingSupplement = nil
                        state.jobs[index].supplementCapturePending = false
                        state.jobs[index].lastError = "该批次已由任务 #\(sent.sequence) 确认回复；原停放任务已归档，不会重复发送"
                    }
                    state.pendingCaptureRequests.removeAll { $0.sourceJobID.map { sourceIDs.contains($0) } == true }
                    appendEvent(uid: uid, kind: "hosted-local-history-already-answered",
                        detail: "source_jobs=\(sources.map { String($0.sequence) }.joined(separator: ",")); confirmed_job=\(sent.sequence); no new generation or send")
                    changed = true
                    continue
                }
                guard targets.isDisjoint(with: covered) else { continue }
                let sourceIDs = Set(sources.map(\.id))
                var blocked = false
                for job in state.jobs where !sourceIDs.contains(job.id) {
                    guard try identities.canonicalUID(job.uid) == canonical else { continue }
                    let ids = (job.capture.batch?.customerMessageIDs ?? [])
                        .union(job.pendingSupplement?.batch?.customerMessageIDs ?? [])
                    guard !ids.isDisjoint(with: targets) else { continue }
                    let checkpoint = try PDDTextDeliveryAttemptStore(root: store.rootDirectory).load(job.id)
                    if [.queued, .generating, .ready, .sending, .uncertain, .quarantined].contains(job.state)
                        || job.sendWasInvoked || job.deliveryOutcome == .sent || job.deliveryOutcome == .uncertain
                        || checkpoint?.mayHaveSent == true { blocked = true; break }
                }
                guard !blocked else { continue }
                var signatures: [String: Set<String>] = [:]
                for item in captures {
                    for image in item.imageAttachments {
                        signatures[image.messageID, default: []].insert(image.sha256)
                    }
                }
                for source in sources {
                    guard try PDDTextDeliveryAttemptStore(root: store.rootDirectory).load(source.id)?.mayHaveSent != true else {
                        blocked = true; break
                    }
                }
                guard !blocked, signatures.values.allSatisfy({ $0.count == 1 }) else { continue }
                let material = "local-history-recovery:" + sourceIDs.map(\.uuidString).sorted().joined(separator: ",")
                let hex = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
                let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
                    String(hex[hex.index(hex.startIndex, offsetBy: range.lowerBound)..<hex.index(hex.startIndex, offsetBy: range.upperBound)])
                }
                let id = UUID(uuidString: parts.joined(separator: "-"))!
                // Freeze validates synchronized bodies, media bytes and the
                // complete target text locally; it performs no network calls.
                _ = try PinduoduoV2RequestBuilder(rootDirectory: store.rootDirectory, now: now,
                    server: (generator as? PinduoduoV2ReplyGenerator)?.currentServer())
                    .freeze(localJobID: id, capture: capture)
                if !state.jobs.contains(where: { $0.id == id }) {
                    state.nextSequence += 1
                    state.jobs.append(.init(id: id, uid: uid, sequence: state.nextSequence, state: .queued,
                        capture: capture, reply: nil, deliveryOutcome: .notSent, confirmedServiceMessageID: nil,
                        retries: 0, nextAttemptAt: nil, lastError: nil, imageAttachments: capture.imageAttachments,
                        videoAttachments: capture.videoAttachments))
                }
                for index in state.jobs.indices where sourceIDs.contains(state.jobs[index].id) {
                    state.jobs[index].state = .failed
                    state.jobs[index].supersededByJobID = id
                    state.jobs[index].nextAttemptAt = nil
                    state.jobs[index].pendingSupplement = nil
                    state.jobs[index].supplementCapturePending = false
                    state.jobs[index].lastError = "历史界面状态已核对；图片与相关文字已合并到新任务，原任务未发送"
                }
                state.pendingCaptureRequests.removeAll { $0.sourceJobID.map { sourceIDs.contains($0) } == true }
                appendEvent(uid: uid, kind: "hosted-local-history-recovered",
                    detail: "source_jobs=\(sources.map { String($0.sequence) }.joined(separator: ",")) replacement=\(id); input revalidated; no send receipt")
                changed = true
            } catch {
                // Meaningful edits and unverifiable media stay parked. Never
                // overwrite accepted history to force a request through.
            }
        }
        return changed
    }

    private func reconcileConversationIdentities() throws {
        let registry = PDDConversationIdentityStore(root: store.rootDirectory)
        let receipts = CustomerMessageReceipts(root: store.rootDirectory)
        try recoverVerifiedAliasWork(registry: registry, receipts: receipts)
        let originals = state.jobs.filter { [.queued, .ready].contains($0.state) && !$0.sendWasInvoked }
        var reassignments: [(String, Set<String>, String)] = []
        for source in originals {
            guard !identityRecoveryBlockedUIDs.contains(source.uid) else { continue }
            guard let batch = source.capture.batch else { continue }
            do {
                guard let canonical = try registry.owner(messageIDs: batch.customerMessageIDs, boundary: batch.incomingHandoffKey),
                      canonical != source.uid,
                      let index = state.jobs.firstIndex(where: { $0.id == source.id }) else { continue }
                // Every target must independently belong to this canonical chat.
                guard try batch.customerMessageIDs.allSatisfy({ try registry.owner(messageIDs: [$0]) == canonical }) else { continue }
                let canonicalReceipts = try receipts.receipts(uid: canonical)
                let alreadyAnswered = !batch.customerMessageIDs.isEmpty
                    && batch.customerMessageIDs.allSatisfy { canonicalReceipts[$0]?.replySentAt != nil }
                let alreadyOwned = state.jobs.contains { job in
                    guard job.uid == canonical, [.queued, .generating, .ready, .sending].contains(job.state), let other = job.capture.batch else { return false }
                    if let boundary = batch.incomingHandoffKey { return other.incomingHandoffKey == boundary }
                    return !batch.customerMessageIDs.isEmpty && batch.customerMessageIDs.isSubset(of: other.customerMessageIDs)
                }
                // Images already submitted must not be replayed by identity recovery.
                guard source.outgoingImages.isEmpty || source.stageAttempt == 0 else { continue }
                if !alreadyAnswered && !alreadyOwned {
                    guard let capture = try PDDConversationIdentityRecovery.capture(source.capture, canonicalUID: canonical, root: store.rootDirectory) else { continue }
                    try receipts.capture(capture, at: now())
                    state.nextSequence += 1
                    state.jobs.append(AutoReplyJob(id: UUID(), uid: canonical, sequence: state.nextSequence,
                        state: .queued, capture: capture, reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil,
                        retries: 0, nextAttemptAt: nil, lastError: nil,
                        imageAttachments: capture.imageAttachments, videoAttachments: capture.videoAttachments))
                }
                state.jobs[index].state = .failed
                state.jobs[index].deliveryOutcome = .notSent
                state.jobs[index].nextAttemptAt = nil
                state.jobs[index].lastError = "会话身份已核对到 \(canonical)；原任务保留为未发送，后续由同一客户的规范记录处理"
                state.jobs[index].durableAttemptOperationID = nil
                state.jobs[index].supplementCapturePending = false
                state.pendingCaptureRequests.removeAll { $0.uid == source.uid && ($0.sourceJobID == source.id || $0.baseCursor == batch.endCursor) }
                for holdIndex in state.videoHoldingNotices.indices where state.videoHoldingNotices[holdIndex].uid == source.uid
                    && !state.videoHoldingNotices[holdIndex].messageIDs.isDisjoint(with: batch.customerMessageIDs) {
                    state.videoHoldingNotices[holdIndex].uid = canonical
                }
                reassignments.append((source.uid, batch.customerMessageIDs, canonical))
                appendEvent(uid: source.uid, kind: "identity-work-reassigned",
                    detail: "source_job=\(source.id) canonical=\(canonical) answered=\(alreadyAnswered) owned=\(alreadyOwned); no history-folder merge")
            } catch {
                appendEvent(uid: source.uid, kind: "identity-recovery-deferred", detail: error.localizedDescription)
            }
        }
        if !reassignments.isEmpty {
            syncJobs(); try persist(sendCritical: true)
            for (uid, ids, canonical) in reassignments {
                try receipts.closeSuperseded(uid: uid, messageIDs: ids, canonicalUID: canonical, at: now())
            }
        }
        // A receipt copied into a legacy visitor bucket must not trigger endless capture.
        for (uid, ids) in try receipts.awaitingSubmission() {
            for id in ids {
                guard let canonical = try registry.owner(messageIDs: [id]), canonical != uid else { continue }
                let answered = try receipts.receipts(uid: canonical)[id]?.replySentAt != nil
                if answered {
                    try receipts.closeSuperseded(uid: uid, messageIDs: [id], canonicalUID: canonical, at: now())
                }
            }
        }
    }

    private func recoverVerifiedAliasWork(registry: PDDConversationIdentityStore, receipts: CustomerMessageReceipts) throws {
        identityRecoveryBlockedUIDs = []
        let aliases = try registry.aliases()
        for canonical in Set(aliases.values) {
            let aliasUIDs = Set(aliases.filter { $0.value == canonical }.map(\.key))
            let uids = aliasUIDs.union([canonical])
            var active = state.jobs.filter { uids.contains($0.uid) && [.queued, .generating, .ready].contains($0.state) && !$0.sendWasInvoked }
            guard active.contains(where: { aliasUIDs.contains($0.uid) }) else { continue }
            identityRecoveryBlockedUIDs.formUnion(uids)
            if identityRecoveryRetryAt[canonical].map({ $0 > now() }) == true,
               !active.contains(where: { $0.uid == canonical && (try? PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory).load($0.id)) != nil }) { continue }
            do {
                let covered = Set(try receipts.receipts(uid: canonical).filter { $0.value.replySentAt != nil }.map(\.key))
                    .union(manuallyDeletedMessageIDs(uid: canonical))
                let answeredAliases = active.filter { source in
                    let ids = (source.capture.batch?.customerMessageIDs ?? []).union(source.pendingSupplement?.batch?.customerMessageIDs ?? [])
                    return aliasUIDs.contains(source.uid) && source.state != .generating && !ids.isEmpty && ids.isSubset(of: covered)
                }
                if !answeredAliases.isEmpty {
                    let ids = Set(answeredAliases.map(\.id))
                    for index in state.jobs.indices where ids.contains(state.jobs[index].id) {
                        state.jobs[index].state = .failed
                        state.jobs[index].deliveryOutcome = .notSent
                        state.jobs[index].nextAttemptAt = nil
                        state.jobs[index].supplementCapturePending = false
                        state.jobs[index].lastError = "规范会话已确认回复相同消息；别名回复未发送，已结束重复重试"
                    }
                    state.pendingCaptureRequests.removeAll { request in
                        answeredAliases.contains { $0.uid == request.uid && ($0.id == request.sourceJobID || $0.capture.batch?.endCursor == request.baseCursor) }
                    }
                    appendEvent(uid: canonical, kind: "identity-alias-already-answered",
                        detail: "source_jobs=\(answeredAliases.map { String($0.sequence) }.joined(separator: ",")); existing reply receipts preserved; aliases not sent")
                    syncJobs(); try persist(sendCritical: true)
                    for source in answeredAliases {
                        try receipts.closeSuperseded(uid: source.uid, messageIDs: source.capture.batch?.customerMessageIDs ?? [], canonicalUID: canonical, at: now())
                    }
                    active.removeAll { ids.contains($0.id) }
                    if !active.contains(where: { aliasUIDs.contains($0.uid) }) {
                        identityRecoveryBlockedUIDs.subtract(uids)
                        continue
                    }
                }
                // A canonical ready draft already containing all the alias targets
                // can be delivered using its original hosted generation and receipt.
                let attempts = PDDTextDeliveryAttemptStore(root: store.rootDirectory)
                var potentiallySent = Set<String>()
                for job in state.jobs where uids.contains(job.uid) {
                    let checkpoint = try attempts.load(job.id)
                    if job.sendWasInvoked || job.state == .sending || job.deliveryOutcome == .uncertain || checkpoint?.mayHaveSent == true {
                        potentiallySent.formUnion(job.capture.batch?.customerMessageIDs ?? [])
                        potentiallySent.formUnion(job.pendingSupplement?.batch?.customerMessageIDs ?? [])
                    }
                }
                potentiallySent.subtract(covered)
                let canonicalDrafts = active.filter { $0.uid == canonical && $0.state == .ready && $0.reply != nil }
                var redundantAliases: [AutoReplyJob] = []
                for alias in active where aliasUIDs.contains(alias.uid) && alias.state != .generating {
                    let ids = (alias.capture.batch?.customerMessageIDs ?? []).union(alias.pendingSupplement?.batch?.customerMessageIDs ?? [])
                    guard !ids.isEmpty, ids.isDisjoint(with: potentiallySent), alias.deliveryOutcome != .uncertain,
                          try attempts.load(alias.id)?.mayHaveSent != true else { continue }
                    if let draft = canonicalDrafts.first(where: { ids.isSubset(of: $0.capture.batch?.customerMessageIDs ?? []) }),
                       try attempts.load(draft.id)?.mayHaveSent != true {
                        redundantAliases.append(alias)
                    }
                }
                if !redundantAliases.isEmpty {
                    let retired = Set(redundantAliases.map(\.id))
                    for index in state.jobs.indices where retired.contains(state.jobs[index].id) {
                        state.jobs[index].state = .failed
                        state.jobs[index].deliveryOutcome = .notSent
                        state.jobs[index].nextAttemptAt = nil
                        state.jobs[index].supplementCapturePending = false
                        state.jobs[index].lastError = "规范会话已包含相同消息并有待发送回复；保留原回复"
                    }
                    state.pendingCaptureRequests.removeAll { request in
                        request.kind != .videoRecovery && redundantAliases.contains {
                            $0.uid == request.uid && ($0.id == request.sourceJobID || $0.capture.batch?.endCursor == request.baseCursor)
                        }
                    }
                    for index in state.transferTasks.indices where
                        state.transferTasks[index].sourceJobID.map({ retired.contains($0) }) == true
                        && state.transferTasks[index].state == .pending && state.transferTasks[index].submission == nil
                        && state.transferTasks[index].hostedHandoffStartedAt == nil {
                        state.transferTasks[index].state = .failed
                    }
                    appendEvent(uid: canonical, kind: "identity-alias-existing-ready-reused",
                        detail: "source_jobs=\(redundantAliases.map { String($0.sequence) }.joined(separator: ",")); canonical draft retained")
                    syncJobs(); try persist(sendCritical: true)
                    for alias in redundantAliases {
                        try receipts.closeSuperseded(uid: alias.uid, messageIDs: (alias.capture.batch?.customerMessageIDs ?? []).union(alias.pendingSupplement?.batch?.customerMessageIDs ?? []), canonicalUID: canonical, at: now())
                    }
                    active.removeAll { retired.contains($0.id) }
                    if !active.contains(where: { aliasUIDs.contains($0.uid) }) {
                        identityRecoveryBlockedUIDs.subtract(uids)
                        continue
                    }
                }
                let outbox = PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory)
                let canonicalHostedWork = active.filter {
                    $0.uid == canonical && (try? outbox.load($0.id)) != nil
                }
                if !canonicalHostedWork.isEmpty {
                    // Let the original canonical request finish; aliases remain
                    // isolated until its receipts establish which targets remain.
                    let canonicalTargets = canonicalHostedWork.reduce(into: Set<String>()) {
                        $0.formUnion($1.capture.batch?.customerMessageIDs ?? [])
                    }
                    if canonicalTargets.isDisjoint(with: potentiallySent) {
                        identityRecoveryBlockedUIDs.remove(canonical)
                    }
                    identityRecoveryRetryAt[canonical] = now().addingTimeInterval(15)
                    continue
                }
                guard !active.contains(where: { $0.state == .generating || (!$0.outgoingImages.isEmpty && $0.stageAttempt > 0) }),
                      let capture = try PDDConversationIdentityRecovery.currentThreadCapture(canonicalUID: canonical,
                        after: answeredCursor(canonical), jobs: active, root: store.rootDirectory,
                        covered: covered, knownJobs: state.jobs) else {
                    identityRecoveryRetryAt[canonical] = now().addingTimeInterval(15)
                    appendEvent(uid: canonical, kind: "identity-recovery-waiting",
                        detail: "需完整会话依据或等待在途工作结束；15秒后复查；其他客户继续")
                    continue
                }
                // A different job may have attempted these same messages.
                // A fresh recovery UUID must not bypass its uncertain send or
                // durable commit-intent checkpoint. Reconciliation resolves it.
                guard (capture.batch?.customerMessageIDs ?? []).isDisjoint(with: potentiallySent) else {
                    identityRecoveryRetryAt[canonical] = now().addingTimeInterval(15)
                    appendEvent(uid: canonical, kind: "identity-recovery-delivery-unconfirmed",
                        detail: "待恢复消息存在发送尝试或未确认回执；先核对原发送记录，不重新生成或发送")
                    continue
                }
                try receipts.capture(capture, at: now())
                let jobIDs = Set(active.map(\.id))
                for index in state.jobs.indices where jobIDs.contains(state.jobs[index].id) {
                    state.jobs[index].state = .failed
                    state.jobs[index].deliveryOutcome = .notSent
                    state.jobs[index].nextAttemptAt = nil
                    state.jobs[index].durableAttemptOperationID = nil
                    state.jobs[index].supplementCapturePending = false
                    state.jobs[index].lastError = "已通过同一会话的消息依据恢复到 \(canonical)；原回复未发送，使用最新上下文重新生成"
                }
                state.pendingCaptureRequests.removeAll { request in
                    guard request.kind != .videoRecovery, uids.contains(request.uid) else { return false }
                    return request.sourceJobID.map { jobIDs.contains($0) } == true
                        || active.contains { $0.uid == request.uid && $0.capture.batch?.endCursor == request.baseCursor }
                }
                for index in state.transferTasks.indices where
                    state.transferTasks[index].sourceJobID.map({ jobIDs.contains($0) }) == true
                    && state.transferTasks[index].state == .pending && state.transferTasks[index].submission == nil
                    && state.transferTasks[index].hostedHandoffStartedAt == nil {
                    state.transferTasks[index].state = .failed
                }
                for index in state.videoHoldingNotices.indices where aliasUIDs.contains(state.videoHoldingNotices[index].uid) {
                    state.videoHoldingNotices[index].uid = canonical
                }
                state.nextSequence += 1
                state.jobs.append(.init(id: UUID(), uid: canonical, sequence: state.nextSequence, state: .queued,
                    capture: capture, reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil,
                    retries: 0, nextAttemptAt: nil, lastError: nil, imageAttachments: capture.imageAttachments,
                    videoAttachments: capture.videoAttachments))
                latestCapture = capture
                appendEvent(uid: canonical, kind: "identity-split-work-recovered",
                    detail: "source_jobs=\(active.map { String($0.sequence) }.joined(separator: ",")) new_job=\(state.nextSequence) message_ids=\((capture.batch?.customerMessageIDs ?? []).sorted().joined(separator: ",")); old replies not sent")
                syncJobs(); try persist(sendCritical: true)
                for source in active where aliasUIDs.contains(source.uid) {
                    try receipts.closeSuperseded(uid: source.uid, messageIDs: source.capture.batch?.customerMessageIDs ?? [], canonicalUID: canonical, at: now())
                }
                identityRecoveryBlockedUIDs.subtract(uids)
                identityRecoveryRetryAt[canonical] = nil
            } catch {
                identityRecoveryRetryAt[canonical] = now().addingTimeInterval(15)
                appendEvent(uid: canonical, kind: "identity-recovery-deferred", detail: error.localizedDescription)
            }
        }
    }

    private func performDiscovery() async throws {
        try releaseConfirmedTimeoutTriggers()
        lastDiscoveryAt = now()
        let discoveries = try await performUI(stage: "discover", uid: "discovery") {
            driver, lease in
            try await driver.discover(lease: lease)
        }
        try reconcileConversationIdentities()
        if pendingFastDiscoveryAttempts > 0 { pendingFastDiscoveryAttempts -= 1 }
        var changed = false
        for escalation in discoveries.compactMap(\.officialEscalation) {
            guard !state.transferTasks.contains(where: {
                $0.officialEscalation?.identifiesSameNotice(as: escalation) == true
            }) else { continue }
            let digest = SHA256.hash(data: Data("\(escalation.account)\n\(escalation.noticeID)".utf8))
                .map { String(format: "%02x", $0) }.joined()
            let revision = try AutoReplyRevision(digest: digest, ordinal: 1)
            state.transferTasks.append(.init(id: UUID(), sourceJobID: nil, uid: escalation.uid,
                revision: revision, reason: .none, state: .pending, createdAt: now(),
                officialEscalation: escalation))
            appendEvent(uid: escalation.uid, kind: "official-escalation-transfer-queued",
                detail: "notice_id=\(escalation.noticeID); routing=rotation")
            changed = true
        }
        for discovery in discoveries where !discovery.freshVerifiedMessageIDs.isEmpty {
            changed = reactivateParkedWork(discovery) || changed
        }
        for discovery in discoveries
        where discovery.hasUnreadEvidence || discovery.hasUncapturedCustomerMessages {
            if scheduleSupplementCaptureIfActive(uid: discovery.uid) {
                changed = true
            } else {
                ordinaryCaptureAuthorizations.insert(discovery.uid)
                let before = state.pendingCaptureRequests.count
                enqueueCapture(discovery.uid, kind: .ordinary)
                changed = changed || state.pendingCaptureRequests.count != before
            }
            if !discovery.verifiedMessageIDs.isEmpty {
                for index in state.pendingCaptureRequests.indices where
                    state.pendingCaptureRequests[index].uid == discovery.uid
                    && state.pendingCaptureRequests[index].stagedCapture == nil
                    && [.ordinary, .supplement].contains(state.pendingCaptureRequests[index].kind) {
                    let previous = state.pendingCaptureRequests[index].verifiedMessageIDs ?? []
                    guard !discovery.verifiedMessageIDs.isSubset(of: previous) else { continue }
                    state.pendingCaptureRequests[index].verifiedMessageIDs = previous.union(discovery.verifiedMessageIDs)
                    state.pendingCaptureRequests[index].failureCount = nil
                    state.pendingCaptureRequests[index].nextAttemptAt = nil
                    changed = true
                }
            }
        }
        // Recover captured-but-unsubmitted messages even after PDD clears its red dot.
        for (uid, pendingIDs) in try CustomerMessageReceipts(root: store.rootDirectory).awaitingSubmission() {
            var known = Set<String>()
            for job in state.jobs where job.uid == uid {
                known.formUnion(job.capture.batch?.events.map(\.messageID) ?? [])
                known.formUnion(job.pendingSupplement?.batch?.events.map(\.messageID) ?? [])
            }
            for pending in state.pendingVideoBatches where pending.uid == uid {
                known.formUnion(pending.capture.batch?.events.map(\.messageID) ?? [])
            }
            for request in state.pendingCaptureRequests where request.uid == uid {
                known.formUnion(request.stagedCapture?.batch?.customerMessageIDs ?? [])
            }
            let closed = try await CustomerTransferPolicyStore.shared.closedMessageIDs(root: store.rootDirectory, uid: uid)
            let missing = pendingIDs.subtracting(known).subtracting(closed)
                .subtracting(manuallyDeletedMessageIDs(uid: uid))
                .subtracting(verifiedSubmissionPrefix(uid: uid))
            if !missing.isEmpty {
                let requestCount = state.pendingCaptureRequests.count
                enqueueCapture(uid, kind: .tail)
                guard state.pendingCaptureRequests.count > requestCount else { continue }
                appendEvent(uid: uid, kind: "capture-submission-gap-recovered",
                    detail: "message_ids=\(missing.sorted().joined(separator: ","))")
                changed = true
            }
        }
        try await updateCustomerVisibility(driver.visibleConversationsSnapshot())
        if changed {
            syncJobs()
            try persist()
        }
        try queueDiscoveryTimeoutIfEligible()
    }

    private func reactivateParkedWork(_ discovery: AutoReplyDiscovery) -> Bool {
        let uid = discovery.uid
        let evidence = discovery.freshVerifiedMessageIDs
        guard !evidence.isEmpty else { return false }
        var changed = false
        for index in state.jobs.indices where state.jobs[index].uid == uid {
            guard state.jobs[index].absenceParkedAt != nil || state.jobs[index].deliveryParkedAt != nil else { continue }
            let reappeared = state.jobs[index].absenceParkedAt != nil
            guard reappeared || !evidence.isSubset(of: state.jobs[index].deliveryRetryEvidenceIDs ?? []) else { continue }
            state.jobs[index].absenceParkedAt = nil
            state.jobs[index].customerMissingSince = nil
            if state.jobs[index].deliveryParkedAt != nil {
                state.jobs[index].deliveryRetryEvidenceIDs = (state.jobs[index].deliveryRetryEvidenceIDs ?? []).union(evidence)
                state.jobs[index].deliveryParkedAt = nil
                state.jobs[index].deliveryFailureStreak = 0
            } else {
                state.jobs[index].nextAttemptAt = nil
            }
            appendEvent(uid: uid, kind: "parked-reply-reactivated",
                detail: "job=\(state.jobs[index].id); verified conversation observation")
            changed = true
        }
        for index in state.pendingCaptureRequests.indices where state.pendingCaptureRequests[index].uid == uid
            && state.pendingCaptureRequests[index].absenceParkedAt != nil {
            state.pendingCaptureRequests[index].absenceParkedAt = nil
            state.pendingCaptureRequests[index].customerMissingSince = nil
            state.pendingCaptureRequests[index].failureCount = nil
            state.pendingCaptureRequests[index].nextAttemptAt = nil
            if state.pendingCaptureRequests[index].kind == .ordinary { ordinaryCaptureAuthorizations.insert(uid) }
            changed = true
        }
        for index in state.transferTasks.indices where state.transferTasks[index].uid == uid
            && state.transferTasks[index].state == .pending {
            if state.transferTasks[index].absenceParkedAt != nil {
                state.transferTasks[index].absenceParkedAt = nil
                changed = true
            }
            guard state.transferTasks[index].submission != nil,
                  state.transferTasks[index].verificationRequiredAt != nil,
                  !evidence.isSubset(of: state.transferTasks[index].verificationEvidenceIDs ?? []) else { continue }
            state.transferTasks[index].verificationEvidenceIDs = (state.transferTasks[index].verificationEvidenceIDs ?? []).union(evidence)
            state.transferTasks[index].verificationRequiredAt = nil
            state.transferTasks[index].verificationChecks = 0
            state.transferTasks[index].nextAttemptAt = now()
            appendEvent(uid: uid, kind: "transfer-verification-reactivated",
                detail: "task=\(state.transferTasks[index].id); read-only confirmation")
            changed = true
        }
        return changed
    }

    private func queueDiscoveryTimeoutIfEligible() throws {
        guard isRunning, deliveryEnabled, !realDeliveryPausedForPersistence,
              let candidate = driver.discoveryTimeoutHandoff() else { return }
        if let index = state.transferTasks.firstIndex(where: { $0.discoveryTimeout?.isSameTrigger(as: candidate) == true }) {
            let existing = state.transferTasks[index]
            guard existing.uid == candidate.uid, existing.state == .pending, existing.submission == nil,
                  existing.verificationRequiredAt != nil, candidate.evidence != existing.discoveryTimeout?.evidence
            else { return }
            state.transferTasks[index].discoveryTimeout = candidate
            state.transferTasks[index].verificationRequiredAt = nil
            state.transferTasks[index].precommitFailures = nil
            state.transferTasks[index].nextAttemptAt = now()
            appendEvent(uid: candidate.uid, kind: "discovery-timeout-transfer-reopened", detail: "task=\(candidate.taskID); fresh evidence")
            try persist()
            return
        }
        let uid = candidate.uid
        guard !hasActiveJob(uid: uid), !identityRecoveryBlockedUIDs.contains(uid),
              !state.transferTasks.contains(where: { $0.uid == uid && $0.state == .pending }),
              !state.pendingVideoBatches.contains(where: { $0.uid == uid }),
              !state.pendingCaptureRequests.contains(where: { $0.uid == uid && $0.stagedCapture != nil }),
              driver.verifiedCapturePriorities(after: [uid: answeredCursor(uid)])[uid] == nil
        else { return }

        let material = "\(candidate.taskID)|\(candidate.signalKey ?? "")|\(candidate.signalSignature ?? "")|\(candidate.signalRevision ?? 0)"
        let digest = SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }.joined()
        state.transferTasks.append(.init(id: UUID(), sourceJobID: nil, uid: uid,
            revision: try AutoReplyRevision(digest: digest, ordinal: 1), reason: .none,
            state: .pending, createdAt: now(), discoveryTimeout: candidate))
        appendEvent(uid: uid, kind: "discovery-timeout-transfer-queued", detail: "task=\(candidate.taskID); routing=rotation")
        try persist()
    }

    private func releaseConfirmedTimeoutTriggers() throws {
        var changed = false
        for index in state.transferTasks.indices where state.transferTasks[index].state == .completed
            && state.transferTasks[index].submission != nil
            && state.transferTasks[index].discoveryTimeoutReleased != true {
            guard let candidate = state.transferTasks[index].discoveryTimeout else { continue }
            do {
                try driver.finishDiscoveryTimeout(candidate)
                state.transferTasks[index].discoveryTimeoutReleased = true
                changed = true
            } catch {
                appendEvent(uid: candidate.uid, kind: "discovery-timeout-release-deferred",
                    detail: "task=\(candidate.taskID); \(error.localizedDescription)")
            }
        }
        if changed { try persist() }
    }

    private func verifiedSubmissionPrefix(uid: String) -> Set<String> {
        let cursor = answeredCursor(uid)
        guard cursor.count > 0 else { return [] }
        if let verified = verifiedSubmissionPrefixes[uid], verified.cursor == cursor {
            return verified.messageIDs
        }
        // A tail scan cannot recover messages it will always skip. Validate the
        // exact prefix so reordering or a stale count alone cannot hide new work.
        let chatStore = PerUserChatStore(rootDirectory: store.rootDirectory)
        guard let history = try? chatStore.loadAXFirst(uid: uid),
              let timeline = try? AutoReplyTimeline.make(messages: history),
              timeline.validatesPrefix(cursor) else { return [] }
        let ids = Set(timeline.events.prefix(cursor.count).map(\.messageID))
        verifiedSubmissionPrefixes[uid] = (cursor, ids)
        return ids
    }

    private func nextDeliveryReconciliationIndex() -> Int? {
        guard driver.supportsTextDeliveryTracking, let visible = driver.visibleConversationsSnapshot() else { return nil }
        return state.jobs.indices.first {
            let job = state.jobs[$0]
            return job.state == .completed && job.deliveryOutcome == .uncertain && job.outgoingImages.isEmpty
                && (job.nextAttemptAt.map { $0 <= now() } ?? false)
                && customerIsVisible(job.uid, in: visible) == true
        }
    }

    private func reconcileDelivery(at index: Int) async throws {
        let job = state.jobs[index]
        guard let reply = job.reply, let batch = job.capture.batch else { return }
        lastDeliveryReconciliationAt = now()
        state.jobs[index].nextAttemptAt = now().addingTimeInterval(60)
        try persist(sendCritical: true)
        do {
            let result = try await performUI(stage: "delivery-reconcile", uid: job.uid) { driver, lease in
                try await driver.reconcileTextDelivery(uid: job.uid, text: reply, deliveryID: job.id,
                    expectedCustomerMessageIDs: Set(batch.events.map(\.messageID)), lease: lease)
            }
            if case .sent(let id) = result {
                let occurredAt = now()
                state.jobs[index].deliveryOutcome = .sent
                state.jobs[index].confirmedServiceMessageID = id
                state.jobs[index].nextAttemptAt = nil
                if state.jobs[index].lastError?.hasPrefix("转接结果待核对 · ") != true {
                    state.jobs[index].lastError = nil
                }
                try CustomerMessageReceipts(root: store.rootDirectory).replied(job.capture, at: occurredAt)
                state.confirmedAutoReplyMessageIDsByUID[job.uid, default: []].insert(id)
                if let boundary = batch.incomingHandoffKey {
                    try await CustomerTransferPolicyStore.shared.acknowledgeIncomingReply(root: store.rootDirectory,
                        uid: job.uid, boundaryKey: boundary)
                }
                markProvisionalReceiptsAnswered(in: batch, uid: job.uid)
                try transactionalStore.archiveTerminal(state.jobs[index])
                appendEvent(uid: job.uid, kind: "reply-delivery-reconciled", detail: "job=\(job.id) message=\(id)")
                if let receipt = job.hostedGeneration, let hostedDeliveryRecorder {
                    do {
                        try hostedDeliveryRecorder.enqueueVerifiedSend(
                            receipt: receipt, actualSentText: reply,
                            serviceMessageID: id, occurredAt: occurredAt
                        )
                        appendEvent(uid: job.uid, kind: "hosted-delivery-ack-enqueued",
                            detail: "job=\(receipt.jobId)")
                        Task { await hostedDeliveryRecorder.flushPending() }
                    } catch {
                        appendEvent(uid: job.uid, kind: "hosted-delivery-ack-pending",
                            detail: "job=\(receipt.jobId)")
                    }
                }
            }
        } catch {
            appendEvent(uid: job.uid, kind: "reply-delivery-reconciliation-deferred", detail: error.localizedDescription)
        }
        syncJobs()
        try persist(sendCritical: true)
    }

    private func deliverPriorityReply(at index: Int) async throws {
        nextWorkLane = 1
        consecutiveSendTurns += 1
        workTurnsSinceDiscovery += 1
        appendEvent(uid: state.jobs[index].uid, kind: "ready-reply-priority-selected", detail: "job=\(state.jobs[index].id)")
        try await deliverJob(at: index)
        if state.jobs.indices.contains(index), state.jobs[index].state == .completed,
           state.jobs[index].deliveryOutcome != nil {
            state.consecutiveDeliveryCount += 1
            try persist()
        }
    }

    private func nextReadyJobIndex() -> Int? {
        guard deliveryEnabled, !realDeliveryPausedForPersistence else { return nil }
        return state.jobs.indices
            .filter { state.jobs[$0].state == .ready }
            .filter { state.jobs[$0].absenceParkedAt == nil && state.jobs[$0].deliveryParkedAt == nil }
            .filter { !identityRecoveryBlockedUIDs.contains(state.jobs[$0].uid) }
            .filter { !PDDConversationIdentityStore.isSharedVisitorUID(state.jobs[$0].uid) }
            .filter { state.jobs[$0].customerMissingSince.map { now().timeIntervalSince($0) < 600 } ?? true }
            .filter { state.jobs[$0].nextAttemptAt.map { $0 <= now() } ?? true }
            .filter { state.jobs[$0].deliveryNotBefore.map { $0 <= now() } ?? true }
            .filter { isHeadOfLine($0) }
            .min { lhs, rhs in
                let left = state.jobs[lhs]
                let right = state.jobs[rhs]
                let leftFresh = left.stageAttempt == 0
                let rightFresh = right.stageAttempt == 0
                if leftFresh != rightFresh { return leftFresh }
                if !leftFresh {
                    let leftDue = left.nextAttemptAt ?? .distantPast
                    let rightDue = right.nextAttemptAt ?? .distantPast
                    if leftDue != rightDue { return leftDue < rightDue }
                }
                return left.sequence < right.sequence
            }
    }

    private func customerIsVisible(_ uid: String, in visible: [PDDConversationLocator]) -> Bool? {
        let known = driver.conversationLocatorsSnapshot()?[uid] ?? state.conversationLocatorsByUID[uid]
        guard uid.hasPrefix("PDD-") || known != nil else { return nil }
        if visible.contains(where: { locator in
            PDDConversationKey.make(locator: locator) == uid
                || PDDConversationKey.make(locator: .init(nickname: locator.nickname)) == uid
                || (known?.normalizedIdentifier != nil && known?.normalizedIdentifier == locator.normalizedIdentifier)
                || (known != nil && known?.normalizedNickname == locator.normalizedNickname)
        }) { return true }
        guard let known, !visible.contains(where: { known.couldBeSameDisplayedCustomer(as: $0) }) else {
            return nil
        }
        return false
    }

    private func updateCustomerVisibility(_ visible: [PDDConversationLocator]?) async throws {
        let activeStates: Set<AutoReplyJobState> = [.queued, .generating, .ready]
        let uids = Set(state.jobs.filter { activeStates.contains($0.state) }.map(\.uid))
            .union(state.pendingCaptureRequests.map(\.uid))
        var changed = false
        for uid in uids.sorted() {
            let jobIndexes = state.jobs.indices.filter {
                state.jobs[$0].uid == uid && activeStates.contains(state.jobs[$0].state)
            }
            let requestIndexes = state.pendingCaptureRequests.indices.filter { state.pendingCaptureRequests[$0].uid == uid }
            let previous = jobIndexes.compactMap { state.jobs[$0].customerMissingSince }
                + requestIndexes.compactMap { state.pendingCaptureRequests[$0].customerMissingSince }
            let present = visible.flatMap { customerIsVisible(uid, in: $0) }
            let kind = jobIndexes.isEmpty ? "capture" : "reply"
            let missingSince = present == false ? (previous.min() ?? now()) : nil
            if let missingSince {
                if previous.isEmpty {
                    appendEvent(uid: uid, kind: "\(kind)-customer-absent",
                        detail: "Customer absent from conversation list; park after 600s")
                }
                if now().timeIntervalSince(missingSince) >= 600 {
                    if jobIndexes.contains(where: { state.jobs[$0].absenceParkedAt == nil })
                        || requestIndexes.contains(where: { state.pendingCaptureRequests[$0].absenceParkedAt == nil }) {
                        parkAbsentCustomerWork(uid: uid, at: now())
                        changed = true
                    }
                }
            } else if !previous.isEmpty {
                let suffix = present == true ? "visible" : "presence-uncertain"
                appendEvent(uid: uid, kind: "\(kind)-customer-\(suffix)", detail: "Continuous absence timer reset")
            }

            for index in jobIndexes where state.jobs[index].customerMissingSince != missingSince {
                state.jobs[index].customerMissingSince = missingSince
                changed = true
            }
            for index in requestIndexes where state.pendingCaptureRequests[index].customerMissingSince != missingSince {
                state.pendingCaptureRequests[index].customerMissingSince = missingSince
                changed = true
            }
        }
        if changed { syncJobs(); try persist() }
    }

    private func parkAbsentCustomerWork(uid: String, at date: Date) {
        for index in state.jobs.indices where state.jobs[index].uid == uid
            && [.queued, .generating, .ready].contains(state.jobs[index].state)
            && state.jobs[index].absenceParkedAt == nil {
            let id = state.jobs[index].id
            generationAttempts[id] = nil
            liveGenerationJobIDs.remove(id)
            generationTasks.removeValue(forKey: id)?.cancel()
            if state.jobs[index].state == .generating { state.jobs[index].state = .queued }
            state.jobs[index].absenceParkedAt = date
            appendEvent(uid: uid, kind: "reply-parked-customer-absent",
                detail: "job=\(id); captured work retained until verified reappearance")
        }
        for index in state.pendingCaptureRequests.indices where state.pendingCaptureRequests[index].uid == uid
            && state.pendingCaptureRequests[index].absenceParkedAt == nil {
            state.pendingCaptureRequests[index].absenceParkedAt = date
            appendEvent(uid: uid, kind: "capture-parked-customer-absent",
                detail: "request=\(state.pendingCaptureRequests[index].id); captured work retained")
        }
        for index in state.transferTasks.indices where state.transferTasks[index].uid == uid
            && state.transferTasks[index].state == .pending && state.transferTasks[index].submission == nil {
            state.transferTasks[index].absenceParkedAt = date
        }
    }

    private func nextPendingTransferTaskIndex(discoveryOnly: Bool = false) -> Int? {
        guard deliveryEnabled, !realDeliveryPausedForPersistence else { return nil }
        return state.transferTasks.indices
            .filter { state.transferTasks[$0].state == .pending && state.transferTasks[$0].absenceParkedAt == nil }
            .filter { state.transferTasks[$0].hostedHandoffStartedAt == nil }
            .filter { state.transferTasks[$0].verificationRequiredAt == nil }
            .filter { state.transferTasks[$0].nextAttemptAt.map { $0 <= now() } ?? true }
            .filter { !PDDConversationIdentityStore.isSharedVisitorUID(state.transferTasks[$0].uid) }
            .filter { taskIndex in
                let task = state.transferTasks[taskIndex]
                if task.discoveryTimeout != nil {
                    if task.submission != nil { return true }
                    return !state.transferTasks.contains {
                        $0.id != task.id && $0.uid == task.uid && $0.state == .pending && $0.submission != nil
                    }
                }
                if let escalation = task.officialEscalation {
                    // A second notice in a conversation must wait until the
                    // first final click has a known outcome.
                    return task.submission != nil || !state.transferTasks.contains {
                        $0.id != task.id && $0.officialEscalation?.couldReferToSameConversation(as: escalation) == true
                            && $0.state == .pending && $0.submission != nil
                    }
                }
                if discoveryOnly { return false }
                let source = state.jobs.first { $0.id == task.sourceJobID }
                // A completed send attempt can still have an uncertain delivery receipt.
                return source?.state == (task.hostedFailureCode == nil ? .completed : .quarantined)
            }
            .min {
                state.transferTasks[$0].createdAt < state.transferTasks[$1].createdAt
            }
    }

    private func executeTransferTask(at index: Int) async throws {
        guard state.transferTasks.indices.contains(index) else { return }
        let task = state.transferTasks[index]
        let hostedFailure = task.hostedFailureCode != nil
        let source = state.jobs.first { $0.id == task.sourceJobID }
        let targets = source?.capture.batch?.customerMessageIDs ?? []
        let apiHandoff = !hostedFailure && source?.replyAction == .replyThenTransfer
        if hostedFailure {
            // Persist intent before entering the transfer UI. If the process
            // stops after a click, the restart leaves the result for review.
            state.transferTasks[index].hostedHandoffStartedAt = now()
            try persist(sendCritical: true)
        }
        let result: AutoReplyTransferResult
        if apiHandoff || task.officialEscalation != nil || task.discoveryTimeout != nil {
            guard let outcome = try await executeReplyThenTransfer(at: index, targets: targets) else { return }
            result = outcome
        } else {
            appendEvent(uid: task.uid, kind: "transfer-started", detail: "routing=rotation task=\(task.id)")
            do {
                result = try await performUI(stage: "transfer", uid: task.uid) { driver, lease in
                    if hostedFailure {
                        return try await driver.transferHostedFailure(uid: task.uid,
                            expectedCustomerMessageIDs: targets, lease: lease)
                    }
                    return try await driver.transferToAnyHuman(uid: task.uid, lease: lease)
                }
            } catch let error as PDDTransferPrecommitError {
                if hostedFailure, task.nextAttemptAt != nil {
                    state.transferTasks[index].state = .failed
                    markHostedHandoffForReview(task)
                    appendEvent(uid: task.uid, kind: "transfer-failed", detail: "转接目标无法核对；需人工跟进：\(error.localizedDescription)")
                    try persist()
                    return
                }
                state.transferTasks[index].hostedHandoffStartedAt = nil
                state.transferTasks[index].nextAttemptAt = now().addingTimeInterval(15)
                appendEvent(uid: task.uid, kind: "transfer-precommit-retry-deferred",
                    detail: "No transfer control invoked; retry_in=15s; other customers continue; \(error.localizedDescription)")
                try persist()
                return
            } catch {
                state.transferTasks[index].state = .failed
                markHostedHandoffForReview(task)
                appendEvent(uid: task.uid, kind: "transfer-failed",
                    detail: "转人工任务失败，已隔离且继续处理其他客户：\(error.localizedDescription)")
                try persist()
                return
            }
        }
        state.transferTasks[index].nextAttemptAt = nil
        switch result {
        case .transferred(let agentLabel):
            if let candidate = task.discoveryTimeout {
                state.transferTasks[index].state = .completed
                appendEvent(uid: task.uid, kind: "discovery-timeout-transfer-completed",
                    detail: "task=\(candidate.taskID); recipient=\(agentLabel)")
                try persist(sendCritical: true)
                try releaseConfirmedTimeoutTriggers()
                return
            }
            // Close all work already observed for this customer. Returning to this
            // profile cannot revive an old pending generation or handoff request.
            let closedIDs = Set(state.jobs.filter { $0.uid == task.uid }
                .flatMap { $0.capture.fullHistory.filter { $0.sender == .customer }.map(\.id) })
            if hostedFailure {
                do {
                    try await CustomerTransferPolicyStore.shared.completeHandoff(
                        root: store.rootDirectory, uid: task.uid, messageIDs: closedIDs)
                } catch {
                    state.transferTasks[index].state = .failed
                    markHostedHandoffForReview(task)
                    appendEvent(uid: task.uid, kind: "transfer-verification-required",
                        detail: "转接已确认，但无法保存接管状态；请人工核对：\(error.localizedDescription)")
                    syncJobs()
                    try persist()
                    return
                }
            }
            state.transferTasks[index].state = .completed
            for jobIndex in state.jobs.indices where state.jobs[jobIndex].uid == task.uid {
                let jobID = state.jobs[jobIndex].id
                generationAttempts[jobID] = nil
                liveGenerationJobIDs.remove(jobID)
                generationTasks.removeValue(forKey: jobID)?.cancel()
                if [.discovered, .capturing, .queued, .generating, .ready].contains(state.jobs[jobIndex].state) {
                    state.jobs[jobIndex].state = .quarantined
                    state.jobs[jobIndex].lastError = "Closed after successful human handoff"
                }
                if hostedFailure, state.jobs[jobIndex].state == .quarantined,
                   let ids = state.jobs[jobIndex].capture.batch?.customerMessageIDs, !ids.isEmpty,
                   ids.isSubset(of: targets), !state.jobs[jobIndex].sendWasInvoked {
                    state.jobs[jobIndex].state = .completed
                    state.jobs[jobIndex].deliveryOutcome = .notSent
                    let failure = state.jobs[jobIndex].lastError ?? ""
                    state.jobs[jobIndex].lastError = "托管生成失败，已转人工 · \(failure.replacingOccurrences(of: "等待人工转接 · ", with: "", options: .anchored))"
                }
                state.jobs[jobIndex].pendingSupplement = nil
                state.jobs[jobIndex].supplementCapturePending = false
            }
            state.pendingCaptureRequests.removeAll { $0.uid == task.uid }
            state.pendingVideoBatches.removeAll { $0.uid == task.uid }
            state.deferredVideoTransferEvents.removeAll { $0.uid == task.uid }
            syncJobs()
            try persist()
            if !hostedFailure {
                try await CustomerTransferPolicyStore.shared.completeHandoff(
                    root: store.rootDirectory, uid: task.uid, messageIDs: closedIDs)
            }
            try CodexSessionRegistry(rootDirectory: store.rootDirectory).invalidate(uid: task.uid)
            let submittedReason = state.transferTasks[index].submission?.reasonText
            appendEvent(
                uid: task.uid, kind: "transfer-completed",
                detail: submittedReason.map { "已转移给：\(agentLabel) · reason=\($0)" }
                    ?? "已无原因直接转移给：\(agentLabel)"
            )
        case .failed(let reason):
            state.transferTasks[index].state = .failed
            markHostedHandoffForReview(task)
            appendEvent(
                uid: task.uid, kind: "transfer-failed",
                detail: "转人工任务失败，已隔离且继续处理其他客户：\(reason)"
            )
        }
        syncJobs()
        try persist()
    }

    private func executeReplyThenTransfer(at index: Int, targets: Set<String>) async throws -> AutoReplyTransferResult? {
        let task = state.transferTasks[index]
        let result: PDDReplyThenTransferResult
        do {
            if let submission = task.submission {
                result = try await performUI(stage: "transfer", uid: task.uid) { driver, lease in
                    if let candidate = task.discoveryTimeout {
                        return try await driver.verifyDiscoveryTimeout(candidate, attempt: submission, lease: lease)
                    }
                    if let escalation = task.officialEscalation {
                        return try await driver.verifyOfficialEscalation(escalation, attempt: submission, lease: lease)
                    }
                    return try await driver.verifyReplyThenHandoff(uid: task.uid, expectedCustomerMessageIDs: targets,
                        attempt: submission, lease: lease)
                }
            } else {
                appendEvent(uid: task.uid, kind: task.discoveryTimeout == nil ? "transfer-started" : "discovery-timeout-transfer-started",
                    detail: "routing=rotation task=\(task.id)")
                result = try await performUI(stage: "transfer", uid: task.uid) { driver, lease in
                    let checkpoint: (PDDReplyThenTransferAttempt) throws -> Void = { submission in
                        try lease.validate()
                        guard self.state.transferTasks.indices.contains(index),
                              self.state.transferTasks[index].id == task.id,
                              self.state.transferTasks[index].submission == nil else { throw CancellationError() }
                        self.state.transferTasks[index].submission = submission
                        self.state.transferTasks[index].verificationChecks = nil
                        self.state.transferTasks[index].nextAttemptAt = submission.submittedAt.addingTimeInterval(2)
                        try self.persist(sendCritical: true)
                    }
                    let excluded = Set([task.rejectedRecipient].compactMap { $0 })
                    if let candidate = task.discoveryTimeout {
                        return try await driver.transferDiscoveryTimeout(candidate, excludedRecipients: excluded,
                            lease: lease, beforeSubmitting: checkpoint)
                    }
                    if let escalation = task.officialEscalation {
                        return try await driver.transferOfficialEscalation(escalation, excludedRecipients: excluded,
                            lease: lease, beforeSubmitting: checkpoint)
                    }
                    return try await driver.transferReplyThenHandoff(uid: task.uid, expectedCustomerMessageIDs: targets,
                        excludedRecipients: excluded, transferReason: task.reason, lease: lease, beforeSubmitting: checkpoint)
                }
            }
        } catch is PDDDiscoveryTimeoutAlreadyResolved where task.discoveryTimeout != nil && task.submission == nil {
            state.transferTasks[index].state = .completed
            state.transferTasks[index].nextAttemptAt = nil
            appendEvent(uid: task.uid, kind: "discovery-timeout-transfer-no-work", detail: "task=\(task.id); trigger retired")
            try persist()
            return nil
        } catch let error as PDDTransferPrecommitError where state.transferTasks[index].submission == nil && task.discoveryTimeout == nil {
            let failures = (task.precommitFailures ?? 0) + 1
            state.transferTasks[index].precommitFailures = failures
            guard task.officialEscalation != nil || failures < 3 else { return .failed(error.localizedDescription) }
            return try deferUnsubmittedTransfer(at: index, detail: error.localizedDescription)
        } catch {
            if state.transferTasks[index].submission != nil {
                try deferReplyThenTransferVerification(at: index, didCheck: task.submission != nil,
                    detail: error.localizedDescription)
                return nil
            }
            if error is CancellationError { return nil }
            if task.discoveryTimeout != nil {
                return try deferDiscoveryTimeoutTransfer(at: index, detail: error.localizedDescription)
            }
            if task.officialEscalation != nil {
                return try deferUnsubmittedTransfer(at: index, detail: error.localizedDescription)
            }
            return .failed(error.localizedDescription)
        }

        switch result {
        case .confirmed(let agentLabel):
            return .transferred(agentLabel: agentLabel)
        case .explicitRejection(let detail):
            guard task.rejectedRecipient == nil, let rejected = state.transferTasks[index].submission else {
                return .failed(detail)
            }
            state.transferTasks[index].rejectedRecipient = rejected.recipient
            state.transferTasks[index].submission = nil
            state.transferTasks[index].verificationChecks = nil
            state.transferTasks[index].nextAttemptAt = now()
            appendEvent(uid: task.uid, kind: "transfer-recipient-rejected",
                detail: "recipient=\(rejected.recipient); try next eligible agent; \(detail)")
            try persist(sendCritical: true)
            return nil
        case .ambiguous(let detail), .failed(let detail):
            guard state.transferTasks[index].submission != nil else {
                if task.discoveryTimeout != nil { return try deferDiscoveryTimeoutTransfer(at: index, detail: detail) }
                if task.officialEscalation != nil { return try deferUnsubmittedTransfer(at: index, detail: detail) }
                return .failed(detail)
            }
            try deferReplyThenTransferVerification(at: index, didCheck: task.submission != nil, detail: detail)
            return nil
        }
    }

    private func deferDiscoveryTimeoutTransfer(at index: Int, detail: String) throws -> AutoReplyTransferResult? {
        let failures = (state.transferTasks[index].precommitFailures ?? 0) + 1
        state.transferTasks[index].precommitFailures = failures
        if failures < 3 { return try deferUnsubmittedTransfer(at: index, detail: detail) }
        state.transferTasks[index].verificationRequiredAt = now()
        state.transferTasks[index].nextAttemptAt = nil
        appendEvent(uid: state.transferTasks[index].uid, kind: "discovery-timeout-needs-review",
            detail: "task=\(state.transferTasks[index].id); precommit attempts=\(failures); \(detail)")
        try persist()
        return nil
    }

    private func deferUnsubmittedTransfer(at index: Int, detail: String) throws -> AutoReplyTransferResult? {
        state.transferTasks[index].nextAttemptAt = now().addingTimeInterval(15)
        appendEvent(uid: state.transferTasks[index].uid, kind: "transfer-precommit-retry-deferred",
            detail: "No transfer submitted; retry_in=15s; \(detail)")
        try persist()
        return nil
    }

    private func deferReplyThenTransferVerification(at index: Int, didCheck: Bool, detail: String) throws {
        let task = state.transferTasks[index]
        guard let submission = task.submission else { return }
        let checks = (task.verificationChecks ?? 0) + (didCheck ? 1 : 0)
        let offsets: [TimeInterval] = [2, 5, 10]
        state.transferTasks[index].verificationChecks = checks
        if offsets.indices.contains(checks) {
            state.transferTasks[index].nextAttemptAt = submission.submittedAt.addingTimeInterval(offsets[checks])
            appendEvent(uid: task.uid, kind: "transfer-verification-pending",
                detail: "task=\(task.id) recipient=\(submission.recipient) checks=\(checks); \(detail)")
        } else {
            state.transferTasks[index].nextAttemptAt = nil
            state.transferTasks[index].verificationRequiredAt = now()
            if let jobIndex = state.jobs.firstIndex(where: { $0.id == task.sourceJobID }) {
                state.jobs[jobIndex].lastError = "转接结果待核对 · \(submission.recipient) · \(detail)"
                syncJobs()
            }
            appendEvent(uid: task.uid, kind: "transfer-verification-required",
                detail: "转接结果待核对 / Transfer needs verification · recipient=\(submission.recipient); \(detail)")
        }
        try persist(sendCritical: true)
    }

    private func deliverJob(at index: Int) async throws {
        guard let reply = state.jobs[index].reply,
              !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let batch = state.jobs[index].capture.batch else {
            state.jobs[index].state = .failed
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].lastError = "任务缺少回复或客户批次；已隔离，其他会话继续"
            appendEvent(uid: state.jobs[index].uid, kind: "invalid-ready-job-isolated",
                detail: "job=\(state.jobs[index].id)")
            syncJobs()
            try persist()
            return
        }
        let uid = state.jobs[index].uid
        state.jobs[index].state = .sending
        state.jobs[index].durableAttemptOperationID = UUID()
        state.jobs[index].sendWasInvoked = false
        syncJobs()
        try persist(sendCritical: true)
        guard state.jobs.indices.contains(index), state.jobs[index].state == .sending else {
            return
        }
        do {
            if driver.supportsTextDeliveryTracking, state.jobs[index].outgoingImages.isEmpty {
                let attempts = PDDTextDeliveryAttemptStore(root: store.rootDirectory)
                let existing = try attempts.load(state.jobs[index].id)
                if existing?.mayHaveSent != true, existing?.stage != .wordingRejected {
                    try attempts.save(.init(uid: uid, replySHA256: PDDTextDeliveryAttempt.hash(reply),
                        stage: .prepared, updatedAt: now()), id: state.jobs[index].id)
                }
            }
        } catch {
            state.jobs[index].state = .ready
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].sendWasInvoked = false
            state.jobs[index].durableAttemptOperationID = nil
            state.jobs[index].nextAttemptAt = now().addingTimeInterval(15)
            state.jobs[index].lastError = "发送凭据尚未保存；未执行发送，将重试"
            syncJobs()
            try persist(sendCritical: true)
            return
        }
        state.jobs[index].sendWasInvoked = true
        // Persist the follow-up scan before the send, so a crash cannot erase it.
        enqueueCapture(uid, kind: .tail, baseCursor: batch.endCursor)
        do {
            try persist(sendCritical: true)
        } catch {
            state.jobs[index].state = .ready
            state.jobs[index].durableAttemptOperationID = nil
            state.jobs[index].sendWasInvoked = false
            syncJobs()
            throw error
        }
        guard state.jobs.indices.contains(index),
              state.jobs[index].state == .sending,
              state.jobs[index].sendWasInvoked else {
            return
        }
        currentUIOwner = "send:\(state.jobs[index].uid)"
        defer { currentUIOwner = nil }
        let result: AutoReplyDeliveryResult
        let outgoingImages = state.jobs[index].outgoingImages
        let deliveryID = state.jobs[index].id
        do {
            result = try await performUI(stage: outgoingImages.isEmpty ? "send" : "send-images", uid: uid) { driver, lease in
                try await driver.send(
                    uid: uid,
                    text: reply,
                    outgoingImages: outgoingImages,
                    deliveryID: deliveryID,
                    expectedCustomerCursor: batch.endCursor,
                    expectedCustomerMessageIDs: Set(batch.events.map(\.messageID)),
                    lease: lease
                )
            }
        } catch {
            if outgoingImages.isEmpty, driver.supportsTextDeliveryTracking,
               let attempt = try? PDDTextDeliveryAttemptStore(root: store.rootDirectory).load(deliveryID),
               attempt.uid == uid, attempt.replySHA256 == PDDTextDeliveryAttempt.hash(reply), !attempt.mayHaveSent {
                if isRunning, state.jobs[index].replyAction == .replyThenTransfer {
                    removeUnnecessaryPreSendTail(uid: uid, cursor: batch.endCursor, deliveryID: deliveryID)
                    try completeUnsentReplyBeforeTransfer(at: index, reason: error.localizedDescription)
                } else {
                    state.jobs[index].state = .ready
                    state.jobs[index].deliveryOutcome = .notSent
                    state.jobs[index].sendWasInvoked = false
                    state.jobs[index].durableAttemptOperationID = nil
                    state.jobs[index].nextAttemptAt = now().addingTimeInterval(5)
                    state.jobs[index].lastError = "发送前中断；未发送回复已保留"
                    appendEvent(uid: uid, kind: "reply-pre-send-interruption-retained", detail: "job=\(deliveryID)")
                }
            } else {
                try finalizeUncertainSend(at: index, batch: batch, reason: "发送执行失败：\(error.localizedDescription)")
            }
            syncJobs()
            try persist(sendCritical: true)
            return
        }

        switch result {
        case .sent(let serviceMessageID):
            state.jobs[index].state = .completed
            state.jobs[index].deliveryOutcome = .sent
            state.jobs[index].confirmedServiceMessageID = serviceMessageID
            try CustomerMessageReceipts(root: store.rootDirectory).replied(state.jobs[index].capture, at: now())
            state.confirmedAutoReplyMessageIDsByUID[state.jobs[index].uid, default: []].insert(serviceMessageID)
            if let key = batch.incomingHandoffKey {
                try await CustomerTransferPolicyStore.shared.acknowledgeIncomingReply(
                    root: store.rootDirectory, uid: uid, boundaryKey: key
                )
            }
            appendEvent(uid: uid, kind: "reply-delivery-confirmed", detail: "service_message=\(serviceMessageID)")
            markProvisionalReceiptsAnswered(in: batch, uid: state.jobs[index].uid)
            enqueueTransferTaskIfNeeded(at: index)
            _ = state.advanceSourceAndPromoteSupplement(at: index)
            try transactionalStore.archiveTerminal(state.jobs[index])
            syncJobs()
            try persist(sendCritical: true)
            if let receipt = state.jobs[index].hostedGeneration,
               let hostedDeliveryRecorder {
                do {
                    try hostedDeliveryRecorder.enqueueVerifiedSend(
                        receipt: receipt, actualSentText: reply,
                        serviceMessageID: serviceMessageID, occurredAt: now()
                    )
                    appendEvent(uid: uid, kind: "hosted-delivery-ack-enqueued", detail: "job=\(receipt.jobId)")
                    Task { await hostedDeliveryRecorder.flushPending() }
                } catch {
                    appendEvent(uid: uid, kind: "hosted-delivery-ack-pending", detail: "job=\(receipt.jobId)")
                }
            }
        case .failedBeforeSend(let reason):
            if outgoingImages.isEmpty { removeUnnecessaryPreSendTail(uid: uid, cursor: batch.endCursor, deliveryID: deliveryID) }
            if state.jobs[index].replyAction == .replyThenTransfer {
                try completeUnsentReplyBeforeTransfer(at: index, reason: reason)
            } else if reason == "客户消息游标已变化" {
                state.jobs[index].deliveryOutcome = .notSent
                state.jobs[index].lastError = reason
                state.jobs[index].state = .failed
                enqueueCapture(state.jobs[index].uid, kind: .ordinary)
            } else {
                state.jobs[index].durableAttemptOperationID = nil
                state.jobs[index].sendWasInvoked = false
                handleTaskUIFailure(
                    at: index,
                    reason: "\(reason)；发送动作尚未执行，将继续重试"
                )
            }
        case .discardedBeforeSend(let reason):
            if batch.incomingHandoffKey == nil {
                state.jobs[index].durableAttemptOperationID = nil
                state.jobs[index].sendWasInvoked = false
                handleTaskUIFailure(at: index, reason: "\(reason)；未发送回复已保留，将重试")
                break
            }
            state.jobs[index].state = .failed
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].lastError = "\(reason)；已丢弃当前批次并继续"
            state.jobs[index].nextAttemptAt = nil
            state.jobs[index].durableAttemptOperationID = nil
            state.jobs[index].sendWasInvoked = false
            // A superseded handoff is safe to cancel, but no-send is never a
            // delivery receipt for customer messages.
            _ = state.advanceSourceAndPromoteSupplement(at: index, advanceCursor: false)
            try transactionalStore.archiveTerminal(state.jobs[index])
        case .wordingRejected:
            if outgoingImages.isEmpty { removeUnnecessaryPreSendTail(uid: uid, cursor: batch.endCursor, deliveryID: deliveryID) }
            state.jobs[index].state = state.jobs[index].replyAction == .replyThenTransfer ? .completed : .failed
            state.jobs[index].deliveryOutcome = .notSent
            state.jobs[index].lastError = CustomerFacingReplyPolicy.wordingBlockedMessage
            state.jobs[index].nextAttemptAt = nil
            state.jobs[index].durableAttemptOperationID = nil
            state.jobs[index].sendWasInvoked = false
            _ = state.advanceSourceAndPromoteSupplement(at: index, advanceCursor: false)
            try transactionalStore.archiveTerminal(state.jobs[index])
            appendEvent(uid: uid, kind: "reply-wording-blocked", detail: "job=\(deliveryID); rejected draft requires review")
        case .uncertain(let reason):
            try finalizeUncertainSend(at: index, batch: batch, reason: reason)
        }
        syncJobs()
        try persist(sendCritical: true)
    }

    private func completeUnsentReplyBeforeTransfer(at index: Int, reason: String) throws {
        state.jobs[index].state = .completed
        state.jobs[index].deliveryOutcome = .notSent
        state.jobs[index].lastError = "回复尝试一次后未发送：\(reason)；转人工任务不受影响"
        state.jobs[index].nextAttemptAt = nil
        state.jobs[index].durableAttemptOperationID = nil
        state.jobs[index].sendWasInvoked = false
        _ = state.advanceSourceAndPromoteSupplement(at: index)
        try transactionalStore.archiveTerminal(state.jobs[index])
    }

    private func removeUnnecessaryPreSendTail(uid: String, cursor: AutoReplyCursor, deliveryID: UUID) {
        do {
            if let attempt = try PDDTextDeliveryAttemptStore(root: store.rootDirectory).load(deliveryID) {
                guard attempt.uid == uid, !attempt.mayHaveSent else { return }
            }
            let receipts = try CustomerMessageReceipts(root: store.rootDirectory).receipts(uid: uid)
            guard !receipts.values.contains(where: { $0.requiresSubmission && $0.submittedAt == nil && $0.replySentAt == nil && $0.closedAt == nil }) else { return }
            let count = state.pendingCaptureRequests.count
            state.pendingCaptureRequests.removeAll { $0.uid == uid && $0.kind == .tail && $0.baseCursor == cursor }
            if count != state.pendingCaptureRequests.count {
                appendEvent(uid: uid, kind: "pre-send-tail-scan-released", detail: "No send executed and no uncaptured submission gap; delivery retry retained")
            }
        } catch { appendEvent(uid: uid, kind: "pre-send-tail-check-deferred", detail: error.localizedDescription) }
    }

    private func coalesceQueuedVideoReplies() {
        let videoIDs = state.jobs.filter { $0.state == .queued && $0.absenceParkedAt == nil && !$0.capture.videoAttachments.isEmpty }.map(\.id)
        for videoID in videoIDs {
            guard let video = state.jobs.first(where: { $0.id == videoID && $0.state == .queued }),
                  (try? PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory).load(video.id)) == nil else { continue }
            let ids = Set(video.capture.videoAttachments.map(\.messageID))
            let candidates = state.jobs.filter { job in
                guard job.uid == video.uid, job.state == .queued, job.capture.batch?.incomingHandoffKey == nil,
                      job.retries == 0, job.pendingSupplement == nil, !job.supplementCapturePending,
                      job.customerMissingSince == nil, job.absenceParkedAt == nil,
                      (try? PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory).load(job.id)) == nil else { return false }
                if job.id == video.id { return true }
                guard job.capture.batch?.events.allSatisfy({ $0.kind == .text }) == true else { return false }
                let historyIDs = job.capture.fullHistory.map(\.id)
                guard let videoPosition = historyIDs.lastIndex(where: { ids.contains($0) }) else { return false }
                return job.capture.batch?.events.allSatisfy { event in
                    historyIDs.firstIndex(of: event.messageID).map { $0 > videoPosition } ?? false
                } == true
            }.sorted { $0.sequence < $1.sequence }
            guard candidates.count > 1, let first = candidates.first,
                  let joined = PDDVideoReplyBatch.joining(candidates.map(\.capture)),
                  let index = state.jobs.firstIndex(where: { $0.id == first.id }) else { continue }
            state.jobs[index] = AutoReplyJob(id: first.id, uid: first.uid, sequence: first.sequence, state: .queued,
                capture: joined, reply: nil, deliveryOutcome: nil, confirmedServiceMessageID: nil, retries: 0,
                nextAttemptAt: nil, lastError: nil, imageAttachments: joined.imageAttachments, videoAttachments: joined.videoAttachments)
            let removed = Set(candidates.dropFirst().map(\.id))
            state.jobs.removeAll { removed.contains($0.id) }
            appendEvent(uid: first.uid, kind: "video-text-batch-joined", detail: "queued_batches=\(candidates.count) message_ids=\((joined.batch?.customerMessageIDs ?? []).sorted().joined(separator: ","))")
        }
    }

    /// A verified supplement may have rediscovered a video that already has
    /// prepared evidence in the next queued job. Finish that capture before
    /// freezing the next hosted request, including the newer text.
    private func preparedVideoFollowup(
        for request: AutoReplyCaptureRequest, capture: AutoReplyCapture
    ) -> (index: Int, capture: AutoReplyCapture)? {
        guard request.kind == .supplement, request.replyTargetsVerified == true,
              request.isDue(at: now()), capture.uid == request.uid,
              let sourceIndex = supplementSourceIndex(for: request),
              state.jobs[sourceIndex].uid == request.uid,
              state.jobs[sourceIndex].pendingSupplement == nil,
              let incoming = capture.batch, incoming.incomingHandoffKey == nil,
              incoming.events.allSatisfy({ $0.kind == .video || $0.kind == .text }),
              let timeline = try? AutoReplyTimeline.make(messages: capture.fullHistory),
              timeline.cursor == capture.customerCursor else { return nil }
        let videoIDs = Set(incoming.events.filter { $0.kind == .video }.map(\.messageID))
        guard !videoIDs.isEmpty,
              incoming.customerMessageIDs.isDisjoint(with: manuallyDeletedMessageIDs(uid: request.uid))
        else { return nil }

        let source = state.jobs[sourceIndex]
        let covered = coveredMessageIDs(uid: request.uid)
        let receipts = CustomerMessageReceipts(root: store.rootDirectory)
        let outbox = PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory)
        var matches: [(Int, AutoReplyCapture)] = []
        for index in state.jobs.indices {
            let job = state.jobs[index]
            guard job.uid == request.uid, job.sequence > source.sequence, job.state == .queued,
                  job.reply == nil, !job.sendWasInvoked, job.retries == 0, job.stageAttempt == 0,
                  job.hostedGeneration == nil, job.durableAttemptOperationID == nil,
                  job.pendingSupplement == nil, !job.supplementCapturePending,
                  job.absenceParkedAt == nil, job.customerMissingSince == nil,
                  let batch = job.capture.batch, batch.incomingHandoffKey == nil,
                  batch.customerMessageIDs.isSubset(of: incoming.customerMessageIDs),
                  timeline.validatesPrefix(job.capture.customerCursor) else { continue }

            let prepared = Set(job.capture.videoAttachments.map(\.messageID))
            let newerIDs = incoming.customerMessageIDs.subtracting(batch.customerMessageIDs)
            let laterIDs = Set(timeline.events.dropFirst(job.capture.customerCursor.count).map(\.messageID))
            guard videoIDs.isSubset(of: batch.customerMessageIDs.intersection(prepared)),
                  Set(request.remainingMediaMessageIDs ?? []).isSubset(of: prepared),
                  !newerIDs.isEmpty, newerIDs.isSubset(of: laterIDs), newerIDs.isDisjoint(with: covered),
                  incoming.events.filter({ newerIDs.contains($0.messageID) }).allSatisfy({ $0.kind == .text }),
                  batch.events.allSatisfy({ incoming.events.contains($0) }) else { continue }
            do {
                guard try outbox.load(job.id) == nil else { continue }
                let recorded = try receipts.receipts(uid: request.uid)
                guard incoming.customerMessageIDs.allSatisfy({ id in
                    let receipt = recorded[id]
                    return receipt?.submittedAt == nil && receipt?.replySentAt == nil && receipt?.closedAt == nil
                }) else { continue }
            } catch {
                continue // Leave unverifiable work to the existing capture/recovery path.
            }
            guard var joined = PDDVideoReplyBatch.joining([job.capture, capture]) else { continue }
            joined.pendingVideoMessageIDs.removeAll { prepared.contains($0) }
            guard joined.pendingVideoMessageIDs.isEmpty else { continue }
            joined.knowledgeEvidence = capture.knowledgeEvidence ?? job.capture.knowledgeEvidence
            matches.append((index, joined))
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }

    @discardableResult
    private func launchQueuedGenerations() -> Bool {
        let promoted = promoteCapturedFollowups()
        // Disabled by request: a ready answer must keep its own delivery turn.
        // New questions generate independently; never replace an existing reply.
        // let replaced = coalesceKnownUnsentTextDrafts()
        if promoted {
            syncJobs()
            do { try persist(sendCritical: true) }
            catch { recordPersistenceFailure(error, sendCritical: true); return false }
            archiveSupersededDrafts()
        }
        coalesceQueuedVideoReplies()
        let awaitingVideoFollowup = Set(state.pendingCaptureRequests.compactMap { request -> Int? in
            guard let staged = request.stagedCapture else { return nil }
            return preparedVideoFollowup(for: request, capture: staged)?.index
        })
        let queued = state.jobs.indices.filter { index in
            state.jobs[index].state == .queued
                && !awaitingVideoFollowup.contains(index)
                && state.jobs[index].absenceParkedAt == nil
                && !identityRecoveryBlockedUIDs.contains(state.jobs[index].uid)
                && !PDDConversationIdentityStore.isSharedVisitorUID(state.jobs[index].uid)
                && !generationWaitsForVideo(state.jobs[index])
                && (state.jobs[index].customerMissingSince.map { now().timeIntervalSince($0) < 600 } ?? true)
                && (state.jobs[index].nextAttemptAt.map { $0 <= now() } ?? true)
                && isHeadOfGeneration(index)
        }
        guard !queued.isEmpty else { return false }
        let dynamic = concurrencyPolicy.limit(
            queueDepth: queued.count + liveGenerationJobIDs.count,
            availableMemoryBytes: availableMemoryBytes(),
            activeCleanup: liveGenerationJobIDs.count,
            now: now()
        )
        let capacity = configuredMaximumConcurrentGenerations.map { min($0, dynamic) }
            ?? dynamic
        let slots = max(0, capacity - liveGenerationJobIDs.count)
        guard slots > 0 else { return false }

        for index in queued.prefix(slots) {
            let id = state.jobs[index].id
            var capture = state.jobs[index].capture
            capture.pendingReplyDrafts = unconfirmedDrafts(before: index)
            state.jobs[index].capture = capture
            state.jobs[index].state = .generating
            appendEvent(uid: capture.uid, kind: "generation-dispatched", detail: "job=\(id)")
            liveGenerationJobIDs.insert(id)
            let attempt = UUID()
            generationAttempts[id] = attempt
            let deadline = capture.batch?.incomingHandoffKey != nil
                ? min(generationTimeout, .seconds(75)) : generationTimeout
            generationTasks[id] = Task { [weak self, generator] in
                do {
                    let result = try await withOperationDeadline(deadline, stage: "generation") {
                        if let durable = generator as? any DurableJobAutoReplyGenerating {
                            return try await durable.generate(jobID: id, capture: capture)
                        }
                        return try await generator.generate(capture)
                    }
                    self?.generationFinished(jobID: id, attemptID: attempt, result: .success(result))
                } catch {
                    self?.generationFinished(jobID: id, attemptID: attempt, result: .failure(error))
                }
            }
        }
        syncJobs()
        do {
            try persist()
        } catch {
            recordPersistenceFailure(error, sendCritical: false)
        }
        return true
    }

    private func generationWaitsForVideo(_ job: AutoReplyJob) -> Bool {
        let prepared = Set(job.videoAttachments.map(\.messageID))
            .union(job.capture.videoAttachments.map(\.messageID))
        let targets = Set(job.capture.batch?.events.filter { $0.kind == .video }.map(\.messageID) ?? [])
            .union(job.capture.pendingVideoMessageIDs).subtracting(prepared)
        return state.pendingVideoBatches.contains {
            $0.uid == job.uid && !targets.isDisjoint(with: $0.expectedMessageIDs)
        }
    }

    /// A background retry may outlive the original video reply. Its UI capture
    /// must not reopen that answered turn or absorb a later customer message.
    @discardableResult
    private func releaseTerminalVideoWaits() -> Bool {
        guard !state.pendingVideoBatches.isEmpty else { return false }
        var terminalByUID: [String: Set<String>] = [:]
        for uid in Set(state.pendingVideoBatches.map(\.uid)) {
            var ids = Set(state.jobs.filter {
                $0.uid == uid && $0.state == .completed
                    && ($0.deliveryOutcome == .sent || $0.deliveryOutcome == .uncertain)
            }.flatMap { $0.capture.batch?.customerMessageIDs ?? [] })
            do {
                let receipts = try CustomerMessageReceipts(root: store.rootDirectory).receipts(uid: uid)
                ids.formUnion(receipts.values.filter { $0.replySentAt != nil }.map(\.messageID))
            } catch {
                appendEvent(uid: uid, kind: "video-terminal-receipts-unavailable", detail: error.localizedDescription)
            }
            terminalByUID[uid] = ids
        }
        var changed = false
        for pending in state.pendingVideoBatches {
            let terminal = terminalByUID[pending.uid] ?? []
            let released = Set(pending.expectedMessageIDs).intersection(terminal)
            guard !released.isEmpty,
                  let index = state.pendingVideoBatches.firstIndex(where: { $0.id == pending.id }) else { continue }
            state.pendingVideoBatches.remove(at: index)
            if let capture = captureByRemovingMessages(pending.capture, messageIDs: terminal) {
                let expected = pending.expectedMessageIDs.filter { !terminal.contains($0) }
                let retained = PDDPendingVideoBatch(id: pending.id, uid: pending.uid,
                    capture: capture, expectedMessageIDs: expected,
                    completedAttachmentsByMessageID: pending.completedAttachmentsByMessageID.filter { !terminal.contains($0.key) },
                    failedMessageIDs: pending.failedMessageIDs.subtracting(terminal),
                    duplicateMessageIDs: pending.duplicateMessageIDs.subtracting(terminal),
                    allowsIndependentText: pending.allowsIndependentText, createdAt: pending.createdAt)
                state.pendingVideoBatches.append(retained)
                let resolved = Set(retained.completedAttachmentsByMessageID.keys)
                    .union(retained.failedMessageIDs).union(retained.duplicateMessageIDs)
                if Set(expected).isSubset(of: resolved) {
                    promotePendingVideoBatch(at: state.pendingVideoBatches.count - 1)
                }
            }
            appendEvent(uid: pending.uid, kind: "video-terminal-wait-released",
                detail: "message_ids=\(released.sorted().joined(separator: ",")); background retry remains independent; later unsent messages preserved")
            changed = true
        }
        return changed
    }

    private func generationFinished(jobID: UUID, attemptID: UUID, result: Result<CodexReplyResult, Error>) {
        guard generationAttempts[jobID] == attemptID else { return }
        generationAttempts[jobID] = nil
        generationTasks[jobID] = nil
        liveGenerationJobIDs.remove(jobID)
        guard let index = state.jobs.firstIndex(where: { $0.id == jobID }),
              state.jobs[index].state == .generating else { return }
        var terminalHostedCode: String?
        switch result {
        case .success(let generated):
            state.jobs[index].reply = generated.reply
            state.jobs[index].hostedRecoveryChecks = nil
            if state.jobs[index].lastError == PinduoduoV2ClientError.recoveryPending.errorDescription {
                state.jobs[index].lastError = nil
                state.jobs[index].nextAttemptAt = nil
            }
            state.jobs[index].outgoingImages = generated.outgoingImages
            state.jobs[index].replyAction = generated.action
            state.jobs[index].transferReason = generated.transferReason
            state.jobs[index].hostedGeneration = generated.hostedGeneration
            state.jobs[index].generationDiagnostic = generated.diagnostic
            if generated.hostedGeneration == nil, state.jobs[index].capture.batch?.incomingHandoffKey != nil {
                state.jobs[index].replyAction = .reply
                state.jobs[index].transferReason = .none
            }
            state.jobs[index].state = .ready
            appendEvent(uid: state.jobs[index].uid, kind: "generation-ready",
                detail: "job=\(jobID) action=\(state.jobs[index].replyAction.rawValue)")
            enqueueTransferTaskIfNeeded(at: index)
            concurrencyPolicy.recordSuccess(now: now())
        case .failure(let error as PinduoduoV2ClientError) where error == .recoveryPending:
            scheduleHostedRecovery(at: index)
        case .failure(let error as OperationTimeout) where error.stage == "generation"
            && generator is PinduoduoV2ReplyGenerator
            && ((try? PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory).load(jobID)) != nil):
            scheduleHostedRecovery(at: index)
        case .failure(let error):
            state.jobs[index].retries += 1
            state.jobs[index].lastError = retryPolicy.boundedDescription(error)
            appendEvent(uid: state.jobs[index].uid, kind: "generation-failed",
                detail: "job=\(jobID) \(retryPolicy.boundedDescription(error))")
            if let hostedError = error as? PinduoduoV2ClientError {
                if hostedError.retryable {
                    switch retryPolicy.decision(attempt: state.jobs[index].retries, error: error, now: now()) {
                    case .retry(let date), .rebuildSessionAndRetry(let date):
                        state.jobs[index].state = .queued
                        state.jobs[index].nextAttemptAt = date
                    case .failRevision:
                        state.jobs[index].state = .quarantined
                        state.jobs[index].deliveryOutcome = .notSent
                        state.jobs[index].nextAttemptAt = nil
                    }
                } else {
                    state.jobs[index].state = .quarantined
                    state.jobs[index].deliveryOutcome = .notSent
                    state.jobs[index].nextAttemptAt = nil
                    if case .jobFailed(let code, _) = hostedError {
                        terminalHostedCode = code
                    }
                }
                break
            }
            if error is PinduoduoV2CredentialError {
                state.jobs[index].state = .quarantined
                state.jobs[index].deliveryOutcome = .notSent
                state.jobs[index].nextAttemptAt = nil
                break
            }
            if state.jobs[index].capture.batch?.incomingHandoffKey != nil, !(error is CancellationError) {
                state.jobs[index].reply = PDDAXIncomingTransfer.fallbackReply(history: state.jobs[index].capture.fullHistory)
                state.jobs[index].replyAction = .reply
                state.jobs[index].transferReason = .none
                state.jobs[index].state = .ready
                state.jobs[index].nextAttemptAt = nil
                appendEvent(uid: state.jobs[index].uid, kind: "incoming-handoff-fallback-ready",
                    detail: "Generation unavailable; acknowledge receipt without creating a transfer loop")
                break
            }
            if retryPolicy.isBackpressure(error) {
                concurrencyPolicy.recordBackpressure(now: now())
            }
            let disposition = CodexFailureClassifier.classify(error)
            switch disposition {
            case .transferImmediately(let reason):
                prepareCodexFailureTransfer(at: index, reason: reason, error: error)
            case .retryOnceThenTransfer(let reason) where state.jobs[index].retries >= 2:
                prepareCodexFailureTransfer(at: index, reason: reason, error: error)
            case .retryOnceThenTransfer:
                state.jobs[index].state = .queued
                state.jobs[index].nextAttemptAt = now().addingTimeInterval(1)
            case .ordinaryRetry, .cancelled:
                switch retryPolicy.decision(
                    attempt: state.jobs[index].retries,
                    error: error,
                    now: now()
                ) {
                case .retry(let date), .rebuildSessionAndRetry(let date):
                    state.jobs[index].state = .queued
                    state.jobs[index].nextAttemptAt = date
                case .failRevision:
                    state.jobs[index].state = .quarantined
                    state.jobs[index].deliveryOutcome = .notSent
                    state.jobs[index].nextAttemptAt = nil
                    if state.jobs[index].pendingSupplement != nil
                        || state.jobs[index].supplementCapturePending {
                        _ = state.advanceSourceAndPromoteSupplement(at: index)
                    } else {
                        enqueueCapture(state.jobs[index].uid, kind: .ordinary)
                    }
                }
            }
        }
        recoverHostedTimestampConflicts()
        if let terminalHostedCode { _ = enqueueHostedFailureTransfer(at: index, code: terminalHostedCode) }
        syncJobs()
        do {
            // A generated reply is never eligible for delivery until the exact
            // ready/failed transition has a durable checkpoint.
            try persist(sendCritical: state.jobs[index].state == .ready)
        } catch {
            recordPersistenceFailure(
                error,
                sendCritical: state.jobs[index].state == .ready
            )
        }
    }

    private func scheduleHostedRecovery(at index: Int) {
        let checks = (state.jobs[index].hostedRecoveryChecks ?? 0) + 1
        let delays: [TimeInterval] = [30, 60, 120, 300]
        let delay = delays[min(checks - 1, delays.count - 1)]
        state.jobs[index].hostedRecoveryChecks = checks
        state.jobs[index].state = .queued
        state.jobs[index].lastError = PinduoduoV2ClientError.recoveryPending.errorDescription
        state.jobs[index].nextAttemptAt = now().addingTimeInterval(delay)
        appendEvent(uid: state.jobs[index].uid, kind: "hosted-recovery-scheduled",
            detail: "job=\(state.jobs[index].id); checks=\(checks); retry_in=\(Int(delay))s; preserve frozen request")
    }

    private func prepareCodexFailureTransfer(
        at index: Int,
        reason: String,
        error: Error
    ) {
        state.jobs[index].reply = CustomerFacingFallback.handoff(history: state.jobs[index].capture.fullHistory)
        state.jobs[index].replyAction = .replyThenTransfer
        state.jobs[index].transferReason = .troubleshootingExhausted
        state.jobs[index].state = .ready
        state.jobs[index].nextAttemptAt = nil
        state.jobs[index].lastError = "\(reason)：\(retryPolicy.boundedDescription(error))"
        enqueueTransferTaskIfNeeded(at: index)
        appendEvent(
            uid: state.jobs[index].uid,
            kind: "codex-failure-transfer",
            detail: "\(reason)；已生成客套回复并建立独立转人工任务"
        )
    }

    private func nextVerifiedCaptureRequest() -> AutoReplyCaptureRequest? {
        let pendingMediaUIDs = Set(state.pendingCaptureRequests.compactMap { $0.stagedCapture?.uid })
        let candidates = state.pendingCaptureRequests.indices.filter { index in
            let request = state.pendingCaptureRequests[index]
            let uid = request.uid
            guard request.isDue(at: now()),
                  !identityRecoveryBlockedUIDs.contains(uid),
                  !PDDConversationIdentityStore.isSharedVisitorUID(uid) else { return false }
            if request.stagedCapture != nil { return true }
            guard !pendingMediaUIDs.contains(uid) else { return false }
            if request.kind == .supplement { return supplementSourceIndex(for: request) != nil }
            return request.kind == .ordinary && ordinaryCaptureAuthorizations.contains(uid)
                && !hasActiveJob(uid: uid)
        }
        guard !candidates.isEmpty else { return nil }
        let cursors = Dictionary(candidates.compactMap { index -> (String, AutoReplyCursor)? in
            let request = state.pendingCaptureRequests[index]
            guard request.stagedCapture == nil else { return nil }
            return (request.uid, request.kind == .supplement ? request.baseCursor : answeredCursor(request.uid))
        }, uniquingKeysWith: { first, _ in first })
        let verified = driver.verifiedCapturePriorities(after: cursors)
        let selected = candidates.compactMap { index -> (index: Int, date: Date)? in
            let request = state.pendingCaptureRequests[index]
            if request.stagedCapture != nil { return (index, request.stagedCaptureAt ?? .distantPast) }
            return (request.stagedCaptureAt ?? verified[request.uid]).map { (index, $0) }
        }.min { $0.date == $1.date ? $0.index < $1.index : $0.date < $1.date }
        guard let selected else { return nil }
        var request = state.pendingCaptureRequests.remove(at: selected.index)
        if request.stagedCapture == nil { request.stagedCaptureAt = selected.date }
        if request.kind == .ordinary { ordinaryCaptureAuthorizations.remove(request.uid) }
        return request
    }

    private func nextCaptureRequest(excluding stagedUIDs: Set<String>) -> AutoReplyCaptureRequest? {
        var deferred: [AutoReplyCaptureRequest] = []
        while !state.pendingCaptureRequests.isEmpty {
            let request = state.pendingCaptureRequests.removeFirst()
            if stagedUIDs.contains(request.uid) || !request.isDue(at: now()) {
                deferred.append(request)
                continue
            }
            if PDDConversationIdentityStore.isSharedVisitorUID(request.uid) {
                var waiting = request
                waiting.nextAttemptAt = now().addingTimeInterval(30)
                deferred.append(waiting)
                appendEvent(uid: request.uid, kind: "identity-capture-waiting",
                    detail: "旧共享访客记录需先用平台消息核对身份；保留请求，30秒后复查，不占用聊天窗口")
                continue
            }
            if request.kind == .ordinary {
                guard ordinaryCaptureAuthorizations.contains(request.uid) else { continue }
            }
            if request.kind == .supplement || request.kind == .videoRecovery
                || !hasActiveJob(uid: request.uid) {
                if request.kind == .ordinary { ordinaryCaptureAuthorizations.remove(request.uid) }
                state.pendingCaptureRequests.append(contentsOf: deferred)
                return request
            }
            deferred.append(request)
        }
        state.pendingCaptureRequests.append(contentsOf: deferred)
        return nil
    }

    private func nextSupplementCaptureRequest(excluding stagedUIDs: Set<String>) -> AutoReplyCaptureRequest? {
        guard let index = state.pendingCaptureRequests.firstIndex(where: {
            guard $0.kind == .supplement && !stagedUIDs.contains($0.uid) && ($0.tailAttempt ?? 0) == 0
                && $0.failureCount == nil else { return false }
            guard !PDDConversationIdentityStore.isSharedVisitorUID($0.uid) else { return false }
            guard $0.isDue(at: now()) else { return false }
            guard let source = supplementSourceIndex(for: $0) else { return false }
            return isHeadOfLine(source)
        })
        else { return nil }
        return state.pendingCaptureRequests.remove(at: index)
    }

    private func capture(request: AutoReplyCaptureRequest) async throws {
        let uid = request.uid
        let startingCursor = request.kind == .ordinary || request.kind == .tail
            ? answeredCursor(uid) : request.baseCursor

        if let staged = request.stagedCapture {
            var request = request
            let capture: AutoReplyCapture
            do { capture = try recheckStagedReplyTargets(staged, request: &request) }
            catch {
                request.nextAttemptAt = now().addingTimeInterval(30)
                state.pendingCaptureRequests.append(request)
                appendEvent(uid: uid, kind: "staged-reply-target-check-deferred", detail: error.localizedDescription)
                try persist()
                throw error
            }
            try await captureNextMedia(request: request, capture: capture, startingCursor: startingCursor)
            return
        }

        let sourceIndex = request.kind == .supplement ? supplementSourceIndex(for: request) : nil
        let includeImages = sourceIndex.map { !state.jobs[$0].imageCaptureAttempted } ?? true
        let rawCapture: AutoReplyCapture
        do {
            if (request.kind == .ordinary || request.kind == .supplement),
               let saved = try await driver.captureVerifiedInbox(uid: uid, after: startingCursor) {
                try Task.checkCancellation()
                try recordCapture(saved, verifiedAt: request.stagedCaptureAt)
                let media = saved.batch?.events.filter { $0.kind == .image || $0.kind == .video }.map(\.messageID) ?? []
                if !media.isEmpty {
                    var pending = request
                    pending.stagedCapture = saved
                    pending.stagedCaptureAt = request.stagedCaptureAt ?? now()
                    pending.remainingMediaMessageIDs = media
                    pending.replyTargetsVerified = true
                    pending.failureCount = nil
                    pending.nextAttemptAt = nil
                    state.pendingCaptureRequests.append(pending)
                    latestCapture = saved
                    syncJobs()
                    try persist()
                    acknowledgeCapture(saved)
                    return
                }
                rawCapture = saved
            } else {
                if includeImages, let sourceIndex {
                    state.jobs[sourceIndex].imageCaptureAttempted = true
                    syncJobs()
                    try persist()
                }
                rawCapture = try await performUI(stage: "capture", uid: uid) { driver, lease in
                    try await driver.capture(uid: uid, after: startingCursor, includeImages: includeImages,
                        onlyVideoMessageID: request.kind == .videoRecovery ? request.videoMessageID : nil, lease: lease)
                }
                try recordCapture(rawCapture)
            }
        } catch {
            if !state.pendingCaptureRequests.contains(where: { $0.id == request.id }) {
                deferFailedCapture(request, error: error)
            }
            throw error
        }

        try await finishCapture(rawCapture, request: request, startingCursor: startingCursor)
        acknowledgeCapture(rawCapture)
    }

    private func recordCapture(_ capture: AutoReplyCapture, verifiedAt: Date? = nil) throws {
        try CustomerMessageReceipts(root: store.rootDirectory).capture(capture, at: now())
        let ids = (capture.batch?.customerMessageIDs ?? []).sorted().joined(separator: ",")
        let delay = verifiedAt.map { "; verified_wait_ms=\(max(0, Int(now().timeIntervalSince($0) * 1_000)))" } ?? ""
        appendEvent(uid: capture.uid, kind: "customer-messages-captured", detail: "message_ids=\(ids)\(delay)")
    }

    private func recheckStagedReplyTargets(_ capture: AutoReplyCapture, request: inout AutoReplyCaptureRequest) throws
        -> AutoReplyCapture {
        guard request.replyTargetsVerified != true, request.kind != .videoRecovery,
              let batch = capture.batch, batch.incomingHandoffKey == nil else { return capture }
        let timeline = try AutoReplyTimeline.make(messages: capture.fullHistory)
        let older = timeline.lateHistoryIDs(in: batch.customerMessageIDs, after: batch.startCursor)
        guard !older.isEmpty else {
            request.replyTargetsVerified = true
            return capture
        }
        let inbox = PDDVerifiedCaptureInbox(root: store.rootDirectory)
        let entry = try inbox.load(uid: request.uid, includingAcknowledged: true)
        var protected = entry?.verifiedUnreadMessageIDs ?? []
        if let card = entry?.firstVerifiedProductCardID { protected.insert(card) }
        let skipped = protected.isEmpty ? older
            : timeline.lateHistoryIDs(in: batch.customerMessageIDs, after: batch.startCursor, preserving: protected)
        guard !skipped.isEmpty else {
            request.replyTargetsVerified = true
            return capture
        }
        let filtered = captureByReplacingBatch(capture, with: try batch.excluding(skipped))
        let unclaimed = skipped.subtracting(coveredMessageIDs(uid: request.uid))
        try CustomerMessageReceipts(root: store.rootDirectory)
            .closeUnsubmitted(uid: request.uid, messageIDs: unclaimed, reason: "late-history-context-only", at: now())
        request.replyTargetsVerified = true
        request.stagedCapture = filtered
        request.remainingMediaMessageIDs?.removeAll { skipped.contains($0) }
        appendEvent(uid: request.uid, kind: "capture-late-history-context-only",
            detail: "restored=true message_ids=\(skipped.sorted().joined(separator: ","))")
        return filtered
    }

    private func acknowledgeCapture(_ capture: AutoReplyCapture) {
        do { try driver.acknowledgeDiscoveryCapture(capture) }
        catch {
            appendEvent(uid: capture.uid, kind: "discovery-capture-ack-deferred", detail: error.localizedDescription)
        }
    }

    @discardableResult
    private func deferFailedCapture(_ request: AutoReplyCaptureRequest, error: Error) -> Bool {
        var retry = request
        if error is CancellationError || !isRunning {
            state.pendingCaptureRequests.append(retry)
        } else {
            let failures = (request.failureCount ?? 0) + 1
            retry.failureCount = failures
            let backoff: [TimeInterval] = [15, 60, 180]
            let backoffIndex = failures - (request.stagedCapture == nil ? 2 : 1)
            if backoffIndex < 0 {
                retry.nextAttemptAt = nil
                state.pendingCaptureRequests.append(retry)
                appendEvent(uid: request.uid, kind: "capture-requeued", detail: "request=\(request.id) kind=\(request.kind)")
            } else if backoff.indices.contains(backoffIndex) {
                let delay = backoff[backoffIndex]
                retry.nextAttemptAt = now().addingTimeInterval(delay)
                state.pendingCaptureRequests.append(retry)
                appendEvent(uid: request.uid, kind: "capture-retry-deferred",
                    detail: "request=\(request.id) kind=\(request.kind) retry_in=\(Int(delay))s")
            } else {
                appendEvent(uid: request.uid, kind: "capture-retry-parked", detail: "request=\(request.id) kind=\(request.kind)")
                if request.stagedCapture != nil { return false }
                // Keep the parked request so an unchanged discovery cannot create a new retry loop.
                retry.nextAttemptAt = .distantFuture
                state.pendingCaptureRequests.append(retry)
            }
        }
        if request.kind == .ordinary { ordinaryCaptureAuthorizations.insert(request.uid) }
        return true
    }

    private func captureNextMedia(
        request: AutoReplyCaptureRequest, capture: AutoReplyCapture, startingCursor: AutoReplyCursor
    ) async throws {
        // Keep the durable request in state while transfer events or Stop can checkpoint it.
        state.pendingCaptureRequests.append(request)
        if let followup = preparedVideoFollowup(for: request, capture: capture) {
            var enriched = capture
            let targets = capture.batch?.customerMessageIDs ?? []
            enriched.videoAttachments = followup.capture.videoAttachments.filter { targets.contains($0.messageID) }
            enriched.pendingVideoMessageIDs = []
            try await finishCapture(enriched, request: request, startingCursor: startingCursor)
            return
        }
        guard let messageID = request.remainingMediaMessageIDs?.first else {
            try await finishCapture(capture, request: request, startingCursor: startingCursor)
            return
        }
        var enriched = capture
        do {
            enriched = try await performUI(stage: "capture", uid: capture.uid) { driver, lease in
                try await driver.captureMedia(capture, messageID: messageID, lease: lease)
            }
        } catch {
            guard state.pendingCaptureRequests.contains(where: { $0.id == request.id }) else { throw error }
            state.pendingCaptureRequests.removeAll { $0.id == request.id }
            if deferFailedCapture(request, error: error) { throw error }
            enriched.ocrDiagnostic = [enriched.ocrDiagnostic, "media unavailable \(messageID): \(error.localizedDescription)"]
                .compactMap { $0 }.joined(separator: "；")
        }
        state.pendingCaptureRequests.removeAll { $0.id == request.id }
        var pending = request
        pending.stagedCapture = enriched
        pending.remainingMediaMessageIDs = Array((request.remainingMediaMessageIDs ?? []).dropFirst())
        pending.failureCount = nil
        pending.nextAttemptAt = nil
        state.pendingCaptureRequests.append(pending)
        try persist()
        if pending.remainingMediaMessageIDs?.isEmpty == true {
            try await finishCapture(enriched, request: pending, startingCursor: startingCursor)
        }
    }

    private func finishCapture(_ rawCapture: AutoReplyCapture, request: AutoReplyCaptureRequest,
                               startingCursor: AutoReplyCursor) async throws {
        let uid = request.uid
        try reconcileVisibleReplies(in: rawCapture, uid: uid)
        let observedCapture = normalizeObservation(rawCapture, uid: uid)
        guard let normalizedCapture = captureByRemovingMessages(observedCapture,
            messageIDs: manuallyDeletedMessageIDs(uid: uid)) else {
            if request.kind == .supplement, let index = supplementSourceIndex(for: request) {
                state.jobs[index].supplementCapturePending = false
                if Self.isLocalHistoryConflict(state.jobs[index]) {
                    _ = recoverLocalHistoryConflicts()
                }
            }
            latestCapture = observedCapture
            syncJobs(); try persistFinishedCapture(request)
            return
        }
        let capture: AutoReplyCapture
        if request.kind == .ordinary || request.kind == .tail {
            let closed = try await CustomerTransferPolicyStore.shared.closedMessageIDs(
                root: store.rootDirectory, uid: uid)
            let aliasCovered = confirmedAliasMessageIDs(in: normalizedCapture)
            let receiptClosed = try CustomerMessageReceipts(root: store.rootDirectory).closedMessageIDs(uid: uid)
            let covered = coveredMessageIDs(uid: uid).union(closed).union(aliasCovered).union(receiptClosed)
                .union(manuallyDeletedMessageIDs(uid: uid))
            if !aliasCovered.isEmpty {
                appendEvent(uid: uid, kind: "masked-name-delivery-reconciled",
                    detail: "Previously sent reply verified after its exact target message in this chat; covered_message_ids=\(aliasCovered.sorted().joined(separator: ","))")
            }
            guard let filtered = captureByRemovingMessages(
                normalizedCapture, messageIDs: covered
            ) else {
                latestCapture = normalizedCapture
                let inFlight = Set(state.jobs.filter {
                    $0.uid == uid && [.queued, .generating, .ready, .sending].contains($0.state)
                }.flatMap { $0.capture.batch?.events.map(\.messageID) ?? [] })
                let observed = Set(normalizedCapture.batch?.events.map(\.messageID) ?? [])
                if normalizedCapture.customerCursor.count > startingCursor.count,
                   inFlight.isDisjoint(with: observed) {
                    state.answeredCursors[uid] = normalizedCapture.customerCursor
                }
                syncJobs()
                try persistFinishedCapture(request)
                return
            }
            capture = filtered
        } else {
            capture = normalizedCapture
        }
        if let batch = capture.batch, batch.incomingHandoffKey == nil,
           let parked = state.jobs.first(where: {
               $0.uid == uid && $0.state == .quarantined
                   && $0.capture.batch?.events == batch.events
                   && imageInputIdentity($0.capture) == imageInputIdentity(capture)
                   && $0.capture.videoAttachments == capture.videoAttachments
                   && $0.capture.pendingVideoMessageIDs == capture.pendingVideoMessageIDs
           }) {
            if request.kind == .supplement, let index = supplementSourceIndex(for: request) {
                state.jobs[index].supplementCapturePending = false
                if Self.isLocalHistoryConflict(state.jobs[index]) {
                    _ = recoverLocalHistoryConflicts()
                }
            }
            latestCapture = capture
            appendEvent(uid: uid, kind: "parked-batch-already-recorded", detail: "job=\(parked.id); identical text/media retained; no duplicate generation")
            syncJobs(); try persistFinishedCapture(request)
            return
        }
        latestCapture = capture
        if request.kind != .videoRecovery, let batch = capture.batch, batch.incomingHandoffKey == nil,
           !batch.events.isEmpty, batch.events.allSatisfy({ $0.kind == .text }),
           let pendingIndex = state.pendingVideoBatches.firstIndex(where: { $0.uid == uid && !$0.allowsIndependentText }),
           batch.customerMessageIDs.isDisjoint(with: Set(state.pendingVideoBatches[pendingIndex].expectedMessageIDs)),
           let joined = PDDVideoReplyBatch.joining([state.pendingVideoBatches[pendingIndex].capture, capture]) {
            state.pendingVideoBatches[pendingIndex].capture = joined
            appendEvent(uid: uid, kind: "video-text-batch-joined", detail: "message_ids=\(batch.customerMessageIDs.sorted().joined(separator: ","))")
            syncJobs(); try persistFinishedCapture(request); return
        }
        if request.kind == .tail, let batch = capture.batch,
           let index = activeJobIndex(uid: uid) {
            let count = state.jobs[index].pendingSupplement?.customerCursor.count ?? -1
            if capture.customerCursor.count > count {
                state.jobs[index].pendingSupplement = capture
            }
            appendEvent(uid: uid, kind: "post-send-capture-attached",
                detail: "message_ids=\(batch.customerMessageIDs.sorted().joined(separator: ","))")
            syncJobs()
            try persistFinishedCapture(request)
            return
        }
        if request.kind == .supplement {
            let sourceIndex = supplementSourceIndex(for: request)
            guard let index = sourceIndex else {
                enqueueCapture(uid, kind: .ordinary)
                syncJobs()
                try persistFinishedCapture(request)
                return
            }
            if capture.batch != nil {
                if let followup = preparedVideoFollowup(for: request, capture: capture) {
                    let previousJob = state.jobs[followup.index]
                    let sourceWasPending = state.jobs[index].supplementCapturePending
                    updateQueuedCapture(at: followup.index, capture: followup.capture)
                    state.jobs[index].supplementCapturePending = false
                    latestCapture = followup.capture
                    syncJobs()
                    do {
                        try persistFinishedCapture(request, sendCritical: true)
                    } catch {
                        state.jobs[followup.index] = previousJob
                        state.jobs[index].supplementCapturePending = sourceWasPending
                        syncJobs()
                        throw error
                    }
                    appendEvent(uid: uid, kind: "video-text-batch-joined",
                        detail: "job=\(previousJob.id); reused prepared video; message_ids=\(followup.capture.batch?.events.map(\.messageID).joined(separator: ",") ?? "")")
                    return
                }
                if try reconcileInflightSupplementWithPromotedRevision(capture, from: index) {
                    state.jobs[index].supplementCapturePending = false
                    syncJobs()
                    try persistFinishedCapture(request)
                    return
                }
                let currentCount = state.jobs[index].pendingSupplement?.customerCursor.count ?? -1
                if capture.customerCursor.count > currentCount {
                    state.jobs[index].pendingSupplement = capture
                }
                state.jobs[index].supplementCapturePending = false
                if [.completed, .failed, .uncertain, .quarantined].contains(state.jobs[index].state) {
                    if state.jobs[index].state != .quarantined || !Self.isLocalHistoryConflict(state.jobs[index]) {
                        _ = state.advanceSourceAndPromoteSupplement(at: index)
                    }
                }
            } else if state.jobs[index].pendingSupplement != nil {
                state.jobs[index].supplementCapturePending = false
            } else if [.completed, .failed, .uncertain, .quarantined].contains(state.jobs[index].state) {
                let attempt = request.tailAttempt ?? 0
                if attempt < 2 {
                    state.pendingCaptureRequests.append(AutoReplyCaptureRequest(
                        uid: request.uid,
                        kind: .supplement,
                        baseCursor: request.baseCursor,
                        tailAttempt: attempt + 1,
                        sourceJobID: request.sourceJobID
                    ))
                } else {
                    state.jobs[index].supplementCapturePending = false
                    enqueueCapture(uid, kind: .ordinary)
                }
            } else {
                state.jobs[index].supplementCapturePending = false
            }
            if state.jobs[index].state == .quarantined,
               Self.isLocalHistoryConflict(state.jobs[index]),
               !state.jobs[index].supplementCapturePending {
                _ = recoverLocalHistoryConflicts()
            }
            syncJobs()
            try persistFinishedCapture(request)
            return
        }
        if request.kind != .videoRecovery && answeredCursor(uid) != startingCursor
            && request.stagedCapture == nil {
            enqueueCapture(uid, kind: .ordinary)
            syncJobs()
            try persistFinishedCapture(request)
            return
        }
        guard capture.batch != nil else {
            if request.kind == .videoRecovery {
                requeueVideoRecoveryIfNeeded(request)
                syncJobs()
                try persistFinishedCapture(request)
                return
            }
            if capture.customerCursor.count > startingCursor.count {
                state.answeredCursors[uid] = capture.customerCursor
            }
            syncJobs()
            try persistFinishedCapture(request)
            return
        }
        if !capture.pendingVideoMessageIDs.isEmpty {
            if let endCursor = capture.batch?.endCursor,
               endCursor.count > answeredCursor(uid).count {
                state.answeredCursors[uid] = endCursor
            }
            let alreadyPending = state.pendingVideoBatches.contains {
                $0.uid == uid && $0.capture.batch?.endCursor == capture.batch?.endCursor
            }
            if !alreadyPending {
                state.pendingVideoBatches.append(PDDPendingVideoBatch(
                    uid: uid,
                    capture: capture,
                    expectedMessageIDs: capture.pendingVideoMessageIDs
                ))
            }
            if request.kind == .videoRecovery,
               let target = request.videoMessageID,
               !capture.pendingVideoMessageIDs.contains(target) {
                requeueVideoRecoveryIfNeeded(request)
            }
            syncJobs()
            try persistFinishedCapture(request)
            let deferred = state.deferredVideoTransferEvents.filter {
                $0.uid == uid && capture.pendingVideoMessageIDs.contains($0.messageID)
            }
            state.deferredVideoTransferEvents.removeAll {
                $0.uid == uid && capture.pendingVideoMessageIDs.contains($0.messageID)
            }
            for event in deferred { await receiveVideoTransferEvent(event) }
            return
        }
        if request.kind == .videoRecovery {
            requeueVideoRecoveryIfNeeded(request)
            syncJobs()
            try persistFinishedCapture(request)
            return
        }
        enqueueReply(for: capture)
        syncJobs()
        try persistFinishedCapture(request)
    }

    private func persistFinishedCapture(_ request: AutoReplyCaptureRequest, sendCritical: Bool = false) throws {
        let checkpoint = state.pendingCaptureRequests.first { $0.id == request.id && $0.stagedCapture != nil }
        if let checkpoint { state.pendingCaptureRequests.removeAll { $0.id == checkpoint.id } }
        do { try persist(sendCritical: sendCritical) }
        catch {
            if let checkpoint { state.pendingCaptureRequests.append(checkpoint) }
            throw error
        }
    }

    private func enqueueReply(for capture: AutoReplyCapture) {
        let videoOnly = capture.batch.map { batch in
            !batch.events.isEmpty && batch.events.allSatisfy { $0.kind == .video }
        } ?? false
        let fallback = videoOnly && capture.videoAttachments.isEmpty
            ? CustomerFacingFallback.productProblemQuestion(history: capture.fullHistory)
            : nil
        state.nextSequence += 1
        state.jobs.append(AutoReplyJob(
            id: UUID(),
            uid: capture.uid,
            sequence: state.nextSequence,
            state: fallback == nil ? .queued : .ready,
            capture: capture,
            reply: fallback,
            deliveryOutcome: nil,
            confirmedServiceMessageID: nil,
            retries: 0,
            nextAttemptAt: nil,
            lastError: nil,
            imageAttachments: capture.imageAttachments,
            videoAttachments: capture.videoAttachments
        ))
    }

    private func requeueVideoRecoveryIfNeeded(_ request: AutoReplyCaptureRequest) {
        let attempt = request.tailAttempt ?? 0
        guard attempt < 1 else {
            appendEvent(
                uid: request.uid,
                kind: "video-recovery-dropped",
                detail: "连续两次未找到目标视频；已删除本次恢复请求并继续扫描"
            )
            if let messageID = request.videoMessageID,
               let index = state.pendingVideoBatches.firstIndex(where: {
                   $0.uid == request.uid && $0.expectedMessageIDs.contains(messageID)
               }) {
                state.pendingVideoBatches[index].failedMessageIDs.insert(messageID)
                let pending = state.pendingVideoBatches[index]
                let terminal = Set(pending.completedAttachmentsByMessageID.keys)
                    .union(pending.failedMessageIDs)
                    .union(pending.duplicateMessageIDs)
                if Set(pending.expectedMessageIDs).isSubset(of: terminal) {
                    promotePendingVideoBatch(at: index)
                }
            }
            return
        }
        state.pendingCaptureRequests.append(AutoReplyCaptureRequest(
            uid: request.uid,
            kind: .videoRecovery,
            baseCursor: request.baseCursor,
            tailAttempt: attempt + 1,
            sourceJobID: request.sourceJobID,
            videoMessageID: request.videoMessageID
        ))
    }

    private func imageInputIdentity(_ capture: AutoReplyCapture) -> [String] {
        capture.imageAttachments.map {
            [$0.messageID, $0.sha256, $0.mimeType.lowercased(), String($0.byteCount)].joined(separator: "\u{1f}")
        }.sorted()
    }

    private func normalizeObservation(_ rawCapture: AutoReplyCapture, uid: String) -> AutoReplyCapture {
        let observedServiceIDs = Set(
            rawCapture.fullHistory.lazy.filter { $0.sender == .service }.map(\.id)
        )
        state.axFirstBaselinedUIDs.insert(uid)
        state.knownServiceMessageIDsByUID[uid, default: []].formUnion(observedServiceIDs)
        return AutoReplyCapture(
            uid: rawCapture.uid,
            fullHistory: rawCapture.fullHistory,
            batch: rawCapture.batch,
            customerCursor: rawCapture.customerCursor,
            unexpectedServiceMessageIDs: [],
            knowledgeEvidence: rawCapture.knowledgeEvidence,
            ocrDiagnostic: rawCapture.ocrDiagnostic,
            imageAttachments: rawCapture.imageAttachments,
            videoAttachments: rawCapture.videoAttachments,
            pendingVideoMessageIDs: rawCapture.pendingVideoMessageIDs
        )
    }

    private func reconcileVisibleReplies(in capture: AutoReplyCapture, uid: String) throws {
        var usedServiceIDs = state.confirmedAutoReplyMessageIDsByUID[uid] ?? []
        let candidateIndices = state.jobs.indices
            .filter { state.jobs[$0].uid == uid && state.jobs[$0].state != .completed }
            .filter { state.jobs[$0].reply != nil && state.jobs[$0].capture.batch != nil }
            .sorted { state.jobs[$0].sequence < state.jobs[$1].sequence }

        for jobIndex in candidateIndices {
            guard let reply = state.jobs[jobIndex].reply,
                  let batch = state.jobs[jobIndex].capture.batch,
                  let targetMessageID = batch.events.last?.messageID,
                  let targetIndex = capture.fullHistory.lastIndex(where: { $0.id == targetMessageID }),
                  targetIndex < capture.fullHistory.index(before: capture.fullHistory.endIndex),
                  let service = capture.fullHistory[capture.fullHistory.index(after: targetIndex)...]
                    .first(where: {
                        $0.sender == .service
                            && !usedServiceIDs.contains($0.id)
                            && $0.content == reply
                    })
            else { continue }

            state.jobs[jobIndex].state = .completed
            state.jobs[jobIndex].deliveryOutcome = .sent
            state.jobs[jobIndex].confirmedServiceMessageID = service.id
            state.jobs[jobIndex].lastError = nil
            state.jobs[jobIndex].nextAttemptAt = nil
            if let batch = state.jobs[jobIndex].capture.batch {
                markProvisionalReceiptsAnswered(in: batch, uid: uid)
            }
            enqueueTransferTaskIfNeeded(at: jobIndex)
            _ = state.advanceSourceAndPromoteSupplement(at: jobIndex)
            state.confirmedAutoReplyMessageIDsByUID[uid, default: []].insert(service.id)
            usedServiceIDs.insert(service.id)
            appendEvent(uid: uid, kind: "delivery-reconciled", detail: service.id)
            try transactionalStore.archiveTerminal(state.jobs[jobIndex])
            if let receipt = state.jobs[jobIndex].hostedGeneration,
               let hostedDeliveryRecorder {
                do {
                    try hostedDeliveryRecorder.enqueueVerifiedSend(
                        receipt: receipt, actualSentText: reply,
                        serviceMessageID: service.id, occurredAt: service.capturedAt
                    )
                    appendEvent(uid: uid, kind: "hosted-delivery-ack-enqueued", detail: "job=\(receipt.jobId)")
                    Task { await hostedDeliveryRecorder.flushPending() }
                } catch {
                    appendEvent(uid: uid, kind: "hosted-delivery-ack-pending", detail: "job=\(receipt.jobId)")
                }
            }
        }
    }

    private func enqueueCapture(
        _ uid: String,
        kind: AutoReplyCaptureRequestKind,
        baseCursor: AutoReplyCursor? = nil,
        tailAttempt: Int? = nil,
        sourceJobID: UUID? = nil
    ) {
        if kind == .ordinary, !ordinaryCaptureAuthorizations.contains(uid) { return }
        let cursor = baseCursor ?? answeredCursor(uid)
        let duplicate = state.pendingCaptureRequests.contains { request in
            guard request.uid == uid, request.kind == kind else { return false }
            if kind == .tail && request.stagedCapture == nil { return true }
            return request.baseCursor == cursor && request.sourceJobID == sourceJobID
        }
        guard !duplicate else { return }
        if kind == .ordinary && hasActiveJob(uid: uid) { return }
        state.pendingCaptureRequests.append(AutoReplyCaptureRequest(
            uid: uid,
            kind: kind,
            baseCursor: cursor,
            tailAttempt: tailAttempt,
            sourceJobID: sourceJobID
        ))
    }

    private func admitRecoveredVideo(uid: String, attachment: AutoReplyVideoAttachment) {
        guard !manuallyDeletedMessageIDs(uid: uid).contains(attachment.messageID) else { return }
        guard !state.jobs.contains(where: {
            $0.uid == uid && $0.videoAttachments.contains { existing in
                existing.messageID == attachment.messageID
            }
        }) else { return }
        let messageID = "video-analysis:\(attachment.messageID)"
        let message = PDDChatMessage(
            id: messageID, sender: .customer, content: "[视频]",
            displayTime: nil, kind: .video, capturedAt: now()
        )
        guard let timeline = try? AutoReplyTimeline.make(messages: [message]),
              let batch = try? timeline.freeze(after: .empty) else { return }
        let capture = AutoReplyCapture(
            uid: uid, fullHistory: [message], batch: batch,
            customerCursor: timeline.cursor, unexpectedServiceMessageIDs: [],
            ocrDiagnostic: "后台重试已成功下载客户视频",
            videoAttachments: [attachment]
        )
        state.nextSequence += 1
        state.jobs.append(AutoReplyJob(
            id: UUID(), uid: uid, sequence: state.nextSequence, state: .queued,
            capture: capture, reply: nil, deliveryOutcome: nil,
            confirmedServiceMessageID: nil, retries: 0, nextAttemptAt: nil,
            lastError: nil, videoAttachments: [attachment]
        ))
    }

    @discardableResult
    private func scheduleSupplementCaptureIfActive(uid: String) -> Bool {
        guard let index = activeJobIndex(uid: uid) else { return false }
        guard !state.jobs[index].supplementCapturePending else { return false }
        let baseCursor = state.jobs[index].capture.batch?.endCursor
            ?? state.jobs[index].capture.customerCursor
        state.jobs[index].supplementCapturePending = true
        let before = state.pendingCaptureRequests.count
        enqueueCapture(
            uid, kind: .supplement, baseCursor: baseCursor,
            sourceJobID: state.jobs[index].id
        )
        return state.pendingCaptureRequests.count != before
    }

    private func failAndContinue(at index: Int, reason: String) {
        guard state.jobs[index].capture.batch != nil else { return }
        let uid = state.jobs[index].uid
        state.jobs[index].state = .failed
        state.jobs[index].deliveryOutcome = .notSent
        state.jobs[index].lastError = "\(reason)；已跳过当前批次并继续"
        state.jobs[index].nextAttemptAt = nil
        if !state.advanceSourceAndPromoteSupplement(at: index) {
            enqueueCapture(uid, kind: .ordinary)
        }
    }

    private func handleTaskUIFailure(at index: Int, reason: String) {
        state.jobs[index].stageAttempt += 1
        let failures = (state.jobs[index].deliveryFailureStreak ?? (state.jobs[index].stageAttempt - 1)) + 1
        state.jobs[index].deliveryFailureStreak = failures
        state.jobs[index].deliveryOutcome = .notSent
        state.jobs[index].lastError = reason
        state.jobs[index].state = .ready
        let delay = TaskFailurePolicy.retryDelay(forFailureCount: failures)
        state.jobs[index].nextAttemptAt = now().addingTimeInterval(delay)
        if TaskFailurePolicy.uiDecision(previousFailures: failures - 1) == .parkRevision {
            state.jobs[index].deliveryParkedAt = now()
            appendEvent(uid: state.jobs[index].uid, kind: "reply-delivery-parked",
                detail: "job=\(state.jobs[index].id); failures=\(failures); awaiting verified conversation evidence")
        } else {
            appendEvent(uid: state.jobs[index].uid, kind: "reply-not-sent-retry-scheduled",
                detail: "attempt=\(state.jobs[index].stageAttempt) retry_in=\(Int(delay))s \(reason)")
        }
    }

    private func finalizeUncertainSend(
        at index: Int,
        batch: FrozenCustomerBatch,
        reason: String
    ) throws {
        let uid = state.jobs[index].uid
        let attempt = state.jobs[index].outgoingImages.isEmpty
            ? try? PDDTextDeliveryAttemptStore(root: store.rootDirectory).load(state.jobs[index].id)
            : nil
        state.jobs[index].state = .completed
        state.jobs[index].deliveryOutcome = .uncertain
        state.jobs[index].lastError = reason
        let tracked = attempt != nil
        state.jobs[index].nextAttemptAt = tracked ? now().addingTimeInterval(15) : nil
        _ = state.advanceSourceAndPromoteSupplement(at: index)
        if !tracked { try transactionalStore.archiveTerminal(state.jobs[index]) }
        appendEvent(uid: uid, kind: "reply-delivery-reconciliation-pending", detail: "job=\(state.jobs[index].id); no confirmed delivery receipt")
        if attempt?.mayHaveSent == true,
           let receipt = state.jobs[index].hostedGeneration,
           let hostedDeliveryRecorder {
            do {
                try hostedDeliveryRecorder.enqueueUnknown(receipt: receipt, occurredAt: now())
                appendEvent(uid: uid, kind: "hosted-delivery-unknown-enqueued", detail: "job=\(receipt.jobId)")
                Task { await hostedDeliveryRecorder.flushPending() }
            } catch {
                appendEvent(uid: uid, kind: "hosted-delivery-unknown-pending", detail: "job=\(receipt.jobId)")
            }
        }
    }

    private func performUI<Value: Sendable>(
        stage: String,
        uid: String,
        operation: @escaping @MainActor @Sendable (
            any AutoReplyAutomationDriver, UIOperationLease
        ) async throws -> Value
    ) async throws -> Value {
        do {
            let current = try transactionalStore.loadCheckpoint()
            guard current.token == checkpointToken else {
                throw AutoReplyTransactionalStoreError.checkpointChanged
            }
        } catch {
            realDeliveryPausedForPersistence = true
            lastRuntimeIssue = "持久化状态异常，自动客服已停止：\(error.localizedDescription)"
            stop()
            throw error
        }
        let lease = uiLeaseRegistry.acquire(uid: uid)
        AutomationStepLog.record(root: store.rootDirectory, uid: uid, step: "\(stage)-operation-started",
            detail: "operation=\(lease.operationID)")
        activeUIOperationID = lease.operationID
        currentUIOwner = "\(stage):\(uid)"
        defer {
            uiLeaseRegistry.release(lease)
            if activeUIOperationID == lease.operationID {
                activeUIOperationID = nil
                currentUIOwner = nil
            }
        }
        do {
            let deadline = uiOperationTimeoutOverride ?? timeout(for: stage)
            let result = try await withOperationDeadline(
                deadline,
                stage: stage,
                shouldDeferTimeout: { lease.isDeadlineSuspended },
                maximumDuration: deadline
            ) {
                try lease.validate()
                let value = try await operation(self.driver, lease)
                try lease.validate()
                return value
            }
            AutomationStepLog.record(root: store.rootDirectory, uid: uid, step: "\(stage)-operation-completed",
                detail: "operation=\(lease.operationID)")
            return result
        } catch {
            AutomationStepLog.record(root: store.rootDirectory, uid: uid, step: "\(stage)-operation-failed",
                detail: "operation=\(lease.operationID) \(error.localizedDescription)")
            uiLeaseRegistry.revoke(operationID: lease.operationID)
            // Cleanup may itself be stuck. Revocation is synchronous above;
            // never await an unbounded driver cleanup while holding the pump.
            Task { [driver] in
                _ = try? await withOperationDeadline(.seconds(1), stage: "ui-cleanup") {
                    await driver.revokeCurrentUIOperation(operationID: lease.operationID)
                    return true
                }
            }
            throw error
        }
    }

    private func timeout(for stage: String) -> Duration {
        .seconds(PDDUIStageTimeouts.approved.outerSeconds(forOperationNamed: stage))
    }

    private func hasActiveJob(uid: String) -> Bool {
        activeJobIndex(uid: uid) != nil
    }

    private func releaseTextFromRetryingVideoBatch(at index: Int) {
        state.pendingVideoBatches[index].allowsIndependentText = true
        let capture = state.pendingVideoBatches[index].capture
        guard let batch = capture.batch, batch.incomingHandoffKey == nil else { return }
        let textIDs = Set(batch.events.filter { $0.kind == .text }.map(\.messageID))
        guard !textIDs.isEmpty,
              let retained = captureByRemovingMessages(capture, messageIDs: textIDs),
              let text = captureByRemovingMessages(capture, messageIDs: batch.customerMessageIDs.subtracting(textIDs))
        else { return }
        state.pendingVideoBatches[index].capture = retained
        if let uncovered = captureByRemovingMessages(text, messageIDs: coveredMessageIDs(uid: capture.uid)) {
            enqueueReply(for: uncovered)
            appendEvent(uid: capture.uid, kind: "video-retry-text-released",
                detail: "message_ids=\((uncovered.batch?.customerMessageIDs ?? []).sorted().joined(separator: ","))")
        }
    }

    private func promotePendingVideoBatch(at index: Int) {
        guard state.pendingVideoBatches.indices.contains(index) else { return }
        let pending = state.pendingVideoBatches.remove(at: index)
        let attachments = pending.expectedMessageIDs.compactMap {
            pending.completedAttachmentsByMessageID[$0]
        }
        guard let uncoveredCapture = captureByRemovingMessages(
            pending.capture, messageIDs: coveredMessageIDs(uid: pending.uid)
        ) else {
            if let end = pending.capture.batch?.endCursor,
               end.count > (state.answeredCursors[pending.uid]?.count ?? 0) {
                state.answeredCursors[pending.uid] = end
            }
            appendEvent(
                uid: pending.uid, kind: "video-batch-already-covered",
                detail: pending.expectedMessageIDs.sorted().joined(separator: ",")
            )
            return
        }
        let retainedCapture = captureByRemovingMessages(
            uncoveredCapture, messageIDs: pending.duplicateMessageIDs
        )
        guard let retainedCapture else {
            if let end = pending.capture.batch?.endCursor,
               end.count > (state.answeredCursors[pending.uid]?.count ?? 0) {
                state.answeredCursors[pending.uid] = end
            }
            appendEvent(
                uid: pending.uid, kind: "video-content-duplicate",
                detail: pending.duplicateMessageIDs.sorted().joined(separator: ",")
            )
            return
        }
        let failed = pending.failedMessageIDs
        let diagnostic: String
        if failed.isEmpty {
            diagnostic = retainedCapture.ocrDiagnostic ?? ""
        } else {
            let suffix = "视频内容暂未读取成功，请简短询问客户希望查看什么"
            let existing = retainedCapture.ocrDiagnostic ?? ""
            diagnostic = existing.isEmpty ? suffix : "\(existing)；\(suffix)"
        }
        let capture = AutoReplyCapture(
            uid: retainedCapture.uid,
            fullHistory: retainedCapture.fullHistory,
            batch: retainedCapture.batch,
            customerCursor: retainedCapture.customerCursor,
            unexpectedServiceMessageIDs: retainedCapture.unexpectedServiceMessageIDs,
            knowledgeEvidence: retainedCapture.knowledgeEvidence,
            ocrDiagnostic: diagnostic.isEmpty ? nil : diagnostic,
            imageAttachments: retainedCapture.imageAttachments,
            videoAttachments: attachments,
            pendingVideoMessageIDs: []
        )
        let isPureFailedVideo = !failed.isEmpty
            && attachments.isEmpty
            && (capture.batch?.events.allSatisfy {
                pending.expectedMessageIDs.contains($0.messageID)
            } == true)
        state.nextSequence += 1
        state.jobs.append(AutoReplyJob(
            id: UUID(),
            uid: pending.uid,
            sequence: state.nextSequence,
            state: isPureFailedVideo ? .ready : .queued,
            capture: capture,
            reply: isPureFailedVideo
                ? CustomerFacingFallback.productProblemQuestion(history: capture.fullHistory)
                : nil,
            deliveryOutcome: nil,
            confirmedServiceMessageID: nil,
            retries: 0,
            nextAttemptAt: nil,
            lastError: nil,
            imageAttachments: capture.imageAttachments,
            videoAttachments: attachments
        ))
    }

    private func confirmedAliasMessageIDs(in capture: AutoReplyCapture) -> Set<String> {
        let customerIDs = Set(capture.fullHistory.filter { $0.sender == .customer }.map(\.id))
        return Set(state.jobs.filter { job in
            guard job.uid != capture.uid, job.state == .completed, job.deliveryOutcome == .sent,
                  let target = job.capture.batch?.events.last?.messageID,
                  let index = capture.fullHistory.lastIndex(where: { $0.id == target && $0.sender == .customer })
            else { return false }
            // Text sender receipts may use a synthetic ax-send ID. In that
            // case, also require the exact delivered reply after the exact
            // target customer message; a sent flag alone is insufficient.
            return capture.fullHistory.dropFirst(index + 1).contains { message in
                message.sender == .service && (message.id == job.confirmedServiceMessageID
                    || (job.reply?.isEmpty == false && message.content == job.reply))
            }
        }.flatMap { $0.capture.batch?.customerMessageIDs ?? [] }).intersection(customerIDs)
    }

    private func coveredMessageIDs(uid: String) -> Set<String> {
        let jobIDs = state.jobs.lazy
            .filter { job in
                guard job.uid == uid else { return false }
                if [.queued, .generating, .ready, .sending].contains(job.state) {
                    return true
                }
                if job.lastError == CustomerFacingReplyPolicy.wordingBlockedMessage { return true }
                return job.state == .completed && job.deliveryOutcome != .notSent
            }
            .flatMap { $0.capture.batch?.events.map(\.messageID) ?? [] }
        let pendingIDs = state.pendingVideoBatches.lazy
            .filter { $0.uid == uid }
            .flatMap { $0.capture.batch?.events.map(\.messageID) ?? [] }
        return Set(jobIDs).union(pendingIDs)
    }

    private func captureByRemovingMessages(
        _ capture: AutoReplyCapture,
        messageIDs: Set<String>
    ) -> AutoReplyCapture? {
        guard !messageIDs.isEmpty, let batch = capture.batch else { return capture }
        let retained = batch.events.filter { !messageIDs.contains($0.messageID) }
        guard retained.count != batch.events.count else { return capture }
        guard !retained.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let jsonl = retained.compactMap { event -> String? in
            guard let data = try? encoder.encode(event) else { return nil }
            return String(data: data, encoding: .utf8)
        }.joined(separator: "\n")
        return captureByReplacingBatch(capture, with: FrozenCustomerBatch(
            startCursor: batch.startCursor, endCursor: batch.endCursor,
            events: retained, targetCustomerJSONL: jsonl
        ))
    }

    private func captureByReplacingBatch(_ capture: AutoReplyCapture, with batch: FrozenCustomerBatch?) -> AutoReplyCapture {
        let retainedIDs = batch?.customerMessageIDs ?? []
        return AutoReplyCapture(
            uid: capture.uid,
            fullHistory: capture.fullHistory,
            batch: batch,
            customerCursor: capture.customerCursor,
            unexpectedServiceMessageIDs: capture.unexpectedServiceMessageIDs,
            knowledgeEvidence: capture.knowledgeEvidence,
            ocrDiagnostic: capture.ocrDiagnostic,
            imageAttachments: capture.imageAttachments.filter {
                retainedIDs.contains($0.messageID)
            },
            videoAttachments: capture.videoAttachments.filter {
                retainedIDs.contains($0.messageID)
            },
            pendingVideoMessageIDs: capture.pendingVideoMessageIDs.filter {
                retainedIDs.contains($0)
            },
            pendingReplyDrafts: capture.pendingReplyDrafts
        )
    }

    private func supplementSourceIndex(for request: AutoReplyCaptureRequest) -> Int? {
        if let sourceJobID = request.sourceJobID {
            return state.jobs.firstIndex(where: { $0.id == sourceJobID })
        }
        let matches = state.jobs.indices.filter { index in
            let job = state.jobs[index]
            return job.uid == request.uid
                && job.capture.batch?.endCursor == request.baseCursor
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private func reconcileInflightSupplementWithPromotedRevision(
        _ capture: AutoReplyCapture,
        from sourceIndex: Int
    ) throws -> Bool {
        guard state.jobs.indices.contains(sourceIndex), let incoming = capture.batch else {
            return false
        }
        let source = state.jobs[sourceIndex]
        let incomingIDs = incoming.events.map(\.messageID)
        let targetIDs = incoming.customerMessageIDs
        let candidateIndices = state.jobs.indices.filter { index in
            let candidate = state.jobs[index]
            return candidate.id != source.id
                && candidate.uid == source.uid
                && candidate.sequence > source.sequence
                && candidate.customerRevision >= source.customerRevision + 1
                && candidate.capture.batch != nil
        }
        if candidateIndices.contains(where: { index in
            guard let promoted = state.jobs[index].capture.batch else { return false }
            return promoted.endCursor == incoming.endCursor
                || promoted.events.map(\.messageID) == incomingIDs
        }) { return true }

        let timeline = try AutoReplyTimeline.make(messages: capture.fullHistory)
        for index in candidateIndices.sorted(by: {
            state.jobs[$0].sequence > state.jobs[$1].sequence
        }) {
            let promotedCursor = state.jobs[index].capture.customerCursor
            guard promotedCursor.count < capture.customerCursor.count,
                  timeline.validatesPrefix(promotedCursor),
                  let delta = try timeline.freeze(after: promotedCursor),
                  let deltaBatch = try delta.excluding(delta.customerMessageIDs.subtracting(targetIDs)) else { continue }
            let deltaIDs = Set(deltaBatch.events.map(\.messageID))
            let deltaCapture = AutoReplyCapture(
                uid: capture.uid,
                fullHistory: capture.fullHistory,
                batch: deltaBatch,
                customerCursor: capture.customerCursor,
                unexpectedServiceMessageIDs: [],
                knowledgeEvidence: capture.knowledgeEvidence,
                ocrDiagnostic: capture.ocrDiagnostic,
                imageAttachments: capture.imageAttachments.filter {
                    deltaIDs.contains($0.messageID)
                },
                videoAttachments: capture.videoAttachments.filter {
                    deltaIDs.contains($0.messageID)
                },
                pendingVideoMessageIDs: capture.pendingVideoMessageIDs.filter {
                    deltaIDs.contains($0)
                }
            )
            if state.jobs[index].state == .queued, deltaCapture.pendingVideoMessageIDs.isEmpty,
               (try? PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory).load(state.jobs[index].id)) == nil,
               let joined = PDDVideoReplyBatch.joining([state.jobs[index].capture, deltaCapture]) {
                updateQueuedCapture(at: index, capture: joined)
            } else {
                let currentCount = state.jobs[index].pendingSupplement?.customerCursor.count ?? -1
                if deltaCapture.customerCursor.count > currentCount {
                    state.jobs[index].pendingSupplement = deltaCapture
                }
            }
            state.jobs[index].supplementCapturePending = false
            if [.completed, .failed, .uncertain, .quarantined].contains(state.jobs[index].state) {
                _ = state.advanceSourceAndPromoteSupplement(at: index)
            }
            return true
        }
        return false
    }

    private func drainDeferredVideoTransferEvents() async {
        let deferred = state.deferredVideoTransferEvents.filter { event in
            state.pendingVideoBatches.contains {
                $0.uid == event.uid && $0.expectedMessageIDs.contains(event.messageID)
            }
        }
        guard !deferred.isEmpty else { return }
        let keys = Set(deferred.map { "\($0.uid)\u{0}\($0.messageID)" })
        state.deferredVideoTransferEvents.removeAll {
            keys.contains("\($0.uid)\u{0}\($0.messageID)")
        }
        for event in deferred {
            await receiveVideoTransferEvent(event)
        }
    }

    private func promoteCapturedFollowups() -> Bool {
        var changed = false
        for id in state.jobs.map(\.id) {
            guard let index = state.jobs.firstIndex(where: { $0.id == id }),
                  [.queued, .generating, .ready, .sending].contains(state.jobs[index].state),
                  state.jobs[index].absenceParkedAt == nil,
                  let pending = state.jobs[index].pendingSupplement, pending.batch != nil else { continue }
            if state.jobs[index].state == .queued, pending.pendingVideoMessageIDs.isEmpty,
               (try? PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory).load(state.jobs[index].id)) == nil,
               let joined = PDDVideoReplyBatch.joining([state.jobs[index].capture, pending]) {
                updateQueuedCapture(at: index, capture: joined)
                state.jobs[index].pendingSupplement = nil
            } else {
                do {
                    if try reconcileInflightSupplementWithPromotedRevision(pending, from: index) {
                        state.jobs[index].pendingSupplement = nil
                    } else {
                        _ = state.advanceSourceAndPromoteSupplement(at: index, advanceCursor: false, retainCaptureRequests: true)
                    }
                } catch {
                    appendEvent(uid: state.jobs[index].uid, kind: "followup-generation-promotion-deferred", detail: error.localizedDescription)
                    continue
                }
            }
            changed = true
            appendEvent(uid: state.jobs[index].uid, kind: "followup-generation-admitted", detail: "source=\(id); delivery completion not required; answered cursor unchanged")
        }
        return changed
    }

    private func updateQueuedCapture(at index: Int, capture: AutoReplyCapture) {
        guard state.jobs[index].state == .queued else { return }
        state.jobs[index].capture = capture
        state.jobs[index].revision = (try? AutoReplyRevision.derived(from: capture, legacyOrdinal: state.jobs[index].customerRevision)) ?? state.jobs[index].revision
        state.jobs[index].imageAttachments = capture.imageAttachments
        state.jobs[index].videoAttachments = capture.videoAttachments
    }

    private func coalesceKnownUnsentTextDrafts() -> Bool {
        var changed = false
        for id in state.jobs.filter({ $0.state == .queued }).sorted(by: { $0.sequence < $1.sequence }).map(\.id) {
            guard let next = state.jobs.firstIndex(where: { $0.id == id }),
                  state.jobs[next].capture.batch?.incomingHandoffKey == nil else { continue }
            let older = state.jobs.indices.filter {
                state.jobs[$0].uid == state.jobs[next].uid && state.jobs[$0].sequence < state.jobs[next].sequence
                    && state.jobs[$0].state == .ready
            }
            for previous in older {
                let source = state.jobs[previous]
                guard source.replyAction == .reply, source.reply?.isEmpty == false, source.capture.batch?.incomingHandoffKey == nil,
                      source.capture.batch?.events.isEmpty == false,
                      source.capture.batch?.events.allSatisfy({ $0.kind == .text }) == true,
                      source.imageAttachments.isEmpty, source.videoAttachments.isEmpty,
                      source.outgoingImages.isEmpty, !source.sendWasInvoked, source.confirmedServiceMessageID == nil,
                      source.deliveryOutcome != .sent, source.deliveryOutcome != .uncertain,
                      !state.transferTasks.contains(where: { $0.sourceJobID == source.id }),
                      let joined = PDDVideoReplyBatch.joining([source.capture, state.jobs[next].capture]) else { continue }
                do {
                    let attempt = try PDDTextDeliveryAttemptStore(root: store.rootDirectory).load(source.id)
                    if let attempt {
                        guard attempt.uid == source.uid,
                              attempt.replySHA256 == PDDTextDeliveryAttempt.hash(source.reply ?? ""),
                              !attempt.mayHaveSent else { continue }
                    }
                } catch {
                    appendEvent(uid: source.uid, kind: "draft-replacement-deferred", detail: "delivery checkpoint unreadable; \(error.localizedDescription)")
                    continue
                }
                changed = true
                updateQueuedCapture(at: next, capture: joined)
                let cooldowns = [state.jobs[next].deliveryNotBefore, source.deliveryNotBefore, source.nextAttemptAt].compactMap { $0 }
                state.jobs[next].deliveryNotBefore = cooldowns.max()
                state.jobs[next].stageAttempt = max(state.jobs[next].stageAttempt, source.stageAttempt)
                state.jobs[previous].state = .completed
                state.jobs[previous].supersededByJobID = id
                state.jobs[previous].deliveryOutcome = .notSent
                state.jobs[previous].nextAttemptAt = nil
                state.jobs[previous].pendingSupplement = nil
                state.jobs[previous].supplementCapturePending = false
                state.jobs[previous].lastError = "未发送草稿已并入较新的完整答复；未推进已回复游标"
                appendEvent(uid: source.uid, kind: "unsent-draft-superseded", detail: "source=\(source.id) replacement=\(id); message coverage retained; sent=false")
            }
        }
        return changed
    }

    private func archiveSupersededDrafts() {
        for job in state.jobs where job.supersededByJobID != nil && job.reply != nil {
            let path = store.rootDirectory.appendingPathComponent("archive/records/\(job.id.uuidString).json")
            guard !FileManager.default.fileExists(atPath: path.path) else { continue }
            do { try transactionalStore.archiveTerminal(job) }
            catch { appendEvent(uid: job.uid, kind: "superseded-draft-archive-deferred", detail: error.localizedDescription) }
        }
    }

    private func unconfirmedDrafts(before index: Int) -> [PendingReplyDraft]? {
        let job = state.jobs[index]
        let earlier = state.jobs.filter { $0.uid == job.uid && $0.sequence < job.sequence }
        let immediatePredecessor = earlier.max { $0.sequence < $1.sequence }?.id
        let prior = earlier.filter {
            $0.reply?.isEmpty == false && ([.ready, .sending].contains($0.state)
                || ($0.id == immediatePredecessor && $0.deliveryOutcome == .uncertain)
                || $0.supersededByJobID == job.id)
        }.sorted { $0.sequence < $1.sequence }
        let head = prior.first { [.ready, .sending].contains($0.state) }
        let selected = head.map { [$0] } ?? []
        let rest = prior.filter { $0.id != head?.id }.suffix(head == nil ? 4 : 3)
        let drafts = (selected + rest).map { PendingReplyDraft(jobID: $0.id,
            messageIDs: Array($0.capture.batch?.customerMessageIDs ?? []).sorted(), text: $0.reply ?? "") }
        return drafts.isEmpty ? nil : drafts
    }

    private func isHeadOfGeneration(_ index: Int) -> Bool {
        let job = state.jobs[index]
        guard !state.transferTasks.contains(where: {
            $0.uid == job.uid && $0.hostedFailureCode != nil && $0.state == .pending
        }) else { return false }
        guard !liveGenerationJobIDs.contains(where: { id in state.jobs.contains { $0.id == id && $0.uid == job.uid } }) else { return false }
        let serializesActiveDelivery = (generator as? any AutoReplyGenerationPolicyProviding)?
            .serializesGenerationBehindActiveDelivery == true
        return !state.jobs.indices.contains { other in
            guard other != index, state.jobs[other].uid == job.uid else { return false }
            let prior = state.jobs[other]
            if prior.state == .generating { return true }
            if serializesActiveDelivery, prior.sequence < job.sequence,
               [.ready, .sending].contains(prior.state) {
                return true
            }
            return prior.sequence < job.sequence && [.discovered, .capturing, .queued].contains(prior.state)
        }
    }

    private func activeJobIndex(uid: String) -> Int? {
        state.jobs.indices.filter {
            let job = state.jobs[$0]
            return job.uid == uid
                && [.queued, .generating, .ready, .sending].contains(job.state)
        }.min { state.jobs[$0].sequence < state.jobs[$1].sequence }
    }

    private func isHeadOfLine(_ index: Int) -> Bool {
        guard state.jobs.indices.contains(index) else { return false }
        let candidate = state.jobs[index]
        return !state.jobs.indices.contains { otherIndex in
            guard otherIndex != index else { return false }
            let other = state.jobs[otherIndex]
            return other.uid == candidate.uid
                && other.sequence < candidate.sequence
                && [.discovered, .capturing, .queued, .generating, .ready, .sending]
                    .contains(other.state)
        }
    }

    private func syncJobs() { jobs = state.jobs }

    private func persist(sendCritical: Bool = false) throws {
        state.repairOverlappingExecutions(at: now())
        if let locators = driver.conversationLocatorsSnapshot() {
            state.conversationLocatorsByUID = locators
        }
        if var receipts = driver.provisionalReceiptsSnapshot() {
            for (uid, existing) in state.provisionalReceiptsByUID {
                for prior in existing where prior.answered {
                    if let index = receipts[uid]?.firstIndex(where: {
                        $0.provisionalMessageID == prior.provisionalMessageID
                    }) {
                        receipts[uid]?[index].answered = true
                    }
                }
            }
            state.provisionalReceiptsByUID = receipts
        }
        if let selectorStates = driver.messageSourceSelectorStatesSnapshot() {
            state.messageSourceSelectorStatesByUID = selectorStates
        }
        for diagnostic in driver.takeConversationDiagnostics() {
            if diagnostic.kind == "official-escalation-needs-review" {
                officialDiscoveryNeedsReviewUntil = now().addingTimeInterval(16)
            }
            appendEvent(
                uid: diagnostic.uid,
                kind: diagnostic.kind,
                detail: diagnostic.detail
            )
        }
        let desired = state
        do {
            checkpointToken = try transactionalStore.commit(expected: checkpointToken) { current in
                current = desired
            }
            realDeliveryPausedForPersistence = false
        } catch {
            recordPersistenceFailure(error, sendCritical: sendCritical)
            throw error
        }
    }

    private func markProvisionalReceiptsAnswered(
        in batch: FrozenCustomerBatch,
        uid: String
    ) {
        let ids = Set(batch.events.map(\.messageID).filter {
            $0.hasPrefix("ocr-provisional-")
        })
        guard !ids.isEmpty, var receipts = state.provisionalReceiptsByUID[uid] else { return }
        for index in receipts.indices {
            if ids.contains(receipts[index].provisionalMessageID) {
                receipts[index].answered = true
            }
        }
        state.provisionalReceiptsByUID[uid] = receipts
    }

    private func restoreHostedFailureTransfers() -> Bool {
        var changed = false
        for index in state.transferTasks.indices where state.transferTasks[index].state == .pending
            && state.transferTasks[index].hostedHandoffStartedAt != nil {
            state.transferTasks[index].state = .failed
            markHostedHandoffForReview(state.transferTasks[index])
            appendEvent(uid: state.transferTasks[index].uid, kind: "transfer-verification-required",
                detail: "上次托管失败转接的结果尚未确认；请人工核对")
            changed = true
        }
        let latest = Dictionary(grouping: state.jobs.indices, by: { state.jobs[$0].uid }).values.compactMap { indices in
            indices.max { state.jobs[$0].sequence < state.jobs[$1].sequence }
        }
        let outbox = PinduoduoV2GenerationOutboxStore(rootDirectory: store.rootDirectory)
        for index in latest.sorted(by: { state.jobs[$0].sequence < state.jobs[$1].sequence }) {
            let job = state.jobs[index]
            guard job.state == .quarantined, let record = try? outbox.load(job.id),
                  record.localJobID == job.id, record.customerUid == job.uid,
                  record.hostedJobID != nil, record.phase == .failed, let code = record.lastErrorCode
            else { continue }
            if enqueueHostedFailureTransfer(at: index, code: code) { changed = true }
        }
        return changed
    }

    private func enqueueHostedFailureTransfer(at index: Int, code: String) -> Bool {
        let job = state.jobs[index]
        guard job.state == .quarantined, ["CODEX_FAILED", "EPERM", "MESSAGE_ID_CONFLICT"].contains(code), !job.sendWasInvoked,
              job.deliveryOutcome == .notSent, let batch = job.capture.batch,
              batch.incomingHandoffKey == nil, !batch.customerMessageIDs.isEmpty,
              !PDDConversationIdentityStore.isSharedVisitorUID(job.uid),
              let receipts = try? CustomerMessageReceipts(root: store.rootDirectory).receipts(uid: job.uid),
              batch.customerMessageIDs.contains(where: { receipts[$0]?.replySentAt == nil && receipts[$0]?.closedAt == nil }),
              !state.transferTasks.contains(where: { task in
                  if task.sourceJobID == job.id { return true }
                  guard task.uid == job.uid else { return false }
                  if task.state == .pending { return true }
                  guard task.hostedFailureCode != nil, task.state == .failed,
                        let previous = state.jobs.first(where: { $0.id == task.sourceJobID })?.capture.batch
                  else { return false }
                  return !previous.customerMessageIDs.isDisjoint(with: batch.customerMessageIDs)
              }) else { return false }
        state.transferTasks.append(.init(id: UUID(), sourceJobID: job.id, uid: job.uid,
            revision: job.revision, reason: .troubleshootingExhausted, state: .pending, createdAt: now(),
            hostedFailureCode: code))
        state.jobs[index].lastError = "等待人工转接 · \(job.lastError ?? code)"
        appendEvent(uid: job.uid, kind: "hosted-failure-transfer-queued",
            detail: "job=\(job.id) code=\(code); 已排队转售后客服")
        return true
    }

    private func markHostedHandoffForReview(_ task: AutoReplyTransferTask) {
        guard let code = task.hostedFailureCode,
              let index = state.jobs.firstIndex(where: { $0.id == task.sourceJobID }) else { return }
        let failure = state.jobs[index].lastError ?? code
        state.jobs[index].lastError = "转接需人工核对 · \(failure.replacingOccurrences(of: "等待人工转接 · ", with: "", options: .anchored))"
        syncJobs()
    }

    private func enqueueTransferTaskIfNeeded(at index: Int) {
        guard state.jobs.indices.contains(index),
              state.jobs[index].replyAction == .replyThenTransfer,
              state.jobs[index].transferReason != .none,
              !state.transferTasks.contains(where: { $0.sourceJobID == state.jobs[index].id })
        else { return }
        let job = state.jobs[index]
        state.transferTasks.append(AutoReplyTransferTask(
            id: UUID(), sourceJobID: job.id, uid: job.uid, revision: job.revision,
            reason: job.transferReason, state: .pending, createdAt: now()
        ))
        appendEvent(
            uid: job.uid, kind: "transfer-task-created",
            detail: "转人工任务已入队；先尝试发送回复，发送结果待核对时仍可转接"
        )
    }

    private func recordPersistenceFailure(_ error: Error, sendCritical: Bool) {
        let checkpointConflict = (error as? AutoReplyTransactionalStoreError) == .checkpointChanged
        if sendCritical || checkpointConflict {
            realDeliveryPausedForPersistence = true
        }
        lastRuntimeIssue = "持久化失败：\(error.localizedDescription)"
    }

    private func appendEvent(uid: String?, kind: String, detail: String) {
        AutomationStepLog.record(root: store.rootDirectory, uid: uid, step: kind, detail: detail)
        state.events.append(AutoReplyEvent(
            id: UUID(), timestamp: now(), uid: uid, kind: kind, detail: detail
        ))
    }
}
