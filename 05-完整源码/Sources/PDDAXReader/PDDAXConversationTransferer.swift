import ApplicationServices
import Foundation

@MainActor
protocol PDDLiveConversationTransferring: AnyObject {
    func transferToAnyHuman(
        uid: String, lease: UIOperationLease
    ) async throws -> AutoReplyTransferResult
    func transferHostedFailure(uid: String, expectedCustomerMessageIDs: Set<String>,
                               lease: UIOperationLease) async throws -> AutoReplyTransferResult
    func transferReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>, excludedRecipients: Set<String>,
                                  transferReason: CodexTransferReason, lease: UIOperationLease,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult
    func verifyReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>, attempt: PDDReplyThenTransferAttempt,
                                lease: UIOperationLease) async throws -> PDDReplyThenTransferResult
    func transferOfficialEscalation(_ escalation: PDDOfficialEscalation, excludedRecipients: Set<String>,
                                    lease: UIOperationLease,
                                    beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult
    func verifyOfficialEscalation(_ escalation: PDDOfficialEscalation, attempt: PDDReplyThenTransferAttempt,
                                  lease: UIOperationLease) async throws -> PDDReplyThenTransferResult
    func transferDiscoveryTimeout(uid: String, excludedRecipients: Set<String>, lease: UIOperationLease,
                                  open: () async throws -> PDDAXSemanticTree,
                                  matches: @escaping (PDDAXSemanticTree) -> Bool,
                                  confirmationMatches: @escaping (PDDAXSemanticTree) -> Bool,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult
    func verifyDiscoveryTimeout(uid: String, attempt: PDDReplyThenTransferAttempt, lease: UIOperationLease,
                                open: () async throws -> PDDAXSemanticTree,
                                matches: (PDDAXSemanticTree) -> Bool) async throws -> PDDReplyThenTransferResult
}

extension PDDLiveConversationTransferring {
    func transferOfficialEscalation(_ escalation: PDDOfficialEscalation, excludedRecipients: Set<String>,
                                    lease: UIOperationLease,
                                    beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        .failed("转接执行器无法转移平台客服协助会话")
    }

    func verifyOfficialEscalation(_ escalation: PDDOfficialEscalation, attempt: PDDReplyThenTransferAttempt,
                                  lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        .ambiguous("转接执行器无法核对平台客服协助转移结果")
    }

    func transferReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>, excludedRecipients: Set<String>,
                                  transferReason: CodexTransferReason, lease: UIOperationLease,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        .failed("转接执行器无法核对已回复会话")
    }

    func verifyReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>, attempt: PDDReplyThenTransferAttempt,
                                lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        .ambiguous("转接执行器无法核对转移结果")
    }

    func transferDiscoveryTimeout(uid: String, excludedRecipients: Set<String>, lease: UIOperationLease,
                                  open: () async throws -> PDDAXSemanticTree,
                                  matches: @escaping (PDDAXSemanticTree) -> Bool,
                                  confirmationMatches: @escaping (PDDAXSemanticTree) -> Bool,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        .failed("转接执行器无法核对捕获超时会话")
    }

    func verifyDiscoveryTimeout(uid: String, attempt: PDDReplyThenTransferAttempt, lease: UIOperationLease,
                                open: () async throws -> PDDAXSemanticTree,
                                matches: (PDDAXSemanticTree) -> Bool) async throws -> PDDReplyThenTransferResult {
        .ambiguous("转接执行器无法核对捕获超时会话的转移结果")
    }

    func transferHostedFailure(uid: String, expectedCustomerMessageIDs: Set<String>,
                               lease: UIOperationLease) async throws -> AutoReplyTransferResult {
        .failed("转接执行器无法核对托管失败批次")
    }
}

@MainActor
protocol PDDTransferClicking: AnyObject {
    func click(at point: CGPoint) throws
    func hover(at point: CGPoint) throws
    func scroll(at point: CGPoint, pixels: Int32) throws -> Bool
}

extension PDDTransferClicking {
    func hover(at point: CGPoint) throws {}
    func scroll(at point: CGPoint, pixels: Int32) throws -> Bool { false }
}

/// Only a failure before any transfer control was invoked permits automatic retry.
struct PDDTransferPrecommitError: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
}

private struct PDDHostedTransferAlreadyAnswered: LocalizedError {
    var errorDescription: String? { "待转接消息之后已有客服回复；请人工核对是否仍需转接" }
}

private struct PDDTransferResultObserved: Error {
    let result: PDDReplyThenTransferResult
}

enum PDDConversationTransferError: LocalizedError {
    case invalidControlFrame(String)
    case clickFailed

    var errorDescription: String? {
        switch self {
        case .invalidControlFrame(let control): return "转人工控件坐标无效：\(control)"
        case .clickFailed: return "无法发送转人工鼠标事件"
        }
    }
}

@MainActor
final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
    private struct RotationPosition: Codable {
        let account: String
        let index: Int
    }

    private let backend: any PDDAXBackend
    private let opener: any PDDConversationOpening
    private let clicker: any PDDTransferClicking
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private let logRoot: URL?
    private let menuSubmitter: any PDDTransferMenuSubmitting
    private let rotationURL: URL?
    private var lastConfirmedRecipient: RotationPosition?

    init(
        backend: any PDDAXBackend,
        opener: any PDDConversationOpening,
        clicker: any PDDTransferClicking,
        logRoot: URL? = nil,
        menuSubmitter: (any PDDTransferMenuSubmitting)? = nil,
        sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.backend = backend
        self.opener = opener
        self.clicker = clicker
        self.sleep = sleep
        self.logRoot = logRoot
        let rotationURL = logRoot?.appendingPathComponent("transfer-rotation.json")
        self.rotationURL = rotationURL
        if let rotationURL, FileManager.default.fileExists(atPath: rotationURL.path) {
            do {
                lastConfirmedRecipient = try JSONDecoder().decode(RotationPosition.self, from: Data(contentsOf: rotationURL))
            } catch {
                AutomationStepLog.record(root: logRoot, uid: nil, step: "transfer-rotation-load-failed", detail: error.localizedDescription)
            }
        }
        self.menuSubmitter = menuSubmitter ?? PDDTransferMenuSubmitter(
            backend: backend, clicker: clicker, logRoot: logRoot, sleep: sleep)
    }

    func transferToAnyHuman(
        uid: String, lease: UIOperationLease
    ) async throws -> AutoReplyTransferResult {
        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-open-started", detail: "routing=rotation")
        do {
            return try await transferInRotation(uid: uid, expectedTargets: nil, lease: lease)
        } catch {
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-error", detail: error.localizedDescription)
            throw error
        }
    }

    func transferHostedFailure(uid: String, expectedCustomerMessageIDs: Set<String>,
                               lease: UIOperationLease) async throws -> AutoReplyTransferResult {
        guard !expectedCustomerMessageIDs.isEmpty else { return .failed("缺少待转接的客户消息") }
        do {
            return try await transferInRotation(uid: uid, expectedTargets: expectedCustomerMessageIDs, lease: lease)
        } catch let error as PDDHostedTransferAlreadyAnswered {
            return .failed(error.localizedDescription)
        }
    }

    func transferReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>, excludedRecipients: Set<String>,
                                  transferReason: CodexTransferReason = .none, lease: UIOperationLease,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        guard !expectedCustomerMessageIDs.isEmpty else { return .failed("缺少原会话客户消息") }
        return try await transferVerifiedChat(uid: uid, excludedRecipients: excludedRecipients, lease: lease,
            reasonText: transferReason.pddTransferRemark,
            open: { try await self.opener.openAndResolve(uid: uid, expectedCustomerMessageIDs: expectedCustomerMessageIDs) },
            matches: { self.matchesReplyHandoffChat(uid: uid, targets: expectedCustomerMessageIDs, in: $0) },
            beforeSubmitting: beforeSubmitting)
    }

    func transferOfficialEscalation(_ escalation: PDDOfficialEscalation, excludedRecipients: Set<String>,
                                    lease: UIOperationLease,
                                    beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        try await transferVerifiedChat(uid: escalation.uid, excludedRecipients: excludedRecipients, lease: lease,
            open: { try await self.opener.openOfficialEscalation(escalation) },
            matches: { escalation.matches($0, requireUnresolved: true) },
            confirmationMatches: { escalation.matches($0) },
            previouslyTransferred: { escalation.previousTransferRecipient(in: $0) },
            beforeSubmitting: beforeSubmitting)
    }

    func verifyOfficialEscalation(_ escalation: PDDOfficialEscalation, attempt: PDDReplyThenTransferAttempt,
                                  lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        try checkLease(lease, uid: escalation.uid)
        try await backend.prepareForeground()
        try checkLease(lease, uid: escalation.uid)
        let tree = try await opener.openOfficialEscalation(escalation)
        try checkLease(lease, uid: escalation.uid)
        if escalation.matches(tree),
           let result = replyHandoffResult(uid: escalation.uid, attempt: attempt, in: tree, allowRejection: false) {
            return result
        }
        return .ambiguous("原平台客服协助会话仍无本次转移的接收凭据")
    }

    private func transferVerifiedChat(
        uid: String, excludedRecipients: Set<String>, lease: UIOperationLease,
        reasonText: String? = nil,
        open: () async throws -> PDDAXSemanticTree, matches: @escaping (PDDAXSemanticTree) -> Bool,
        confirmationMatches: ((PDDAXSemanticTree) -> Bool)? = nil,
        previouslyTransferred: ((PDDAXSemanticTree) -> String?)? = nil,
        requireTail: Bool = true,
        beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        func verify(_ tree: PDDAXSemanticTree) throws {
            guard matches(tree) else {
                throw PDDTransferPrecommitError(detail: "无法核对原会话身份，未提交转移")
            }
        }
        var attempt: PDDReplyThenTransferAttempt?
        do {
            try checkLease(lease, uid: uid)
            try await backend.prepareForeground()
            try checkLease(lease, uid: uid)
            let initial = try await open()
            try checkLease(lease, uid: uid)
            if let recipient = previouslyTransferred?(initial) {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "official-escalation-already-transferred",
                    detail: recipient)
                return .confirmed(agentLabel: recipient)
            }
            try verify(initial)
            guard !PDDAXControlSelection.isTransferDialogVisible(in: initial.nodes) else {
                throw PDDTransferPrecommitError(detail: "转移弹窗已打开，无法核对来源")
            }
            let history = transferHistory(in: initial.rootSnapshot)
            let tailID = history?.children.last(where: {
                $0.attribute(named: "AXDOMIdentifier")?.hasPrefix("middlePanel_list_") == true
            })?.attribute(named: "AXDOMIdentifier")
            guard let agent = PDDAXIncomingTransfer.currentAgent(in: initial.rootSnapshot), !agent.isEmpty,
                  !requireTail || tailID != nil else {
                throw PDDTransferPrecommitError(detail: "转移前无法核对原会话消息或当前客服账号")
            }
            let priorNotices = history.map { noticeCounts(in: $0) } ?? [:]
            let originalID = PDDConversationSnapshotLocator.activeIdentifier(in: initial.rootSnapshot)
            let originalLocator = PDDConversationSnapshotLocator.current(in: initial.rootSnapshot)

            let opened = try await openDialog(uid: uid, initial: initial, expectedTargets: nil, lease: lease, verify: verify)
            try checkLease(lease, uid: uid)
            guard let dialog = PDDAXControlSelection.transferDialog(in: opened.nodes) else {
                throw PDDTransferPrecommitError(detail: "原转移弹窗已关闭")
            }
            // AX tokens are allocated per read. Bind the actual dialog element
            // while the chat underneath it can legitimately disappear from AX.
            let matchesDialog = try backend.bindElement(dialog.id)
            func verifyOpenDialog(_ current: PDDAXSemanticTree) throws {
                guard let dialog = PDDAXControlSelection.transferDialog(in: current.nodes),
                      matchesDialog(dialog.id) else {
                    throw PDDTransferPrecommitError(detail: "原转移弹窗已关闭或变化")
                }
                if let currentAgent = PDDAXIncomingTransfer.currentAgent(in: current.rootSnapshot),
                   !currentAgent.isEmpty, currentAgent != agent {
                    throw PDDTransferPrecommitError(detail: "转移时登录客服账号变化")
                }
                if let originalID, let currentID = PDDConversationSnapshotLocator.activeIdentifier(in: current.rootSnapshot) {
                    guard originalID == currentID else {
                        throw PDDTransferPrecommitError(detail: "转移时切换了原会话")
                    }
                } else if let originalLocator, let currentLocator = PDDConversationSnapshotLocator.current(in: current.rootSnapshot),
                          !originalLocator.couldBeSameDisplayedCustomer(as: currentLocator) {
                    throw PDDTransferPrecommitError(detail: "转移时切换了原会话")
                }
            }
            var customMenuOpened = false
            defer {
                if customMenuOpened {
                    dismissTransferDialog(uid: uid, lease: lease)
                } else {
                    dismissTransferDialog(uid: uid, lease: lease, verify: verifyOpenDialog)
                }
            }

            let (tree, actions) = try await findTransferActions(in: opened, uid: uid, lease: lease,
                currentAgent: agent, excluding: excludedRecipients, verify: verifyOpenDialog)
            let index = nextRecipientIndex(in: actions)
            guard !actions.isEmpty else { return .failed(Self.noEligibleAfterSalesAgent) }
            let action = actions[index]
            guard let control = tree.nodes.first(where: { $0.id == action.controlID }) else {
                throw PDDAXSelectionError.missing("客服转移控件")
            }
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-recipient-selected", detail: action.agentLabel)
            let matchesControl = reasonText == nil ? try backend.bindElement(action.controlID) : nil
            try press(control, uid: uid, step: "transfer-recipient-clicked")
            customMenuOpened = reasonText != nil
            try await sleep(0.15)

            do {
                try await menuSubmitter.submit(uid: uid, reasonText: reasonText, lease: lease, recipientAnchor: { current in
                    try checkLease(lease, uid: uid)
                    // The customer and recipient were verified before opening
                    // the menu. Focusing the custom input can rebuild the AX
                    // dialog and row elements even though the modal stays open.
                    if !customMenuOpened { try verifyOpenDialog(current) }
                    return try transferRecipientAnchor(action, in: current, matchesControl: matchesControl,
                        currentAgent: agent, excluding: excludedRecipients, uid: uid)
                }, beforeSubmitting: { current, submittedReason in
                    if let attempt {
                        if let observed = replyHandoffResult(uid: uid, attempt: attempt, in: current, allowRejection: true) {
                            throw PDDTransferResultObserved(result: observed)
                        }
                        return
                    }
                    let checkpoint = PDDReplyThenTransferAttempt(recipient: action.agentLabel, recipientIndex: index,
                        priorNotices: priorNotices, submittedAt: Date(),
                        baselineTailMessageID: tailID, priorRejections: transferRejections(for: action.agentLabel, in: current.rootSnapshot),
                        allowsTimestampConfirmation: requireTail ? nil : true, reasonText: submittedReason)
                    try beforeSubmitting(checkpoint)
                    attempt = checkpoint
                    AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-submit-started",
                        detail: "recipient=\(action.agentLabel); method=\(submittedReason == nil ? "direct" : "custom"); reason=\(submittedReason ?? "-")")
                })
            } catch let signal as PDDTransferResultObserved {
                return signal.result
            } catch {
                guard attempt != nil else { throw error }
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-control-failed",
                    detail: "recipient=\(action.agentLabel) \(error.localizedDescription)")
            }

            guard let attempt else { throw PDDTransferPrecommitError(detail: "确认转移前菜单已关闭") }
            for _ in 0..<10 {
                try checkLease(lease, uid: uid)
                let current = try backend.readSemanticTree()
                if (confirmationMatches.map { $0(current) } ?? matches(current)),
                   let result = replyHandoffResult(uid: uid, attempt: attempt, in: current, allowRejection: true) {
                    return result
                }
                try await sleep(0.1)
            }
            return .ambiguous("尚未在原会话确认选定客服接收转移")
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as PDDDiscoveryTimeoutAlreadyResolved {
            throw error
        } catch let error as UIOperationLeaseError {
            throw error
        } catch {
            if attempt != nil { return .ambiguous(error.localizedDescription) }
            throw PDDTransferPrecommitError(detail: error.localizedDescription)
        }
    }

    func verifyReplyThenHandoff(uid: String, expectedCustomerMessageIDs: Set<String>, attempt: PDDReplyThenTransferAttempt,
                                lease: UIOperationLease) async throws -> PDDReplyThenTransferResult {
        try checkLease(lease, uid: uid)
        try await backend.prepareForeground()
        try checkLease(lease, uid: uid)
        var tree = try backend.readSemanticTree()
        if !matchesReplyHandoffChat(uid: uid, targets: expectedCustomerMessageIDs, in: tree),
           !PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes),
           let reopened = try await opener.openExactForTransferVerification(uid: uid,
               expectedCustomerMessageIDs: expectedCustomerMessageIDs, lease: lease) {
            tree = reopened
        }
        try checkLease(lease, uid: uid)
        if matchesReplyHandoffChat(uid: uid, targets: expectedCustomerMessageIDs, in: tree),
           let result = replyHandoffResult(uid: uid, attempt: attempt, in: tree, allowRejection: false) {
            return result
        }
        return .ambiguous("原会话仍无本次转移的接收凭据")
    }

    private func checkLease(_ lease: UIOperationLease, uid: String) throws {
        try Task.checkCancellation()
        guard lease.uid == uid else { throw UIOperationLeaseError.revoked }
        try lease.validate()
    }

    private func matchesReplyHandoffChat(uid: String, targets: Set<String>, in tree: PDDAXSemanticTree) -> Bool {
        guard !targets.isEmpty, let proof = opener.recipientVerificationReason(
            uid: uid, expectedCustomerMessageIDs: targets, in: tree) else { return false }
        return ["ax-customer-id", "ax-conversation-id", "ax-customer-message-id", "ax-incoming-transfer-identity"].contains(proof)
    }

    private func transferHistory(in root: AXNodeSnapshot) -> AXNodeSnapshot? {
        func findLists(_ node: AXNodeSnapshot, inChat: Bool = false) -> [AXNodeSnapshot] {
            let inChat = inChat || node.domClasses.contains("middle-panel")
            if inChat && node.role == "AXList" && node.domClasses.contains("msg-list") { return [node] }
            return node.children.flatMap { findLists($0, inChat: inChat) }
        }
        let lists = findLists(root)
        return lists.count == 1 ? lists.first : nil
    }

    private func replyHandoffResult(uid: String, attempt: PDDReplyThenTransferAttempt, in tree: PDDAXSemanticTree,
                                    allowRejection: Bool) -> PDDReplyThenTransferResult? {
        if let history = transferHistory(in: tree.rootSnapshot) {
            let notices = noticeCounts(in: history)
            let tail = attempt.baselineTailMessageID.flatMap { tailID in
                history.children.firstIndex { $0.attribute(named: "AXDOMIdentifier") == tailID }
            }
            let notice: PDDAXIncomingTransfer.TransferNotice?
            if let tail {
                notice = history.children.dropFirst(tail + 1).flatMap { PDDAXIncomingTransfer.transferNotices(in: $0) }.last
            } else {
                // The original baseline may be outside the rendered history when
                // the verified conversation reappears. Only a stable native notice
                // from the immediate submission window can substitute for that tail.
                notice = PDDAXIncomingTransfer.transferNotices(in: history).last.flatMap { candidate in
                    guard candidate.hasStableID,
                          let milliseconds = PDDChatParser.nativeMessageMilliseconds(candidate.marker) else { return nil }
                    if let baseline = attempt.baselineTailMessageID {
                        guard let baselineMillis = PDDChatParser.nativeMessageMilliseconds(baseline),
                              milliseconds > baselineMillis else { return nil }
                    } else if attempt.allowsTimestampConfirmation != true { return nil }
                    let delta = Double(milliseconds) / 1_000 - attempt.submittedAt.timeIntervalSince1970
                    return (0...15).contains(delta) ? candidate : nil
                }
            }
            if let notice, notice.recipient == attempt.recipient, isNewNotice(notice, in: notices, after: attempt.priorNotices) {
                _ = confirmTransfer(uid: uid, account: attempt.recipient, at: attempt.recipientIndex)
                return .confirmed(agentLabel: attempt.recipient)
            }
        }
        if allowRejection,
           let detail = transferRejections(for: attempt.recipient, in: tree.rootSnapshot).subtracting(attempt.priorRejections).sorted().first {
            return .explicitRejection(detail)
        }
        return nil
    }

    private func transferRejections(for recipient: String, in root: AXNodeSnapshot) -> Set<String> {
        let name = PDDTransferMenuControls.normalized(recipient)
        var accepted = Set(["转移给\(name)失败", "无法转移给\(name)"])
        for reason in ["不在线", "已离线", "拒绝接收", "接待人数已达上限"] {
            for prefix in ["转移失败", "转移会话失败", "会话转移失败"] {
                accepted.insert("\(prefix)：\(name)\(reason)")
                accepted.insert("\(prefix):\(name)\(reason)")
            }
        }
        func texts(_ node: AXNodeSnapshot) -> [String] {
            ["AXValue", "AXTitle", "AXDescription"].compactMap(node.attribute(named:))
                .filter { !$0.isEmpty } + node.children.flatMap(texts)
        }
        func visit(_ node: AXNodeSnapshot) -> [String] {
            guard node.domClasses.isDisjoint(with: ["onemsg", "buyer-item", "cs-item", "conversation-list", "chat-list-box"]) else { return [] }
            guard node.role == "AXAlert" else { return node.children.flatMap(visit) }
            return texts(node).map {
                PDDTransferMenuControls.normalized($0).trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
            }.filter(accepted.contains)
        }
        return Set(visit(root))
    }

    func transferDiscoveryTimeout(uid: String, excludedRecipients: Set<String>, lease: UIOperationLease,
                                  open: () async throws -> PDDAXSemanticTree,
                                  matches: @escaping (PDDAXSemanticTree) -> Bool,
                                  confirmationMatches: @escaping (PDDAXSemanticTree) -> Bool,
                                  beforeSubmitting: @escaping (PDDReplyThenTransferAttempt) throws -> Void
    ) async throws -> PDDReplyThenTransferResult {
        try await transferVerifiedChat(uid: uid, excludedRecipients: excludedRecipients, lease: lease,
            open: open, matches: matches, confirmationMatches: confirmationMatches, requireTail: false,
            beforeSubmitting: beforeSubmitting)
    }

    func verifyDiscoveryTimeout(uid: String, attempt: PDDReplyThenTransferAttempt, lease: UIOperationLease,
                                open: () async throws -> PDDAXSemanticTree,
                                matches: (PDDAXSemanticTree) -> Bool) async throws -> PDDReplyThenTransferResult {
        try checkLease(lease, uid: uid)
        try await backend.prepareForeground()
        try checkLease(lease, uid: uid)
        let tree = try await open()
        try checkLease(lease, uid: uid)
        if matches(tree), let result = replyHandoffResult(uid: uid, attempt: attempt, in: tree, allowRejection: false) {
            return result
        }
        return .ambiguous("原捕获超时会话仍无本次转移的接收凭据")
    }

    private func transferInRotation(uid: String, expectedTargets: Set<String>?,
                                    lease: UIOperationLease,
                                    verify: ((PDDAXSemanticTree) throws -> Void)? = nil,
                                    beforeInvokingTransfer: (() throws -> Void)? = nil) async throws -> AutoReplyTransferResult {
        try lease.validate()
        var tree: PDDAXSemanticTree
        do {
            try await backend.prepareForeground()
            try lease.validate()
            if let verify {
                tree = try backend.readSemanticTree()
                guard !PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) else {
                    throw PDDTransferPrecommitError(detail: "转移弹窗已打开，无法安全确认来源")
                }
                try verify(tree)
            } else if let expectedTargets {
                tree = try await opener.openAndResolve(uid: uid, expectedCustomerMessageIDs: expectedTargets)
            } else {
                tree = try await opener.openAndResolve(uid: uid)
            }
        }
        catch is CancellationError { throw CancellationError() }
        catch { throw PDDTransferPrecommitError(detail: error.localizedDescription) }
        try lease.validate()

        if let expectedTargets { try verifyHostedTransferTargets(expectedTargets, in: tree) }
        let originalID = PDDConversationSnapshotLocator.activeIdentifier(in: tree.rootSnapshot)
        let originalLocator = PDDConversationSnapshotLocator.current(in: tree.rootSnapshot)
        let originalAgent = PDDAXIncomingTransfer.currentAgent(in: tree.rootSnapshot)
        var priorNotices = noticeCounts(in: tree.rootSnapshot)

        try beforeInvokingTransfer?()
        if !PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) {
            tree = try await openDialog(uid: uid, initial: tree, expectedTargets: expectedTargets, lease: lease, verify: verify)
        }
        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-dialog-opened")
        defer { dismissTransferDialog(uid: uid, lease: lease) }

        var attemptedLabels = Set<String>()
        while true {
            try lease.validate()
            let agent = originalAgent ?? PDDAXIncomingTransfer.currentAgent(in: tree.rootSnapshot)
            guard let dialog = PDDAXControlSelection.transferDialog(in: tree.nodes) else {
                throw PDDTransferPrecommitError(detail: "无法验证转移弹窗")
            }
            let matchesDialog = try backend.bindElement(dialog.id)
            func verifyDialog(_ current: PDDAXSemanticTree) throws {
                guard let dialog = PDDAXControlSelection.transferDialog(in: current.nodes),
                      matchesDialog(dialog.id) else {
                    throw PDDTransferPrecommitError(detail: "原转移弹窗已关闭或变化")
                }
                if let agent, let liveAgent = PDDAXIncomingTransfer.currentAgent(in: current.rootSnapshot),
                   !liveAgent.isEmpty, liveAgent != agent {
                    throw PDDTransferPrecommitError(detail: "转移时登录客服账号变化")
                }
                if let originalID, let currentID = PDDConversationSnapshotLocator.activeIdentifier(in: current.rootSnapshot) {
                    guard originalID == currentID else {
                        throw PDDTransferPrecommitError(detail: "转移时切换了原会话")
                    }
                } else if let originalLocator, let currentLocator = PDDConversationSnapshotLocator.current(in: current.rootSnapshot),
                          !originalLocator.couldBeSameDisplayedCustomer(as: currentLocator) {
                    throw PDDTransferPrecommitError(detail: "转移时切换了原会话")
                }
            }
            let (freshTree, actions) = try await findTransferActions(in: tree, uid: uid, lease: lease,
                currentAgent: agent, excluding: attemptedLabels, verify: verifyDialog)
            tree = freshTree
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-rotation-candidates",
                detail: actions.map(\.agentLabel).joined(separator: ","))
            let start = nextRecipientIndex(in: actions)
            let index = (start..<actions.count).first { !attemptedLabels.contains(actions[$0].agentLabel) }
                ?? (0..<start).first { !attemptedLabels.contains(actions[$0].agentLabel) }
            guard let index else {
                let reason = attemptedLabels.isEmpty ? Self.noEligibleAfterSalesAgent
                    : "已尝试全部可转移客服，均未确认转移成功"
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-failed", detail: reason)
                return .failed(reason)
            }
            let action = actions[index]
            attemptedLabels.insert(action.agentLabel)
            guard isUsable(action.frame) else {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-invalid-recipient-frame", detail: action.agentLabel)
                continue
            }

            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-recipient-selected", detail: action.agentLabel)
            guard let control = tree.nodes.first(where: { $0.id == action.controlID }) else {
                throw PDDAXSelectionError.missing("客服转移控件")
            }
            let matchesControl = try backend.bindElement(action.controlID)
            priorNotices.merge(noticeCounts(in: tree.rootSnapshot), uniquingKeysWith: max)
            let priorRejections = transferRejections(for: action.agentLabel, in: tree.rootSnapshot)
            var submissionStarted = false
            try press(control, uid: uid, step: "transfer-recipient-clicked")
            try await sleep(0.15)
            try lease.validate()
            do {
                try await menuSubmitter.submit(uid: uid, reasonText: nil, lease: lease, recipientAnchor: { current in
                    try lease.validate()
                    try verifyDialog(current)
                    return try transferRecipientAnchor(action, in: current, matchesControl: matchesControl,
                        currentAgent: agent, uid: uid)
                }, beforeSubmitting: { _, _ in
                    submissionStarted = true
                    AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-submit-started",
                        detail: action.agentLabel)
                })
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as UIOperationLeaseError {
                throw error
            } catch {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-control-failed",
                    detail: "recipient=\(action.agentLabel) \(error.localizedDescription)")
                guard submissionStarted else { throw PDDTransferPrecommitError(detail: error.localizedDescription) }
                // Observe the result before any other recipient is attempted: a menu item may submit directly.
                let result = try await waitForTransferResult(uid: uid, targets: expectedTargets,
                    recipient: action.agentLabel, priorNotices: priorNotices, lease: lease)
                if result.succeeded {
                    return confirmTransfer(uid: uid, account: action.agentLabel, at: index)
                }
                // An unresolved menu must never fall through into another recipient's controls.
                return .failed("无法定位转移确认控件：\(error.localizedDescription)")
            }

            guard submissionStarted else { throw PDDTransferPrecommitError(detail: "确认转移前菜单已关闭") }
            let confirmation = try await waitForTransferResult(uid: uid, targets: expectedTargets,
                recipient: action.agentLabel, priorNotices: priorNotices, lease: lease)
            if confirmation.succeeded {
                return confirmTransfer(uid: uid, account: action.agentLabel, at: index)
            }
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-not-confirmed", detail: action.agentLabel)
            if !PDDAXControlSelection.isTransferDialogVisible(in: confirmation.tree.nodes) {
                return .failed("转移弹窗已关闭，但未确认接收客服为选定客服；停止进一步转移")
            }
            // An open dialog alone says nothing about whether the platform
            // accepted the click. Try another agent only after a fresh explicit
            // rejection of this particular recipient in the same dialog.
            do { try verifyDialog(confirmation.tree) }
            catch { return .failed("转移结果待核对；停止进一步转移：\(error.localizedDescription)") }
            guard !transferRejections(for: action.agentLabel, in: confirmation.tree.rootSnapshot)
                .subtracting(priorRejections).isEmpty else {
                return .failed("尚未确认选定客服接收转移；停止进一步转移")
            }
            tree = confirmation.tree
        }
    }

    private typealias TransferAction = PDDOrdinaryTransferAction<AXElementToken>

    private func findTransferActions(
        in initial: PDDAXSemanticTree, uid: String, lease: UIOperationLease,
        currentAgent: String?, excluding excluded: Set<String>,
        verify: (PDDAXSemanticTree) throws -> Void
    ) async throws -> (PDDAXSemanticTree, [TransferAction]) {
        var tree = initial
        func readNext() async throws {
            try await sleep(0.15)
            try checkLease(lease, uid: uid)
            tree = try backend.readSemanticTree()
            try verify(tree)
        }
        func page() throws -> (all: [TransferAction], eligible: [TransferAction], viewport: CGRect?, clip: CGRect?) {
            guard let dialog = PDDAXControlSelection.transferDialog(in: tree.nodes) else {
                throw PDDTransferPrecommitError(detail: "原转移弹窗已关闭")
            }
            let actions = try PDDAXControlSelection.ordinaryTransferActions(in: tree.nodes, includeOffscreen: true)
            let exclusions = savedTransferExclusions.union(excluded)
            let eligible = actions.filter {
                PDDAXControlSelection.isEligibleTransferAction($0, currentAgent: currentAgent, excluding: exclusions)
            }
            let viewport = PDDAXControlSelection.transferTableViewport(in: tree.nodes, dialog: dialog, actions: actions)
            let clip = viewport ?? (PDDTransferMenuControls.valid(dialog.frame) ? dialog.frame : nil)
            return (actions, eligible, viewport, clip)
        }
        func visible(_ actions: [TransferAction], in viewport: CGRect?) -> [TransferAction] {
            actions.filter { PDDAXControlSelection.isVisibleTransferAction($0, in: viewport) }
        }

        try checkLease(lease, uid: uid)
        try verify(tree)
        var current = try page()
        for _ in 0..<5 where current.eligible.isEmpty {
            try await readNext()
            current = try page()
        }
        let initialVisible = visible(current.eligible, in: current.clip)
        if !initialVisible.isEmpty { return (tree, initialVisible) }

        let exclusions = savedTransferExclusions.union(excluded)
        let blocked = current.all.filter { exclusions.contains($0.agentLabel) }.count
        let otherRejected = current.all.count - current.eligible.count - blocked
        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-table-search",
            detail: "rows=\(current.all.count); eligible_offscreen=\(current.eligible.count); excluded=\(blocked); account_or_role_rejected=\(otherRejected)")
        if !current.eligible.isEmpty {
            let target = current.eligible[nextRecipientIndex(in: current.eligible)]
            try checkLease(lease, uid: uid)
            if try backend.scrollToVisible(target.controlID) {
                try await readNext()
                current = try page()
                guard current.eligible.contains(where: { $0.agentLabel == target.agentLabel }) else {
                    throw PDDTransferPrecommitError(detail: "滚动后无法核对选定的售后客服")
                }
                let revealed = visible(current.eligible, in: current.clip)
                if revealed.contains(where: { $0.agentLabel == target.agentLabel }) {
                    return (tree, revealed)
                }
            }
        }

        // Scan both directions in case the pane retained a previous scroll offset.
        var moved = false
        for direction: Int32 in [-1, 1] {
            var reachedEnd = false
            for _ in 0..<8 {
                guard let viewport = current.viewport, !current.all.isEmpty else { break }
                let before = current.all.map { "\($0.agentLabel):\($0.frame)" }
                let distance = Int32(max(1, min(viewport.height * 0.75, 500)))
                try checkLease(lease, uid: uid)
                guard try clicker.scroll(at: CGPoint(x: viewport.midX, y: viewport.midY),
                                         pixels: direction * distance) else { break }
                try await readNext()
                current = try page()
                if current.all.map({ "\($0.agentLabel):\($0.frame)" }) == before {
                    try await readNext()
                    current = try page()
                }
                let revealed = visible(current.eligible, in: current.clip)
                if !revealed.isEmpty { return (tree, revealed) }
                if current.all.map({ "\($0.agentLabel):\($0.frame)" }) != before {
                    moved = true
                } else if current.viewport != nil, !visible(current.all, in: current.clip).isEmpty {
                    reachedEnd = true
                    break
                }
            }
            guard reachedEnd else {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-table-incomplete",
                    detail: "rows=\(current.all.count); eligible=\(current.eligible.count); scroll_boundary_unverified")
                throw PDDTransferPrecommitError(detail: BilingualText.lines(
                    "无法完整读取转移客服列表", "Could not inspect the full transfer recipient list"))
            }
        }
        guard moved || visible(current.all, in: current.clip).count == current.all.count else {
            throw PDDTransferPrecommitError(detail: BilingualText.lines(
                "转移客服列表未滚动", "Transfer recipient list did not scroll"))
        }
        guard current.eligible.isEmpty else {
            throw PDDTransferPrecommitError(detail: BilingualText.lines(
                "无法显示合格售后的转移控件", "Could not reveal an eligible after-sales transfer control"))
        }
        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-table-exhausted",
            detail: "rows=\(current.all.count); eligible=0")
        return (tree, [])
    }

    private static let noEligibleAfterSalesAgent = BilingualText.lines(
        "未找到可转移的售后客服", "No eligible after-sales agent"
    )

    private var savedTransferExclusions: Set<String> {
        PDDTransferExclusions.names(
            from: UserDefaults.standard.string(forKey: PDDTransferExclusions.defaultsKey) ?? ""
        )
    }

    private func transferRecipientAnchor(
        _ selected: PDDOrdinaryTransferAction<AXElementToken>, in tree: PDDAXSemanticTree,
        matchesControl: ((AXElementToken) -> Bool)?, currentAgent: String?, excluding excluded: Set<String> = [],
        uid: String
    ) throws -> CGRect {
        let matches = try PDDAXControlSelection.ordinaryTransferActions(in: tree.nodes).filter {
            $0.agentLabel == selected.agentLabel
        }
        guard matches.count == 1, let row = matches.first else {
            throw PDDTransferPrecommitError(detail: "售后客服行无法唯一确认（可见匹配：\(matches.count)）")
        }
        guard matchesControl?(row.controlID) ?? true else {
            throw PDDTransferPrecommitError(detail: "选定售后客服的转移控件已更换")
        }
        guard PDDAXControlSelection.isEligibleTransferAction(row, currentAgent: currentAgent,
            excluding: savedTransferExclusions.union(excluded)) else {
            throw PDDTransferPrecommitError(detail: "选定客服已不符合售后转移条件")
        }
        if row.frame != selected.frame {
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-recipient-control-moved",
                detail: "recipient=\(row.agentLabel); previous=\(selected.frame); current=\(row.frame)")
        }
        return row.frame
    }

    private func dismissTransferDialog(uid: String, lease: UIOperationLease,
                                       verify: ((PDDAXSemanticTree) throws -> Void)? = nil) {
        guard (try? lease.validate()) != nil,
              let current = try? backend.readSemanticTree(),
              PDDAXControlSelection.isTransferDialogVisible(in: current.nodes) else { return }
        do {
            try verify?(current)
            try lease.validate()
            if let close = PDDAXControlSelection.transferDialogCloseControl(in: current.nodes) {
                try press(close, uid: uid, step: "transfer-dialog-close-clicked")
            } else if let point = PDDAXControlSelection.transferDialogDismissPoint(in: current.nodes) {
                // Escape is also a PDD close-chat shortcut; use a verified modal backdrop.
                try clicker.click(at: point)
            } else {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-dialog-cleanup-unavailable",
                    detail: "No verified close control or modal backdrop")
                return
            }
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-dialog-dismissed",
                detail: "Remaining transfer dialog dismissal requested; other conversations continue")
        } catch {
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-dialog-cleanup-failed", detail: error.localizedDescription)
        }
    }

    private func nextRecipientIndex(in actions: [PDDOrdinaryTransferAction<AXElementToken>]) -> Int {
        guard !actions.isEmpty, let lastConfirmedRecipient else { return 0 }
        if let index = actions.firstIndex(where: { $0.agentLabel == lastConfirmedRecipient.account }) {
            return (index + 1) % actions.count
        }
        // If the previous recipient left the list, start at its former slot.
        return max(0, lastConfirmedRecipient.index) % actions.count
    }

    private func confirmTransfer(uid: String, account: String, at index: Int) -> AutoReplyTransferResult {
        let position = RotationPosition(account: account, index: index)
        lastConfirmedRecipient = position
        if let rotationURL {
            do {
                try JSONEncoder().encode(position).write(to: rotationURL, options: .atomic)
            } catch {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-rotation-save-failed", detail: error.localizedDescription)
            }
        }
        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-confirmed", detail: account)
        return .transferred(agentLabel: account)
    }

    private func verifyHostedTransferTargets(_ expectedTargets: Set<String>, in tree: PDDAXSemanticTree) throws {
        let messages = PDDChatParser.parse(root: tree.rootSnapshot).messages
        let visibleTargets = Set(messages.filter { $0.sender == .customer }.map(\.id))
        guard expectedTargets.isSubset(of: visibleTargets),
              let target = messages.lastIndex(where: { $0.sender == .customer && expectedTargets.contains($0.id) })
        else { throw PDDTransferPrecommitError(detail: "无法在当前会话核对全部待转接消息") }
        guard !messages.dropFirst(target + 1).contains(where: { $0.sender == .service }) else {
            throw PDDHostedTransferAlreadyAnswered()
        }
    }

    private func openDialog(uid: String, initial: PDDAXSemanticTree, expectedTargets: Set<String>?,
                            lease: UIOperationLease, verify: ((PDDAXSemanticTree) throws -> Void)?) async throws -> PDDAXSemanticTree {
        var tree = initial
        for attempt in 1...3 {
            try lease.validate()
            if attempt > 1 {
                try await backend.prepareForeground()
                try lease.validate()
                tree = try backend.readSemanticTree()
                if PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) { return tree }
                if let verify {
                    try verify(tree)
                } else if let expectedTargets {
                    tree = try await opener.openAndResolve(uid: uid, expectedCustomerMessageIDs: expectedTargets)
                    try verifyHostedTransferTargets(expectedTargets, in: tree)
                } else {
                    tree = try await opener.openAndResolve(uid: uid)
                }
            }
            try lease.validate()
            if PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) { return tree }
            let id = try PDDAXControlSelection.transferConversationTrigger(in: tree.nodes)
            guard let trigger = tree.nodes.first(where: { $0.id == id }), isUsable(trigger.frame) else {
                throw PDDConversationTransferError.invalidControlFrame("转移会话")
            }
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-open-attempt", detail: "attempt=\(attempt)/3 foreground prepared")
            do {
                try press(trigger, uid: uid, step: "transfer-trigger-clicked", forceCoordinate: attempt > 1)
            } catch {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-trigger-action-failed", detail: error.localizedDescription)
            }
            if let opened = try await waitForDialog(lease: lease) { return opened }
            tree = try backend.readSemanticTree()
        }
        saveOpenFailure(uid: uid, tree: tree)
        throw PDDAXSelectionError.missing("转移会话弹窗（已前置窗口并重新定位重试3次）")
    }

    private func waitForDialog(lease: UIOperationLease) async throws -> PDDAXSemanticTree? {
        for _ in 0..<20 {
            try lease.validate()
            let tree = try backend.readSemanticTree()
            if PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) { return tree }
            try await sleep(0.1)
        }
        return nil
    }

    private func saveOpenFailure(uid: String, tree: PDDAXSemanticTree) {
        guard let logRoot else { return }
        do {
            let nodes: [[String: Any]] = tree.nodes.filter { node in
                ["AXWindow", "AXWebArea"].contains(node.role)
                    || [node.value, node.title].compactMap { $0 }.contains { $0.contains("转移") || $0 == "请输入内容" }
                    || node.domClasses.contains { $0.contains("transfer") || $0.contains("dialog") }
            }.map { node in
                ["token": node.id.rawValue, "role": node.role, "value": node.value ?? "", "title": node.title ?? "",
                 "actions": Array(node.actionNames), "classes": Array(node.domClasses),
                 "frame": ["x": node.frame.minX, "y": node.frame.minY, "width": node.frame.width, "height": node.frame.height]]
            }
            let data = try JSONSerialization.data(
                withJSONObject: ["uid": uid, "nodes": nodes], options: [.prettyPrinted, .sortedKeys]
            )
            let url = try AutomationStepLog.writeDiagnostic(
                root: logRoot, folder: .transfer, name: "open-failed-\(UUID().uuidString).json", data: data
            )
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-open-diagnostic-saved", detail: url.path)
        } catch {
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-open-diagnostic-failed", detail: error.localizedDescription)
        }
    }

    private func noticeCounts(in root: AXNodeSnapshot) -> [PDDAXIncomingTransfer.TransferNotice: Int] {
        Dictionary(PDDAXIncomingTransfer.transferNotices(in: root).map { ($0, 1) }, uniquingKeysWith: +)
    }

    private func isNewNotice(_ notice: PDDAXIncomingTransfer.TransferNotice,
                             in current: [PDDAXIncomingTransfer.TransferNotice: Int],
                             after baseline: [PDDAXIncomingTransfer.TransferNotice: Int]) -> Bool {
        let earlier = baseline[notice] ?? 0
        return earlier == 0 || (!notice.hasStableID && current[notice, default: 0] > earlier)
    }

    private func waitForTransferResult(
        uid: String, targets: Set<String>?,
        recipient: String,
        priorNotices: [PDDAXIncomingTransfer.TransferNotice: Int],
        lease: UIOperationLease
    ) async throws -> (succeeded: Bool, tree: PDDAXSemanticTree) {
        var latest = try backend.readSemanticTree()
        for _ in 0..<10 {
            try lease.validate()
            if !PDDAXControlSelection.isTransferDialogVisible(in: latest.nodes),
               targets.map({ matchesReplyHandoffChat(uid: uid, targets: $0, in: latest) }) ?? true,
               let history = targets == nil ? latest.rootSnapshot : transferHistory(in: latest.rootSnapshot) {
                let notices = PDDAXIncomingTransfer.transferNotices(in: history)
                if let notice = notices.last, notice.recipient == recipient,
                   isNewNotice(notice, in: noticeCounts(in: history), after: priorNotices) {
                    return (true, latest)
                }
            }
            try await sleep(0.1)
            latest = try backend.readSemanticTree()
        }
        return (false, latest)
    }

    private func isUsable(_ frame: CGRect) -> Bool {
        PDDTransferMenuControls.valid(frame)
    }

    private func press(_ node: PDDAXSemanticNode<AXElementToken>, uid: String, step: String, forceCoordinate: Bool = false) throws {
        let useAX = node.actionNames.contains("AXPress") && !forceCoordinate
        if useAX { try backend.performPress(node.id) }
        else { try clicker.click(at: CGPoint(x: node.frame.midX, y: node.frame.midY)) }
        AutomationStepLog.record(root: logRoot, uid: uid, step: step,
            detail: "route=\(useAX ? "AXPress" : "AX-frame") x=\(node.frame.midX) y=\(node.frame.midY)")
    }
}

@MainActor
final class CGEventPDDTransferClicker: PDDTransferClicking {
    func scroll(at point: CGPoint, pixels: Int32) throws -> Bool {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
            wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0) else {
            throw PDDConversationTransferError.clickFailed
        }
        try hover(at: point)
        event.location = point
        event.post(tap: .cghidEventTap)
        return true
    }

    func hover(at point: CGPoint) throws {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
            mouseCursorPosition: point, mouseButton: .left) else { throw PDDConversationTransferError.clickFailed }
        event.post(tap: .cghidEventTap)
    }
    func click(at point: CGPoint) throws {
        guard let moved = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                 mouseCursorPosition: point, mouseButton: .left), let down = CGEvent(
            mouseEventSource: nil, mouseType: .leftMouseDown,
            mouseCursorPosition: point, mouseButton: .left
        ), let up = CGEvent(
            mouseEventSource: nil, mouseType: .leftMouseUp,
            mouseCursorPosition: point, mouseButton: .left
        ) else { throw PDDConversationTransferError.clickFailed }
        moved.post(tap: .cghidEventTap)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

}
