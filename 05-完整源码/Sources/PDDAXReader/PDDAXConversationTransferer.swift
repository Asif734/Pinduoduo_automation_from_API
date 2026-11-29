import ApplicationServices
import Foundation

@MainActor
protocol PDDLiveConversationTransferring: AnyObject {
    func transferToAnyHuman(
        uid: String, lease: UIOperationLease
    ) async throws -> AutoReplyTransferResult
    func transferHostedFailure(uid: String, expectedCustomerMessageIDs: Set<String>,
                               lease: UIOperationLease) async throws -> AutoReplyTransferResult
    func transferDiscoveryTimeout(uid: String, lease: UIOperationLease,
                                  verify: @escaping (PDDAXSemanticTree) throws -> Void,
                                  beforeInvokingTransfer: @escaping () throws -> Void) async throws -> AutoReplyTransferResult
}

extension PDDLiveConversationTransferring {
    func transferDiscoveryTimeout(uid: String, lease: UIOperationLease,
                                  verify: @escaping (PDDAXSemanticTree) throws -> Void,
                                  beforeInvokingTransfer: @escaping () throws -> Void) async throws -> AutoReplyTransferResult {
        .failed("转接执行器无法核对捕获超时会话")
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
}

extension PDDTransferClicking {
    func hover(at point: CGPoint) throws {}
}

/// Only a failure before any transfer control was invoked permits automatic retry.
struct PDDTransferPrecommitError: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
}

private struct PDDHostedTransferAlreadyAnswered: LocalizedError {
    var errorDescription: String? { "待转接消息之后已有客服回复；请人工核对是否仍需转接" }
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

    func transferDiscoveryTimeout(uid: String, lease: UIOperationLease,
                                  verify: @escaping (PDDAXSemanticTree) throws -> Void,
                                  beforeInvokingTransfer: @escaping () throws -> Void) async throws -> AutoReplyTransferResult {
        try await transferInRotation(uid: uid, expectedTargets: nil, lease: lease,
            verify: verify, beforeInvokingTransfer: beforeInvokingTransfer)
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
        var priorNotices = noticeCounts(in: tree)

        try beforeInvokingTransfer?()
        if !PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) {
            tree = try await openDialog(uid: uid, initial: tree, expectedTargets: expectedTargets, lease: lease, verify: verify)
        }
        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-dialog-opened")
        defer {
            if (try? lease.validate()) != nil,
               let current = try? backend.readSemanticTree(),
               PDDAXControlSelection.isTransferDialogVisible(in: current.nodes) {
                do {
                    var dismissed = true
                    if let close = PDDAXControlSelection.transferDialogCloseControl(in: current.nodes) {
                        try press(close, uid: uid, step: "transfer-dialog-close-clicked")
                    } else if let point = PDDAXControlSelection.transferDialogDismissPoint(in: current.nodes) {
                        // Click only the modal backdrop. Escape is also a PDD close-chat shortcut.
                        try clicker.click(at: point)
                    } else {
                        dismissed = false
                        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-dialog-cleanup-unavailable",
                            detail: "No verified close control or modal backdrop")
                    }
                    if dismissed {
                        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-dialog-dismissed",
                            detail: "Remaining transfer dialog dismissal requested; other conversations continue")
                    }
                } catch {
                    AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-dialog-cleanup-failed", detail: error.localizedDescription)
                }
            }
        }

        var attemptedLabels = Set<String>()
        while true {
            try lease.validate()
            try verify?(tree)
            let actions = try PDDAXControlSelection.eligibleTransferActions(in: tree.nodes)
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-rotation-candidates",
                detail: actions.map(\.agentLabel).joined(separator: ","))
            let start = nextRecipientIndex(in: actions)
            let index = (start..<actions.count).first { !attemptedLabels.contains(actions[$0].agentLabel) }
                ?? (0..<start).first { !attemptedLabels.contains(actions[$0].agentLabel) }
            guard let index else {
                let reason = actions.isEmpty ? "未找到可转移的客服账号"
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
            priorNotices.merge(noticeCounts(in: tree), uniquingKeysWith: max)
            try press(control, uid: uid, step: "transfer-recipient-clicked")
            try await sleep(0.15)
            try lease.validate()
            if let verify { try verify(backend.readSemanticTree()) }
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-submit-started", detail: action.agentLabel)
            do {
                try await menuSubmitter.submit(uid: uid, anchor: action.frame, lease: lease)
            } catch {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-control-failed",
                    detail: "recipient=\(action.agentLabel) \(error.localizedDescription)")
                // Observe the result before any other recipient is attempted: a menu item may submit directly.
                let result = try await waitForTransferResult(recipient: action.agentLabel, priorNotices: priorNotices, lease: lease)
                if result.succeeded {
                    return confirmTransfer(uid: uid, account: action.agentLabel, at: index)
                }
                // An unresolved menu must never fall through into another recipient's controls.
                return .failed("无法定位转移确认控件：\(error.localizedDescription)")
            }

            let confirmation = try await waitForTransferResult(recipient: action.agentLabel, priorNotices: priorNotices, lease: lease)
            if confirmation.succeeded {
                return confirmTransfer(uid: uid, account: action.agentLabel, at: index)
            }
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-not-confirmed", detail: action.agentLabel)
            if !PDDAXControlSelection.isTransferDialogVisible(in: confirmation.tree.nodes) {
                return .failed("转移弹窗已关闭，但未确认接收客服为选定客服；停止进一步转移")
            }
            tree = confirmation.tree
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

    private func noticeCounts(in tree: PDDAXSemanticTree) -> [PDDAXIncomingTransfer.TransferNotice: Int] {
        Dictionary(PDDAXIncomingTransfer.transferNotices(in: tree.rootSnapshot).map { ($0, 1) }, uniquingKeysWith: +)
    }

    private func waitForTransferResult(
        recipient: String,
        priorNotices: [PDDAXIncomingTransfer.TransferNotice: Int],
        lease: UIOperationLease
    ) async throws -> (succeeded: Bool, tree: PDDAXSemanticTree) {
        var latest = try backend.readSemanticTree()
        for _ in 0..<10 {
            try lease.validate()
            if !PDDAXControlSelection.isTransferDialogVisible(in: latest.nodes) {
                let notices = PDDAXIncomingTransfer.transferNotices(in: latest.rootSnapshot)
                if let notice = notices.last, notice.recipient == recipient {
                    let priorCount = priorNotices[notice] ?? 0
                    if priorCount == 0 || (!notice.hasStableID && notices.filter { $0 == notice }.count > priorCount) {
                        return (true, latest)
                    }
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
