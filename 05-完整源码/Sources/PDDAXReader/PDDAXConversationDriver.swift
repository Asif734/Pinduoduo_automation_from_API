import CryptoKit
import Foundation

enum PDDAXConversationDriverError: LocalizedError {
    case uidNotFound(String)
    case uidNotAllowed(String)
    case nicknameCandidatesExhausted(String)
    case identityRedirect(String, String)

    var errorDescription: String? {
        switch self {
        case .uidNotFound(let uid): return "无法通过 AX 打开并核对会话：\(uid)"
        case .identityRedirect(let uid, let canonical): return "会话身份已核对：\(uid) → \(canonical)，待处理消息保留并重新定位"
        case .uidNotAllowed(let uid): return "UID 不在自动回复允许范围：\(uid)"
        case .nicknameCandidatesExhausted(let uid):
            return "当前会话的目标消息暂未核对成功，将重试定位：\(uid)"
        }
    }
}

@MainActor
protocol PDDConversationOpening: AnyObject {
    func recipientVerificationReason(uid: String, expectedCustomerMessageIDs: Set<String>,
                                     in tree: PDDAXSemanticTree) -> String?
    func openAndResolve(uid: String) async throws -> PDDAXSemanticTree
    func openAndResolve(
        uid: String,
        expectedCustomerMessageIDs: Set<String>
    ) async throws -> PDDAXSemanticTree
    func openExactForTransferVerification(uid: String, expectedCustomerMessageIDs: Set<String>,
                                          lease: UIOperationLease) async throws -> PDDAXSemanticTree?
    func openOfficialEscalation(_ escalation: PDDOfficialEscalation) async throws -> PDDAXSemanticTree
}

extension PDDConversationOpening {
    func openOfficialEscalation(_ escalation: PDDOfficialEscalation) async throws -> PDDAXSemanticTree {
        throw PDDTransferPrecommitError(detail: "无法核对平台客服协助会话")
    }

    func recipientVerificationReason(uid: String, expectedCustomerMessageIDs: Set<String>,
                                     in tree: PDDAXSemanticTree) -> String? {
        PDDAXRecipientVerification.reason(uid: uid, expectedAXMessageIDs: expectedCustomerMessageIDs, tree: tree)
    }
    func openAndResolve(
        uid: String,
        expectedCustomerMessageIDs: Set<String>
    ) async throws -> PDDAXSemanticTree {
        try await openAndResolve(uid: uid)
    }
    func openExactForTransferVerification(uid: String, expectedCustomerMessageIDs: Set<String>,
                                          lease: UIOperationLease) async throws -> PDDAXSemanticTree? {
        nil
    }
}

@MainActor
final class PDDAXConversationDriver: PDDConversationOpening {
    private let backend: any PDDAXBackend
    private let chatStore: PerUserChatStore
    private let allowedUIDs: Set<String>?
    private let ocrSupplement: (any PDDOCRSupplementing)?
    private let unreadEvidence: any PDDUnreadEvidenceDetecting
    private let imageResolver: (any PDDCustomerImageResolving)?
    private let imageDownloader: (any PDDCustomerImageDownloading)?
    private let imageRootDirectory: URL?
    private let frozenImageStore: FrozenImageStore?
    private let videoCoordinator: PDDVideoForegroundCoordinator?
    private var unreadUIDs = Set<String>()
    private var restoredPendingDiscovery = false
    private var timeoutHandoff: PDDDiscoveryTimeoutHandoff?
    private(set) var captureTimeoutNeedsReview = false
    private var officialEscalations: [PDDOfficialEscalation] = []
    private var nextOfficialInspection: [String: Date] = [:]
    private var observedAXMessageIDs = Set<String>()
    private var observedAXPayloadIDs = Set<String>()
    private var diagnosticRecordedAt: [String: Date] = [:]
    private var handledHandoffsByUID: [String: String] = [:]
    private var settlingSince: [String: Date] = [:]
    private var settlingAttention = Set<String>()
    private var unresolvedSnapshots: [String: (since: Date, observations: Int)] = [:]
    private let now: @Sendable () -> Date
    private var identities: PDDConversationIdentityStore { .init(root: chatStore.rootDirectory) }
    private var latestVisibleConversations: [PDDConversationLocator]?
    private var baselinedUIDs = Set<String>()
    private var knownServiceIDsByUID: [String: Set<String>] = [:]
    private var conversationLabelByUID: [String: String] = [:]
    private var conversationLocatorsByUID: [String: PDDConversationLocator] = [:]
    private var conversationDiagnostics: [PDDConversationDiagnostic] = []
    private var sourceSelector = PDDMessageSourceSelector()
    private var provisionalReceiptsByUID: [String: [PDDProvisionalReceipt]] = [:]
    var onOCRDiagnostic: ((String) -> Void)?

    init(
        backend: any PDDAXBackend,
        chatStore: PerUserChatStore,
        allowedUIDs: Set<String>?,
        ocrSupplement: (any PDDOCRSupplementing)? = nil,
        unreadEvidence: (any PDDUnreadEvidenceDetecting)? = nil,
        imageResolver: (any PDDCustomerImageResolving)? = nil,
        imageDownloader: (any PDDCustomerImageDownloading)? = nil,
        imageRootDirectory: URL? = nil,
        videoResolver: (any PDDCustomerVideoResolving)? = nil,
        videoDownloader: (any PDDCustomerVideoDownloading)? = nil,
        videoRootDirectory: URL? = nil,
        videoArmer: (any PDDVideoTransferArming)? = nil,
        videoPreviewOpener: (any PDDVideoPreviewOpening)? = nil,
        videoOperationTimeout: Duration = .seconds(12),
        captureOperationTimeout: Duration = .seconds(25),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.backend = backend
        self.now = now
        self.chatStore = chatStore
        self.allowedUIDs = allowedUIDs
        self.captureTimeoutNeedsReview = ((try? PDDPendingDiscoveryStore(root: chatStore.rootDirectory).load()) ?? [])
            .contains(where: \.timeoutNeedsReview)
        self.ocrSupplement = ocrSupplement
        self.unreadEvidence = unreadEvidence ?? PDDLiveUnreadEvidenceDetector()
        self.imageResolver = imageResolver
        self.imageDownloader = imageDownloader
        self.imageRootDirectory = imageRootDirectory
        self.frozenImageStore = imageRootDirectory.map {
            FrozenImageStore(
                rootDirectory: $0.deletingLastPathComponent()
                    .appendingPathComponent("frozen-images", isDirectory: true)
            )
        }
        if let videoArmer, let videoPreviewOpener {
            videoCoordinator = PDDVideoForegroundCoordinator(
                armer: videoArmer, opener: videoPreviewOpener
            )
        } else {
            videoCoordinator = nil
        }
        _ = videoResolver
        _ = videoDownloader
        _ = videoRootDirectory
        _ = videoOperationTimeout
        _ = captureOperationTimeout
    }

    private var discoveryStore: PDDPendingDiscoveryStore { .init(root: chatStore.rootDirectory) }
    private var signalStore: PDDDiscoverySignalStore { .init(root: chatStore.rootDirectory) }

    private var captureInbox: PDDVerifiedCaptureInbox { .init(root: chatStore.rootDirectory) }

    private func pendingInboxEntries(includeReceiptRecovery: Bool = false,
                                     matchingUIDs: Set<String>? = nil) throws -> [PDDVerifiedCaptureInbox.Entry] {
        var inboxUIDs = matchingUIDs
        if let matchingUIDs {
            for alias in try identities.aliases().keys {
                if let owner = try? identities.canonicalUID(alias), matchingUIDs.contains(owner) {
                    inboxUIDs?.insert(alias)
                }
            }
        }
        var entries: [String: PDDVerifiedCaptureInbox.Entry] = [:]
        for entry in try captureInbox.entries(includingAcknowledged: includeReceiptRecovery, matchingUIDs: inboxUIDs) {
            do {
                let uid = try identities.canonicalUID(entry.uid)
                if entry.acknowledged == true {
                    let receipts = try CustomerMessageReceipts(root: chatStore.rootDirectory).receipts(uid: uid)
                    guard entry.messages.contains(where: { message in
                        guard let receipt = receipts[message.id] else { return false }
                        return receipt.requiresSubmission && receipt.submittedAt == nil && receipt.closedAt == nil && receipt.replySentAt == nil
                    }) else { continue }
                }
                let old = entries[uid]
                entries[uid] = .init(uid: uid, locator: entry.locator,
                    messages: PDDVerifiedCaptureInbox.merging(old?.messages ?? [], entry.messages),
                    snapshot: entry.snapshot, unread: entry.unread || old?.unread == true,
                    capturedAt: old?.capturedAt ?? entry.capturedAt,
                    firstUnreadCustomerID: old?.firstUnreadCustomerID ?? entry.firstUnreadCustomerID,
                    firstVerifiedProductCardID: old?.firstVerifiedProductCardID ?? entry.firstVerifiedProductCardID,
                    verifiedUnreadMessageIDs: (old?.verifiedUnreadMessageIDs ?? []).union(entry.verifiedUnreadMessageIDs ?? []))
            } catch {
                discoveryLog("capture-inbox-owner-deferred", uid: entry.uid, detail: error.localizedDescription)
            }
        }
        return entries.values.sorted { $0.capturedAt < $1.capturedAt }
    }

    func verifiedTextCaptureUIDs(after cursors: [String: AutoReplyCursor]) -> Set<String> {
        guard let entries = try? pendingInboxEntries(includeReceiptRecovery: true, matchingUIDs: Set(cursors.keys)) else {
            return []
        }
        return Set(entries.compactMap { entry -> String? in
            guard let cursor = cursors[entry.uid], isAllowed(entry.uid),
                  baselinedUIDs.contains(entry.uid) || cursor != .empty || entry.unread || entry.firstVerifiedProductCardID != nil,
                  PDDAXIncomingTransfer.unansweredHandoff(in: entry.snapshot.replay) == nil,
                  let batch = try? stagedBatch(entry, after: cursor),
                  !batch.events.isEmpty,
                  batch.events.allSatisfy({ $0.kind == .text || $0.kind == .link }) else { return nil }
            return entry.uid
        })
    }

    func verifiedCapturePriorities(after cursors: [String: AutoReplyCursor]) -> [String: Date] {
        guard let entries = try? pendingInboxEntries(matchingUIDs: Set(cursors.keys)) else { return [:] }
        return Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            guard let cursor = cursors[entry.uid], isAllowed(entry.uid),
                  baselinedUIDs.contains(entry.uid) || cursor != .empty || entry.unread || entry.firstVerifiedProductCardID != nil,
                  (try? stagedBatch(entry, after: cursor)) != nil
                    || PDDAXIncomingTransfer.unansweredHandoff(in: entry.snapshot.replay) != nil else { return nil }
            return (entry.uid, entry.capturedAt)
        })
    }

    func captureVerifiedInbox(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture? {
        guard let entry = try pendingInboxEntries(matchingUIDs: [uid]).first(where: { $0.uid == uid }) else { return nil }
        return try await capture(uid: uid, after: cursor, lease: nil, allowOCR: false,
                                 enrichAttachments: false, verifiedEntry: entry)
    }

    func discover() async throws -> [AutoReplyDiscovery] {
        timeoutHandoff = nil
        officialEscalations = []
        let saved = try pendingInboxEntries()
        let live: [AutoReplyDiscovery]
        do { live = try await discoverLive(saved: saved) }
        catch {
            guard !saved.isEmpty || !officialEscalations.isEmpty else { throw error }
            discoveryLog("discovery-live-read-deferred", detail: error.localizedDescription)
            live = []
        }
        var result = live
        for entry in saved where !result.contains(where: { $0.uid == entry.uid }) {
            result.append(discoveryFromInbox(entry))
        }
        for index in live.indices {
            if let entry = try? captureInbox.load(uid: live[index].uid) {
                result[index].verifiedMessageIDs.formUnion(discoveryFromInbox(entry).verifiedMessageIDs)
            }
        }
        for escalation in officialEscalations {
            result.append(.init(uid: escalation.uid, hasUnreadEvidence: false, officialEscalation: escalation))
        }
        return result
    }

    func openOfficialEscalation(_ escalation: PDDOfficialEscalation) async throws -> PDDAXSemanticTree {
        let tree = try backend.readSemanticTree()
        if escalation.matches(tree) { return tree }
        guard PDDAXIncomingTransfer.currentAgent(in: tree.rootSnapshot) == escalation.account else {
            throw PDDTransferPrecommitError(detail: "平台客服协助会话所属账号已经变化")
        }
        guard !PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) else {
            throw PDDTransferPrecommitError(detail: "其他转移弹窗仍然打开")
        }
        let rows = try PDDAXControlSelection.conversationRows(in: tree.nodes).filter { row in
            if let id = escalation.conversationID { return row.domIdentifier == id }
            return row.visibleLabel == escalation.nickname
        }
        guard rows.count == 1, let row = rows.first else {
            throw PDDTransferPrecommitError(detail: "原平台客服协助会话不可见或会话行不唯一")
        }
        let current = try await readAfterSelection(row) { escalation.matches($0) }
        guard escalation.matches(current) else {
            throw PDDTransferPrecommitError(detail: "原平台客服协助会话或通知尚无法核对")
        }
        return current
    }

    private func readAfterSelection(
        _ row: PDDConversationRow<AXElementToken>, matches: (PDDAXSemanticTree) -> Bool
    ) async throws -> PDDAXSemanticTree {
        _ = try pressConversationRow(row)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        while true {
            try Task.checkCancellation()
            let current = try backend.readSemanticTree()
            if matches(current) || ContinuousClock.now >= deadline { return current }
            try await Task.sleep(nanoseconds: 120_000_000)
        }
    }

    func discoveryTimeoutHandoff() -> PDDDiscoveryTimeoutHandoff? { timeoutHandoff }

    func matchesDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, in tree: PDDAXSemanticTree,
                                 afterSubmission: Bool) -> Bool {
        guard let task = try? timeoutTask(for: candidate, afterSubmission: afterSubmission) else { return false }
        if afterSubmission { return (try? timeoutTargetUID(task: task, in: tree)) == candidate.uid }
        return (try? timeoutHandoffUID(task: task, in: tree)) == candidate.uid
    }

    func openDiscoveryTimeout(_ candidate: PDDDiscoveryTimeoutHandoff, afterSubmission: Bool) async throws -> PDDAXSemanticTree {
        let task = try timeoutTask(for: candidate, afterSubmission: afterSubmission)
        let tree = try backend.readSemanticTree()
        if matchesDiscoveryTimeout(candidate, in: tree, afterSubmission: afterSubmission) { return tree }
        guard !PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) else {
            throw PDDTransferPrecommitError(detail: "其他转移弹窗仍然打开")
        }
        let rows = try PDDAXControlSelection.conversationRows(in: tree.nodes)
        guard let row = pendingRow(task, in: rows) else {
            throw PDDTransferPrecommitError(detail: "原捕获超时会话不在列表中")
        }
        let active = try PDDAXControlSelection.currentConversationRow(in: tree.nodes)
        let previous = active?.rowID == row.rowID ? [] : customerIDs(in: tree)
        let current = try await readAfterSelection(row) { current in
            previous.isDisjoint(with: customerIDs(in: current))
                && matchesDiscoveryTimeout(candidate, in: current, afterSubmission: afterSubmission)
        }
        guard previous.isDisjoint(with: customerIDs(in: current)),
              matchesDiscoveryTimeout(candidate, in: current, afterSubmission: afterSubmission) else {
            throw PDDTransferPrecommitError(detail: "原会话身份无法核对，或客户消息现已可读取")
        }
        return current
    }

    private func timeoutTask(for candidate: PDDDiscoveryTimeoutHandoff, afterSubmission: Bool) throws -> PDDPendingDiscovery {
        if let task = try discoveryStore.load().first(where: { candidate.matchesTrigger($0) }) {
            guard afterSubmission || task.isOverdueForHandoff(at: now()) else { throw PDDDiscoveryTimeoutAlreadyResolved() }
            return task
        }
        guard afterSubmission, let locator = candidate.locator else { throw PDDDiscoveryTimeoutAlreadyResolved() }
        var task = PDDPendingDiscovery(locator: locator, occurrence: 0, unread: true, at: now())
        task.resolvedUID = candidate.uid
        return task
    }

    func finishDiscoveryTimeoutHandoff(_ candidate: PDDDiscoveryTimeoutHandoff) throws {
        let tasks = try discoveryStore.load()
        guard tasks.contains(where: { candidate.matchesTrigger($0) }) else { return }
        try releaseDiscoveryTasks(tasks, keeping: tasks.filter { !candidate.matchesTrigger($0) },
            uid: candidate.uid, step: "discovery-timeout-handoff-confirmed")
        unreadUIDs.remove(candidate.uid)
    }

    private func timeoutTargetUID(task: PDDPendingDiscovery, in tree: PDDAXSemanticTree) throws -> String? {
        guard task.identityConflictAt == nil,
              selectedPendingRow(task, in: tree) != nil, rowAndPaneLabelsAgree(in: tree) else { return nil }
        if task.locator.normalizedIdentifier == nil {
            let rows = try PDDAXControlSelection.conversationRows(in: tree.nodes)
            guard rows.filter({ $0.visibleLabel == task.locator.normalizedNickname }).count == 1 else { return nil }
        }
        let owner = try identities.owner(messageIDs: customerIDs(in: tree))
        let stableID = task.locator.normalizedIdentifier
        let known = try identities.owner(stableID: stableID)
        let named = try identities.canonicalUID(PDDConversationKey.make(locator: task.locator))
        let corroboratedNameOwner = owner == named ? owner : nil
        guard let proposedUID = task.resolvedUID ?? known ?? stableID.map({
            PDDConversationKey.make(locator: .init(domIdentifier: $0, nickname: task.locator.nickname))
        }) ?? corroboratedNameOwner else { return nil }
        let uid = try identities.canonicalUID(proposedUID)
        guard isAllowed(uid), known == nil || known == uid, owner == nil || owner == uid else { return nil }

        let proof = PDDAXRecipientVerification.reason(uid: uid, locator: task.locator,
            expectedAXMessageIDs: try identities.anchors(uid: uid), tree: tree)
        guard proof == "ax-conversation-id" || (proof == "ax-customer-message-id" && owner == uid) else { return nil }
        return uid
    }

    private func timeoutHandoffUID(task: PDDPendingDiscovery, in tree: PDDAXSemanticTree) throws -> String? {
        guard let uid = try timeoutTargetUID(task: task, in: tree),
              try timeoutBlocker(task: task, target: uid, tree: tree) == nil else { return nil }
        return uid
    }

    private func timeoutBlocker(task: PDDPendingDiscovery, target: String?, tree: PDDAXSemanticTree) throws -> String? {
        guard let uid = target else { return "original-chat-identity-unverified" }
        if PDDAXIncomingTransfer.unansweredHandoff(in: tree.rootSnapshot) != nil { return "incoming-handoff-readable" }
        let visible = PDDAXVisibleMessageEvidence.extract(root: tree.rootSnapshot)
        let actual = Set(visible.messages.filter { $0.sender == .customer }.map(\.id))
        let emptyTailID = PDDChatParser.emptyCustomerTailID(in: tree.rootSnapshot)
        // An existing transcript is safe only when it belongs to this customer.
        // New readable messages take the normal capture route.
        let history = Set(try chatStore.loadAXFirst(uid: uid).filter { $0.sender == .customer }.map(\.id))
        if !actual.isSubset(of: history) { return "new-readable-customer-message" }
        if let emptyTailID {
            if history.contains(emptyTailID) { return "tail-already-captured" }
            if unreadPreviewEmoji(for: task, in: tree) != nil { return "emoji-preview-readable" }
        } else {
            if visible.messages.last?.sender == .service { return "last-visible-message-is-service" }
        }
        if (try? PDDAXControlSelection.transferConversationTrigger(in: tree.nodes)) == nil { return "transfer-control-unavailable" }
        return nil
    }

    private func discoveryFromInbox(_ entry: PDDVerifiedCaptureInbox.Entry) -> AutoReplyDiscovery {
        let verified: ArraySlice<PDDChatMessage>
        if entry.firstUnreadCustomerID == nil, let cardID = entry.firstVerifiedProductCardID {
            verified = entry.messages.drop(while: { $0.id != cardID })
        } else {
            verified = entry.messages[...]
        }
        return .init(uid: entry.uid, hasUnreadEvidence: entry.unread, hasUncapturedCustomerMessages: true,
                     verifiedMessageIDs: Set(verified.filter { $0.sender == .customer }.map(\.id)))
    }

    private func discoverLive(saved: [PDDVerifiedCaptureInbox.Entry]) async throws -> [AutoReplyDiscovery] {
        latestVisibleConversations = nil
        var tree = try backend.readSemanticTree()
        func officialRows(in tree: PDDAXSemanticTree, rows: [PDDConversationRow<AXElementToken>])
            -> [PDDConversationRow<AXElementToken>] {
            rows.filter { row in
                PDDOfficialEscalation.isSupportTitle(row.visibleLabel)
                    && discoveryRowTexts(row.rowID, tree: tree).contains {
                        $0 == "官方" || $0.hasPrefix("消费者求助平台")
                    }
            }
        }
        var visibleRows = try PDDAXControlSelection.conversationRows(in: tree.nodes)
        var activeEscalation = PDDOfficialEscalation.verified(in: tree)
        if let activeEscalation { officialEscalations.append(activeEscalation) }
        var currentRow = try PDDAXControlSelection.currentConversationRow(in: tree.nodes)
        var inspectedOfficialRow = false
        if let row = officialRows(in: tree, rows: visibleRows).first(where: { row in
            row.rowID != currentRow?.rowID
                && (nextOfficialInspection[row.domIdentifier ?? row.visibleLabel] ?? .distantPast) <= now()
        }), !PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) {
            let key = row.domIdentifier ?? row.visibleLabel
            nextOfficialInspection[key] = now().addingTimeInterval(15)
            inspectedOfficialRow = true
            let priorNoticeIDs = PDDOfficialEscalation.paneNoticeIDs(in: tree)
            let account = PDDAXIncomingTransfer.currentAgent(in: tree.rootSnapshot)
            func match(_ snapshot: PDDAXSemanticTree) -> Bool {
                guard let candidate = PDDOfficialEscalation.verified(in: snapshot), candidate.account == account,
                      !priorNoticeIDs.contains(candidate.noticeID) else { return false }
                if let id = row.domIdentifier { return id == candidate.conversationID }
                return row.visibleLabel == candidate.nickname
            }
            do {
                tree = try await readAfterSelection(row, matches: match)
                activeEscalation = match(tree) ? PDDOfficialEscalation.verified(in: tree) : nil
                if let verified = activeEscalation {
                    officialEscalations.append(verified)
                } else {
                    flagOfficialReview(locator: .init(domIdentifier: row.domIdentifier, nickname: row.visibleLabel),
                        detail: "原会话、官方标识或通知未核对")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                flagOfficialReview(locator: .init(domIdentifier: row.domIdentifier, nickname: row.visibleLabel),
                    detail: error.localizedDescription)
                tree = try backend.readSemanticTree()
                activeEscalation = nil
            }
            // Keep ordinary unread discovery moving using freshly read AX
            // tokens, even when several official rows are waiting.
            visibleRows = try PDDAXControlSelection.conversationRows(in: tree.nodes)
            currentRow = try PDDAXControlSelection.currentConversationRow(in: tree.nodes)
        }
        let currentLocator = PDDConversationSnapshotLocator.current(in: tree.rootSnapshot)
        if activeEscalation == nil, let currentLocator,
           PDDOfficialEscalation.isSupportTitle(currentLocator.nickname),
           PDDOfficialEscalation.paneContainsNotice(in: tree),
           !PDDOfficialEscalation.paneNoticeIDs(in: tree).contains(where: {
               PDDOfficialEscalation.verified(in: tree, matchingNotice: $0) != nil
           }) {
            let key = currentLocator.normalizedIdentifier ?? currentLocator.nickname
            if (nextOfficialInspection[key] ?? .distantPast) <= now() {
                nextOfficialInspection[key] = now().addingTimeInterval(15)
                flagOfficialReview(locator: currentLocator, detail: "原会话、官方标识或通知未核对")
            }
        }
        recordFirstObservedMessages(in: tree)
        try refreshVisibleConversations(in: tree)
        var tasks = try discoveryStore.load()
        defer { captureTimeoutNeedsReview = tasks.contains(where: \.timeoutNeedsReview) }
        let originalTasks = tasks
        if !restoredPendingDiscovery {
            restoredPendingDiscovery = true
            for index in tasks.indices where tasks[index].attempts <= 3 || tasks[index].isOverdueForHandoff(at: now()) {
                tasks[index].nextAttemptAt = min(tasks[index].nextAttemptAt, now())
            }
        }
        let transferRows = PDDAXIncomingTransfer.pendingRows(in: tree)
        var unreadDetectionSucceeded = true
        let unreadRows: [PDDConversationRow<AXElementToken>]
        do { unreadRows = try await unreadEvidence.unreadRows(in: tree) }
        catch {
            guard !tasks.isEmpty else { throw error }
            unreadRows = []
            unreadDetectionSucceeded = false
            discoveryLog("discovery-unread-refresh-deferred", detail: error.localizedDescription)
        }
        var seen = Set<AXElementToken>()
        var officialRowIDs = Set(officialRows(in: tree, rows: visibleRows).map(\.rowID))
        if activeEscalation != nil, let currentRow { officialRowIDs.insert(currentRow.rowID) }
        let triggered = (transferRows + unreadRows).filter {
            !officialRowIDs.contains($0.rowID) && seen.insert($0.rowID).inserted
        }
        let parsed = visibleRows.filter { !officialRowIDs.contains($0.rowID) }
        seen = []
        let rows = (parsed + triggered).filter { seen.insert($0.rowID).inserted }.sorted {
            if $0.frame.minY != $1.frame.minY { return $0.frame.minY < $1.frame.minY }
            return $0.rowID.rawValue < $1.rowID.rawValue
        }
        var signals = try signalStore.load()
        var activeSignalKeys = Set<String>()
        for row in triggered {
            let locator = PDDConversationLocator(domIdentifier: row.domIdentifier, nickname: row.visibleLabel)
            let occurrence = rows.filter { $0.visibleLabel == row.visibleLabel }.firstIndex { $0.rowID == row.rowID } ?? 0
            let unread = unreadRows.contains { $0.rowID == row.rowID }
            let transferOnly = !unread && transferRows.contains { $0.rowID == row.rowID }
            let texts = discoveryRowTexts(row.rowID, tree: tree)
            let key = "\(locator.normalizedIdentifier ?? locator.normalizedNickname):\(occurrence):\(transferOnly ? "transfer" : "unread")"
            let material = texts.joined(separator: "\n")
            let signature = SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
            activeSignalKeys.insert(key)
            var old = signals[key]
            if transferOnly {
                let unreadKey = "\(locator.normalizedIdentifier ?? locator.normalizedNickname):\(occurrence):unread"
                if let previous = signals[unreadKey], previous.signature == signature, previous.handled {
                    old = previous
                    old?.active = true // Clearing the dot is not a second transfer.
                }
            }
            // A handled signal needs a fresh unread edge or changed preview to
            // select a background conversation again. Elapsed time is not evidence.
            let isolatedSignal = tasks.contains {
                $0.identityConflictAt != nil && $0.signalKey == key && $0.signalSignature == signature
            }
            let unchangedHandled = old?.active == true && old?.signature == signature
                && (old?.handled == true || isolatedSignal)
            signals[key] = .init(signature: signature, active: true, handled: unchangedHandled,
                handledAt: unchangedHandled ? old?.handledAt : nil)
            guard !unchangedHandled else { continue }
            let id = PDDPendingDiscoveryStore.retain(locator: locator, occurrence: occurrence,
                unread: true, at: now(), in: &tasks)
            if let index = tasks.firstIndex(where: { $0.id == id }) {
                if let previous = tasks[index].signalSignature,
                   previous != signature || old?.active == false {
                    tasks[index].signalRevision = (tasks[index].signalRevision ?? 0) + 1
                    tasks[index].attempts = 0
                    tasks[index].nextAttemptAt = now()
                    tasks[index].reopenedStalePane = nil
                    tasks[index].resetTimeoutChecks()
                }
                tasks[index].signalKey = key
                tasks[index].signalSignature = signature
                tasks[index].transferOnly = transferOnly
                tasks[index].previewTexts = texts
            }
            if !originalTasks.contains(where: { $0.id == id }) {
                discoveryLog("discovery-task-retained", detail: "task=\(id) source=\(transferOnly ? "transfer" : "unread") label=\(row.visibleLabel); retained before selection")
            }
        }
        for key in Array(signals.keys) where !activeSignalKeys.contains(key) {
            // A failed screenshot is unknown, not a cleared unread edge.
            if unreadDetectionSucceeded || key.hasSuffix(":transfer") { signals[key]?.active = false }
        }
        try signalStore.save(signals)
        // Persist the trigger before a click can clear Pinduoduo's unread dot.
        if tasks != originalTasks { try discoveryStore.save(tasks) }
        let savedByUID = Dictionary(uniqueKeysWithValues: saved.map { ($0.uid, $0) })
        let previousSignals = Dictionary(uniqueKeysWithValues: originalTasks.map { ($0.id, $0.signalSignature) })
        let discoveryTime = now()
        if let locator = try refreshedLocator(in: tree),
           let owner = verifiedActiveOwner(in: tree, locator: locator),
           isAllowed(owner) {
            let verified = verifiedCurrentMessageIDs(uid: owner, in: tree)
            for index in tasks.indices where tasks[index].identityConflictAt != nil
                || tasks[index].nextAttemptAt == .distantFuture {
                let task = tasks[index]
                guard !verified.isEmpty, task.timeoutHandoffAttemptedAt == nil,
                      selectedPendingRow(task, in: tree) != nil else { continue }
                // Isolated tasks retain their original resolved owner. An
                // exhausted unresolved task needs an original stable ID.
                if let expected = task.resolvedUID {
                    guard try identities.canonicalUID(expected) == owner else { continue }
                } else {
                    guard task.identityConflictAt == nil,
                          let stable = task.locator.normalizedIdentifier,
                          try identities.owner(stableID: stable) == owner else { continue }
                }
                if !task.observedCustomerIDs.isEmpty {
                    guard !verified.isDisjoint(with: task.observedCustomerIDs) else { continue }
                } else {
                    // Without a retained message anchor, require the original
                    // stable row identifier to be independently registered.
                    guard let stable = task.locator.normalizedIdentifier,
                          locator.normalizedIdentifier == stable,
                          try identities.owner(stableID: stable) == owner else { continue }
                }
                if task.identityConflictAt == nil {
                    guard !verified.isSubset(of: task.observedCustomerIDs),
                          PDDAXCaptureSurface.hasReadableMessages(in: tree) else { continue }
                }
                tasks[index].identityConflictAt = nil
                tasks[index].attempts = 1
                tasks[index].nextAttemptAt = discoveryTime
                tasks[index].previousPaneIDs = nil
                tasks[index].lastSelectionAt = nil
                tasks[index].reopenedStalePane = nil
                tasks[index].resetTimeoutChecks()
                discoveryLog("discovery-identity-reactivated", uid: owner,
                             detail: "task=\(task.id) expected-owner-proven")
            }
        }
        let reviewingTimeouts = tasks.indices.filter {
            tasks[$0].timeoutNeedsReview && tasks[$0].isOverdueForHandoff(at: discoveryTime)
        }
        let activeTimeoutRow = reviewingTimeouts.isEmpty ? nil : try PDDAXControlSelection.currentConversationRow(in: tree.nodes)
        let activeTimeoutEvidence = reviewingTimeouts.isEmpty ? nil : PDDAXVisibleMessageEvidence.extract(root: tree.rootSnapshot).fingerprint
        for index in reviewingTimeouts {
            let task = tasks[index]
            guard let row = pendingRow(task, in: rows) else { continue }
            let stableRowReturned = task.timeoutRowWasMissing == true && task.locator.normalizedIdentifier != nil
            let verifiedPaneChanged = activeTimeoutRow?.rowID == row.rowID
                && task.timeoutEvidence != activeTimeoutEvidence
                && ((try? timeoutTargetUID(task: task, in: tree)) ?? nil) != nil
            if stableRowReturned || verifiedPaneChanged { tasks[index].resetTimeoutChecks() }
        }
        if tasks != originalTasks { try discoveryStore.save(tasks) }
        let deadlineChecks = tasks.filter {
            $0.isOverdueForHandoff(at: discoveryTime)
                && ($0.nextTimeoutCheckAt ?? .distantPast) <= discoveryTime
        }
        let deadlineIDs = Set(deadlineChecks.map(\.id))
        for pending in deadlineChecks + tasks.filter({ !deadlineIDs.contains($0.id) && $0.nextAttemptAt <= discoveryTime })
        where pending.identityConflictAt == nil {
            guard let index = tasks.firstIndex(where: { $0.id == pending.id }) else { continue }
            let selected = try? PDDAXControlSelection.currentConversationRow(in: tree.nodes)
            if !deadlineIDs.contains(pending.id),
               let resolved = pending.resolvedUID, let uid = try? identities.canonicalUID(resolved),
               let entry = savedByUID[uid], !pending.observedCustomerIDs.isEmpty,
               pending.observedCustomerIDs.isSubset(of: Set(entry.messages.map(\.id))),
               previousSignals[pending.id] == .some(pending.signalSignature),
               pendingRow(pending, in: rows)?.rowID != selected?.rowID {
                continue
            }
            guard var row = pendingRow(pending, in: rows) else {
                if deadlineIDs.contains(pending.id) {
                    tasks[index].timeoutRowWasMissing = true
                    deferTimeoutCheck(&tasks[index], reason: "original-row-unavailable")
                }
                if pending.nextAttemptAt <= discoveryTime { tasks[index].nextAttemptAt = now().addingTimeInterval(15) }
                try discoveryStore.save(tasks)
                continue
            }
            var task = tasks.remove(at: index)
            task.previewTexts = discoveryRowTexts(row.rowID, tree: tree)
            let age = now().timeIntervalSince(task.firstSeenAt)
            let firstAttempt = task.attempts == 0
            let checkingTimeout = deadlineIDs.contains(task.id)
            if checkingTimeout, task.timeoutRowWasMissing == true {
                task.timeoutRowWasMissing = false
                task.timeoutProofEpoch = (task.timeoutProofEpoch ?? 0) + 1
            }
            if task.nextAttemptAt <= discoveryTime {
                task.attempts += 1
                let retryDelays: [TimeInterval] = [2, 4, 8, 15, 30, 30]
                task.nextAttemptAt = retryDelays.indices.contains(task.attempts - 1)
                    ? now().addingTimeInterval(retryDelays[task.attempts - 1]) : .distantFuture
            }
            tasks.append(task) // Fair retry order survives unread/list changes.
            try discoveryStore.save(tasks)
            // A healthy chat tree is sufficient. Optional Chromium exposure
            // recovery must never become a prerequisite for capture.
            if !PDDAXCaptureSurface.hasReadableMessages(in: tree), age >= 10 && (task.lastRefreshAt.map { now().timeIntervalSince($0) >= 10 } ?? true) {
                tasks[tasks.count - 1].lastRefreshAt = now()
                task.lastRefreshAt = now()
                try discoveryStore.save(tasks)
                do {
                    try backend.requestAccessibilityRefresh()
                    discoveryLog("discovery-AX-refresh-requested", detail: "task=\(task.id) age=\(Int(age))s")
                } catch {
                    discoveryLog("discovery-AX-refresh-deferred", detail: "task=\(task.id); request is optional; \(error.localizedDescription)")
                }
                do {
                    // Re-read even when the optional request is rejected. Only
                    // the actual tree determines whether capture can proceed.
                    tree = try backend.readSemanticTree()
                    recordFirstObservedMessages(in: tree)
                    try refreshVisibleConversations(in: tree)
                    let freshRows = (try? PDDAXControlSelection.conversationRows(in: tree.nodes)) ?? []
                    guard let fresh = pendingRow(task, in: freshRows) else {
                        if checkingTimeout {
                            tasks[tasks.count - 1].timeoutRowWasMissing = true
                            deferTimeoutCheck(&tasks[tasks.count - 1], reason: "original-row-unavailable-after-refresh")
                            try discoveryStore.save(tasks)
                        }
                        return []
                    }
                    row = fresh
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if checkingTimeout {
                        deferTimeoutCheck(&tasks[tasks.count - 1], reason: "ax-resample-failed")
                        try discoveryStore.save(tasks)
                    }
                    discoveryLog("discovery-AX-resample-deferred", detail: "task=\(task.id) \(error.localizedDescription)")
                    return []
                }
            }
            let active = try? PDDAXControlSelection.currentConversationRow(in: tree.nodes)
            let staleReadablePane = !firstAttempt && active?.rowID == row.rowID
                && task.reopenedStalePane != true && PDDAXCaptureSurface.hasReadableMessages(in: tree)
                && (try? discoverySelectionReady(task: task, tree: tree)) == false
            let reselect = firstAttempt || active?.rowID != row.rowID || staleReadablePane
            var previousPaneIDs = task.previousPaneIDs ?? []
            if reselect {
                if active?.rowID != row.rowID {
                    let previous = customerIDs(in: tree)
                    let expected = try identities.canonicalUID(task.resolvedUID
                        ?? identities.owner(stableID: task.locator.normalizedIdentifier)
                        ?? PDDConversationKey.make(locator: task.locator))
                    // A previous pane already independently proven to be the
                    // intended thread is usable once its row is also selected.
                    previousPaneIDs = (try? identities.owner(messageIDs: previous)) == expected ? [] : previous
                    tasks[tasks.count - 1].previousPaneIDs = previousPaneIDs
                }
                if staleReadablePane {
                    tasks[tasks.count - 1].reopenedStalePane = true
                }
                task.lastSelectionAt = now()
                tasks[tasks.count - 1].lastSelectionAt = now()
                try discoveryStore.save(tasks)
                do {
                    row = try pressConversationRow(row)
                    discoveryLog("discovery-row-selected", detail: "task=\(task.id) attempt=\(task.attempts) age=\(Int(age))s")
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    repeat {
                        try Task.checkCancellation()
                        tree = try backend.readSemanticTree()
                        recordFirstObservedMessages(in: tree)
                        if try discoverySelectionReady(task: task, tree: tree, excluding: previousPaneIDs) { break }
                        if ContinuousClock.now >= deadline { break }
                        try await Task.sleep(nanoseconds: 120_000_000)
                    } while true
                    try refreshVisibleConversations(in: tree)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if checkingTimeout {
                        deferTimeoutCheck(&tasks[tasks.count - 1], reason: "selection-or-pane-read-failed")
                        try discoveryStore.save(tasks)
                    }
                    throw error
                }
            }
            let current = try refreshedLocator(in: tree)
            let locator = current ?? PDDConversationLocator(domIdentifier: row.domIdentifier, nickname: row.visibleLabel)
            if checkingTimeout {
                let target = try? timeoutTargetUID(task: task, in: tree)
                if previousPaneIDs.isDisjoint(with: customerIDs(in: tree)),
                   let uid = try? timeoutHandoffUID(task: task, in: tree) {
                    timeoutHandoff = .init(taskID: task.id, uid: uid, locator: task.locator,
                        evidence: "\(task.timeoutProofEpoch ?? 0):" + PDDAXVisibleMessageEvidence.extract(root: tree.rootSnapshot).fingerprint,
                        signalKey: task.signalKey, signalSignature: task.signalSignature, signalRevision: task.signalRevision)
                    tasks[tasks.count - 1].nextTimeoutCheckAt = now().addingTimeInterval(15)
                    try discoveryStore.save(tasks)
                    return []
                }
                tasks[tasks.count - 1].timeoutRowWasMissing = false
                tasks[tasks.count - 1].timeoutEvidence = PDDAXVisibleMessageEvidence.extract(root: tree.rootSnapshot).fingerprint
                let reason = !previousPaneIDs.isDisjoint(with: customerIDs(in: tree))
                    ? "previous-pane-still-visible" : (try timeoutBlocker(task: task, target: target, tree: tree) ?? "transfer-recheck-required")
                if ["new-readable-customer-message", "emoji-preview-readable", "incoming-handoff-readable"].contains(reason) {
                    tasks[tasks.count - 1].nextTimeoutCheckAt = now().addingTimeInterval(15)
                } else {
                    deferTimeoutCheck(&tasks[tasks.count - 1], reason: reason)
                }
                try discoveryStore.save(tasks)
            }
            if !(try discoverySelectionReady(task: task, tree: tree, excluding: previousPaneIDs)) {
                let owners = try identities.evidenceOwners(messageIDs: customerIDs(in: tree), stableID: nil,
                    boundary: PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)?.identityBoundaryKey)
                recordCaptureDiagnostic(owners.count > 1 ? "conflicting-owner-evidence" : "selected-pane-mismatch",
                    task: task, tree: tree)
                noteSettling(key: task.id.uuidString, label: task.locator.nickname)
                discoveryLog("discovery-selected-chat-loading", detail: "task=\(task.id) expected=\(task.locator.nickname) observed=\(current?.nickname ?? "unknown") messages=\(customerIDs(in: tree).count); readiness not confirmed; task retained")
                return []
            }
            let expected = try task.resolvedUID.map { try identities.canonicalUID($0) }
            tasks[tasks.count - 1].previousPaneIDs = nil
            if let expected, let owner = verifiedActiveOwner(in: tree, locator: locator), owner != expected {
                let cardID = isAllowed(owner) ? try await verifiedOpenProductCard(uid: owner, locator: locator, in: tree) : nil
                let fresh = isAllowed(owner) && (cardID != nil || hasNewVisibleCustomer(uid: owner, in: tree))
                if fresh {
                    // The old unread trigger belongs to an unverified row. The
                    // new messages are independently proven by the active pane.
                    try stageVerifiedCapture(uid: owner, locator: locator, tree: tree, unread: false,
                        firstVerifiedProductCardID: cardID)
                    rememberLocator(locator, uid: owner)
                    discoveryLog("discovery-current-owner-captured", uid: owner, detail: "stale_task=\(task.id)")
                }
                try isolateDiscoveryIdentityConflict(task, in: &tasks, tree: tree)
                if fresh {
                    return [.init(uid: owner, hasUnreadEvidence: false, hasUncapturedCustomerMessages: true,
                                  freshVerifiedMessageIDs: verifiedCurrentMessageIDs(uid: owner, in: tree))]
                }
                return []
            }
            guard let uid = try resolveForDiscovery(in: tree, locator: locator, task: task) else {
                recordCaptureDiagnostic("identity-unresolved", task: task, tree: tree)
                noteSettling(key: task.id.uuidString, label: locator.nickname)
                return []
            }
            if let expected, expected != uid {
                try isolateDiscoveryIdentityConflict(task, in: &tasks, tree: tree)
                return []
            }
            let legacyUID = PDDCustomerIdentity.resolve(from: tree.rootSnapshot)
            guard isAllowed(uid) || legacyUID.map(isAllowed) == true else {
                recordCaptureDiagnostic("customer-not-allowed", task: task, tree: tree)
                return []
            }
            guard legacyUID != nil || isReadableChatSurface(tree) else {
                recordCaptureDiagnostic("message-surface-unreadable", task: task, tree: tree)
                return []
            }
            if PDDAXControlSelection.composerCandidates(in: tree.nodes).count != 1 {
                recordCaptureDiagnostic("verified-read-without-unique-composer", task: task, tree: tree)
            }
            tasks[tasks.count - 1].resolvedUID = uid
            tasks[tasks.count - 1].locator = locator
            tasks[tasks.count - 1].observedCustomerIDs.formUnion(customerIDs(in: tree))
            try discoveryStore.save(tasks)
            settlingSince.removeValue(forKey: task.id.uuidString)
            settlingAttention.remove(task.id.uuidString)
            unresolvedSnapshots.removeValue(forKey: task.id.uuidString)
            let recoveredEmoji = unreadPreviewEmoji(for: task, in: tree)
            let unreadPreviewTexts = task.requiresUnreadCapture && task.signalKey?.hasSuffix(":unread") == true
                ? Set(discoveryRowTexts(row.rowID, tree: tree, previewOnly: true)).intersection(task.previewTexts ?? [])
                : []
            try stageVerifiedCapture(uid: uid, locator: locator, tree: tree,
                unread: task.requiresUnreadCapture, recoveredEmoji: recoveredEmoji, unreadPreviewTexts: unreadPreviewTexts)
            rememberLocator(locator, uid: uid)
            if task.requiresUnreadCapture { unreadUIDs.insert(uid) }
            if let legacyUID, task.requiresUnreadCapture {
                conversationLabelByUID[legacyUID] = row.visibleLabel
                unreadUIDs.insert(legacyUID)
            }
            discoveryLog("discovery-task-identified", detail: "task=\(task.id) uid=\(uid); awaiting durable capture")
            return [.init(uid: uid, hasUnreadEvidence: task.requiresUnreadCapture,
                          hasUncapturedCustomerMessages: recoveredEmoji != nil || hasNewVisibleCustomer(uid: uid, in: tree),
                          freshVerifiedMessageIDs: verifiedCurrentMessageIDs(uid: uid, in: tree))]
        }

        if isReadableChatSurface(tree), let row = try PDDAXControlSelection.currentConversationRow(in: tree.nodes),
           !officialRowIDs.contains(row.rowID), activeEscalation == nil, !inspectedOfficialRow {
            guard !customerIDs(in: tree).isEmpty || PDDAXIncomingTransfer.unansweredHandoff(in: tree.rootSnapshot) != nil else {
                return [] // Merely opening an empty chat is not new work.
            }
            let locator = PDDConversationLocator(domIdentifier: row.domIdentifier, nickname: row.visibleLabel)
            // A pending row has its own retry schedule; do not busy-loop or reset its grace.
            let matchingTasks = tasks.filter { task in
                if let left = task.locator.normalizedIdentifier, let right = locator.normalizedIdentifier {
                    return left == right
                }
                // A visitor/mask compatibility hint must never suppress an
                // unrelated active customer's red-dot-free message check.
                return task.locator.normalizedNickname == locator.normalizedNickname
                    && pendingRow(task, in: rows)?.rowID == row.rowID
            }
            if matchingTasks.contains(where: { $0.identityConflictAt == nil }) {
                if let owner = verifiedActiveOwner(in: tree, locator: locator), isAllowed(owner) {
                    let verified = verifiedCurrentMessageIDs(uid: owner, in: tree)
                    if !verified.isEmpty {
                        return [.init(uid: owner, hasUnreadEvidence: false, hasUncapturedCustomerMessages: false,
                                      freshVerifiedMessageIDs: verified)]
                    }
                }
                return []
            }
            if !matchingTasks.isEmpty, verifiedActiveOwner(in: tree, locator: locator) == nil { return [] }
            guard let resolved = try resolveForDiscovery(in: tree, locator: locator) else {
                let id = PDDPendingDiscoveryStore.retain(locator: locator, occurrence: 0,
                    unread: false, at: now(), in: &tasks)
                if let index = tasks.firstIndex(where: { $0.id == id }) { tasks[index].attempts = max(tasks[index].attempts, 1) }
                try discoveryStore.save(tasks)
                noteSettling(key: id.uuidString, label: locator.nickname)
                return []
            }
            let uid = try identities.canonicalUID(resolved)
            guard isAllowed(uid) else { return [] }
            rememberLocator(locator, uid: uid)
            if let cardID = try await verifiedOpenProductCard(uid: uid, locator: locator, in: tree) {
                try stageVerifiedCapture(uid: uid, locator: locator, tree: tree, unread: false,
                    firstVerifiedProductCardID: cardID)
                discoveryLog("discovery-product-card-without-red-dot", uid: uid, detail: "message_id=\(cardID)")
                return [.init(uid: uid, hasUnreadEvidence: false, hasUncapturedCustomerMessages: true,
                              verifiedMessageIDs: [cardID], freshVerifiedMessageIDs: verifiedCurrentMessageIDs(uid: uid, in: tree))]
            }
            let fresh = hasNewVisibleCustomer(uid: uid, in: tree)
                || recoverableUnassignedTail(uid: uid, in: tree) != nil
            if fresh {
                try stageVerifiedCapture(uid: uid, locator: locator, tree: tree, unread: false)
                discoveryLog("visible-customer-message-without-red-dot", uid: uid)
            }
            return [.init(uid: uid, hasUnreadEvidence: false, hasUncapturedCustomerMessages: fresh,
                          freshVerifiedMessageIDs: verifiedCurrentMessageIDs(uid: uid, in: tree))]
        }
        return []
    }

    private func deferTimeoutCheck(_ task: inout PDDPendingDiscovery, reason: String) {
        task.deferTimeoutCheck(at: now())
        discoveryLog(task.timeoutNeedsReview ? "discovery-timeout-needs-review" : "discovery-timeout-handoff-deferred",
            uid: task.resolvedUID, detail: "task=\(task.id) check=\(task.timeoutChecks ?? 0) reason=\(reason)")
    }

    private func flagOfficialReview(locator: PDDConversationLocator, detail: String) {
        conversationDiagnostics.append(.init(uid: PDDConversationKey.make(locator: locator),
            kind: "official-escalation-needs-review", detail: detail))
    }

    func acknowledgeDiscoveryCapture(_ capture: AutoReplyCapture) throws {
        let ids = Set(capture.fullHistory.map(\.id))
        let receiptIDs = Set(try CustomerMessageReceipts(root: chatStore.rootDirectory).receipts(uid: capture.uid).keys)
        for entry in try captureInbox.entries() where try identities.canonicalUID(entry.uid) == capture.uid {
            guard Set(entry.messages.filter { $0.sender == .customer }.map(\.id)).isSubset(of: receiptIDs) else { continue }
            try captureInbox.acknowledge(uid: entry.uid, capturedIDs: ids)
        }
        let tasks = try discoveryStore.load()
        guard !tasks.isEmpty else { return }
        let capturedIDs = Set(capture.fullHistory.filter { $0.sender == .customer }.map(\.id))
        let retained = tasks.filter { task in
            guard let resolved = task.resolvedUID,
                  resolved == capture.uid || (try? identities.canonicalUID(resolved)) == capture.uid else { return true }
            guard task.observedCustomerIDs.isSubset(of: capturedIDs) else { return true }
            // Identifying the chat or reading its old history is not proof
            // that the unread customer message has been captured.
            if task.requiresUnreadCapture && capture.batch == nil {
                let handledTransfer = handledHandoffsByUID[capture.uid] != nil
                    && (task.transferOnly == true || task.signalKey == nil
                        || (task.previewTexts ?? []).contains { PDDAXIncomingTransfer.recipient($0) != nil })
                let latest = capture.fullHistory.last
                let previewMatches = latest.map { message in
                    let content = PDDOCRNormalizer.normalize(message.content)
                    return !content.isEmpty && (task.previewTexts ?? []).contains {
                        PDDOCRNormalizer.normalize($0) == content
                    }
                } ?? false
                let receipts = (try? CustomerMessageReceipts(root: chatStore.rootDirectory).receipts(uid: capture.uid)) ?? [:]
                let customerIDs = task.observedCustomerIDs
                let allCaptured = !customerIDs.isEmpty && customerIDs.allSatisfy { receipts[$0] != nil }
                // A handled transfer or an exact preview of an already replied
                // thread is positive no-work evidence. Partial/empty reads stay pending.
                return !(handledTransfer || (latest?.sender == .service && previewMatches && allCaptured))
            }
            return capture.batch == nil && (task.observedCustomerIDs.isEmpty
                || !task.observedCustomerIDs.isSubset(of: capturedIDs))
        }
        try releaseDiscoveryTasks(tasks, keeping: retained, uid: capture.uid,
            step: capture.batch == nil ? "discovery-inspection-no-work" : "discovery-capture-confirmed")
    }

    func acknowledgeOmittedDiscovery(uid: String, messageIDs: Set<String>) throws {
        for entry in try captureInbox.entries() where try identities.canonicalUID(entry.uid) == uid {
            let customerIDs = Set(entry.messages.filter { $0.sender == .customer }.map(\.id))
            guard customerIDs.isSubset(of: messageIDs) else { continue }
            try captureInbox.acknowledge(uid: entry.uid, capturedIDs: Set(entry.messages.map(\.id)))
        }
        let tasks = try discoveryStore.load()
        let retained = tasks.filter { task in
            guard let resolved = task.resolvedUID,
                  resolved == uid || (try? identities.canonicalUID(resolved)) == uid else { return true }
            return !task.observedCustomerIDs.isSubset(of: messageIDs)
        }
        try releaseDiscoveryTasks(tasks, keeping: retained, uid: uid, step: "discovery-capture-omitted")
        unreadUIDs.remove(uid)
    }

    private func releaseDiscoveryTasks(_ tasks: [PDDPendingDiscovery], keeping retained: [PDDPendingDiscovery],
                                       uid: String, step: String) throws {
        guard retained != tasks else { return }
        // Save signal disposition first, so an unchanged signal cannot reopen the chat.
        for task in tasks where task.identityConflictAt == nil && !retained.contains(where: { $0.id == task.id }) {
            try signalStore.finish(task, at: now())
        }
        try discoveryStore.save(retained)
        captureTimeoutNeedsReview = retained.contains(where: \.timeoutNeedsReview)
        for task in tasks where !retained.contains(where: { $0.id == task.id }) {
            settlingSince.removeValue(forKey: task.id.uuidString)
            settlingAttention.remove(task.id.uuidString)
            unresolvedSnapshots.removeValue(forKey: task.id.uuidString)
            let legacyKey = "locator:\(task.locator.normalizedIdentifier ?? task.locator.normalizedNickname)"
            settlingSince.removeValue(forKey: legacyKey)
            settlingAttention.remove(legacyKey)
            unresolvedSnapshots.removeValue(forKey: legacyKey)
            discoveryLog(step, uid: uid, detail: "task=\(task.id); pending trigger released")
        }
    }

    private func isolateDiscoveryIdentityConflict(_ task: PDDPendingDiscovery, in tasks: inout [PDDPendingDiscovery],
                                                   tree: PDDAXSemanticTree) throws {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else { return }
        recordCaptureDiagnostic("resolved-owner-changed", task: task, tree: tree)
        tasks[index].identityConflictAt = now()
        try discoveryStore.save(tasks)
        try signalStore.finish(task, at: now())
        conversationDiagnostics.append(.init(uid: task.resolvedUID ?? "identity-pending",
            kind: "conversation-identity-attention",
            detail: "会话身份与原任务不同；已保留原任务，等待新证据或人工核对"))
        discoveryLog("discovery-task-identity-isolated", detail: "task=\(task.id); unchanged evidence will not reopen chat")
    }

    private func recordCaptureDiagnostic(_ reason: String, task: PDDPendingDiscovery?, tree: PDDAXSemanticTree) {
        let key = "\(task?.id.uuidString ?? "visible"):\(reason)"
        let date = now()
        guard diagnosticRecordedAt[key].map({ date.timeIntervalSince($0) >= 30 }) ?? true else { return }
        diagnosticRecordedAt[key] = date
        let record = PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)
        let owners = (try? identities.evidenceOwners(messageIDs: customerIDs(in: tree),
            stableID: (try? refreshedLocator(in: tree))?.normalizedIdentifier,
            boundary: record?.identityBoundaryKey)) ?? []
        let diagnostic = PDDAXCaptureDiagnostic(reason: reason, task: task, tree: tree,
            ownerCandidates: owners, at: date)
        do {
            let path = try diagnostic.save(root: chatStore.rootDirectory)
            discoveryLog("capture-readiness-diagnostic", detail:
                "reason=\(reason) task=\(task?.id.uuidString ?? "visible") owners=\(owners.sorted().joined(separator: ",")) composer_candidates=\(diagnostic.composerCandidateCount) readable_messages=\(diagnostic.readableMessagePane) customer_ids=\(diagnostic.messageIDs.count) snapshot=\(path.path); no submission from diagnostic")
        } catch {
            // Diagnostic I/O must never become another capture prerequisite.
            discoveryLog("capture-diagnostic-write-deferred", detail: error.localizedDescription)
        }
    }

    private func recordFirstObservedMessages(in tree: PDDAXSemanticTree) {
        let date = now()
        let parsed = PDDAXVisibleMessageEvidence.extract(root: tree.rootSnapshot, capturedAt: date)
        var messages: [String: PDDChatMessage] = [:]
        for message in parsed.messages where message.sender == .customer { messages[message.id] = message }
        let ids = customerIDs(in: tree)
        let unobserved = ids.subtracting(observedAXMessageIDs)
        let readable = Set(messages.keys).subtracting(observedAXPayloadIDs).intersection(ids)
        let changed = unobserved.union(readable)
        guard !changed.isEmpty else { return }
        do {
            let unassigned = try identities.unownedMessageIDs(in: changed)
            for id in unassigned {
                try captureInbox.observeUnassigned(messageID: id, message: messages[id], at: date)
            }
            observedAXPayloadIDs.formUnion(readable)
            observedAXMessageIDs.formUnion(ids)
            for id in unobserved.sorted() {
                discoveryLog("ax-customer-message-first-observed", detail:
                    "message_id=\(id) observed_at_ms=\(Int(date.timeIntervalSince1970 * 1000)) unassigned_durable=\(unassigned.contains(id) && PDDChatParser.nativeMessageMilliseconds(id) != nil); first AX observation in this runtime")
            }
        } catch {
            // The unread task still retains its trigger. Retry durable evidence
            // on the next AX read if the filesystem was unavailable.
            discoveryLog("discovery-unassigned-evidence-write-deferred", detail: error.localizedDescription)
        }
    }

    private func discoverySelectionReady(task: PDDPendingDiscovery, tree: PDDAXSemanticTree,
                                         excluding previousPaneIDs: Set<String> = []) throws -> Bool {
        guard rowAndPaneLabelsAgree(in: tree) else { return false }
        if let current = try refreshedLocator(in: tree), !pendingLocatorMatches(task.locator, current) { return false }
        if let semantic = try PDDAXControlSelection.currentConversationRow(in: tree.nodes),
           !pendingLocatorMatches(task.locator, .init(domIdentifier: semantic.domIdentifier, nickname: semantic.visibleLabel)) { return false }
        // Selected CSS can update before the message pane. Old messages belonging
        // to a different known customer must not be rebound to the new selection.
        let actual = customerIDs(in: tree)
        guard previousPaneIDs.isDisjoint(with: actual) else { return false }
        let owners = try identities.evidenceOwners(messageIDs: actual, stableID: nil,
            boundary: PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)?.identityBoundaryKey)
        if owners.count > 1 {
            // The reconciliation operation has its own restrictions on owner
            // anchors and rejects contradictory established identities.
            guard selectedPendingRow(task, in: tree) != nil, hasSingleActiveChat(tree),
                  (try? knownConversationUID(in: tree)) != nil else { return false }
            return try discoverySelectionReady(task: task, tree: tree, excluding: previousPaneIDs)
        }
        if let owner = owners.first,
           let prior = conversationLocatorsByUID[owner],
           !pendingLocatorMatches(task.locator, prior) {
            let expected = try identities.canonicalUID(task.resolvedUID ?? PDDConversationKey.make(locator: task.locator))
            let anchors = try identities.anchors(uid: expected)
            guard expected == owner, !actual.isDisjoint(with: anchors),
                  selectedPendingRow(task, in: tree) != nil else { return false }
        }
        return PDDAXCaptureSurface.hasReadableMessages(in: tree)
            || (isReadableChatSurface(tree) && PDDChatParser.emptyCustomerTailID(in: tree.rootSnapshot) != nil)
            || PDDAXIncomingTransfer.unansweredHandoff(in: tree.rootSnapshot) != nil
            || PDDCustomerIdentity.resolve(from: tree.rootSnapshot) != nil
    }

    private func rowAndPaneLabelsAgree(in tree: PDDAXSemanticTree) -> Bool {
        guard let row = try? refreshedLocator(in: tree),
              let header = PDDConversationSnapshotLocator.paneNickname(in: tree.rootSnapshot) else { return true }
        return row.couldBeSameDisplayedCustomer(as: .init(nickname: header))
    }

    private func stageVerifiedCapture(uid: String, locator: PDDConversationLocator,
                                      tree: PDDAXSemanticTree, unread: Bool,
                                      recoveredEmoji: PDDChatMessage? = nil,
                                      firstVerifiedProductCardID: String? = nil,
                                      unreadPreviewTexts: Set<String> = []) throws {
        let evidence = PDDAXVisibleMessageEvidence.extract(root: tree.rootSnapshot, capturedAt: now())
        let actual = customerIDs(in: tree)
        let owner = try identities.owner(messageIDs: actual, stableID: locator.normalizedIdentifier,
            boundary: PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)?.identityBoundaryKey)
        guard owner == nil || owner == uid, rowAndPaneLabelsAgree(in: tree) else { return }
        let recoveredPayload = recoverableUnassignedTail(uid: uid, in: tree)
        guard PDDAXCaptureSurface.hasReadableMessages(in: tree)
            || recoveredEmoji != nil
            || recoveredPayload != nil
            || PDDAXIncomingTransfer.unansweredHandoff(in: tree.rootSnapshot) != nil else { return }
        // The caller already resolved identity. Recheck contradictions before saving.
        guard recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: actual, in: tree) != nil
            || (owner == uid && PDDAXRecipientVerification.reason(uid: uid, locator: locator,
                 expectedAXMessageIDs: actual, tree: tree) != nil) else { return }
        var messages = evidence.messages
        if let recoveredEmoji { messages.append(recoveredEmoji) }
        if let prior = recoveredPayload, !messages.contains(where: { $0.id == prior.id }) {
            messages.append(prior)
        }
        let matchingPreview = messages.filter { message in
            message.sender == .customer
                && unreadPreviewTexts.contains(message.content.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var verifiedUnreadID = recoveredEmoji?.id
        if verifiedUnreadID == nil, matchingPreview.count == 1, let match = matchingPreview.first,
           messages.last?.id == match.id {
            if match.kind != .image && match.kind != .video {
                let image = messages.dropLast().last
                if let image, image.sender == .customer, image.kind == .image,
                   PDDChatParser.imageCaptionID(imageID: image.id, caption: match.content) == match.id {
                    verifiedUnreadID = image.id
                } else {
                    verifiedUnreadID = match.id
                }
            } else if let marker = PDDChatParser.nativeMessageMilliseconds(match.id),
                      let service = messages.last(where: { $0.sender == .service }),
                      let serviceMarker = PDDChatParser.nativeMessageMilliseconds(service.id),
                      serviceMarker < marker {
                // A generic media label can match an old thumbnail while the new
                // message is loading. Require an accompanying native turn boundary.
                verifiedUnreadID = match.id
            }
        }
        try captureInbox.stage(uid: uid, locator: locator, messages: messages,
            snapshot: tree.rootSnapshot, unread: unread, at: now(),
            firstVerifiedProductCardID: firstVerifiedProductCardID, verifiedUnreadMessageID: verifiedUnreadID)
        do {
            try captureInbox.finishUnassigned(messageIDs: Set(messages.filter { $0.sender == .customer }.map(\.id)))
        } catch {
            discoveryLog("discovery-unassigned-evidence-cleanup-deferred", uid: uid, detail: error.localizedDescription)
        }
        if let recoveredEmoji {
            discoveryLog("discovery-emoji-preview-captured", uid: uid, detail: "message_id=\(recoveredEmoji.id)")
        }
        discoveryLog("discovery-message-content-staged", uid: uid,
            detail: "message_ids=\(messages.filter { $0.sender == .customer }.map(\.id).joined(separator: ",")); durable=true submitted=false")
    }

    private func selectedPendingRow(_ task: PDDPendingDiscovery, in tree: PDDAXSemanticTree) -> PDDConversationRow<AXElementToken>? {
        guard let selected = try? PDDAXControlSelection.currentConversationRow(in: tree.nodes),
              let rows = try? PDDAXControlSelection.conversationRows(in: tree.nodes) else { return nil }
        let ordered = rows.sorted { ($0.frame.minY, $0.rowID.rawValue) < ($1.frame.minY, $1.rowID.rawValue) }
        return pendingRow(task, in: ordered)?.rowID == selected.rowID ? selected : nil
    }

    private func unreadPreviewEmoji(for task: PDDPendingDiscovery, in tree: PDDAXSemanticTree) -> PDDChatMessage? {
        guard task.requiresUnreadCapture, task.signalKey?.hasSuffix(":unread") == true,
              let id = PDDChatParser.emptyCustomerTailID(in: tree.rootSnapshot),
              let row = selectedPendingRow(task, in: tree) else { return nil }
        let preview = Set(discoveryRowTexts(row.rowID, tree: tree, previewOnly: true))
        guard preview.count == 1, let content = preview.first,
              task.previewTexts?.contains(content) == true, PDDChatParser.isEmojiPreview(content) else { return nil }
        return .init(id: id, sender: .customer, content: content, displayTime: nil,
            kind: .text, capturedAt: now(), fromEmojiPreview: true)
    }

    private func discoveryRowTexts(_ row: AXElementToken, tree: PDDAXSemanticTree, previewOnly: Bool = false) -> [String] {
        let children = Dictionary(grouping: tree.nodes, by: \.parentID)
        func visit(_ id: AXElementToken, inPreview: Bool = false) -> [String] {
            (children[id] ?? []).flatMap { node -> [String] in
                if node.domClasses.contains(where: { $0.contains("nickname") }) { return [] }
                let inPreview = inPreview || node.domClasses.contains("chat-message-content")
                let emojiLabel = PDDChatParser.isInlineEmoji(role: node.role, classes: node.domClasses)
                    ? node.accessibilityDescription : nil
                let texts = [node.value, node.title, emojiLabel].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && !$0.contains("秒后超时") }
                return (previewOnly && !inPreview ? [] : texts) + visit(node.id, inPreview: inPreview)
            }
        }
        return visit(row)
    }

    private func hasNewVisibleCustomer(uid: String, in tree: PDDAXSemanticTree) -> Bool {
        let known = Set(((try? chatStore.loadAXFirst(uid: uid)) ?? []).map(\.id))
        return baselinedUIDs.contains(uid) && PDDAXVisibleMessageEvidence.extract(root: tree.rootSnapshot)
            .messages.contains { $0.sender == .customer && $0.fromProductCard != true && !known.contains($0.id) }
    }

    private func recoverableUnassignedTail(uid: String, in tree: PDDAXSemanticTree) -> PDDChatMessage? {
        // The current proven chat must still contain the exact native ID.
        // Recover only the earlier readable payload of that ID. Media uses
        // its ordinary verified attachment path.
        guard let id = PDDChatParser.emptyCustomerTailID(in: tree.rootSnapshot),
              let prior = try? captureInbox.unassignedEvidence(messageID: id)?.message,
              prior.sender == .customer, prior.id == id,
              prior.kind == .text || prior.kind == .link,
              verifiedCurrentMessageIDs(uid: uid, in: tree).contains(id) else { return nil }
        return prior
    }

    private func verifiedOpenProductCard(
        uid: String, locator: PDDConversationLocator, in tree: PDDAXSemanticTree
    ) async throws -> String? {
        let visible = PDDAXVisibleMessageEvidence.extract(root: tree.rootSnapshot).messages
        let afterService = visible.dropFirst((visible.lastIndex { $0.sender == .service } ?? -1) + 1)
        let cards = afterService.filter { $0.fromProductCard == true }
        guard !cards.isEmpty, PDDAXCaptureSurface.hasReadableMessages(in: tree), hasSingleActiveChat(tree),
              PDDAXIncomingTransfer.unansweredHandoff(in: tree.rootSnapshot) == nil else { return nil }
        let history = try chatStore.loadAXFirst(uid: uid)
        let historyCustomerIDs = Set(history.filter { $0.sender == .customer }.map(\.id))
        guard PDDAXRecipientVerification.reason(uid: uid, locator: locator,
            expectedAXMessageIDs: historyCustomerIDs, tree: tree) != nil else { return nil }

        let receipts = try CustomerMessageReceipts(root: chatStore.rootDirectory).receipts(uid: uid)
        let closed = try await CustomerTransferPolicyStore.shared.closedMessageIDs(root: chatStore.rootDirectory, uid: uid)
        let stagedIDs = Set(try captureInbox.load(uid: uid)?.messages.map(\.id) ?? [])
        let excluded = historyCustomerIDs.union(receipts.keys).union(closed).union(stagedIDs)
        let serviceIDs = Set((history + visible).filter { $0.sender == .service }.map(\.id))
            .union(knownServiceIDsByUID[uid] ?? [])
        let latestService = serviceIDs.compactMap(PDDChatParser.nativeMessageMilliseconds).max() ?? 0
        let date = now()
        let baselined = baselinedUIDs.contains(uid)
        return cards.first { card in
            guard !excluded.contains(card.id), let milliseconds = PDDChatParser.nativeMessageMilliseconds(card.id),
                  milliseconds > latestService else { return false }
            let nativeDate = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
            let age = date.timeIntervalSince(nativeDate)
            return age >= 0 && (baselined || age <= 180)
        }?.id
    }

    private func pendingRow(_ task: PDDPendingDiscovery, in rows: [PDDConversationRow<AXElementToken>]) -> PDDConversationRow<AXElementToken>? {
        if let id = task.locator.normalizedIdentifier {
            return rows.first { $0.domIdentifier == id }
        }
        let exact = rows.filter { $0.visibleLabel.trimmingCharacters(in: .whitespacesAndNewlines) == task.locator.normalizedNickname }
        if exact.indices.contains(task.occurrence) { return exact[task.occurrence] }
        let compatible = rows.filter { pendingLocatorMatches(task.locator, .init(domIdentifier: $0.domIdentifier, nickname: $0.visibleLabel)) }
        return compatible.count == 1 ? compatible[0] : nil
    }

    private func pendingLocatorMatches(_ left: PDDConversationLocator, _ right: PDDConversationLocator) -> Bool {
        if let l = left.normalizedIdentifier, let r = right.normalizedIdentifier { return l == r }
        return left.couldBeSameDisplayedCustomer(as: right)
    }

    private func discoveryLog(_ kind: String, uid: String? = nil, detail: String = "") {
        AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid, step: kind, detail: detail)
    }

    func openAndResolve(uid: String) async throws -> PDDAXSemanticTree {
        try await openAndResolve(uid: uid, expectedCustomerMessageIDs: [])
    }

    func openAndResolve(
        uid: String,
        expectedCustomerMessageIDs: Set<String>
    ) async throws -> PDDAXSemanticTree {
        guard isAllowed(uid) else { throw PDDAXConversationDriverError.uidNotAllowed(uid) }
        var tree = try backend.readSemanticTree()
        recordFirstObservedMessages(in: tree)
        // Reconcile a proven split before checking expected target ownership.
        // This never presses a control or relies on a nickname alone.
        _ = try? knownConversationUID(in: tree)
        let canonical = try identities.canonicalUID(uid)
        if canonical != uid { throw PDDAXConversationDriverError.identityRedirect(uid, canonical) }
        if let owner = try identities.owner(messageIDs: expectedCustomerMessageIDs.filter { !$0.hasPrefix(FrozenCustomerBatch.incomingHandoffPrefix) },
            boundary: expectedCustomerMessageIDs.first { $0.hasPrefix(FrozenCustomerBatch.incomingHandoffPrefix) }.map { String($0.dropFirst(FrozenCustomerBatch.incomingHandoffPrefix.count)) }), owner != uid {
            throw PDDAXConversationDriverError.identityRedirect(uid, owner)
        }
        if PDDCustomerIdentity.resolve(from: tree.rootSnapshot) == uid { return tree }
        if uid.hasPrefix("PDD-"), let locator = conversationLocatorsByUID[uid] {
            if let reason = recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: expectedCustomerMessageIDs, in: tree),
               isReadableChatSurface(tree) {
                logRecipientVerification(uid: uid, reason: reason, tree: tree)
                return tree
            }
            let rows = try PDDAXControlSelection.conversationRows(in: tree.nodes)
            let identifierMatch = locator.domIdentifier.flatMap { identifier in
                rows.first { $0.domIdentifier == identifier }
            }
            let nicknameMatches = rows.filter {
                normalizedNickname($0.visibleLabel) == locator.normalizedNickname
            }
            if let identifierMatch {
                _ = try pressConversationRow(identifierMatch)
                let observation = try await waitForRecipient(uid: uid, expected: expectedCustomerMessageIDs, previous: tree)
                tree = observation.tree
                if !observation.previousPaneStillVisible,
                   let reason = recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: expectedCustomerMessageIDs, in: tree),
                   isReadableChatSurface(tree) {
                    logRecipientVerification(uid: uid, reason: reason, tree: tree, afterSelection: true)
                    return tree
                }
            }

            let nicknameCandidates = nicknameMatches
            if nicknameMatches.count > 1 {
                conversationDiagnostics.append(.init(
                    uid: uid,
                    kind: "conversation-nickname-ambiguous",
                    detail: "昵称 \(locator.normalizedNickname) 匹配到 \(nicknameMatches.count) 个会话，按 AX 身份逐一核对"
                ))
            }
            for (position, candidate) in nicknameCandidates.enumerated() {
                // AX element tokens are rebuilt after every tree read. Resolve
                // the row again instead of pressing a token from the old list.
                let refreshedRows = try PDDAXControlSelection.conversationRows(in: tree.nodes)
                let refreshedMatches = refreshedRows.filter {
                    normalizedNickname($0.visibleLabel) == locator.normalizedNickname
                }
                let exactRow = candidate.domIdentifier.flatMap { identifier in
                    refreshedRows.first { $0.domIdentifier == identifier }
                }
                guard var selected = exactRow ?? (refreshedMatches.indices.contains(position) ? refreshedMatches[position] : nil)
                else { continue }
                selected = try pressConversationRow(selected)
                let observation = try await waitForRecipient(uid: uid, expected: expectedCustomerMessageIDs, previous: tree)
                tree = observation.tree
                guard !observation.previousPaneStillVisible else { continue }
                // An expired row identifier can refresh only when actual
                // customer-message evidence independently identifies the chat.
                let previousLocator = conversationLocatorsByUID[uid]
                if let refreshed = selected.domIdentifier, refreshed != locator.domIdentifier,
                   containsTargetMessage(expectedCustomerMessageIDs, uid: uid, in: tree.rootSnapshot) {
                    conversationLocatorsByUID[uid]?.domIdentifier = refreshed
                }
                if let reason = recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: expectedCustomerMessageIDs, in: tree),
                   isReadableChatSurface(tree) {
                    logRecipientVerification(uid: uid, reason: reason, tree: tree, afterSelection: true)
                    if let refreshed = selected.domIdentifier,
                       refreshed != locator.domIdentifier {
                        conversationLocatorsByUID[uid]?.domIdentifier = refreshed
                        conversationDiagnostics.append(.init(
                            uid: uid,
                            kind: "conversation-identifier-refreshed",
                            detail: "旧 identifier 已失效，已通过昵称和目标消息重新定位并刷新"
                        ))
                    }
                    return tree
                }
                conversationLocatorsByUID[uid] = previousLocator
            }
            if !expectedCustomerMessageIDs.isEmpty {
                throw PDDAXConversationDriverError.nicknameCandidatesExhausted(uid)
            }
            throw PDDAXConversationDriverError.uidNotFound(uid)
        }
        var visitedRowIDs = Set<AXElementToken>()
        while true {
            let rows = try PDDAXControlSelection.conversationRows(in: tree.nodes)
            let targetLabel = conversationLabelByUID[uid]
            guard let row = rows.first(where: { candidate in
                (targetLabel == nil || candidate.visibleLabel == targetLabel)
                    && visitedRowIDs.insert(candidate.rowID).inserted
            }) else { break }
            _ = try pressConversationRow(row)
            let observation = try await waitForRecipient(uid: uid, expected: expectedCustomerMessageIDs, previous: tree)
            tree = observation.tree
            if !observation.previousPaneStillVisible,
               PDDCustomerIdentity.resolve(from: tree.rootSnapshot) == uid { return tree }
        }
        throw PDDAXConversationDriverError.uidNotFound(uid)
    }

    func openExactForTransferVerification(uid: String, expectedCustomerMessageIDs: Set<String>,
                                          lease: UIOperationLease) async throws -> PDDAXSemanticTree? {
        guard isAllowed(uid), try identities.canonicalUID(uid) == uid, lease.uid == uid else { return nil }
        try Task.checkCancellation()
        try lease.validate()
        let previous = try backend.readSemanticTree()
        guard !PDDAXControlSelection.isTransferDialogVisible(in: previous.nodes) else { return nil }
        let storedIdentifier = conversationLocatorsByUID[uid]?.normalizedIdentifier
        let rows = (try? PDDAXControlSelection.conversationRows(in: previous.nodes)) ?? []
        let matches = rows.filter { row in
            guard let identifier = row.domIdentifier else { return false }
            if let storedIdentifier { return identifier == storedIdentifier }
            return uid.hasPrefix("PDD-ID-") && PDDConversationKey.make(
                locator: .init(domIdentifier: identifier, nickname: row.visibleLabel)) == uid
        }
        guard matches.count == 1, let row = matches.first else { return nil }
        try lease.validate()
        try backend.performPress(row.rowID)
        let observed = try await waitForRecipient(uid: uid, expected: expectedCustomerMessageIDs, previous: previous)
        try lease.validate()
        guard !observed.previousPaneStillVisible, isReadableChatSurface(observed.tree),
              let proof = recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: expectedCustomerMessageIDs, in: observed.tree),
              ["ax-conversation-id", "ax-customer-message-id", "ax-customer-id", "ax-incoming-transfer-identity"].contains(proof)
        else { return nil }
        return observed.tree
    }

    /// Selection is safe to repeat; Send and transfer commits never use this.
    /// Retry once only after obtaining new AX tokens and an unambiguous row.
    private func pressConversationRow(_ row: PDDConversationRow<AXElementToken>) throws -> PDDConversationRow<AXElementToken> {
        do {
            try backend.performPress(row.rowID)
            return row
        } catch let error as PDDAXBackendError {
            switch error {
            case .staleElement, .actionFailed(.invalidUIElement), .actionFailed(.cannotComplete): break
            default: throw error
            }
            try Task.checkCancellation()
            let fresh = try backend.readSemanticTree()
            let rows = try PDDAXControlSelection.conversationRows(in: fresh.nodes)
            let matches = rows.filter { candidate in
                if let identifier = row.domIdentifier { return candidate.domIdentifier == identifier }
                return normalizedNickname(candidate.visibleLabel) == normalizedNickname(row.visibleLabel)
            }
            guard matches.count == 1, let selected = matches.first else { throw error }
            discoveryLog("conversation-row-press-retry", detail: "fresh AX row; bounded retry=1")
            try backend.performPress(selected.rowID)
            return selected
        }
    }

    private func waitForRecipient(uid: String, expected: Set<String>, previous: PDDAXSemanticTree)
        async throws -> (tree: PDDAXSemanticTree, previousPaneStillVisible: Bool) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let previousIDs = customerIDs(in: previous).filter { $0.hasPrefix("middlePanel_list_") }
        let previousUID = PDDCustomerIdentity.resolve(from: previous.rootSnapshot)
        let previousProof = recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: expected, in: previous)
        var tree = try backend.readSemanticTree()
        var loggedSettling = false
        while true {
            try Task.checkCancellation()
            recordFirstObservedMessages(in: tree)
            let proof = recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: expected, in: tree)
            let currentUID = PDDCustomerIdentity.resolve(from: tree.rootSnapshot)
            let showsPreviousPane = previousProof == nil && (
                !previousIDs.isDisjoint(with: customerIDs(in: tree))
                || (previousUID != nil && previousUID == currentUID && currentUID != uid)
            )
            // A row press can leave the earlier chat readable while the new
            // pane loads. A genuinely different, loaded candidate can move on.
            if showsPreviousPane && !loggedSettling {
                loggedSettling = true
                AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid, step: "reply-target-ax-settling",
                    detail: "Previous message pane still visible after selecting conversation")
            }
            let readable = PDDAXCaptureSurface.hasReadableMessages(in: tree)
                || currentUID != nil
                || PDDAXIncomingTransfer.unansweredHandoff(in: tree.rootSnapshot) != nil
                || proof == "ax-conversation-id" || (!expected.isEmpty && proof != nil)
            if !showsPreviousPane && readable {
                if !uid.hasPrefix("PDD-"), let currentUID, currentUID != uid {
                    // Native customer IDs directly distinguish two loaded
                    // candidates; the next row may be checked immediately.
                    return (tree, false)
                }
                let expectedNativeAnchor = expected.contains { $0.hasPrefix("middlePanel_list_") }
                // A weak nickname match may be legitimate after the target
                // message scrolls away, but first allow the native anchor
                // time to appear. Stronger independent proofs can proceed.
                if let proof, proof != "ax-unique-active-conversation" || !expectedNativeAnchor {
                    return (tree, false)
                }
                // A refreshed conversation identifier may be accepted by the
                // caller only after matching an expected message anchor.
                if !expected.isEmpty, containsTargetMessage(expected, uid: uid, in: tree.rootSnapshot),
                   hasSingleActiveChat(tree) { return (tree, false) }
                // Advance to another nickname candidate only after establishing
                // that this is a different thread. Partial panes keep settling.
                if let locator = try refreshedLocator(in: tree),
                   let owner = verifiedActiveOwner(in: tree, locator: locator), owner != uid {
                    logRecipientRejection(uid: uid, reason: "different-verified-owner", expected: expected, tree: tree)
                    return (tree, false)
                }
            }
            if ContinuousClock.now >= deadline {
                if showsPreviousPane || proof == nil {
                    logRecipientRejection(uid: uid, reason: showsPreviousPane ? "previous-pane-still-visible" : "recipient-proof-timeout",
                                          expected: expected, tree: tree)
                }
                return (tree, showsPreviousPane)
            }
            try await Task.sleep(nanoseconds: 120_000_000)
            tree = try backend.readSemanticTree()
        }
    }

    // OCR IDs belong to our receipt ledger, not Pinduoduo's DOM. Resolve the
    // recorded AX alias before locating a chat. Without an alias, only an
    // independently verified, unique active chat may use the OCR fallback.
    private func containsTargetMessage(_ expected: Set<String>, uid: String, in root: AXNodeSnapshot) -> Bool {
        let actual = PDDChatParser.customerMessageIDs(in: root)
        if !actual.isDisjoint(with: expected) { return true }
        let receipts = (provisionalReceiptsByUID[uid] ?? []).filter {
            expected.contains($0.provisionalMessageID)
        }
        let aliases = Set(receipts.compactMap(\.absorbedAXMessageID))
        if !aliases.isEmpty, !actual.isDisjoint(with: aliases) {
            AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid,
                step: "reply-target-ocr-alias-resolved", detail: aliases.sorted().joined(separator: ","))
            return true
        }
        return false
    }

    func recipientVerificationReason(uid: String, expectedCustomerMessageIDs: Set<String>,
                                     in tree: PDDAXSemanticTree) -> String? {
        func reject(_ reason: String) -> String? {
            logRecipientRejection(uid: uid, reason: reason, expected: expectedCustomerMessageIDs, tree: tree)
            return nil
        }
        guard rowAndPaneLabelsAgree(in: tree) else { return reject("row-pane-label-disagreement") }
        guard PDDChatParser.activeMessageRoot(in: tree.rootSnapshot) != nil else {
            return reject("ambiguous-message-pane")
        }
        let aliases = (provisionalReceiptsByUID[uid] ?? []).filter {
            expectedCustomerMessageIDs.contains($0.provisionalMessageID)
        }.compactMap(\.absorbedAXMessageID)
        let actual = customerIDs(in: tree)
        let record = PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)
        do {
            if let selectedID = try refreshedLocator(in: tree)?.normalizedIdentifier,
               let owner = try identities.owner(stableID: selectedID), owner != uid { return reject("stable-id-owner-mismatch") }
            if let owner = try identities.owner(messageIDs: actual, boundary: record?.identityBoundaryKey), owner != uid {
                return reject("message-or-handoff-owner-mismatch")
            }
            if let owner = try identities.owner(boundary: record?.identityBoundaryKey), owner == uid,
               record?.identityBoundaryKey != nil, isReadableChatSurface(tree) { return "ax-incoming-transfer-identity" }
        } catch PDDConversationIdentityStore.IdentityError.conflictingEvidence {
            return reject("conflicting-owner-evidence")
        } catch { return reject("identity-store-read-failed") }
        let known = (try? identities.anchors(uid: uid)) ?? []
        let assessment = PDDAXRecipientVerification.assess(uid: uid, locator: conversationLocatorsByUID[uid],
            expectedAXMessageIDs: expectedCustomerMessageIDs.union(aliases).union(known), tree: tree)
        switch assessment {
        case .verified(let reason): return reason
        case .rejected(let reason): return reject(reason)
        }
    }

    private func logRecipientRejection(uid: String, reason: String, expected: Set<String>, tree: PDDAXSemanticTree) {
        let key = "recipient:\(uid):\(reason)"
        let date = now()
        guard diagnosticRecordedAt[key].map({ date.timeIntervalSince($0) >= 30 }) ?? true else { return }
        diagnosticRecordedAt[key] = date
        let actual = customerIDs(in: tree)
        let record = PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)
        let owners = (try? identities.evidenceOwners(messageIDs: actual,
            stableID: (try? refreshedLocator(in: tree))?.normalizedIdentifier,
            boundary: record?.identityBoundaryKey)) ?? []
        discoveryLog("reply-target-ax-rejected", uid: uid,
            detail: "reason=\(reason) expected_ids=\(expected.count) actual_ids=\(actual.count) matching_ids=\(expected.intersection(actual).count) owners=\(owners.sorted().joined(separator: ","))")
    }

    private func logRecipientVerification(uid: String, reason: String, tree: PDDAXSemanticTree, afterSelection: Bool = false) {
        if let current = try? refreshedLocator(in: tree),
           rowAndPaneLabelsAgree(in: tree),
           reason == "ax-conversation-id"
                || (afterSelection && ["ax-customer-message-id", "ax-incoming-transfer-identity"].contains(reason))
                || current.normalizedNickname == conversationLocatorsByUID[uid]?.normalizedNickname {
            rememberLocator(current, uid: uid)
        }
        AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid,
            step: "reply-target-ax-verified", detail: "route=\(reason) ocr_required=false")
    }

    private func rememberLocator(_ locator: PDDConversationLocator, uid: String) {
        if let previous = conversationLocatorsByUID[uid], previous.normalizedNickname != locator.normalizedNickname {
            AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid,
                step: "conversation-display-name-refreshed",
                detail: "previous=\(previous.normalizedNickname) current=\(locator.normalizedNickname) identity=customer-message-id")
        }
        conversationLabelByUID[uid] = locator.nickname
        conversationLocatorsByUID[uid] = .init(
            domIdentifier: locator.domIdentifier ?? conversationLocatorsByUID[uid]?.domIdentifier,
            nickname: locator.nickname)
    }

    private func customerIDs(in tree: PDDAXSemanticTree) -> Set<String> {
        PDDChatParser.customerMessageIDs(in: tree.rootSnapshot)
    }

    private func refreshedLocator(in tree: PDDAXSemanticTree) throws -> PDDConversationLocator? {
        if let current = PDDConversationSnapshotLocator.current(in: tree.rootSnapshot) { return current }
        return try PDDAXControlSelection.currentConversationRow(in: tree.nodes).map {
            PDDConversationLocator(domIdentifier: $0.domIdentifier, nickname: $0.visibleLabel)
        }
    }

    private func verifiedActiveOwner(in tree: PDDAXSemanticTree, locator: PDDConversationLocator) -> String? {
        guard hasSingleActiveChat(tree) else { return nil }
        return try? identities.owner(messageIDs: customerIDs(in: tree), stableID: locator.normalizedIdentifier,
            boundary: PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)?.identityBoundaryKey)
    }

    private func verifiedCurrentMessageIDs(uid: String, in tree: PDDAXSemanticTree) -> Set<String> {
        guard let locator = try? refreshedLocator(in: tree),
              verifiedActiveOwner(in: tree, locator: locator) == uid,
              recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: [], in: tree) != nil else { return [] }
        return customerIDs(in: tree)
    }

    private func resolveDiscoveredUID(in tree: PDDAXSemanticTree, locator: PDDConversationLocator, task: PDDPendingDiscovery? = nil) throws -> String? {
        let ids = customerIDs(in: tree)
        let incoming = PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)
        let boundary = incoming?.identityBoundaryKey
        let uid: String
        if let known = try knownConversationUID(in: tree) { uid = known }
        else if let stable = locator.normalizedIdentifier { uid = PDDConversationKey.make(locator: .init(domIdentifier: stable, nickname: locator.nickname)) }
        else if incoming != nil && ids.isEmpty {
            recordCaptureDiagnostic("handoff-without-message-identity", task: task, tree: tree)
            return nil
        }
        else if !ids.isEmpty {
            let labelKey = PDDConversationKey.make(locator: locator)
            let previous = try chatStore.loadAXFirst(uid: labelKey)
            if !PDDConversationIdentityStore.generic(locator.nickname), previous.isEmpty,
               (try identities.anchors(uid: labelKey)).isEmpty {
                uid = labelKey
            } else {
                // An occupied masked label plus a disjoint one-message AX read
                // is unresolved, not immediate evidence of a second customer.
                let key = PDDConversationIdentityStore.anchoredUID(messageIDs: ids, boundary: boundary)
                let waitKey = task?.id.uuidString ?? "locator:\(locator.normalizedIdentifier ?? locator.normalizedNickname)"
                if !PDDConversationIdentityStore.generic(locator.nickname), boundary == nil {
                    let prior = unresolvedSnapshots[waitKey]
                    let since = task?.firstSeenAt ?? prior?.since ?? now()
                    let observations = max(prior?.observations ?? 0, (task?.attempts ?? 1) - 1)
                    unresolvedSnapshots[waitKey] = (since, observations + 1)
                    guard now().timeIntervalSince(since) >= 30, observations >= 1 else {
                        recordCaptureDiagnostic("waiting-for-message-anchors", task: task, tree: tree)
                        return nil
                    }
                }
                uid = key
            }
        } else if !PDDConversationIdentityStore.generic(locator.nickname),
                  (try chatStore.loadAXFirst(uid: PDDConversationKey.make(locator: locator))).isEmpty {
            // Empty named rows may be discovered, but cannot trigger a customer turn.
            uid = PDDConversationKey.make(locator: locator)
        } else {
            recordCaptureDiagnostic("no-message-identity", task: task, tree: tree)
            return nil
        }
        let legacy = PDDCustomerIdentity.resolve(from: tree.rootSnapshot)
        let emptyHistory = try chatStore.loadAXFirst(uid: uid).isEmpty
        guard PDDAXRecipientVerification.reason(uid: uid, locator: locator, expectedAXMessageIDs: ids, tree: tree) != nil
            || (boundary != nil && isReadableChatSurface(tree))
            || (locator.normalizedIdentifier != nil && isReadableChatSurface(tree))
            || (legacy != nil && !PDDConversationIdentityStore.generic(locator.nickname))
            || (ids.isEmpty && boundary == nil && !PDDConversationIdentityStore.generic(locator.nickname)
                && emptyHistory && isReadableChatSurface(tree)) else {
            recordCaptureDiagnostic("recipient-proof-rejected", task: task, tree: tree)
            return nil
        }
        // A retry may infer a candidate while the old task expects another
        // customer. Only independently registered evidence can override it.
        if let expected = task?.resolvedUID, try identities.canonicalUID(expected) != uid { return uid }
        if isReadableChatSurface(tree), legacy == nil {
            try identities.remember(uid: uid, messageIDs: ids, stableID: locator.normalizedIdentifier, boundary: boundary,
                provisional: uid.hasPrefix("PDD-CHAT-") && locator.normalizedIdentifier == nil && boundary == nil, at: now())
        }
        return uid
    }

    private func resolveForDiscovery(in tree: PDDAXSemanticTree, locator: PDDConversationLocator, task: PDDPendingDiscovery? = nil) throws -> String? {
        do { return try resolveDiscoveredUID(in: tree, locator: locator, task: task) }
        catch PDDConversationIdentityStore.IdentityError.conflictingEvidence {
            recordCaptureDiagnostic("conflicting-owner-evidence", task: task, tree: tree)
            noteSettling(key: task?.id.uuidString ?? "locator:\(locator.normalizedIdentifier ?? locator.normalizedNickname)", label: locator.nickname)
            return nil
        }
    }

    /// Used by the stopped app's read-only check. Reads the supplied current
    /// tree only; it never opens a conversation, generates, or sends a message.
    func reconcileVisibleIdentity(in tree: PDDAXSemanticTree) throws {
        recordCaptureDiagnostic("visible-read-check", task: nil, tree: tree)
        guard rowAndPaneLabelsAgree(in: tree), let uid = try knownConversationUID(in: tree) else { return }
        logRecipientVerification(uid: uid,
            reason: PDDAXRecipientVerification.reason(uid: uid, locator: conversationLocatorsByUID[uid], tree: tree) ?? "",
            tree: tree)
    }

    private func noteSettling(key: String, label: String) {
        let date = now()
        if settlingSince[key] == nil {
            settlingSince[key] = date
            conversationDiagnostics.append(.init(uid: "identity-pending", kind: "conversation-identity-settling",
                detail: "已打开转入/访客会话，等候可核对身份；30秒宽限；其他客户继续 label=\(label)"))
        }
        if date.timeIntervalSince(settlingSince[key] ?? date) >= 30, settlingAttention.insert(key).inserted {
            conversationDiagnostics.append(.init(uid: "identity-pending", kind: "conversation-identity-attention",
                detail: "会话身份超过30秒仍未核对；保留待处理，继续轮询其他客户，不按游客名称创建客户"))
        }
    }

    private func knownConversationUID(in tree: PDDAXSemanticTree, readOnly: Bool = false) throws -> String? {
        let actual = customerIDs(in: tree)
        let record = PDDAXIncomingTransfer.incomingRecord(in: tree.rootSnapshot)
        let stable = try refreshedLocator(in: tree)?.normalizedIdentifier
        do {
            if let owner = try identities.owner(messageIDs: actual, stableID: stable, boundary: record?.identityBoundaryKey) {
                if !readOnly { try persistVerifiedRepairHistory(uid: owner, actual: actual, tree: tree) }
                return owner
            }
        } catch PDDConversationIdentityStore.IdentityError.conflictingEvidence {
            guard !readOnly, hasSingleActiveChat(tree),
                  let repair = try identities.reconcileVerifiedThread(messageIDs: actual, stableID: stable,
                    boundary: record?.identityBoundaryKey) else { throw PDDConversationIdentityStore.IdentityError.conflictingEvidence }
            try persistVerifiedRepairHistory(uid: repair.canonicalUID, actual: actual, tree: tree)
            return repair.canonicalUID
        }
        guard !actual.isEmpty else { return nil }
        // Legacy histories can establish an unambiguous registered owner.
        // A longer transcript is insufficient to resolve competing owners.
        let matches = conversationLocatorsByUID.compactMap { uid, locator -> String? in
            guard !PDDConversationIdentityStore.isSharedVisitorUID(uid),
                  let history = try? chatStore.loadAXFirst(uid: uid) else { return nil }
            let known = Set(history.filter { $0.sender == .customer }.map(\.id))
            let overlap = actual.intersection(known).count
            guard overlap > 0,
                  PDDAXRecipientVerification.reason(uid: uid, locator: locator, expectedAXMessageIDs: actual.intersection(known), tree: tree) != nil
            else { return nil }
            return try? identities.canonicalUID(uid)
        }
        let owners = Set(matches)
        guard owners.count <= 1 else { throw PDDConversationIdentityStore.IdentityError.conflictingEvidence }
        return owners.first
    }

    private func hasSingleActiveChat(_ tree: PDDAXSemanticTree) -> Bool {
        guard isReadableChatSurface(tree), rowAndPaneLabelsAgree(in: tree) else { return false }
        let semantic = ((try? PDDAXControlSelection.conversationRows(in: tree.nodes)) ?? []).filter { row in
            tree.nodes.contains { $0.id == row.rowID && $0.domClasses.contains { $0 == "active" || $0.contains("selected") } }
        }.count
        let snapshot = PDDConversationSnapshotLocator.activeCount(in: tree.rootSnapshot)
        guard let locator = try? refreshedLocator(in: tree) else { return false }
        return max(semantic, snapshot) == 1
            && PDDAXRecipientVerification.reason(uid: PDDConversationKey.make(locator: locator),
                locator: locator, expectedAXMessageIDs: customerIDs(in: tree), tree: tree) != nil
    }

    private func persistVerifiedRepairHistory(uid: String, actual: Set<String>, tree: PDDAXSemanticTree) throws {
        let proof = try identities.repairProof(uid: uid)
        guard !proof.isEmpty, proof.isSubset(of: actual), hasSingleActiveChat(tree) else { return }
        let history = try chatStore.loadAXFirst(uid: uid)
        guard !proof.isSubset(of: Set(history.filter { $0.sender == .customer }.map(\.id))) else { return }
        _ = try chatStore.mergeAXFirst(uid: uid, messages: PDDChatParser.parse(root: tree.rootSnapshot).messages)
        AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid, step: "identity-recovery-current-thread-captured",
            detail: "verified_message_ids=\(actual.sorted().joined(separator: ",")); current AX only; no folder merge")
    }

    private func refreshVisibleConversations(in tree: PDDAXSemanticTree) throws {
        guard tree.nodes.contains(where: { node in
            node.domClasses.contains { $0.lowercased().contains("chat-list-box") || $0.lowercased().contains("conversation-list") }
        }) else { latestVisibleConversations = nil; return }
        var locators = try PDDAXControlSelection.conversationRows(in: tree.nodes).map {
            PDDConversationLocator(domIdentifier: $0.domIdentifier, nickname: $0.visibleLabel)
        }
        for locator in PDDConversationSnapshotLocator.all(in: tree.rootSnapshot) where !locators.contains(locator) {
            locators.append(locator)
        }
        let hasUnparsedRows = tree.nodes.contains { node in
            node.domClasses.contains { $0.lowercased().contains("chat-item-box") }
        } && locators.isEmpty
        guard !hasUnparsedRows else { latestVisibleConversations = nil; return }
        if let uid = try? knownConversationUID(in: tree, readOnly: true),
           let known = conversationLocatorsByUID[uid], !locators.contains(known) {
            locators.append(known)
        }
        latestVisibleConversations = locators
    }

    func restoreConversationLocators(_ locators: [String: PDDConversationLocator]) {
        conversationLocatorsByUID = locators
    }

    func visibleConversationsSnapshot() -> [PDDConversationLocator]? { latestVisibleConversations }

    func restoreConversationCaptureState(
        baselinedUIDs: Set<String>,
        knownServiceMessageIDsByUID: [String: Set<String>]
    ) {
        self.baselinedUIDs = baselinedUIDs
        knownServiceIDsByUID = knownServiceMessageIDsByUID
    }

    func restoreProvisionalReceipts(_ receipts: [String: [PDDProvisionalReceipt]]) {
        provisionalReceiptsByUID = receipts
    }

    func provisionalReceiptsSnapshot() -> [String: [PDDProvisionalReceipt]] {
        provisionalReceiptsByUID
    }

    func restoreMessageSourceSelectorStates(
        _ states: [String: PDDMessageSourceSelectorState]
    ) {
        sourceSelector.restore(states)
    }

    func messageSourceSelectorStatesSnapshot() -> [String: PDDMessageSourceSelectorState] {
        sourceSelector.snapshot()
    }

    func conversationLocatorsSnapshot() -> [String: PDDConversationLocator]? {
        conversationLocatorsByUID
    }

    func takeConversationDiagnostics() -> [PDDConversationDiagnostic] {
        defer { conversationDiagnostics.removeAll() }
        return conversationDiagnostics
    }

    func capture(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture {
        try await capture(
            uid: uid, after: cursor, lease: nil, allowOCR: true,
            enrichAttachments: true
        )
    }

    /// Preserve messages seen during a send before the UI can clear unread state.
    func observeSendSnapshot(uid: String, root: AXNodeSnapshot, expectedCustomerMessageIDs: Set<String>) throws {
        let evidence = PDDAXVisibleMessageEvidence.extract(root: root)
        guard evidence.isStructurallyValid else { return }
        if let owner = try identities.owner(messageIDs: Set(evidence.messages.filter { $0.sender == .customer }.map(\.id))), owner != uid {
            throw PDDAXConversationDriverError.identityRedirect(uid, owner)
        }
        let known = Set(try chatStore.loadAXFirst(uid: uid).map(\.id))
        var newIDs = Set(evidence.messages.filter { $0.sender == .customer && !known.contains($0.id) }.map(\.id))
        if let boundary = expectedCustomerMessageIDs.compactMap(PDDChatParser.nativeMessageMilliseconds).max() {
            let events = AutoReplyTimeline.customerEvents(from: evidence.messages)
            if !AutoReplyTimeline.lateHistoryIDs(in: newIDs, among: events, before: boundary).isEmpty {
                let unread = try pendingInboxEntries(includeReceiptRecovery: true, matchingUIDs: [uid])
                    .first?.verifiedUnreadMessageIDs ?? []
                newIDs.subtract(AutoReplyTimeline.lateHistoryIDs(in: newIDs, among: events, before: boundary, preserving: unread))
            }
        }
        _ = try chatStore.mergeAXFirst(uid: uid, messages: evidence.messages)
        try CustomerMessageReceipts(root: chatStore.rootDirectory)
            .observe(uid: uid, messages: evidence.messages, actionableIDs: newIDs)
        if !newIDs.isEmpty {
            AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid, step: "customer-messages-captured-during-send",
                detail: "message_ids=\(newIDs.sorted().joined(separator: ","))")
        }
    }

    func capture(
        uid: String,
        after cursor: AutoReplyCursor,
        lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await capture(uid: uid, after: cursor, includeImages: true, lease: lease)
    }

    func capture(
        uid: String,
        after cursor: AutoReplyCursor,
        includeImages: Bool,
        lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await capture(
            uid: uid, after: cursor, lease: Optional(lease), allowOCR: true,
            enrichAttachments: true, includeImages: includeImages
        )
    }

    func capture(
        uid: String,
        after cursor: AutoReplyCursor,
        includeImages: Bool,
        onlyVideoMessageID: String?,
        lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await capture(
            uid: uid, after: cursor, lease: Optional(lease), allowOCR: true,
            enrichAttachments: true, includeImages: includeImages,
            onlyVideoMessageID: onlyVideoMessageID
        )
    }

    func preflight(uid: String, after cursor: AutoReplyCursor) async throws -> AutoReplyCapture {
        try await capture(
            uid: uid, after: cursor, lease: nil, allowOCR: false,
            enrichAttachments: false, useInbox: false
        )
    }

    func preflight(
        uid: String,
        after cursor: AutoReplyCursor,
        lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try await capture(
            uid: uid, after: cursor, lease: Optional(lease), allowOCR: false,
            enrichAttachments: false, useInbox: false
        )
    }

    private func stagedBatch(_ entry: PDDVerifiedCaptureInbox.Entry, after cursor: AutoReplyCursor) throws -> FrozenCustomerBatch? {
        let history = try chatStore.loadAXFirst(uid: entry.uid)
        let combined = PDDVerifiedCaptureInbox.merging(
            history, entry.messages, preservingRecordedPayloads: true
        )
        let timeline = try AutoReplyTimeline.make(messages: combined)
        let prefix = Array(combined.prefix((combined.lastIndex { $0.sender == .service }).map { $0 + 1 } ?? 0))
        let serviceCursor = try AutoReplyTimeline.make(messages: prefix).cursor
        let start = verifiedProductCardCursor(entry, in: timeline, after: cursor) ?? (cursor == .empty
            ? (verifiedUnreadCursor(entry, in: timeline) ?? (baselinedUIDs.contains(entry.uid) ? cursor : serviceCursor))
            : cursor)
        let batch: FrozenCustomerBatch?
        do { batch = try timeline.freeze(after: start) }
        catch AutoReplyTimelineError.invalidPrefix {
            // Match capture's cursor recovery so earlier media is still included when required.
            guard let recovered = timeline.prefixCursor(at: min(start.count, serviceCursor.count)) else {
                throw AutoReplyTimelineError.invalidPrefix
            }
            batch = try timeline.freeze(after: recovered)
        }
        return try withoutLateHistory(batch, timeline: timeline, after: cursor, previousHistory: history, entry: entry)
    }

    private func withoutLateHistory(_ batch: FrozenCustomerBatch?, timeline: AutoReplyTimeline,
                                    after cursor: AutoReplyCursor, previousHistory: [PDDChatMessage],
                                    entry: PDDVerifiedCaptureInbox.Entry?) throws
        -> FrozenCustomerBatch? {
        guard let batch, batch.incomingHandoffKey == nil else { return batch }
        var verified = entry?.verifiedUnreadMessageIDs ?? []
        if let card = entry?.firstVerifiedProductCardID { verified.insert(card) }
        let proof = timeline.validatesPrefix(cursor) ? timeline : try AutoReplyTimeline.make(messages: previousHistory)
        guard let boundary = proof.nativeCustomerBoundary(after: cursor) else { return batch }
        return try batch.excluding(AutoReplyTimeline.lateHistoryIDs(in: batch.customerMessageIDs,
            among: timeline.events, before: boundary, preserving: verified))
    }

    private func verifiedUnreadCursor(
        _ entry: PDDVerifiedCaptureInbox.Entry?, in timeline: AutoReplyTimeline
    ) -> AutoReplyCursor? {
        guard let id = entry?.firstUnreadCustomerID,
              let index = timeline.events.firstIndex(where: { $0.messageID == id }) else { return nil }
        return timeline.prefixCursor(at: index)
    }

    private func verifiedProductCardCursor(
        _ entry: PDDVerifiedCaptureInbox.Entry?, in timeline: AutoReplyTimeline, after cursor: AutoReplyCursor
    ) -> AutoReplyCursor? {
        guard entry?.firstUnreadCustomerID == nil,
              let id = entry?.firstVerifiedProductCardID,
              let index = timeline.events.firstIndex(where: { $0.messageID == id })
        else { return nil }
        if cursor.count > index, timeline.validatesPrefix(cursor) { return cursor }
        return timeline.prefixCursor(at: index)
    }

    private func capture(
        uid: String,
        after cursor: AutoReplyCursor,
        lease: UIOperationLease?,
        allowOCR: Bool,
        enrichAttachments: Bool,
        useInbox: Bool = true,
        includeImages: Bool = true,
        onlyVideoMessageID: String? = nil,
        verifiedEntry: PDDVerifiedCaptureInbox.Entry? = nil
    ) async throws -> AutoReplyCapture {
        AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid, step: "capture-started")
        let staged = try verifiedEntry ?? (useInbox ? pendingInboxEntries(includeReceiptRecovery: true, matchingUIDs: [uid])
            .first(where: { $0.uid == uid }) : nil)
        var needsLiveMedia = onlyVideoMessageID != nil
        if let staged, enrichAttachments {
            let mediaBatch = try stagedBatch(staged, after: cursor)
            needsLiveMedia = needsLiveMedia || mediaBatch?.events.contains { $0.kind == .image || $0.kind == .video } == true
        }
        var openedTree: PDDAXSemanticTree
        if let staged, !needsLiveMedia {
            let canonical = try identities.canonicalUID(uid)
            guard canonical == uid else { throw PDDAXConversationDriverError.identityRedirect(uid, canonical) }
            guard isAllowed(uid) else { throw PDDAXConversationDriverError.uidNotAllowed(uid) }
            openedTree = .init(rootSnapshot: staged.snapshot.replay, nodes: [])
            if staged.unread { unreadUIDs.insert(uid) }
            discoveryLog("capture-using-verified-inbox", uid: uid, detail: "no chat selection; live send verification remains required")
        } else {
            openedTree = try await openAndResolve(uid: uid)
        }
        let record = PDDAXIncomingTransfer.incomingRecord(in: openedTree.rootSnapshot)
        if uid.hasPrefix("PDD-"), isReadableChatSurface(openedTree) {
            try identities.remember(uid: uid, messageIDs: customerIDs(in: openedTree),
                stableID: try refreshedLocator(in: openedTree)?.normalizedIdentifier, boundary: record?.identityBoundaryKey)
        }
        let hasUnreadEvidence = unreadUIDs.contains(uid)
        var capturedAt = Date()
        var evidence = authoritativeEvidence(in: openedTree, capturedAt: capturedAt)
        if let staged {
            let live = evidence.isStructurallyValid ? evidence.messages : []
            let messages = PDDVerifiedCaptureInbox.merging(staged.messages, live, preservingRecordedPayloads: true)
            evidence = .init(messageNodeCount: messages.count, messages: messages, diagnostics: [],
                fingerprint: PDDAXVisibleMessageEvidence.extract(root: staged.snapshot.replay).fingerprint,
                isStructurallyValid: !messages.isEmpty)
        }
        let existingAXFirst = try chatStore.loadAXFirst(uid: uid)
        let existingIDs = Set(existingAXFirst.map(\.id))
        handledHandoffsByUID.removeValue(forKey: uid)
        if let record {
            let closed = try await CustomerTransferPolicyStore.shared.closedMessageIDs(root: chatStore.rootDirectory, uid: uid)
            if record.hasServiceReply || closed.contains(FrozenCustomerBatch.incomingHandoffPrefix + record.handoff.boundaryKey) {
                handledHandoffsByUID[uid] = record.handoff.boundaryKey
            }
        }
        var provisionalMessage: PDDChatMessage?
        var sourceDiagnostic: String

        sourceLoop: while true {
            if staged != nil, evidence.isStructurallyValid {
                sourceDiagnostic = "AX 权威读取：已验证的持久化消息 \(evidence.messages.count) 条"
                break sourceLoop
            }
            // The trusted platform notice is actionable even when chat history
            // has not loaded; do not wait for OCR to manufacture a customer turn.
            if PDDAXIncomingTransfer.unansweredHandoff(in: openedTree.rootSnapshot) != nil {
                sourceDiagnostic = "AX 平台转入事件：\(evidence.messages.count) 条可见历史消息"
                break sourceLoop
            }
            if handledHandoffsByUID[uid] != nil, evidence.isStructurallyValid,
               evidence.messages.allSatisfy({ existingIDs.contains($0.id) || $0.sender == .service }) {
                sourceDiagnostic = "AX 已确认转入已处理；没有新客户消息"
                break sourceLoop
            }
            switch sourceSelector.observe(
                uid: uid,
                unread: hasUnreadEvidence,
                evidence: evidence,
                now: capturedAt
            ) {
            case .useAX:
                sourceDiagnostic = "AX 权威读取：\(evidence.messages.count) 条可见消息"
                break sourceLoop
            case .resampleAX(let delay):
                try lease?.validate()
                try await Task.sleep(nanoseconds: delay)
                try lease?.validate()
                openedTree = try backend.readSemanticTree()
                recordFirstObservedMessages(in: openedTree)
                guard recipientVerificationReason(uid: uid, expectedCustomerMessageIDs: [], in: openedTree) != nil else {
                    throw PDDAXConversationDriverError.uidNotFound(uid)
                }
                capturedAt = Date()
                evidence = authoritativeEvidence(in: openedTree, capturedAt: capturedAt)
            case .useOCR(let reason):
                guard allowOCR else {
                    sourceDiagnostic = "无红点，跳过 OCR；AX \(reason.rawValue)"
                    break sourceLoop
                }
                guard let ocrSupplement else {
                    throw PDDOCRError.engine("AX 失效且未配置 OCR 尾部兜底读取器")
                }
                let ocr: [PDDOCRMessage]
                do {
                    ocr = try await ocrSupplement.messages(uid: uid)
                } catch {
                    onOCRDiagnostic?(error.localizedDescription)
                    throw error
                }
                provisionalMessage = PDDOCRTailSelector.select(
                    uid: uid,
                    ocrMessages: ocr,
                    axMessages: evidence.isStructurallyValid
                        ? evidence.messages
                        : existingAXFirst.filter { !$0.id.hasPrefix("ocr-provisional-") },
                    hasUnreadEvidence: hasUnreadEvidence,
                    capturedAt: capturedAt
                )
                if let provisionalMessage {
                    sourceDiagnostic = "OCR 临时客户消息：\(String(provisionalMessage.content.prefix(80)))"
                } else {
                    sourceDiagnostic = "AX/OCR 均无可信新消息，继续轮询"
                }
                if reason == .unreadAXStale {
                    sourceDiagnostic = "AX 未前进（3/3），启用尾部 OCR；" + sourceDiagnostic
                } else {
                    sourceDiagnostic = "AX \(reason.rawValue)，启用尾部 OCR；" + sourceDiagnostic
                }
                break sourceLoop
            }
        }

        var ledger = PDDProvisionalMessageLedger(
            receipts: provisionalReceiptsByUID[uid] ?? []
        )
        let newAXMessages = evidence.messages.filter { !existingIDs.contains($0.id) }
        let reconciliation = ledger.reconcile(axMessages: newAXMessages, now: capturedAt)
        if !reconciliation.absorbedAXMessageIDs.isEmpty {
            sourceDiagnostic += "；AX 已恢复并吸收 OCR 临时消息"
        }
        if let provisionalMessage,
           !ledger.receipts.contains(where: {
               $0.provisionalMessageID == provisionalMessage.id
           }) {
            ledger.receipts.append(PDDProvisionalReceipt(
                provisionalMessageID: provisionalMessage.id,
                normalizedContent: PDDOCRNormalizer.normalize(provisionalMessage.content),
                firstObservedAt: capturedAt,
                answered: false,
                absorbedAXMessageID: nil
            ))
        }
        provisionalReceiptsByUID[uid] = ledger.receipts

        var messagesToMerge = evidence.isStructurallyValid ? evidence.messages : []
        if let provisionalMessage { messagesToMerge.append(provisionalMessage) }
        let stored = try chatStore.mergeAXFirst(uid: uid, messages: messagesToMerge).history
        let absorbedIDs = Set(ledger.receipts.compactMap(\.absorbedAXMessageID))
        let merged = stored.filter { !absorbedIDs.contains($0.id) }
        var ocrDiagnostic = sourceDiagnostic
        onOCRDiagnostic?(sourceDiagnostic)
        let timeline = try AutoReplyTimeline.make(messages: merged)
        let serviceIDs = Set(merged.filter { $0.sender == .service }.map(\.id))
        let wasBaselined = baselinedUIDs.contains(uid)
        let previousServiceIDs = knownServiceIDsByUID[uid] ?? []
        let unexpected = wasBaselined
            ? serviceIDs.subtracting(previousServiceIDs).sorted()
            : []
        knownServiceIDsByUID[uid, default: []].formUnion(serviceIDs)

        var batch: FrozenCustomerBatch?
        if let handoff = PDDAXIncomingTransfer.unansweredHandoff(in: openedTree.rootSnapshot) {
            let beganBoundary = try await CustomerTransferPolicyStore.shared.beginIncomingHandoff(
                root: chatStore.rootDirectory,
                uid: uid,
                boundaryKey: handoff.boundaryKey,
                priorMessageIDs: Set(handoff.priorCustomerIDs)
            )
            if beganBoundary {
                try CodexSessionRegistry(rootDirectory: chatStore.rootDirectory).invalidate(uid: uid)
            }
            AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid,
                step: "incoming-handoff-detected",
                detail: "boundary=\(handoff.boundaryKey) reset=\(beganBoundary) prior=\(handoff.priorCustomerIDs.count) current=\(handoff.currentCustomerIDs.count)")
            baselinedUIDs.insert(uid)
            if let handoffCursor = try PDDAXIncomingTransfer.recoveryCursor(
                in: merged,
                customerIDs: handoff.currentCustomerIDs
            ) {
                batch = try timeline.freeze(after: handoffCursor)
                ocrDiagnostic += "；检测到转入本账号的系统转接行，仅处理转接后新客户消息"
            } else {
                let closed = try await CustomerTransferPolicyStore.shared.closedMessageIDs(
                    root: chatStore.rootDirectory, uid: uid
                )
                let acknowledged = closed.contains(FrozenCustomerBatch.incomingHandoffPrefix + handoff.boundaryKey)
                batch = acknowledged ? nil : .incomingHandoff(key: handoff.boundaryKey, cursor: timeline.cursor)
                ocrDiagnostic += acknowledged ? "；本次转入已有确认回复，跳过重复"
                    : "；检测到转入本账号的系统转接行，按历史上下文生成一次接续回复"
            }
        } else if let initialCursor = verifiedProductCardCursor(staged, in: timeline, after: cursor) {
            baselinedUIDs.insert(uid)
            batch = try timeline.freeze(after: initialCursor)
        } else if cursor == .empty, let initialCursor = verifiedUnreadCursor(staged, in: timeline) {
            baselinedUIDs.insert(uid)
            batch = try timeline.freeze(after: initialCursor)
        } else if !wasBaselined && cursor == .empty {
            baselinedUIDs.insert(uid)
            if unreadUIDs.remove(uid) != nil {
                let lastServiceIndex = merged.lastIndex { $0.sender == .service }
                let prefix = lastServiceIndex.map { Array(merged[...$0]) } ?? []
                let initialCursor = try AutoReplyTimeline.make(messages: prefix).cursor
                batch = try timeline.freeze(after: initialCursor)
            } else {
                batch = nil
            }
        } else {
            do {
                batch = try timeline.freeze(after: cursor)
            } catch AutoReplyTimelineError.invalidPrefix {
                let lastServiceIndex = merged.lastIndex { $0.sender == .service }
                let prefix = lastServiceIndex.map { Array(merged[...$0]) } ?? []
                let serviceCursor = try AutoReplyTimeline.make(messages: prefix).cursor
                let recoveredCount = min(cursor.count, serviceCursor.count)
                guard let recoveredCursor = timeline.prefixCursor(at: recoveredCount) else {
                    throw AutoReplyTimelineError.invalidPrefix
                }
                batch = try timeline.freeze(after: recoveredCursor)
            }
        }
        if onlyVideoMessageID == nil {
            let unfiltered = batch?.customerMessageIDs ?? []
            batch = try withoutLateHistory(batch, timeline: timeline, after: cursor, previousHistory: existingAXFirst, entry: staged)
            let skipped = unfiltered.subtracting(batch?.customerMessageIDs ?? [])
            if !skipped.isEmpty {
                discoveryLog("capture-late-history-context-only", uid: uid, detail: "message_ids=\(skipped.sorted().joined(separator: ","))")
            }
        }
        unreadUIDs.remove(uid)

        var result = AutoReplyCapture(
            uid: uid, fullHistory: merged, batch: batch, customerCursor: timeline.cursor,
            unexpectedServiceMessageIDs: unexpected, ocrDiagnostic: ocrDiagnostic
        )
        if enrichAttachments, let lease {
            for event in batch?.events ?? [] {
                if let onlyVideoMessageID, event.messageID != onlyVideoMessageID { continue }
                if event.kind != .video && !(includeImages && event.kind == .image) { continue }
                let tree = try backend.readSemanticTree()
                result = try await captureMedia(result, event: event, in: tree, lease: lease)
            }
        }

        AutomationStepLog.record(root: chatStore.rootDirectory, uid: uid, step: "capture-completed",
            detail: "history=\(merged.count) batch=\(batch?.events.count ?? 0) \(result.ocrDiagnostic ?? "")")
        return result
    }

    func captureMedia(_ capture: AutoReplyCapture, messageID: String, lease: UIOperationLease) async throws -> AutoReplyCapture {
        try lease.validate()
        guard let event = capture.batch?.events.first(where: { $0.messageID == messageID }),
              lease.uid == capture.uid else { throw PDDCustomerVideoError.clickFailed }
        let tree = try await openAndResolve(uid: capture.uid, expectedCustomerMessageIDs: [messageID])
        return try await captureMedia(capture, event: event, in: tree, lease: lease)
    }

    private func captureMedia(
        _ capture: AutoReplyCapture, event: ActionableCustomerEvent,
        in initialTree: PDDAXSemanticTree, lease: UIOperationLease
    ) async throws -> AutoReplyCapture {
        try lease.validate()
        let messageID = event.messageID
        var result = capture
        var tree = initialTree
        var image = event.kind == .image ? PDDAXImageSelection.customerImages(in: tree.nodes, messageIDs: [messageID]).first : nil
        var video = event.kind == .video ? PDDAXVideoSelection.customerVideos(in: tree.nodes, messageIDs: [messageID]).first : nil
        if (event.kind == .image ? image == nil : video == nil),
           let node = tree.nodes.first(where: { $0.domIdentifier == messageID }),
           try backend.scrollToVisible(node.id) {
            tree = try backend.readSemanticTree()
            if event.kind == .image {
                image = PDDAXImageSelection.customerImages(in: tree.nodes, messageIDs: [messageID]).first
            } else {
                video = PDDAXVideoSelection.customerVideos(in: tree.nodes, messageIDs: [messageID]).first
            }
        }
        try lease.validate()
        if capture.uid.hasPrefix("PDD-"),
           recipientVerificationReason(uid: capture.uid, expectedCustomerMessageIDs: [messageID], in: tree) == nil {
            throw PDDAXConversationDriverError.uidNotFound(capture.uid)
        }

        if event.kind == .image {
            guard let batch = capture.batch, let imageResolver, let imageDownloader, let imageRootDirectory else { return result }
            do {
                guard let image else { throw PDDCustomerImageError.imageNoLongerClickable }
                let sourceURL = try await imageResolver.resolve(candidate: image, lease: lease)
                let directory = imageRootDirectory
                    .appendingPathComponent(capture.uid, isDirectory: true)
                    .appendingPathComponent(batch.endCursor.digest, isDirectory: true)
                let attachment = try await imageDownloader.download(
                    sourceURL: sourceURL, destinationDirectory: directory, messageID: messageID
                )
                try lease.validate()
                result.imageAttachments.append(try frozenImageStore?.freeze(attachment) ?? attachment)
            } catch {
                try Task.checkCancellation()
                try lease.validate()
                result.ocrDiagnostic = [result.ocrDiagnostic, "图片失败 \(messageID): \(error.localizedDescription)"]
                    .compactMap { $0 }.joined(separator: "；")
            }
        } else if event.kind == .video, let videoCoordinator {
            if let video {
                result.pendingVideoMessageIDs.append(contentsOf: try await videoCoordinator.begin(
                    uid: capture.uid, candidates: [video], lease: lease
                ))
            } else {
                await videoCoordinator.armer.reportFailure(uid: capture.uid, messageID: messageID,
                                                           error: PDDCustomerVideoError.clickFailed)
                result.ocrDiagnostic = [result.ocrDiagnostic, "视频缩略图不可点击 \(messageID)"]
                    .compactMap { $0 }.joined(separator: "；")
            }
        }
        return result
    }

    private func isAllowed(_ uid: String) -> Bool {
        allowedUIDs?.contains(uid) ?? true
    }

    private func isReadableChatSurface(_ tree: PDDAXSemanticTree) -> Bool {
        (try? PDDAXControlSelection.composer(in: tree.nodes)) != nil
            || PDDAXCaptureSurface.hasReadableMessages(in: tree)
    }

    private func authoritativeEvidence(
        in tree: PDDAXSemanticTree,
        capturedAt: Date
    ) -> PDDAXVisibleMessageEvidence {
        let evidence = PDDAXVisibleMessageEvidence.extract(
            root: tree.rootSnapshot,
            capturedAt: capturedAt
        )
        guard isReadableChatSurface(tree) else {
            return PDDAXVisibleMessageEvidence(
                messageNodeCount: evidence.messageNodeCount,
                messages: evidence.messages,
                diagnostics: evidence.diagnostics + ["可核对聊天消息区域缺失；输入区也不可用"],
                fingerprint: evidence.fingerprint,
                isStructurallyValid: false
            )
        }
        return evidence
    }

    private func normalizedNickname(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
