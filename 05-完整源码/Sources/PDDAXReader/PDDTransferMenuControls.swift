import Foundation
import Vision

extension CodexTransferReason {
    var pddTransferRemark: String? {
        switch self {
        case .customerExplicitlyRequestedHuman: return "需要人工客服"
        case .troubleshootingExhausted: return "故障排查"
        case .explicitReturnRefund: return "退货退款"
        case .remoteAssistance: return "远程协助"
        case .refundOperation: return "退款处理"
        case .logisticsLookup: return "物流查询"
        case .none: return nil
        }
    }
}

struct PDDCustomTransferRemarkControls<ID: Hashable> {
    let menu: PDDAXSemanticNode<ID>
    let field: PDDAXSemanticNode<ID>
    let send: PDDAXSemanticNode<ID>
    let count: Int

    var sendEnabled: Bool {
        !send.domClasses.contains("disabled") && !send.domClasses.contains("is-disabled")
    }
}

/// Only the selected recipient's menu is eligible. Never use the chat composer Send.
enum PDDTransferMenuControls {
    static let reason = "无原因直接转移"
    static let labels = [reason, "催发货", "催售后处理", "发货/物流问题", "退款/退货问题", "换货问题", "发送"]
    static let customRemarkPlaceholders = ["其它转移原因", "其他转移原因"]

    static func normalized(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    static func valid(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite && rect.minX.isFinite && rect.minY.isFinite
            && rect.width > 1 && rect.height > 1
    }

    static func axControl<ID: Hashable>(in nodes: [PDDAXSemanticNode<ID>],
                                       label: String, anchor: CGRect,
                                       reasonFrame: CGRect? = nil) -> PDDAXSemanticNode<ID>? {
        let matches = nodes.filter { node in
            valid(node.frame) && texts(node)
                .contains { normalized($0) == label }
                && nearMenu(node.frame, anchor: anchor)
                && (reasonFrame.map { sameRowSend(node.frame, reason: $0) } ?? true)
        }
        // Parent and text child can expose the same label. Collapse only overlapping controls.
        guard let first = matches.first,
              matches.allSatisfy({ $0.frame.intersects(first.frame) }) else { return nil }
        return matches.first(where: { $0.actionNames.contains("AXPress") })
            ?? matches.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    static func texts<ID>(_ node: PDDAXSemanticNode<ID>) -> [String] {
        [node.value, node.title, node.accessibilityDescription].compactMap { $0 }
    }

    /// Chromium sometimes exposes the highlighted row as one text element, with
    /// no independently addressable Send. This is an anchor, never a Send target.
    static func combinedReasonRow<ID: Hashable>(
        in nodes: [PDDAXSemanticNode<ID>], anchor: CGRect
    ) -> PDDAXSemanticNode<ID>? {
        let index = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let matches = nodes.filter { node in
            valid(node.frame) && node.frame.height <= 80 && node.frame.width <= 600
                && nearMenu(node.frame, anchor: anchor)
                && texts(node).contains { normalized($0) == reason + "发送" }
                && belongsToReasonMenu(node, index: index, nodes: nodes)
        }
        guard let first = matches.first,
              matches.allSatisfy({ $0.frame.intersects(first.frame) }) else { return nil }
        return matches.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    static func combinedRowSend<ID: Hashable>(
        in nodes: [PDDAXSemanticNode<ID>], row: PDDAXSemanticNode<ID>
    ) -> PDDAXSemanticNode<ID>? {
        let index = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let matches = nodes.filter { node in
            node.id != row.id && valid(node.frame)
                && texts(node).contains { normalized($0) == "发送" }
                && insideSendPortion(node.frame, row: row.frame)
                && (isDescendant(node, of: row.id, index: index)
                    || row.parentID.flatMap { index[$0] }.map { parent in
                        parent.frame.height <= 80 && parent.frame.width <= 600
                            && parent.frame.contains(row.frame)
                            && isDescendant(node, of: parent.id, index: index)
                    } == true)
        }
        guard let first = matches.first,
              matches.allSatisfy({ $0.frame.intersects(first.frame) }) else { return nil }
        return matches.first { $0.actionNames.contains("AXPress") }
            ?? matches.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    static func customRemark<ID: Hashable>(
        in nodes: [PDDAXSemanticNode<ID>], anchor: CGRect
    ) -> PDDCustomTransferRemarkControls<ID>? {
        let index = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let menus = nodes.filter {
            $0.domClasses.contains("transform-list-popover") && valid($0.frame)
                && $0.frame.width <= 600 && $0.frame.height <= 900 && nearMenu($0.frame, anchor: anchor)
        }
        guard menus.count == 1, let menu = menus.first else { return nil }
        let boxes = nodes.filter {
            $0.domClasses.contains("transfer-remark-edit-box") && valid($0.frame)
                && menu.frame.insetBy(dx: -4, dy: -4).contains($0.frame)
                && isDescendant($0, of: menu.id, index: index)
        }
        guard boxes.count == 1, let box = boxes.first else { return nil }
        let contents = nodes.filter {
            valid($0.frame) && box.frame.insetBy(dx: -4, dy: -4).contains($0.frame)
                && isDescendant($0, of: box.id, index: index)
        }
        let fields = contents.filter {
            $0.role == "AXTextField" && $0.isSettable && $0.domClasses.contains("el-input__inner")
        }
        let sends = contents.filter { control in
            control.domClasses.contains("edit-submit-span")
                && contents.contains { child in
                    isDescendant(child, of: control.id, index: index)
                        && texts(child).contains { normalized($0) == "发送" }
                }
        }
        let counters = contents.compactMap { node -> Int? in
            guard node.role == "AXStaticText",
                  let value = node.value, value.range(of: #"^[0-9]+/60$"#, options: .regularExpression) != nil
            else { return nil }
            return Int(value.dropLast(3))
        }
        guard fields.count == 1, sends.count == 1, counters.count == 1,
              let field = fields.first, let send = sends.first, let count = counters.first,
              count <= 60 else { return nil }
        return .init(menu: menu, field: field, send: send, count: count)
    }

    static func combinedRowSend(in lines: [PDDOCRLine], row: CGRect) -> CGRect? {
        let matches = lines.filter {
            normalized($0.text) == "发送" && reliable($0) && insideSendPortion($0.box, row: row)
        }
        return matches.count == 1 ? matches.first?.box : nil
    }

    private static func insideSendPortion(_ rect: CGRect, row: CGRect) -> Bool {
        row.insetBy(dx: -4, dy: -4).contains(rect)
            && rect.midX > row.midX
            && abs(rect.midY - row.midY) <= max(8, row.height * 0.65)
    }

    private static func isDescendant<ID: Hashable>(
        _ node: PDDAXSemanticNode<ID>, of ancestor: ID,
        index: [ID: PDDAXSemanticNode<ID>]
    ) -> Bool {
        var parent = node.parentID
        var visited = Set<ID>()
        while let id = parent, visited.insert(id).inserted {
            if id == ancestor { return true }
            parent = index[id]?.parentID
        }
        return false
    }

    private static func belongsToReasonMenu<ID: Hashable>(
        _ row: PDDAXSemanticNode<ID>, index: [ID: PDDAXSemanticNode<ID>],
        nodes: [PDDAXSemanticNode<ID>]
    ) -> Bool {
        var parent = row.parentID
        var visited = Set<ID>()
        while let id = parent, visited.insert(id).inserted, let node = index[id] {
            // A portal popup may be a sibling of the dialog, so scope to the
            // bounded menu itself rather than requiring dialog ancestry.
            if valid(node.frame), node.frame.width <= 600, node.frame.height <= 900,
               node.frame.insetBy(dx: -4, dy: -4).contains(row.frame) {
                let otherReasons = Set(nodes.filter {
                    isDescendant($0, of: id, index: index)
                }.flatMap(texts).map(normalized)).intersection(Set(labels.dropFirst().dropLast()))
                if otherReasons.count >= 2 { return true }
            }
            parent = node.parentID
        }
        return false
    }

    static func reasonControl(in lines: [PDDOCRLine], anchor: CGRect) -> CGRect? {
        let candidates = lines.filter {
            normalized($0.text) == reason && reliable($0) && nearMenu($0.box, anchor: anchor)
        }
        guard candidates.count == 1, let candidate = candidates.first else { return nil }
        let otherLabels = Set(lines.filter {
            reliable($0) && labels.dropFirst().dropLast().contains(normalized($0.text))
                && abs($0.box.minX - candidate.box.minX) < 45
                && abs($0.box.midY - candidate.box.midY) < 350
        }.map { normalized($0.text) })
        // Require a real transfer menu, not a matching phrase in customer chat.
        return otherLabels.count >= 2 ? candidate.box : nil
    }

    static func sendControl(in lines: [PDDOCRLine], reason: CGRect) -> CGRect? {
        let matches = lines.filter {
            normalized($0.text) == "发送" && reliable($0) && sameRowSend($0.box, reason: reason)
        }
        return matches.count == 1 ? matches.first?.box : nil
    }

    /// Focus only the placeholder directly below an independently verified
    /// transfer menu. The actual input and Send must subsequently be found in AX.
    static func customRemarkField(in lines: [PDDOCRLine], anchor: CGRect) -> CGRect? {
        guard let reason = reasonControl(in: lines, anchor: anchor) else { return nil }
        let matches = lines.filter {
            customRemarkPlaceholders.contains(normalized($0.text)) && reliable($0)
                && nearMenu($0.box, anchor: anchor)
                && abs($0.box.minX - reason.minX) < 45
                && $0.box.minY > reason.maxY && $0.box.midY - reason.midY < 100
        }
        return matches.count == 1 ? matches.first?.box : nil
    }

    private static func reliable(_ line: PDDOCRLine) -> Bool {
        valid(line.box) && (line.confidence ?? 0) >= 0.75
    }

    private static func nearMenu(_ rect: CGRect, anchor: CGRect) -> Bool {
        valid(anchor) && abs(rect.midX - anchor.midX) < 300
            && abs(rect.midY - anchor.midY) < 600
    }

    private static func sameRowSend(_ rect: CGRect, reason: CGRect) -> Bool {
        rect.minX > reason.maxX && rect.minX - reason.maxX < 220
            && abs(rect.midY - reason.midY) <= max(8, max(rect.height, reason.height) * 0.65)
    }
}

/// Vision supplies individual substring bounds even when it merges the label and Send into one line.
@MainActor
final class PDDTransferMenuVisionRecognizer: PDDOCRRecognizing {
    func recognize(_ image: CGImage) async throws -> [PDDOCRLine] {
        let result = try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).flatMap { observation -> [PDDOCRLine] in
                guard let candidate = observation.topCandidates(1).first else { return [] }
                return (PDDTransferMenuControls.labels + PDDTransferMenuControls.customRemarkPlaceholders).compactMap { label in
                    guard let range = candidate.string.range(of: label),
                          let box = try? candidate.boundingBox(for: range)?.boundingBox else { return nil }
                    return PDDOCRLine(text: label,
                        box: CGRect(x: box.minX * CGFloat(image.width),
                                    y: (1 - box.maxY) * CGFloat(image.height),
                                    width: box.width * CGFloat(image.width), height: box.height * CGFloat(image.height)),
                        confidence: Double(candidate.confidence))
                }
            }
        }.value
        try Task.checkCancellation()
        return result
    }
}

@MainActor
protocol PDDTransferMenuReading: AnyObject {
    /// Returned boxes use global screen points, the same coordinates as AX frames.
    func controls(anchor: CGRect) async throws -> [PDDOCRLine]
}

@MainActor
final class PDDLiveTransferMenuReader: PDDTransferMenuReading {
    private let capture: any PDDOCRCapturing
    private let recognizer: any PDDOCRRecognizing

    init(capture: (any PDDOCRCapturing)? = nil, recognizer: (any PDDOCRRecognizing)? = nil) {
        self.capture = capture ?? PDDWindowOCRCapture()
        self.recognizer = recognizer ?? PDDTransferMenuVisionRecognizer()
    }

    func controls(anchor: CGRect) async throws -> [PDDOCRLine] {
        let frame = try await capture.captureFullWindow()
        let image = frame.fullWindowImage
        guard PDDTransferMenuControls.valid(frame.windowFrame) else {
            throw PDDConversationTransferError.invalidControlFrame("截图窗口")
        }
        let scaleX = CGFloat(image.width) / frame.windowFrame.width
        let scaleY = CGFloat(image.height) / frame.windowFrame.height
        let region = CGRect(x: anchor.midX - 300, y: anchor.midY - 600, width: 600, height: 1200)
            .intersection(frame.windowFrame)
        let crop = CGRect(x: (region.minX - frame.windowFrame.minX) * scaleX,
                          y: (region.minY - frame.windowFrame.minY) * scaleY,
                          width: region.width * scaleX, height: region.height * scaleY).integral
        guard !crop.isEmpty, let cropped = image.cropping(to: crop) else {
            throw PDDConversationTransferError.invalidControlFrame("转移菜单截图")
        }
        return try await recognizer.recognize(cropped).map { line in
            .init(text: line.text,
                  box: CGRect(x: frame.windowFrame.minX + (crop.minX + line.box.minX) / scaleX,
                              y: frame.windowFrame.minY + (crop.minY + line.box.minY) / scaleY,
                              width: line.box.width / scaleX, height: line.box.height / scaleY),
                  confidence: line.confidence)
        }
    }
}

@MainActor
protocol PDDTransferMenuSubmitting: AnyObject {
    func submit(uid: String, reasonText: String?, lease: UIOperationLease,
                recipientAnchor: (PDDAXSemanticTree) throws -> CGRect,
                beforeSubmitting: (PDDAXSemanticTree, String?) throws -> Void) async throws
}

@MainActor
final class PDDTransferMenuSubmitter: PDDTransferMenuSubmitting {
    private let backend: any PDDAXBackend
    private let clicker: any PDDTransferClicking
    private let reader: any PDDTransferMenuReading
    private let logRoot: URL?
    private let sleep: @MainActor (TimeInterval) async throws -> Void

    init(backend: any PDDAXBackend, clicker: any PDDTransferClicking,
         reader: (any PDDTransferMenuReading)? = nil, logRoot: URL? = nil,
         sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.backend = backend; self.clicker = clicker
        self.reader = reader ?? PDDLiveTransferMenuReader(); self.logRoot = logRoot; self.sleep = sleep
    }

    func submit(uid: String, anchor: CGRect, lease: UIOperationLease) async throws {
        try await submit(uid: uid, reasonText: nil, lease: lease, recipientAnchor: { _ in anchor }, beforeSubmitting: { _, _ in })
    }

    func submit(uid: String, reasonText: String? = nil, lease: UIOperationLease,
                recipientAnchor: (PDDAXSemanticTree) throws -> CGRect,
                beforeSubmitting: (PDDAXSemanticTree, String?) throws -> Void) async throws {
        var mayHaveSubmitted = false
        var closedAfterSubmission = false
        func freshMenu(attempt: Int) async throws -> (PDDAXSemanticTree, CGRect)? {
            try lease.validate()
            let tree = try backend.readSemanticTree()
            do {
                guard PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) else {
                    if mayHaveSubmitted {
                        closedAfterSubmission = true
                        return nil
                    }
                    throw PDDTransferPrecommitError(detail: "确认转移前菜单已关闭")
                }
                return (tree, try recipientAnchor(tree))
            } catch let error as PDDTransferPrecommitError {
                // Chromium can temporarily omit dialog controls during layout.
                // Abandon this read (and any prior OCR) and revalidate the retained
                // dialog and recipient on the next iteration before any action.
                guard attempt < 4 else { throw error }
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-refresh",
                    detail: "attempt=\(attempt)/4 \(error.localizedDescription)")
                try await sleep(0.12)
                return nil
            }
        }

        func recordSubmission(_ tree: PDDAXSemanticTree, remark: String? = nil) throws {
            try beforeSubmitting(tree, remark)
            mayHaveSubmitted = true
        }

        if let reasonText {
            if try await submitCustomRemark(uid: uid, text: reasonText, lease: lease,
                freshMenu: freshMenu, beforeSubmitting: { tree in try recordSubmission(tree, remark: reasonText) }) {
                return
            }
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-custom-reason-fallback",
                detail: "reason=\(reasonText); method=direct; custom submission not invoked")
        }

        var selectedReason: (frame: CGRect, anchor: CGRect)?
        for attempt in 1...4 {
            guard let (tree, anchor) = try await freshMenu(attempt: attempt) else { continue }
            if let row = PDDTransferMenuControls.combinedReasonRow(in: tree.nodes, anchor: anchor) {
                selectedReason = (row.frame, anchor)
                log(uid: uid, step: "transfer-no-reason-row-ready", route: "AX-combined", rect: row.frame)
                break
            }
            if let control = PDDTransferMenuControls.axControl(in: tree.nodes,
                label: PDDTransferMenuControls.reason, anchor: anchor) {
                try recordSubmission(tree)
                try press(control, uid: uid, step: "transfer-no-reason-selected", lease: lease)
                selectedReason = (control.frame, anchor)
                break
            }
            let lines = try await reader.controls(anchor: anchor)
            guard let (current, currentAnchor) = try await freshMenu(attempt: attempt) else { continue }
            guard currentAnchor == anchor else {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-stale-ocr",
                    detail: "capture_anchor=\(anchor); current_anchor=\(currentAnchor)")
                continue
            }
            if let rect = PDDTransferMenuControls.reasonControl(in: lines, anchor: anchor) {
                try recordSubmission(current)
                try click(rect, uid: uid, step: "transfer-no-reason-selected", lease: lease)
                selectedReason = (rect, anchor)
                break
            }
            saveLookupFailure(uid: uid, phase: "reason", attempt: attempt,
                anchor: anchor, nodes: tree.nodes, lines: lines)
            try await sleep(0.12)
        }
        guard let selectedReason else { throw PDDAXSelectionError.missing("无原因直接转移菜单项") }
        for attempt in 1...4 {
            try await sleep(0.12)
            guard let (tree, anchor) = try await freshMenu(attempt: attempt) else {
                // Some versions submit directly when the no-reason item is clicked.
                if closedAfterSubmission { return }
                continue
            }
            if let row = PDDTransferMenuControls.combinedReasonRow(in: tree.nodes, anchor: anchor),
               let send = PDDTransferMenuControls.combinedRowSend(in: tree.nodes, row: row) {
                try recordSubmission(tree)
                try press(send, uid: uid, step: "transfer-final-send-clicked", lease: lease)
                return
            }
            let reasonFrame = PDDTransferMenuControls.axControl(in: tree.nodes,
                label: PDDTransferMenuControls.reason, anchor: anchor)?.frame
                ?? (selectedReason.anchor == anchor ? selectedReason.frame : nil)
            if let reasonFrame, let control = PDDTransferMenuControls.axControl(in: tree.nodes,
                label: "发送", anchor: anchor, reasonFrame: reasonFrame) {
                try recordSubmission(tree)
                try press(control, uid: uid, step: "transfer-final-send-clicked", lease: lease)
                return
            }
            let lines = try await reader.controls(anchor: anchor)
            guard let (current, currentAnchor) = try await freshMenu(attempt: attempt) else {
                if closedAfterSubmission { return }
                continue
            }
            guard currentAnchor == anchor else {
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-stale-ocr",
                    detail: "capture_anchor=\(anchor); current_anchor=\(currentAnchor)")
                continue
            }
            let previousRow = PDDTransferMenuControls.combinedReasonRow(in: tree.nodes, anchor: anchor)
            let currentRow = PDDTransferMenuControls.combinedReasonRow(in: current.nodes, anchor: anchor)
            if let previousRow, previousRow.frame != currentRow?.frame {
                saveLookupFailure(uid: uid, phase: "send-row-changed", attempt: attempt,
                    anchor: anchor, nodes: current.nodes, lines: lines)
                continue
            }
            // Combined AX text establishes the selected row. OCR only needs to
            // locate Send inside it; it need not recognize every other reason again.
            if previousRow != nil, let row = currentRow,
               let send = PDDTransferMenuControls.combinedRowSend(in: lines, row: row.frame) {
                try recordSubmission(current)
                try click(send, uid: uid, step: "transfer-final-send-clicked", lease: lease,
                    route: "AX-combined-row-OCR")
                return
            }
            // Re-locate the reason on the latest screenshot; menu placement can change.
            if let reason = PDDTransferMenuControls.reasonControl(in: lines, anchor: anchor),
               let send = PDDTransferMenuControls.sendControl(in: lines, reason: reason) {
                try recordSubmission(current)
                try click(send, uid: uid, step: "transfer-final-send-clicked", lease: lease)
                return
            }
            saveLookupFailure(uid: uid, phase: "send", attempt: attempt,
                anchor: anchor, nodes: current.nodes, lines: lines)
            // A mouse click can occur before Chromium applies its hover state.
            // Re-arm only the freshly recognized reason, then observe a NEW tree
            // and screenshot. Never relax alignment to a footer/composer Send.
            if let reason = PDDTransferMenuControls.reasonControl(in: lines, anchor: anchor) {
                try lease.validate()
                try clicker.hover(at: .init(x: reason.midX, y: reason.midY))
                log(uid: uid, step: "transfer-reason-hover-rearmed", route: "fresh-menu-reason", rect: reason)
                try await sleep(0.2)
            }
        }
        throw PDDAXSelectionError.missing("无原因直接转移同一行的发送按钮")
    }

    /// The custom reason is a draft until its separate Send is pressed.
    /// Return false only when it is safe to use the ordinary direct-transfer path.
    private func submitCustomRemark(
        uid: String, text: String, lease: UIOperationLease,
        freshMenu: (Int) async throws -> (PDDAXSemanticTree, CGRect)?,
        beforeSubmitting: (PDDAXSemanticTree) throws -> Void
    ) async throws -> Bool {
        let expectedCount = text.utf16.count
        guard (1...60).contains(expectedCount) else { return false }
        var matchesMenu: ((AXElementToken) -> Bool)?
        var wroteDraft = false

        // Four bounded attempts plus a final fresh read after the last write.
        for attempt in 1...5 {
            guard let (tree, anchor) = try await freshMenu(min(attempt, 4)) else {
                if attempt < 5 { try await sleep(0.15) }
                continue
            }
            guard let controls = PDDTransferMenuControls.customRemark(in: tree.nodes, anchor: anchor) else {
                // Chromium may display the popup while omitting it from the AX
                // tree until its input receives focus. Use fresh OCR only to
                // focus that field; never enter text or submit through OCR.
                if !wroteDraft, attempt < 5 {
                    let lines = try await reader.controls(anchor: anchor)
                    guard let (current, currentAnchor) = try await freshMenu(min(attempt, 4)),
                          currentAnchor == anchor else { continue }
                    if PDDTransferMenuControls.customRemark(in: current.nodes, anchor: anchor) == nil {
                        if let field = PDDTransferMenuControls.customRemarkField(in: lines, anchor: anchor) {
                            try click(field, uid: uid, step: "transfer-custom-reason-focused", lease: lease)
                        } else {
                            saveLookupFailure(uid: uid, phase: "custom-reason", attempt: attempt,
                                anchor: anchor, nodes: current.nodes, lines: lines)
                        }
                    }
                }
                if attempt < 5 { try await sleep(0.15) }
                continue
            }
            if matchesMenu == nil { matchesMenu = try backend.bindElement(controls.menu.id) }
            guard matchesMenu?(controls.menu.id) == true else {
                throw PDDTransferPrecommitError(detail: "自定义转移原因菜单已变化")
            }
            let currentValue: String
            do { currentValue = try backend.value(of: controls.field.id) }
            catch {
                try Task.checkCancellation()
                try lease.validate()
                if attempt < 5 { try await sleep(0.15) }
                continue
            }

            if currentValue == text, controls.count == expectedCount, controls.sendEnabled {
                try lease.validate()
                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-custom-reason-verified",
                    detail: "reason=\(text); count=\(expectedCount)/60")
                // Persist commit intent immediately before the ONLY submission action.
                try beforeSubmitting(tree)
                try press(controls.send, uid: uid, step: "transfer-custom-reason-send-clicked", lease: lease)
                return true
            }
            guard currentValue.isEmpty || currentValue == text || (wroteDraft && text.hasPrefix(currentValue)) else {
                throw PDDTransferPrecommitError(detail: "自定义转移原因输入区内容已变化")
            }
            guard attempt < 5 else { break }
            if currentValue != text {
                try lease.validate()
                wroteDraft = true
                do {
                    try backend.setValue(text, on: controls.field.id)
                    AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-custom-reason-written",
                        detail: "reason=\(text); attempt=\(attempt)/4")
                } catch {
                    try Task.checkCancellation()
                    try lease.validate()
                    AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-custom-reason-write-deferred",
                        detail: "attempt=\(attempt)/4")
                }
            }
            try await sleep(0.15)
        }

        if wroteDraft {
            // Clear our own unsubmitted draft before using the direct menu item.
            // A replaced/ambiguous dialog must be reopened by the scheduler.
            guard let (tree, anchor) = try await freshMenu(4),
                  let controls = PDDTransferMenuControls.customRemark(in: tree.nodes, anchor: anchor),
                  matchesMenu?(controls.menu.id) == true else {
                throw PDDTransferPrecommitError(detail: "无法核对未提交的自定义转移原因")
            }
            let draft = try backend.value(of: controls.field.id)
            guard draft.isEmpty || text.hasPrefix(draft) else {
                throw PDDTransferPrecommitError(detail: "自定义转移原因输入区内容已变化")
            }
            try lease.validate()
            if !draft.isEmpty { try backend.setValue("", on: controls.field.id) }
            try await sleep(0.15)
            guard let (clearedTree, clearedAnchor) = try await freshMenu(4),
                  let cleared = PDDTransferMenuControls.customRemark(in: clearedTree.nodes, anchor: clearedAnchor),
                  matchesMenu?(cleared.menu.id) == true,
                  try backend.value(of: cleared.field.id).isEmpty,
                  cleared.count == 0, !cleared.sendEnabled else {
                throw PDDTransferPrecommitError(detail: "无法确认自定义转移原因已清空")
            }
        }
        return false
    }

    private func saveLookupFailure(uid: String, phase: String, attempt: Int,
                                   anchor: CGRect, nodes: [PDDAXSemanticNode<AXElementToken>],
                                   lines: [PDDOCRLine]) {
        guard let logRoot else { return }
        do {
            func box(_ rect: CGRect) -> [String: Double] {
                ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
            }
            let candidates: [[String: Any]] = nodes.filter { node in
                abs(node.frame.midX - anchor.midX) < 300 && abs(node.frame.midY - anchor.midY) < 600
                    && PDDTransferMenuControls.texts(node).contains { text in
                        PDDTransferMenuControls.labels.contains { text.contains($0) }
                    }
            }.prefix(40).map {
                ["role": $0.role, "texts": PDDTransferMenuControls.texts($0),
                 "frame": box($0.frame), "actions": Array($0.actionNames), "classes": Array($0.domClasses)]
            }
            let recognized: [[String: Any]] = lines.map {
                ["text": $0.text, "confidence": $0.confidence ?? 0, "frame": box($0.box)]
            }
            let data = try JSONSerialization.data(withJSONObject: ["uid": uid, "phase": phase,
                "attempt": attempt, "anchor": box(anchor), "axCandidates": candidates,
                "ocrCandidates": recognized], options: [.sortedKeys, .prettyPrinted])
            let file = try AutomationStepLog.writeDiagnostic(
                root: logRoot, folder: .transfer, name: "menu-lookup-\(UUID().uuidString).json", data: data
            )
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-lookup-missed",
                detail: "phase=\(phase) attempt=\(attempt)/4 diagnostics=\(file.path)")
        } catch {
            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-diagnostic-failed",
                detail: error.localizedDescription)
        }
    }

    private func press(_ node: PDDAXSemanticNode<AXElementToken>, uid: String, step: String,
                       lease: UIOperationLease) throws {
        try lease.validate()
        if node.actionNames.contains("AXPress") {
            try backend.performPress(node.id)
            log(uid: uid, step: step, route: "AXPress", rect: node.frame)
        } else { try click(node.frame, uid: uid, step: step, lease: lease, route: "AX-frame") }
    }

    private func click(_ rect: CGRect, uid: String, step: String, lease: UIOperationLease,
                       route: String = "menu-text-OCR") throws {
        try lease.validate()
        try clicker.click(at: CGPoint(x: rect.midX, y: rect.midY))
        log(uid: uid, step: step, route: route, rect: rect)
    }

    private func log(uid: String, step: String, route: String, rect: CGRect) {
        AutomationStepLog.record(root: logRoot, uid: uid, step: step,
            detail: "route=\(route) x=\(rect.midX) y=\(rect.midY) width=\(rect.width) height=\(rect.height)")
    }
}
