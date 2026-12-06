# Restore after-sales transfer routing and account exclusions

This guide preserves the transfer changes from original checkout `cffe5ba` through `9fc6ec5` (automation v1.52, build 53). The embedded patch contains the four application files and three regression-test files for these features. It leaves release metadata, packaging instructions, credentials, customer records, and the later `L***` capture fix outside the patch.

Copy this guide outside the repository before rolling back if you plan to clean untracked files. The embedded patch is self-contained, so the later commits are optional when applying it.

## Behavior to restore

- Add a **Transfer Exclusions** button to the automation window. Enter one exact Pinduoduo account name per line, then click **Save**. The app trims whitespace, removes blanks and duplicates, and persists the list locally in `UserDefaults` using `transferExcludedAccounts`. Cancel discards edits. Save an empty list to clear it.
- Keep the hardcoded main account (`主账号`) exclusion. Skip the signed-in agent, unnamed agents, saved exclusions, and any recipient rejected for the current transfer task. Apply the saved list at selection and again before submitting. The test account `格志打印机小硕` is skipped when it appears in the saved list.
- Route automatic handoffs only to accounts whose Pinduoduo row has an explicit after-sales role in its metadata, such as `售后` or `After-sales service`. Skip pre-sales, backend-only, unknown, and conflicting roles. Rotate in dialog order among eligible agents. If a complete search finds none, report **No eligible after-sales agent** and leave the chat in place.
- Wait briefly for recipient rows to load. If the first view contains no eligible visible agent, use Accessibility to reveal a known eligible row or scan the verified table with bounded scrolling. Check a fresh view before using the revealed control. Report incomplete inspection separately from an exhausted list.
- Verify the customer conversation before opening its transfer dialog. Inside the dialog, use the same verified dialog and recipient control, even if the chat pane is hidden or the recipient row moves. Abort on an observed change of conversation or signed-in agent, an ambiguous or ineligible row, or a replaced control. Use the current recipient position for menu lookups and discard OCR results when that position changes during capture.
- Keep the persistent submission checkpoint for verified handoffs. Confirm delivery only with a new receipt for the selected agent and leave uncertain submissions pending for review. The receipt may remain unconfirmed even if Pinduoduo accepted a click.

## Apply the patch after rolling back

Run these commands from the repository root. Replace the guide path if you copied the file elsewhere.

```zsh
guide="$PWD/TRANSFER_ROUTING_CHANGES.md"
patch_file="$(mktemp /tmp/pdd-transfer-routing.XXXXXX)"
sed -n '/^```diff$/,/^```$/p' "$guide" | sed '1d;$d' > "$patch_file"
git apply --check "$patch_file" && git apply "$patch_file"
```

The patch is based on `cffe5ba`. If the check fails on another revision, use the behavior notes and the diff to port the changes by hand. Check the resulting file list with `git status --short`.

## Verify

From `05-完整源码`, run the focused tests, then rebuild to advance the app version and build number.

```zsh
swift test --filter 'PDDAXControlSelectionTests|PDDAXConversationTransfererTests|PDDTransferMenuControlsTests|AutoReplySchedulerTests'
zsh scripts/build_app.sh
```

The tests cover exact-name exclusions, the hardcoded main account, after-sales role recognition, offscreen recipients, delayed table loading, moved or replaced controls, stale OCR, and confirmation behavior. For distribution, follow the current repository instructions for packaging and verifying the manual-install DMG.

## Exact patch

```diff
diff --git a/05-完整源码/Sources/PDDAXReader/AutoReplyView.swift b/05-完整源码/Sources/PDDAXReader/AutoReplyView.swift
index 53a20e6..6fa1c95 100644
--- a/05-完整源码/Sources/PDDAXReader/AutoReplyView.swift
+++ b/05-完整源码/Sources/PDDAXReader/AutoReplyView.swift
@@ -8,6 +8,9 @@ struct AutoReplyView: View {
     @State private var confirmingDataReset = false
     @State private var showingHostedKeySetup = false
     @State private var checkedHostedKeyOnLaunch = false
+    @AppStorage(PDDTransferExclusions.defaultsKey) private var transferExclusions = ""
+    @State private var showingTransferExclusions = false
+    @State private var transferExclusionsDraft = ""
 
     @MainActor
     init() {
@@ -145,6 +148,13 @@ struct AutoReplyView: View {
                         }
                         .disabled(model.canStop)
                         .accessibilityIdentifier("hosted-api-key")
+                        Button {
+                            transferExclusionsDraft = transferExclusions
+                            showingTransferExclusions = true
+                        } label: {
+                            toolbarLabel("转移排除名单", "Transfer Exclusions")
+                        }
+                        .accessibilityIdentifier("transfer-exclusions")
                         Button { Task { await model.downloadLogs() } } label: {
                             toolbarLabel("下载日志", "Download Logs")
                         }
@@ -276,6 +286,9 @@ struct AutoReplyView: View {
         .sheet(isPresented: $showingHostedKeySetup) {
             HostedAPIKeySetupView(save: model.saveHostedAPIKey)
         }
+        .sheet(isPresented: $showingTransferExclusions) {
+            transferExclusionsSheet
+        }
         .alert(BilingualText.lines("删除日志？", "Delete logs?"), isPresented: $confirmingLogDeletion) {
             Button(BilingualText.lines("删除日志", "Delete Logs"), role: .destructive) {
                 Task { await model.deleteLogs() }
@@ -302,6 +315,42 @@ struct AutoReplyView: View {
         }
     }
 
+    private var transferExclusionsSheet: some View {
+        VStack(alignment: .leading, spacing: 12) {
+            Text(BilingualText.lines("转移排除名单", "Transfer Exclusions"))
+                .font(.headline)
+            Text(BilingualText.lines(
+                "每行填写一个客服账号，名称须与拼多多转移会话窗口一致。",
+                "Enter one account per line using the name shown in Pinduoduo’s transfer dialog."
+            ))
+            TextEditor(text: $transferExclusionsDraft)
+                .frame(minHeight: 120)
+                .padding(4)
+                .overlay {
+                    RoundedRectangle(cornerRadius: 6)
+                        .strokeBorder(.secondary.opacity(0.35))
+                        .allowsHitTesting(false)
+                }
+                .accessibilityLabel(BilingualText.lines("排除的客服账号", "Excluded accounts"))
+            HStack {
+                Spacer()
+                Button(BilingualText.lines("取消", "Cancel")) {
+                    showingTransferExclusions = false
+                }
+                .keyboardShortcut(.cancelAction)
+                Button(BilingualText.lines("保存", "Save")) {
+                    transferExclusions = PDDTransferExclusions.names(from: transferExclusionsDraft)
+                        .sorted()
+                        .joined(separator: "\n")
+                    showingTransferExclusions = false
+                }
+                .keyboardShortcut(.defaultAction)
+            }
+        }
+        .padding(20)
+        .frame(width: 460)
+    }
+
     private func toolbarLabel(_ chinese: String, _ english: String) -> some View {
         VStack(spacing: 2) {
             Text(chinese)
diff --git a/05-完整源码/Sources/PDDAXReader/PDDAXControlSelection.swift b/05-完整源码/Sources/PDDAXReader/PDDAXControlSelection.swift
index 73e0fcb..56b9742 100644
--- a/05-完整源码/Sources/PDDAXReader/PDDAXControlSelection.swift
+++ b/05-完整源码/Sources/PDDAXReader/PDDAXControlSelection.swift
@@ -1,5 +1,15 @@
 import Foundation
 
+enum PDDTransferExclusions {
+    static let defaultsKey = "transferExcludedAccounts"
+
+    static func names(from text: String) -> Set<String> {
+        Set(text.split(whereSeparator: \.isNewline)
+            .map { $0.trimmingCharacters(in: .whitespaces) }
+            .filter { !$0.isEmpty })
+    }
+}
+
 enum PDDAXControlSelection {
     static func conversationCandidates<ID: Hashable>(
         in nodes: [PDDAXSemanticNode<ID>]
@@ -140,7 +150,7 @@ enum PDDAXControlSelection {
     }
 
     static func ordinaryTransferActions<ID: Hashable>(
-        in nodes: [PDDAXSemanticNode<ID>]
+        in nodes: [PDDAXSemanticNode<ID>], includeOffscreen: Bool = false
     ) throws -> [PDDOrdinaryTransferAction<ID>] {
         guard let dialog = transferDialog(in: nodes) else {
             throw PDDAXSelectionError.missing("转移会话弹窗")
@@ -148,12 +158,13 @@ enum PDDAXControlSelection {
         let index = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
         let dialogNodes = descendants(of: dialog.id, nodes: nodes)
         var seen = Set<ID>()
-        return dialogNodes.filter { exactTexts($0).contains("转移") }.compactMap { labelNode in
+        let labels = dialogNodes.filter { exactTexts($0).contains("转移") }
+        let actions: [PDDOrdinaryTransferAction<ID>] = labels.compactMap { labelNode in
             let control = nearestAncestor(
                 of: labelNode, in: index,
                 matching: { hasClass($0, fragment: "item-btn-transfer") }
             ) ?? labelNode
-            guard PDDTransferMenuControls.valid(control.frame), seen.insert(control.id).inserted else { return nil }
+            guard seen.insert(control.id).inserted else { return nil }
             let sameVisualRow = dialogNodes.filter { candidate in
                 guard candidate.id != labelNode.id,
                       candidate.role == "AXStaticText",
@@ -166,6 +177,7 @@ enum PDDAXControlSelection {
             let hierarchicalRow = nearestAncestor(
                 of: labelNode, in: index, matching: { $0.role == "AXRow" }
             ).map { [ $0 ] + descendants(of: $0.id, nodes: nodes) } ?? []
+            guard !hierarchicalRow.isEmpty || PDDTransferMenuControls.valid(control.frame) else { return nil }
             let label = (hierarchicalRow.isEmpty
                 ? sameVisualRow.sorted { $0.frame.minX < $1.frame.minX }
                 : hierarchicalRow).flatMap(exactTexts).first { text in
@@ -180,17 +192,70 @@ enum PDDAXControlSelection {
             if $0.frame.minY == $1.frame.minY { return $0.frame.minX < $1.frame.minX }
             return $0.frame.minY < $1.frame.minY
         }
+        guard !includeOffscreen else { return actions }
+        let viewport = transferTableViewport(in: nodes, dialog: dialog, actions: actions)
+        let clip = viewport ?? (PDDTransferMenuControls.valid(dialog.frame) ? dialog.frame : nil)
+        return actions.filter { isVisibleTransferAction($0, in: clip) }
+    }
+
+    static func isVisibleTransferAction<ID>(_ action: PDDOrdinaryTransferAction<ID>, in viewport: CGRect?) -> Bool {
+        PDDTransferMenuControls.valid(action.frame)
+            && (viewport?.contains(CGPoint(x: action.frame.midX, y: action.frame.midY)) ?? true)
+    }
+
+    static func transferTableViewport<ID: Hashable>(
+        in nodes: [PDDAXSemanticNode<ID>], dialog: PDDAXSemanticNode<ID>, actions: [PDDOrdinaryTransferAction<ID>]
+    ) -> CGRect? {
+        guard PDDTransferMenuControls.valid(dialog.frame) else { return nil }
+        let index = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
+        let tables = Set(actions.compactMap { action in
+            index[action.controlID].flatMap { control in
+                nearestAncestor(of: control, in: index, matching: { $0.role == "AXTable" })?.id
+            }
+        })
+        guard tables.count == 1, let table = tables.first.flatMap({ index[$0] }),
+              isDescendant(table, of: dialog.id, in: index) else { return nil }
+        let scrollContainer = nearestAncestor(of: table, in: index) { node in
+            isDescendant(node, of: dialog.id, in: index)
+                && (node.role == "AXScrollArea" || hasClass(node, fragment: "el-table__body-wrapper")
+                    || hasClass(node, fragment: "el-scrollbar__wrap"))
+        }
+        let bounds = PDDTransferMenuControls.valid(table.frame) ? table.frame : scrollContainer?.frame ?? .zero
+        let tableFrame = bounds.intersection(dialog.frame)
+        let clip = scrollContainer?.frame ?? .zero
+        let viewport = PDDTransferMenuControls.valid(clip) ? tableFrame.intersection(clip) : tableFrame
+        return PDDTransferMenuControls.valid(viewport) ? viewport : nil
     }
 
     static func eligibleTransferActions<ID: Hashable>(
-        in nodes: [PDDAXSemanticNode<ID>], currentAgent: String? = nil
+        in nodes: [PDDAXSemanticNode<ID>], currentAgent: String? = nil, excluding excluded: Set<String> = []
     ) throws -> [PDDOrdinaryTransferAction<ID>] {
-        try ordinaryTransferActions(in: nodes).filter { action in
-            action.agentLabel != "未命名客服" && action.agentLabel != currentAgent && !action.routingLabels.contains { label in
-                let accountName = label.split(maxSplits: 1, whereSeparator: { $0 == ":" || $0 == "：" }).first
-                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
-                return accountName == "主账号" || (currentAgent != nil && accountName == currentAgent)
-            }
+        try ordinaryTransferActions(in: nodes).filter {
+            isEligibleTransferAction($0, currentAgent: currentAgent, excluding: excluded)
+        }
+    }
+
+    static func isEligibleTransferAction<ID>(
+        _ action: PDDOrdinaryTransferAction<ID>, currentAgent: String?, excluding excluded: Set<String>
+    ) -> Bool {
+        guard !excluded.contains(action.agentLabel), action.agentLabel != "未命名客服",
+              action.agentLabel != currentAgent else { return false }
+
+        let labels = action.routingLabels
+        guard !labels.contains(where: { label in
+            let accountName = label.split(maxSplits: 1, whereSeparator: { $0 == ":" || $0 == "：" }).first
+                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
+            return accountName == "主账号" || (currentAgent != nil && accountName == currentAgent)
+        }) else { return false }
+
+        let roles = labels.filter { $0 != action.agentLabel }.map { $0.lowercased() }
+        guard !roles.contains(where: {
+            $0.contains("售前") || $0.contains("backend service team")
+                || $0.range(of: #"\bpre[\s-]*sales?\b"#, options: .regularExpression) != nil
+        }) else { return false }
+        return roles.contains {
+            $0.hasPrefix("售后")
+                || $0.range(of: #"^after[\s-]*sales?(?:\b|service\b)"#, options: .regularExpression) != nil
         }
     }
 
diff --git a/05-完整源码/Sources/PDDAXReader/PDDAXConversationTransferer.swift b/05-完整源码/Sources/PDDAXReader/PDDAXConversationTransferer.swift
index de72983..3ba130c 100644
--- a/05-完整源码/Sources/PDDAXReader/PDDAXConversationTransferer.swift
+++ b/05-完整源码/Sources/PDDAXReader/PDDAXConversationTransferer.swift
@@ -81,10 +81,12 @@ extension PDDLiveConversationTransferring {
 protocol PDDTransferClicking: AnyObject {
     func click(at point: CGPoint) throws
     func hover(at point: CGPoint) throws
+    func scroll(at point: CGPoint, pixels: Int32) throws -> Bool
 }
 
 extension PDDTransferClicking {
     func hover(at point: CGPoint) throws {}
+    func scroll(at point: CGPoint, pixels: Int32) throws -> Bool { false }
 }
 
 /// Only a failure before any transfer control was invoked permits automatic retry.
@@ -257,9 +259,9 @@ final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
             let originalID = PDDConversationSnapshotLocator.activeIdentifier(in: initial.rootSnapshot)
             let originalLocator = PDDConversationSnapshotLocator.current(in: initial.rootSnapshot)
 
-            let tree = try await openDialog(uid: uid, initial: initial, expectedTargets: nil, lease: lease, verify: verify)
+            let opened = try await openDialog(uid: uid, initial: initial, expectedTargets: nil, lease: lease, verify: verify)
             try checkLease(lease, uid: uid)
-            guard let dialog = PDDAXControlSelection.transferDialog(in: tree.nodes) else {
+            guard let dialog = PDDAXControlSelection.transferDialog(in: opened.nodes) else {
                 throw PDDTransferPrecommitError(detail: "原转移弹窗已关闭")
             }
             // AX tokens are allocated per read. Bind the actual dialog element
@@ -283,31 +285,28 @@ final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
                     throw PDDTransferPrecommitError(detail: "转移时切换了原会话")
                 }
             }
-            try verifyOpenDialog(tree)
             defer { dismissTransferDialog(uid: uid, lease: lease, verify: verifyOpenDialog) }
 
-            let actions = try PDDAXControlSelection.eligibleTransferActions(in: tree.nodes, currentAgent: agent)
-            let start = nextRecipientIndex(in: actions)
-            let index = (start..<actions.count).first { !excludedRecipients.contains(actions[$0].agentLabel) }
-                ?? (0..<start).first { !excludedRecipients.contains(actions[$0].agentLabel) }
-            guard let index else { return .failed("未找到可转移的其他客服账号") }
+            let (tree, actions) = try await findTransferActions(in: opened, uid: uid, lease: lease,
+                currentAgent: agent, excluding: excludedRecipients, verify: verifyOpenDialog)
+            let index = nextRecipientIndex(in: actions)
+            guard !actions.isEmpty else { return .failed(Self.noEligibleAfterSalesAgent) }
             let action = actions[index]
             guard let control = tree.nodes.first(where: { $0.id == action.controlID }) else {
                 throw PDDAXSelectionError.missing("客服转移控件")
             }
             AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-recipient-selected", detail: action.agentLabel)
+            let matchesControl = try backend.bindElement(action.controlID)
             try press(control, uid: uid, step: "transfer-recipient-clicked")
             try await sleep(0.15)
 
             do {
-                try await menuSubmitter.submit(uid: uid, anchor: action.frame, lease: lease) { current in
+                try await menuSubmitter.submit(uid: uid, lease: lease, recipientAnchor: { current in
                     try checkLease(lease, uid: uid)
                     try verifyOpenDialog(current)
-                    if let row = try PDDAXControlSelection.ordinaryTransferActions(in: current.nodes).first(where: {
-                        $0.frame.contains(CGPoint(x: action.frame.midX, y: action.frame.midY))
-                    }), row.agentLabel != action.agentLabel {
-                        throw PDDTransferPrecommitError(detail: "转移时选定的接收客服行已变化")
-                    }
+                    return try transferRecipientAnchor(action, in: current, matchesControl: matchesControl,
+                        currentAgent: agent, excluding: excludedRecipients, uid: uid)
+                }, beforeSubmitting: { current in
                     if let attempt {
                         if let observed = replyHandoffResult(uid: uid, attempt: attempt, in: current, allowRejection: true) {
                             throw PDDTransferResultObserved(result: observed)
@@ -321,7 +320,7 @@ final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
                     try beforeSubmitting(checkpoint)
                     attempt = checkpoint
                     AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-submit-started", detail: action.agentLabel)
-                }
+                })
             } catch let signal as PDDTransferResultObserved {
                 return signal.result
             } catch {
@@ -497,6 +496,9 @@ final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
         try lease.validate()
 
         if let expectedTargets { try verifyHostedTransferTargets(expectedTargets, in: tree) }
+        let originalID = PDDConversationSnapshotLocator.activeIdentifier(in: tree.rootSnapshot)
+        let originalLocator = PDDConversationSnapshotLocator.current(in: tree.rootSnapshot)
+        let originalAgent = PDDAXIncomingTransfer.currentAgent(in: tree.rootSnapshot)
         var priorNotices = noticeCounts(in: tree.rootSnapshot)
 
         try beforeInvokingTransfer?()
@@ -509,16 +511,39 @@ final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
         var attemptedLabels = Set<String>()
         while true {
             try lease.validate()
-            try verify?(tree)
-            let actions = try PDDAXControlSelection.eligibleTransferActions(in: tree.nodes,
-                currentAgent: PDDAXIncomingTransfer.currentAgent(in: tree.rootSnapshot))
+            let agent = originalAgent ?? PDDAXIncomingTransfer.currentAgent(in: tree.rootSnapshot)
+            guard let dialog = PDDAXControlSelection.transferDialog(in: tree.nodes) else {
+                throw PDDTransferPrecommitError(detail: "无法验证转移弹窗")
+            }
+            let matchesDialog = try backend.bindElement(dialog.id)
+            func verifyDialog(_ current: PDDAXSemanticTree) throws {
+                guard let dialog = PDDAXControlSelection.transferDialog(in: current.nodes),
+                      matchesDialog(dialog.id) else {
+                    throw PDDTransferPrecommitError(detail: "原转移弹窗已关闭或变化")
+                }
+                if let agent, let liveAgent = PDDAXIncomingTransfer.currentAgent(in: current.rootSnapshot),
+                   !liveAgent.isEmpty, liveAgent != agent {
+                    throw PDDTransferPrecommitError(detail: "转移时登录客服账号变化")
+                }
+                if let originalID, let currentID = PDDConversationSnapshotLocator.activeIdentifier(in: current.rootSnapshot) {
+                    guard originalID == currentID else {
+                        throw PDDTransferPrecommitError(detail: "转移时切换了原会话")
+                    }
+                } else if let originalLocator, let currentLocator = PDDConversationSnapshotLocator.current(in: current.rootSnapshot),
+                          !originalLocator.couldBeSameDisplayedCustomer(as: currentLocator) {
+                    throw PDDTransferPrecommitError(detail: "转移时切换了原会话")
+                }
+            }
+            let (freshTree, actions) = try await findTransferActions(in: tree, uid: uid, lease: lease,
+                currentAgent: agent, excluding: attemptedLabels, verify: verifyDialog)
+            tree = freshTree
             AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-rotation-candidates",
                 detail: actions.map(\.agentLabel).joined(separator: ","))
             let start = nextRecipientIndex(in: actions)
             let index = (start..<actions.count).first { !attemptedLabels.contains(actions[$0].agentLabel) }
                 ?? (0..<start).first { !attemptedLabels.contains(actions[$0].agentLabel) }
             guard let index else {
-                let reason = actions.isEmpty ? "未找到可转移的客服账号"
+                let reason = attemptedLabels.isEmpty ? Self.noEligibleAfterSalesAgent
                     : "已尝试全部可转移客服，均未确认转移成功"
                 AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-failed", detail: reason)
                 return .failed(reason)
@@ -534,14 +559,21 @@ final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
             guard let control = tree.nodes.first(where: { $0.id == action.controlID }) else {
                 throw PDDAXSelectionError.missing("客服转移控件")
             }
+            let matchesControl = try backend.bindElement(action.controlID)
             priorNotices.merge(noticeCounts(in: tree.rootSnapshot), uniquingKeysWith: max)
             try press(control, uid: uid, step: "transfer-recipient-clicked")
             try await sleep(0.15)
             try lease.validate()
-            if let verify { try verify(backend.readSemanticTree()) }
-            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-submit-started", detail: action.agentLabel)
             do {
-                try await menuSubmitter.submit(uid: uid, anchor: action.frame, lease: lease)
+                try await menuSubmitter.submit(uid: uid, lease: lease, recipientAnchor: { current in
+                    try lease.validate()
+                    try verifyDialog(current)
+                    return try transferRecipientAnchor(action, in: current, matchesControl: matchesControl,
+                        currentAgent: agent, uid: uid)
+                }, beforeSubmitting: { _ in
+                    AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-submit-started",
+                        detail: action.agentLabel)
+                })
             } catch {
                 AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-control-failed",
                     detail: "recipient=\(action.agentLabel) \(error.localizedDescription)")
@@ -566,6 +598,149 @@ final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
         }
     }
 
+    private typealias TransferAction = PDDOrdinaryTransferAction<AXElementToken>
+
+    private func findTransferActions(
+        in initial: PDDAXSemanticTree, uid: String, lease: UIOperationLease,
+        currentAgent: String?, excluding excluded: Set<String>,
+        verify: (PDDAXSemanticTree) throws -> Void
+    ) async throws -> (PDDAXSemanticTree, [TransferAction]) {
+        var tree = initial
+        func readNext() async throws {
+            try await sleep(0.15)
+            try checkLease(lease, uid: uid)
+            tree = try backend.readSemanticTree()
+            try verify(tree)
+        }
+        func page() throws -> (all: [TransferAction], eligible: [TransferAction], viewport: CGRect?, clip: CGRect?) {
+            guard let dialog = PDDAXControlSelection.transferDialog(in: tree.nodes) else {
+                throw PDDTransferPrecommitError(detail: "原转移弹窗已关闭")
+            }
+            let actions = try PDDAXControlSelection.ordinaryTransferActions(in: tree.nodes, includeOffscreen: true)
+            let exclusions = savedTransferExclusions.union(excluded)
+            let eligible = actions.filter {
+                PDDAXControlSelection.isEligibleTransferAction($0, currentAgent: currentAgent, excluding: exclusions)
+            }
+            let viewport = PDDAXControlSelection.transferTableViewport(in: tree.nodes, dialog: dialog, actions: actions)
+            let clip = viewport ?? (PDDTransferMenuControls.valid(dialog.frame) ? dialog.frame : nil)
+            return (actions, eligible, viewport, clip)
+        }
+        func visible(_ actions: [TransferAction], in viewport: CGRect?) -> [TransferAction] {
+            actions.filter { PDDAXControlSelection.isVisibleTransferAction($0, in: viewport) }
+        }
+
+        try checkLease(lease, uid: uid)
+        try verify(tree)
+        var current = try page()
+        for _ in 0..<5 where current.eligible.isEmpty {
+            try await readNext()
+            current = try page()
+        }
+        let initialVisible = visible(current.eligible, in: current.clip)
+        if !initialVisible.isEmpty { return (tree, initialVisible) }
+
+        let exclusions = savedTransferExclusions.union(excluded)
+        let blocked = current.all.filter { exclusions.contains($0.agentLabel) }.count
+        let otherRejected = current.all.count - current.eligible.count - blocked
+        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-table-search",
+            detail: "rows=\(current.all.count); eligible_offscreen=\(current.eligible.count); excluded=\(blocked); account_or_role_rejected=\(otherRejected)")
+        if !current.eligible.isEmpty {
+            let target = current.eligible[nextRecipientIndex(in: current.eligible)]
+            try checkLease(lease, uid: uid)
+            if try backend.scrollToVisible(target.controlID) {
+                try await readNext()
+                current = try page()
+                guard current.eligible.contains(where: { $0.agentLabel == target.agentLabel }) else {
+                    throw PDDTransferPrecommitError(detail: "滚动后无法核对选定的售后客服")
+                }
+                let revealed = visible(current.eligible, in: current.clip)
+                if revealed.contains(where: { $0.agentLabel == target.agentLabel }) {
+                    return (tree, revealed)
+                }
+            }
+        }
+
+        // Scan both directions in case the pane retained a previous scroll offset.
+        var moved = false
+        for direction: Int32 in [-1, 1] {
+            var reachedEnd = false
+            for _ in 0..<8 {
+                guard let viewport = current.viewport, !current.all.isEmpty else { break }
+                let before = current.all.map { "\($0.agentLabel):\($0.frame)" }
+                let distance = Int32(max(1, min(viewport.height * 0.75, 500)))
+                try checkLease(lease, uid: uid)
+                guard try clicker.scroll(at: CGPoint(x: viewport.midX, y: viewport.midY),
+                                         pixels: direction * distance) else { break }
+                try await readNext()
+                current = try page()
+                if current.all.map({ "\($0.agentLabel):\($0.frame)" }) == before {
+                    try await readNext()
+                    current = try page()
+                }
+                let revealed = visible(current.eligible, in: current.clip)
+                if !revealed.isEmpty { return (tree, revealed) }
+                if current.all.map({ "\($0.agentLabel):\($0.frame)" }) != before {
+                    moved = true
+                } else if current.viewport != nil, !visible(current.all, in: current.clip).isEmpty {
+                    reachedEnd = true
+                    break
+                }
+            }
+            guard reachedEnd else {
+                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-table-incomplete",
+                    detail: "rows=\(current.all.count); eligible=\(current.eligible.count); scroll_boundary_unverified")
+                throw PDDTransferPrecommitError(detail: BilingualText.lines(
+                    "无法完整读取转移客服列表", "Could not inspect the full transfer recipient list"))
+            }
+        }
+        guard moved || visible(current.all, in: current.clip).count == current.all.count else {
+            throw PDDTransferPrecommitError(detail: BilingualText.lines(
+                "转移客服列表未滚动", "Transfer recipient list did not scroll"))
+        }
+        guard current.eligible.isEmpty else {
+            throw PDDTransferPrecommitError(detail: BilingualText.lines(
+                "无法显示合格售后的转移控件", "Could not reveal an eligible after-sales transfer control"))
+        }
+        AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-table-exhausted",
+            detail: "rows=\(current.all.count); eligible=0")
+        return (tree, [])
+    }
+
+    private static let noEligibleAfterSalesAgent = BilingualText.lines(
+        "未找到可转移的售后客服", "No eligible after-sales agent"
+    )
+
+    private var savedTransferExclusions: Set<String> {
+        PDDTransferExclusions.names(
+            from: UserDefaults.standard.string(forKey: PDDTransferExclusions.defaultsKey) ?? ""
+        )
+    }
+
+    private func transferRecipientAnchor(
+        _ selected: PDDOrdinaryTransferAction<AXElementToken>, in tree: PDDAXSemanticTree,
+        matchesControl: (AXElementToken) -> Bool, currentAgent: String?, excluding excluded: Set<String> = [],
+        uid: String
+    ) throws -> CGRect {
+        let matches = try PDDAXControlSelection.ordinaryTransferActions(in: tree.nodes).filter {
+            $0.agentLabel == selected.agentLabel
+        }
+        guard matches.count == 1, let row = matches.first else {
+            throw PDDTransferPrecommitError(detail: "售后客服行无法唯一确认（可见匹配：\(matches.count)）")
+        }
+        guard matchesControl(row.controlID) else {
+            throw PDDTransferPrecommitError(detail: "选定售后客服的转移控件已更换")
+        }
+        guard PDDAXControlSelection.isEligibleTransferAction(row, currentAgent: currentAgent,
+            excluding: savedTransferExclusions.union(excluded)) else {
+            throw PDDTransferPrecommitError(detail: "选定客服已不符合售后转移条件")
+        }
+        if row.frame != selected.frame {
+            AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-recipient-control-moved",
+                detail: "recipient=\(row.agentLabel); previous=\(selected.frame); current=\(row.frame)")
+        }
+        return row.frame
+    }
+
     private func dismissTransferDialog(uid: String, lease: UIOperationLease,
                                        verify: ((PDDAXSemanticTree) throws -> Void)? = nil) {
         guard (try? lease.validate()) != nil,
@@ -744,6 +919,17 @@ final class PDDAXConversationTransferer: PDDLiveConversationTransferring {
 
 @MainActor
 final class CGEventPDDTransferClicker: PDDTransferClicking {
+    func scroll(at point: CGPoint, pixels: Int32) throws -> Bool {
+        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
+            wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0) else {
+            throw PDDConversationTransferError.clickFailed
+        }
+        try hover(at: point)
+        event.location = point
+        event.post(tap: .cghidEventTap)
+        return true
+    }
+
     func hover(at point: CGPoint) throws {
         guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
             mouseCursorPosition: point, mouseButton: .left) else { throw PDDConversationTransferError.clickFailed }
diff --git a/05-完整源码/Sources/PDDAXReader/PDDTransferMenuControls.swift b/05-完整源码/Sources/PDDAXReader/PDDTransferMenuControls.swift
index 5a78aab..0842358 100644
--- a/05-完整源码/Sources/PDDAXReader/PDDTransferMenuControls.swift
+++ b/05-完整源码/Sources/PDDAXReader/PDDTransferMenuControls.swift
@@ -228,18 +228,11 @@ final class PDDLiveTransferMenuReader: PDDTransferMenuReading {
 
 @MainActor
 protocol PDDTransferMenuSubmitting: AnyObject {
-    func submit(uid: String, anchor: CGRect, lease: UIOperationLease) async throws
-    func submit(uid: String, anchor: CGRect, lease: UIOperationLease,
+    func submit(uid: String, lease: UIOperationLease,
+                recipientAnchor: (PDDAXSemanticTree) throws -> CGRect,
                 beforeSubmitting: (PDDAXSemanticTree) throws -> Void) async throws
 }
 
-extension PDDTransferMenuSubmitting {
-    func submit(uid: String, anchor: CGRect, lease: UIOperationLease,
-                beforeSubmitting: (PDDAXSemanticTree) throws -> Void) async throws {
-        throw PDDTransferPrecommitError(detail: "转移菜单无法记录提交意图")
-    }
-}
-
 @MainActor
 final class PDDTransferMenuSubmitter: PDDTransferMenuSubmitting {
     private let backend: any PDDAXBackend
@@ -256,18 +249,20 @@ final class PDDTransferMenuSubmitter: PDDTransferMenuSubmitting {
     }
 
     func submit(uid: String, anchor: CGRect, lease: UIOperationLease) async throws {
-        try await submit(uid: uid, anchor: anchor, lease: lease, beforeSubmitting: { _ in })
+        try await submit(uid: uid, lease: lease, recipientAnchor: { _ in anchor }, beforeSubmitting: { _ in })
     }
 
-    func submit(uid: String, anchor: CGRect, lease: UIOperationLease,
+    func submit(uid: String, lease: UIOperationLease,
+                recipientAnchor: (PDDAXSemanticTree) throws -> CGRect,
                 beforeSubmitting: (PDDAXSemanticTree) throws -> Void) async throws {
-        var selectedReason: CGRect?
+        var selectedReason: (frame: CGRect, anchor: CGRect)?
         for attempt in 1...4 {
             try lease.validate()
             let tree = try backend.readSemanticTree()
             guard PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) else { return }
+            let anchor = try recipientAnchor(tree)
             if let row = PDDTransferMenuControls.combinedReasonRow(in: tree.nodes, anchor: anchor) {
-                selectedReason = row.frame
+                selectedReason = (row.frame, anchor)
                 log(uid: uid, step: "transfer-no-reason-row-ready", route: "AX-combined", rect: row.frame)
                 break
             }
@@ -275,17 +270,23 @@ final class PDDTransferMenuSubmitter: PDDTransferMenuSubmitting {
                 label: PDDTransferMenuControls.reason, anchor: anchor) {
                 try beforeSubmitting(tree)
                 try press(control, uid: uid, step: "transfer-no-reason-selected", lease: lease)
-                selectedReason = control.frame
+                selectedReason = (control.frame, anchor)
                 break
             }
             let lines = try await reader.controls(anchor: anchor)
             try lease.validate()
             let current = try backend.readSemanticTree()
             guard PDDAXControlSelection.isTransferDialogVisible(in: current.nodes) else { return }
+            let currentAnchor = try recipientAnchor(current)
+            guard currentAnchor == anchor else {
+                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-stale-ocr",
+                    detail: "capture_anchor=\(anchor); current_anchor=\(currentAnchor)")
+                continue
+            }
             if let rect = PDDTransferMenuControls.reasonControl(in: lines, anchor: anchor) {
                 try beforeSubmitting(current)
                 try click(rect, uid: uid, step: "transfer-no-reason-selected", lease: lease)
-                selectedReason = rect
+                selectedReason = (rect, anchor)
                 break
             }
             saveLookupFailure(uid: uid, phase: "reason", attempt: attempt,
@@ -299,6 +300,7 @@ final class PDDTransferMenuSubmitter: PDDTransferMenuSubmitting {
             let tree = try backend.readSemanticTree()
             // Some versions submit directly when the no-reason item is clicked.
             guard PDDAXControlSelection.isTransferDialogVisible(in: tree.nodes) else { return }
+            let anchor = try recipientAnchor(tree)
             if let row = PDDTransferMenuControls.combinedReasonRow(in: tree.nodes, anchor: anchor),
                let send = PDDTransferMenuControls.combinedRowSend(in: tree.nodes, row: row) {
                 try beforeSubmitting(tree)
@@ -306,8 +308,9 @@ final class PDDTransferMenuSubmitter: PDDTransferMenuSubmitting {
                 return
             }
             let reasonFrame = PDDTransferMenuControls.axControl(in: tree.nodes,
-                label: PDDTransferMenuControls.reason, anchor: anchor)?.frame ?? selectedReason
-            if let control = PDDTransferMenuControls.axControl(in: tree.nodes,
+                label: PDDTransferMenuControls.reason, anchor: anchor)?.frame
+                ?? (selectedReason.anchor == anchor ? selectedReason.frame : nil)
+            if let reasonFrame, let control = PDDTransferMenuControls.axControl(in: tree.nodes,
                 label: "发送", anchor: anchor, reasonFrame: reasonFrame) {
                 try beforeSubmitting(tree)
                 try press(control, uid: uid, step: "transfer-final-send-clicked", lease: lease)
@@ -317,6 +320,12 @@ final class PDDTransferMenuSubmitter: PDDTransferMenuSubmitting {
             try lease.validate()
             let current = try backend.readSemanticTree()
             guard PDDAXControlSelection.isTransferDialogVisible(in: current.nodes) else { return }
+            let currentAnchor = try recipientAnchor(current)
+            guard currentAnchor == anchor else {
+                AutomationStepLog.record(root: logRoot, uid: uid, step: "transfer-menu-stale-ocr",
+                    detail: "capture_anchor=\(anchor); current_anchor=\(currentAnchor)")
+                continue
+            }
             let previousRow = PDDTransferMenuControls.combinedReasonRow(in: tree.nodes, anchor: anchor)
             let currentRow = PDDTransferMenuControls.combinedReasonRow(in: current.nodes, anchor: anchor)
             if let previousRow, previousRow.frame != currentRow?.frame {
diff --git a/05-完整源码/Tests/PDDAXReaderTests/PDDAXControlSelectionTests.swift b/05-完整源码/Tests/PDDAXReaderTests/PDDAXControlSelectionTests.swift
index ba650b4..e978299 100644
--- a/05-完整源码/Tests/PDDAXReaderTests/PDDAXControlSelectionTests.swift
+++ b/05-完整源码/Tests/PDDAXReaderTests/PDDAXControlSelectionTests.swift
@@ -26,14 +26,18 @@ final class PDDAXControlSelectionTests: XCTestCase {
         XCTAssertEqual(try PDDAXControlSelection.eligibleTransferActions(in: nodes).map(\.controlID), ["control"])
     }
 
-    func testExcludesMainAccountEvenWhenItsRowContainsAfterSalesText() throws {
+    func testAfterSalesRoutingUsesRoleTextAndPreservesAccountExclusions() throws {
         let accounts = [
             ("主账号", "售后"),
             ("主账号： 主账号", "After-sales service"),
             ("格志打印小赵", "售后After-salesservice"),
             ("格志打印机小七", "售后 王梅After-sales service"),
-            ("格志打印机西西", "售后 叶定英After-sales service"),
-            ("格志打印机初一", "售前 张晓坤")
+            ("格志打印机西西", "After-sales service"),
+            ("格志打印机小硕", "售后-孟加拉 After-sales service"),
+            ("售前-小邹", "售前邹亚男"),
+            ("格志打印小关", "李娟 backend service team"),
+            ("售后-无角色账号", ""),
+            ("混合角色", "售后 / 售前 Pre-sale")
         ]
         var nodes = [
             node("dialog", role: "AXGroup", value: "转移会话"),
@@ -43,14 +47,25 @@ final class PDDAXControlSelectionTests: XCTestCase {
             let row = "row-\(index)"
             nodes += [
                 node(row, parent: "dialog", role: "AXRow"),
-                node("name-\(index)", parent: row, role: "AXStaticText", value: account.0),
-                node("remark-\(index)", parent: row, role: "AXStaticText", value: account.1),
+                node("account-cell-\(index)", parent: row, role: "AXCell"),
+                node("name-\(index)", parent: "account-cell-\(index)", role: "AXStaticText", value: account.0),
+                node("role-cell-\(index)", parent: row, role: "AXCell"),
+                node("role-\(index)", parent: "role-cell-\(index)", role: "AXStaticText", value: account.1),
                 node("transfer-\(index)", parent: row, role: "AXGroup", value: "转移",
                      frame: .init(x: 500, y: 140 + 40 * index, width: 48, height: 24))
             ]
         }
         let eligible = try PDDAXControlSelection.eligibleTransferActions(in: nodes)
-        XCTAssertEqual(eligible.map(\.agentLabel), ["格志打印小赵", "格志打印机小七", "格志打印机西西", "格志打印机初一"])
+        XCTAssertEqual(eligible.map(\.agentLabel), ["格志打印小赵", "格志打印机小七", "格志打印机西西", "格志打印机小硕"])
+
+        let exclusions = PDDTransferExclusions.names(from: "  格志打印机小硕  \n\n格志打印机小硕")
+        XCTAssertEqual(exclusions, ["格志打印机小硕"])
+        XCTAssertEqual(try PDDAXControlSelection.eligibleTransferActions(
+            in: nodes, currentAgent: "格志打印小赵", excluding: exclusions
+        ).map(\.agentLabel), ["格志打印机小七", "格志打印机西西"])
+        XCTAssertTrue(try PDDAXControlSelection.eligibleTransferActions(
+            in: nodes, excluding: Set(eligible.map(\.agentLabel))
+        ).isEmpty)
     }
 
     func testSelectsOnlyComposerUnderChatPanel() throws {
diff --git a/05-完整源码/Tests/PDDAXReaderTests/PDDAXConversationTransfererTests.swift b/05-完整源码/Tests/PDDAXReaderTests/PDDAXConversationTransfererTests.swift
index 95ee448..e030993 100644
--- a/05-完整源码/Tests/PDDAXReaderTests/PDDAXConversationTransfererTests.swift
+++ b/05-完整源码/Tests/PDDAXReaderTests/PDDAXConversationTransfererTests.swift
@@ -13,7 +13,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
             .init(role: "AXWebArea", attributes: [("AXTitle", "客服甲")])
         ]), nodes: original.nodes)
         let backend = TransferBackendStub(tree: dialog)
-        let clicker = TransferClickerSpy { _ in backend.tree = self.transferredTree(recipient: "客服乙") }
+        let clicker = TransferClickerSpy(backend: backend) { _ in backend.tree = self.transferredTree(recipient: "客服乙") }
         let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: dialog),
             clicker: clicker, menuSubmitter: clicker, sleep: { _ in })
 
@@ -23,6 +23,118 @@ final class PDDAXConversationTransfererTests: XCTestCase {
         XCTAssertEqual(clicker.noReasonAnchors.map(\.minY), [220])
     }
 
+    func testReplyHandoffRevealsOffscreenAfterSalesAccountBeforeSelectingIt() async throws {
+        let opening = handoffTree()
+        let visible = handoffTree(dialog: true)
+        let hidden = PDDAXSemanticTree(rootSnapshot: visible.rootSnapshot,
+            nodes: visible.nodes.map { $0.id.rawValue == 10
+                ? node(10, parent: 8, role: "AXGroup", value: "转移") : $0 })
+        let backend = TransferBackendStub(tree: opening)
+        backend.onScrollToVisible = { token in
+            XCTAssertEqual(token.rawValue, 10)
+            backend.tree = visible
+            return true
+        }
+        let clicker = TransferClickerSpy()
+        clicker.onClick = { point in
+            if point.y == 112 { backend.tree = hidden }
+        }
+        backend.onPress = { _ in
+            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "offscreen-confirmed")])
+        }
+        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
+            clicker: clicker, sleep: { _ in })
+        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
+            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
+            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) {
+            XCTAssertEqual($0.recipient, "客服乙")
+        }
+        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
+        XCTAssertEqual(clicker.clickedPoints.map(\.y), [112, 232])
+    }
+
+    func testReplyHandoffWaitsForLateRecipientRows() async throws {
+        let opening = handoffTree()
+        let populated = handoffTree(dialog: true)
+        let backend = TransferBackendStub(tree: opening)
+        let clicker = TransferClickerSpy()
+        clicker.onClick = { point in
+            if point.y == 112 {
+                backend.tree = .init(rootSnapshot: populated.rootSnapshot,
+                    nodes: populated.nodes.filter { [0, 1, 2, 3].contains($0.id.rawValue) })
+            }
+        }
+        backend.onPress = { _ in
+            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "loaded-confirmed")])
+        }
+        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
+            clicker: clicker, sleep: { seconds in
+                if seconds == 0.15, backend.tree.nodes.count == 4 { backend.tree = populated }
+            })
+        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
+            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
+            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in }
+        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
+    }
+
+    func testReplyHandoffScrollsTableWhenRowsAreNotExposedUntilVisible() async throws {
+        let opening = handoffTree()
+        let populated = handoffTree(dialog: true)
+        let backend = TransferBackendStub(tree: opening)
+        let clicker = TransferClickerSpy()
+        clicker.onClick = { point in
+            if point.y == 112 {
+                backend.tree = .init(rootSnapshot: populated.rootSnapshot,
+                    nodes: populated.nodes.filter { ![8, 9, 10, 11, 13].contains($0.id.rawValue) })
+            }
+        }
+        clicker.onScroll = { point, pixels in
+            XCTAssertEqual(point, CGPoint(x: 500, y: 210))
+            XCTAssertLessThan(pixels, 0)
+            backend.tree = populated
+            return true
+        }
+        backend.onPress = { _ in
+            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "scanned-confirmed")])
+        }
+        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
+            clicker: clicker, sleep: { _ in })
+        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
+            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
+            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in }
+        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
+    }
+
+    func testReplyHandoffRejectsRecipientWhoseRoleChangesDuringReveal() async throws {
+        let opening = handoffTree()
+        let populated = handoffTree(dialog: true)
+        let backend = TransferBackendStub(tree: opening)
+        let clicker = TransferClickerSpy()
+        clicker.onClick = { point in
+            if point.y == 112 {
+                backend.tree = .init(rootSnapshot: populated.rootSnapshot, nodes: populated.nodes.map {
+                    $0.id.rawValue == 10 ? self.node(10, parent: 8, role: "AXGroup", value: "转移") : $0
+                })
+            }
+        }
+        backend.onScrollToVisible = { _ in
+            backend.tree = .init(rootSnapshot: populated.rootSnapshot, nodes: populated.nodes.map {
+                $0.id.rawValue == 13 ? self.node(13, parent: 8, role: "AXStaticText", value: "售前") : $0
+            })
+            return true
+        }
+        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
+            clicker: clicker, sleep: { _ in })
+        do {
+            _ = try await transferer.transferReplyThenHandoff(uid: handoffUID,
+                expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
+                lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in XCTFail("Unexpected submission") }
+            XCTFail("Expected a precommit failure")
+        } catch { XCTAssertTrue(error is PDDTransferPrecommitError) }
+        XCTAssertEqual(clicker.clickedPoints.map(\.y), [112])
+        XCTAssertFalse(backend.pressedIDs.map(\.rawValue).contains(101))
+    }
+
     func testOfficialEscalationTransfersWithHiddenPaneAndNoCustomerMessage() async throws {
         let nickname = "平台客服协助真***中"
         let noticeID = "middlePanel_list_1796023029000"
@@ -185,6 +297,90 @@ final class PDDAXConversationTransfererTests: XCTestCase {
         XCTAssertTrue(backend.pressedIDs.isEmpty)
     }
 
+    func testReplyHandoffKeepsVerifiedRecipientWhenItsControlMoves() async throws {
+        let opening = handoffTree()
+        let dialog = handoffTree(dialog: true)
+        let backend = TransferBackendStub(tree: opening)
+        let clicker = TransferClickerSpy()
+        clicker.onClick = { point in
+            if point.y == 112 { backend.tree = dialog }
+            if point.y == 232 {
+                backend.tree = .init(rootSnapshot: dialog.rootSnapshot, nodes: dialog.nodes.map {
+                    $0.id.rawValue == 10
+                        ? self.node(10, parent: 8, role: "AXGroup", value: "转移",
+                            frame: .init(x: 500, y: 229, width: 48, height: 24)) : $0
+                })
+            }
+        }
+        backend.onPress = { _ in
+            backend.tree = self.handoffTree(notices: [self.handoffNotice(id: "moved-confirmed")])
+        }
+        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
+            clicker: clicker, sleep: { _ in })
+        let result = try await transferer.transferReplyThenHandoff(uid: handoffUID,
+            expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
+            lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) {
+            XCTAssertEqual($0.recipient, "客服乙")
+        }
+        XCTAssertEqual(result, .confirmed(agentLabel: "客服乙"))
+        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [101])
+    }
+
+    func testReplyHandoffStopsIfConversationOrRecipientControlIsReplacedInsideDialog() async throws {
+        for changeConversation in [true, false] {
+            let opening = handoffTree()
+            let backend = TransferBackendStub(tree: opening)
+            let clicker = TransferClickerSpy()
+            clicker.onClick = { point in
+                if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
+                if point.y == 232 {
+                    if changeConversation {
+                        backend.tree = self.handoffTree(target: "middlePanel_list_999", dialog: true)
+                    } else {
+                        backend.invalidatedControl = .init(rawValue: 10)
+                    }
+                }
+            }
+            let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
+                clicker: clicker, sleep: { _ in })
+            do {
+                _ = try await transferer.transferReplyThenHandoff(uid: handoffUID,
+                    expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
+                    lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in XCTFail("Unexpected submission") }
+                XCTFail("Expected a precommit failure")
+            } catch {
+                XCTAssertTrue(error.localizedDescription.contains(changeConversation ? "切换了原会话" : "转移控件已更换"))
+            }
+            XCTAssertFalse(backend.pressedIDs.map(\.rawValue).contains(101))
+        }
+    }
+
+    func testReplyHandoffStopsIfSelectedRowDisappearsBeforeSubmission() async throws {
+        let opening = handoffTree()
+        let backend = TransferBackendStub(tree: opening)
+        let clicker = TransferClickerSpy()
+        clicker.onClick = { point in
+            if point.y == 112 { backend.tree = self.handoffTree(dialog: true) }
+            if point.y == 232 {
+                let current = backend.tree
+                backend.tree = .init(rootSnapshot: current.rootSnapshot,
+                    nodes: current.nodes.filter { ![8, 9, 10, 11, 13].contains($0.id.rawValue) })
+            }
+        }
+        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: opening),
+            clicker: clicker, sleep: { _ in })
+
+        do {
+            _ = try await transferer.transferReplyThenHandoff(uid: handoffUID,
+                expectedCustomerMessageIDs: [handoffTarget], excludedRecipients: [],
+                lease: UIOperationLeaseRegistry().acquire(uid: handoffUID)) { _ in
+                XCTFail("A missing recipient must never record submission intent")
+            }
+            XCTFail("Expected a precommit failure")
+        } catch { XCTAssertTrue(error is PDDTransferPrecommitError) }
+        XCTAssertFalse(backend.pressedIDs.map(\.rawValue).contains(101))
+    }
+
     func testReplyHandoffClosedDialogWithAStaleOrOutsideNoticeRemainsAmbiguous() async throws {
         let stale = handoffNotice(id: "transfer-old")
         let outside = handoffNotice(id: "unrelated-notice")
@@ -277,7 +473,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
         backend.onPrepare = {
             if backend.foregroundPreparations == 2 { backend.tree = moved; opener.tree = moved }
         }
-        let clicker = TransferClickerSpy { _ in backend.tree = self.transferredTree(recipient: "客服甲") }
+        let clicker = TransferClickerSpy(backend: backend) { _ in backend.tree = self.transferredTree(recipient: "客服甲") }
         clicker.onClick = { point in
             if point == CGPoint(x: 735, y: 212) { backend.tree = self.transferDialogTree() }
         }
@@ -295,7 +491,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
         let dialog = transferDialogTree()
         let backend = TransferBackendStub(tree: opening)
         let opener = TransferOpenerStub(tree: opening)
-        let clicker = TransferClickerSpy()
+        let clicker = TransferClickerSpy(backend: backend)
         clicker.onClick = { point in
             if point == CGPoint(x: 835, y: 112) { backend.tree = dialog }
             if point.y == 192 || point.y == 232 { backend.retainedElementWasReplaced = true }
@@ -338,7 +534,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
     func testOpeningFailureIsBoundedAndSavesAXEvidenceWithoutSelectingRecipient() async throws {
         let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
         defer { try? FileManager.default.removeItem(at: root) }
-        let backend = TransferBackendStub(tree: chatTree()); let clicker = TransferClickerSpy()
+        let backend = TransferBackendStub(tree: chatTree()); let clicker = TransferClickerSpy(backend: backend)
         let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: chatTree()),
             clicker: clicker, logRoot: root, menuSubmitter: clicker, sleep: { _ in })
         do {
@@ -360,7 +556,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
                 actionNames: ["AXPress"], isSettable: false, frame: node.frame)
         })
         let backend = TransferBackendStub(tree: dialog)
-        let clicker = TransferClickerSpy { _ in backend.tree = self.transferredTree(recipient: "客服甲") }
+        let clicker = TransferClickerSpy(backend: backend) { _ in backend.tree = self.transferredTree(recipient: "客服甲") }
         let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: dialog),
             clicker: clicker, menuSubmitter: clicker, sleep: { _ in })
         let result = try await transferer.transferToAnyHuman(uid: "customer", lease: UIOperationLeaseRegistry().acquire(uid: "customer"))
@@ -376,7 +572,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
             actionNames: ["AXPress"], isSettable: false)
         let dialog = PDDAXSemanticTree(rootSnapshot: original.rootSnapshot, nodes: original.nodes + [close])
         let backend = TransferBackendStub(tree: dialog)
-        let clicker = TransferClickerSpy()
+        let clicker = TransferClickerSpy(backend: backend)
         let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: dialog),
             clicker: clicker, menuSubmitter: clicker, sleep: { _ in })
         guard case .failed = try await transferer.transferToAnyHuman(uid: "customer",
@@ -387,7 +583,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
         let dialog = transferDialogTree()
         let backend = TransferBackendStub(tree: dialog)
         let opener = TransferOpenerStub(tree: chatTree())
-        let clicker = TransferClickerSpy {
+        let clicker = TransferClickerSpy(backend: backend) {
             if $0 == 2 { backend.tree = self.transferredTree(recipient: "客服乙") }
         }
         let transferer = PDDAXConversationTransferer(
@@ -408,7 +604,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
 
     func testClosedDialogWithoutMatchingRecipientDoesNotClaimSuccessOrTryAnotherRecipient() async throws {
         let backend = TransferBackendStub(tree: transferDialogTree())
-        let clicker = TransferClickerSpy { _ in backend.tree = self.transferredTree(recipient: "主账号") }
+        let clicker = TransferClickerSpy(backend: backend) { _ in backend.tree = self.transferredTree(recipient: "主账号") }
         let transferer = PDDAXConversationTransferer(backend: backend,
             opener: TransferOpenerStub(tree: chatTree()), clicker: clicker, menuSubmitter: clicker, sleep: { _ in })
         let result = try await transferer.transferToAnyHuman(uid: "PDD-customer",
@@ -423,7 +619,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
         let dialog = transferDialogTree(includePreSales: true)
 
         let expected: [(recipient: String?, rowY: CGFloat)] = [
-            ("客服甲", 180), (nil, 220), ("客服乙", 220), ("客服丙", 260), ("客服甲", 180)
+            ("客服甲", 180), (nil, 220), ("客服乙", 220), ("客服甲", 180), ("客服乙", 220)
         ]
         for (index, step) in expected.enumerated() {
             // Closing the dialog can expose an old notice for the chosen recipient.
@@ -431,7 +627,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
             let initial = step.recipient == nil
                 ? PDDAXSemanticTree(rootSnapshot: oldNotice.rootSnapshot, nodes: dialog.nodes) : dialog
             let backend = TransferBackendStub(tree: initial)
-            let clicker = TransferClickerSpy { _ in
+            let clicker = TransferClickerSpy(backend: backend) { _ in
                 backend.tree = step.recipient.map { self.transferredTree(recipient: $0) } ?? oldNotice
             }
             let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: initial),
@@ -491,7 +687,7 @@ final class PDDAXConversationTransfererTests: XCTestCase {
     func testReportsFailureAfterEveryEligibleAccountWasTried() async throws {
         let dialog = transferDialogTree()
         let backend = TransferBackendStub(tree: dialog)
-        let clicker = TransferClickerSpy()
+        let clicker = TransferClickerSpy(backend: backend)
         let transferer = PDDAXConversationTransferer(
             backend: backend, opener: TransferOpenerStub(tree: chatTree()),
             clicker: clicker, menuSubmitter: clicker, sleep: { _ in }
@@ -509,14 +705,14 @@ final class PDDAXConversationTransfererTests: XCTestCase {
     func testOnlyMainAccountAvailableSkipsTransfer() async throws {
         let dialog = transferDialogTree(onlyMainAccount: true)
         let backend = TransferBackendStub(tree: dialog)
-        let clicker = TransferClickerSpy()
+        let clicker = TransferClickerSpy(backend: backend)
         let transferer = PDDAXConversationTransferer(
             backend: backend, opener: TransferOpenerStub(tree: dialog), clicker: clicker, menuSubmitter: clicker, sleep: { _ in }
         )
         let result = try await transferer.transferToAnyHuman(
             uid: "PDD-customer", lease: UIOperationLeaseRegistry().acquire(uid: "PDD-customer")
         )
-        XCTAssertEqual(result, .failed("未找到可转移的客服账号"))
+        XCTAssertEqual(result, .failed(BilingualText.lines("未找到可转移的售后客服", "No eligible after-sales agent")))
         XCTAssertTrue(clicker.clickedPoints.isEmpty)
         XCTAssertTrue(clicker.noReasonAnchors.isEmpty)
     }
@@ -533,9 +729,9 @@ final class PDDAXConversationTransfererTests: XCTestCase {
     private func transferDialogTree(onlyMainAccount: Bool = false, includePreSales: Bool = false) -> PDDAXSemanticTree {
         var nodes = [
             node(0, role: "AXWindow"),
-            node(1, parent: 0, role: "AXGroup", value: "转移会话"),
+            node(1, parent: 0, role: "AXGroup", value: "转移会话", frame: .init(x: 300, y: 80, width: 400, height: 500)),
             node(2, parent: 1, role: "AXTextField", value: "请输入内容", settable: true),
-            node(3, parent: 1, role: "AXTable"),
+            node(3, parent: 1, role: "AXTable", frame: .init(x: 350, y: 130, width: 300, height: 160)),
             node(20, parent: 3, role: "AXRow"),
             node(21, parent: 20, role: "AXStaticText", value: "主账号"),
             node(22, parent: 20, role: "AXGroup", value: "转移",
@@ -588,18 +784,21 @@ final class PDDAXConversationTransfererTests: XCTestCase {
 @MainActor
 private final class TransferBackendStub: PDDAXBackend {
     var retainedElementWasReplaced = false
+    var invalidatedControl: AXElementToken?
     var foregroundPreparations = 0
     var onPrepare: (() -> Void)?
     var pressedIDs: [AXElementToken] = []
     var onPress: ((AXElementToken) -> Void)?
+    var onScrollToVisible: ((AXElementToken) -> Bool)?
     var tree: PDDAXSemanticTree
     init(tree: PDDAXSemanticTree) { self.tree = tree }
     func prepareForeground() async throws { foregroundPreparations += 1; onPrepare?() }
     func readSemanticTree() throws -> PDDAXSemanticTree { tree }
     func bindElement(_ id: AXElementToken) throws -> @MainActor (AXElementToken) -> Bool {
-        { $0 == id && !self.retainedElementWasReplaced }
+        { $0 == id && $0 != self.invalidatedControl && !self.retainedElementWasReplaced }
     }
     func performPress(_ id: AXElementToken) throws { pressedIDs.append(id); onPress?(id) }
+    func scrollToVisible(_ id: AXElementToken) throws -> Bool { onScrollToVisible?(id) ?? false }
     func setValue(_ text: String, on id: AXElementToken) throws {}
     func value(of id: AXElementToken) throws -> String { "" }
 }
@@ -622,13 +821,27 @@ private final class TransferOpenerStub: PDDConversationOpening {
 @MainActor
 private final class TransferClickerSpy: PDDTransferClicking, PDDTransferMenuSubmitting {
     var onClick: ((CGPoint) -> Void)?
+    var onScroll: ((CGPoint, Int32) -> Bool)?
     private let onSubmit: (Int) -> Void
     private(set) var clickedPoints: [CGPoint] = []
     private(set) var noReasonAnchors: [CGRect] = []
-    init(onSubmit: @escaping (Int) -> Void = { _ in }) { self.onSubmit = onSubmit }
+    private let backend: TransferBackendStub?
+    init(backend: TransferBackendStub? = nil, onSubmit: @escaping (Int) -> Void = { _ in }) {
+        self.backend = backend
+        self.onSubmit = onSubmit
+    }
     func click(at point: CGPoint) throws { clickedPoints.append(point); onClick?(point) }
+    func scroll(at point: CGPoint, pixels: Int32) throws -> Bool { onScroll?(point, pixels) ?? true }
     func submit(uid: String, anchor: CGRect, lease: UIOperationLease) async throws {
         noReasonAnchors.append(anchor)
         onSubmit(noReasonAnchors.count)
     }
+    func submit(uid: String, lease: UIOperationLease,
+                recipientAnchor: (PDDAXSemanticTree) throws -> CGRect,
+                beforeSubmitting: (PDDAXSemanticTree) throws -> Void) async throws {
+        let tree = try XCTUnwrap(backend).tree
+        let anchor = try recipientAnchor(tree)
+        try beforeSubmitting(tree)
+        try await submit(uid: uid, anchor: anchor, lease: lease)
+    }
 }
diff --git a/05-完整源码/Tests/PDDAXReaderTests/PDDTransferMenuControlsTests.swift b/05-完整源码/Tests/PDDAXReaderTests/PDDTransferMenuControlsTests.swift
index d66b6c7..e97ce45 100644
--- a/05-完整源码/Tests/PDDAXReaderTests/PDDTransferMenuControlsTests.swift
+++ b/05-完整源码/Tests/PDDAXReaderTests/PDDTransferMenuControlsTests.swift
@@ -35,6 +35,30 @@ final class PDDTransferMenuControlsTests: XCTestCase {
         XCTAssertEqual(reader.calls, 2)
     }
 
+    func testRecipientMovementInvalidatesOCRForBothReasonAndSend() async throws {
+        let backend = MenuBackend(nodes: dialog)
+        let reader = MenuReader()
+        reader.results = [
+            menu(y: 600),
+            menu(y: 610),
+            menu(y: 620) + [line("发送", x: 1070, y: 620)],
+            menu(y: 630) + [line("发送", x: 1070, y: 630)]
+        ]
+        var current = anchor
+        reader.onRead = {
+            if reader.calls == 0 || reader.calls == 2 { current = current.offsetBy(dx: 0, dy: 10) }
+        }
+        let clicker = MenuClicker()
+        let submitter = PDDTransferMenuSubmitter(backend: backend, clicker: clicker,
+            reader: reader, sleep: { _ in })
+        var commits = 0
+        try await submitter.submit(uid: "customer", lease: lease(),
+            recipientAnchor: { _ in current }, beforeSubmitting: { _ in commits += 1 })
+        XCTAssertEqual(reader.calls, 4)
+        XCTAssertEqual(commits, 2)
+        XCTAssertEqual(clicker.points, [.init(x: 920, y: 620), .init(x: 1085, y: 640)])
+    }
+
     func testUnknownOrAmbiguousMenuDoesNotUseOldOffsets() async throws {
         let backend = MenuBackend(nodes: dialog)
         let reader = MenuReader()
```
