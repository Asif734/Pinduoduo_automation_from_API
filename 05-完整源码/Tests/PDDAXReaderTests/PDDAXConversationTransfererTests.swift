import XCTest
@testable import PDDAXReader

@MainActor
final class PDDAXConversationTransfererTests: XCTestCase {
    func testHostedFailureRequiresLiveTargetAndStopsAfterAServiceReply() async throws {
        func message(_ id: String, _ sender: String) -> AXNodeSnapshot {
            .init(role: "AXGroup", attributes: [("AXDOMClassList", "[onemsg]"), ("AXDOMIdentifier", id)], children: [
                .init(role: "AXGroup", attributes: [("AXDOMClassList", "[\(sender)]")], children: [
                    .init(role: "AXStaticText", attributes: [("AXDOMClassList", "[msg-content-box]"), ("AXValue", "message")])])])
        }
        let target = "middlePanel_list_1"
        let current = PDDAXSemanticTree(rootSnapshot: .init(role: "AXWindow", children: [
            message(target, "buyer-item"), message("middlePanel_list_2", "cs-item")
        ]), nodes: chatTree().nodes)
        let backend = TransferBackendStub(tree: current)
        let clicker = TransferClickerSpy()
        let transferer = PDDAXConversationTransferer(backend: backend,
            opener: TransferOpenerStub(tree: current), clicker: clicker, sleep: { _ in })
        let lease = UIOperationLeaseRegistry().acquire(uid: "customer")
        do {
            _ = try await transferer.transferHostedFailure(uid: "customer",
                expectedCustomerMessageIDs: ["middlePanel_list_missing"], lease: lease)
            XCTFail("A missing target must stay unverified")
        } catch { XCTAssertTrue(error is PDDTransferPrecommitError) }
        let result = try await transferer.transferHostedFailure(uid: "customer",
            expectedCustomerMessageIDs: [target], lease: lease)
        XCTAssertEqual(result, .failed("待转接消息之后已有客服回复；请人工核对是否仍需转接"))
        XCTAssertTrue(clicker.clickedPoints.isEmpty)
        XCTAssertTrue(backend.pressedIDs.isEmpty)
    }

    func testMissedOpeningClickBringsWindowForwardAndRelocatesBeforeRetry() async throws {
        let backend = TransferBackendStub(tree: chatTree())
        let opener = TransferOpenerStub(tree: chatTree())
        let moved = tree([
            node(0, role: "AXWindow"), node(1, parent: 0, role: "AXGroup", classes: ["middle-panel"]),
            node(2, parent: 1, role: "AXStaticText", value: "转移会话", frame: .init(x: 700, y: 200, width: 70, height: 24))])
        backend.onPrepare = {
            if backend.foregroundPreparations == 2 { backend.tree = moved; opener.tree = moved }
        }
        let clicker = TransferClickerSpy { _ in backend.tree = self.transferredTree(recipient: "客服甲") }
        clicker.onClick = { point in
            if point == CGPoint(x: 735, y: 212) { backend.tree = self.transferDialogTree() }
        }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: opener, clicker: clicker,
            menuSubmitter: clicker, sleep: { _ in })
        let result = try await transferer.transferToAnyHuman(uid: "customer", lease: UIOperationLeaseRegistry().acquire(uid: "customer"))
        XCTAssertEqual(result, .transferred(agentLabel: "客服甲"))
        XCTAssertEqual(Array(clicker.clickedPoints.prefix(2)), [.init(x: 835, y: 112), .init(x: 735, y: 212)])
        XCTAssertEqual(backend.foregroundPreparations, 2)
        XCTAssertEqual(opener.openedUIDs, ["customer", "customer"])
    }

    func testTimeoutTransferRechecksChatBeforeSubmittingTheHandoff() async throws {
        let opening = chatTree()
        let dialog = transferDialogTree()
        let backend = TransferBackendStub(tree: opening)
        let opener = TransferOpenerStub(tree: opening)
        let clicker = TransferClickerSpy()
        clicker.onClick = { point in
            if point == CGPoint(x: 835, y: 112) { backend.tree = dialog }
        }
        var checkpoints = 0
        var validations = 0
        let transferer = PDDAXConversationTransferer(backend: backend, opener: opener, clicker: clicker,
            menuSubmitter: clicker, sleep: { _ in })
        let lease = UIOperationLeaseRegistry().acquire(uid: "customer")
        do {
            _ = try await transferer.transferDiscoveryTimeout(uid: "customer", lease: lease) { _ in
                validations += 1
                if validations == 3 { throw PDDTransferPrecommitError(detail: "chat changed") }
            } beforeInvokingTransfer: {
                checkpoints += 1
            }
            XCTFail("A different chat must prevent final submission")
        } catch {
            XCTAssertTrue(error is PDDTransferPrecommitError)
        }
        XCTAssertEqual(checkpoints, 1)
        XCTAssertEqual(validations, 3)
        XCTAssertTrue(clicker.noReasonAnchors.isEmpty)
        XCTAssertTrue(opener.openedUIDs.isEmpty)
    }

    func testOpeningFailureIsBoundedAndSavesAXEvidenceWithoutSelectingRecipient() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = TransferBackendStub(tree: chatTree()); let clicker = TransferClickerSpy()
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: chatTree()),
            clicker: clicker, logRoot: root, menuSubmitter: clicker, sleep: { _ in })
        do {
            _ = try await transferer.transferToAnyHuman(uid: "customer", lease: UIOperationLeaseRegistry().acquire(uid: "customer"))
            XCTFail("dialog never opened")
        } catch { XCTAssertTrue(error.localizedDescription.contains("重试3次")) }
        XCTAssertEqual(clicker.clickedPoints.count, 3)
        XCTAssertEqual(backend.foregroundPreparations, 3)
        XCTAssertTrue(clicker.noReasonAnchors.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("logs/transfer-diagnostics"), includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
    }
    func testRecipientUsesAXPressWhenAvailable() async throws {
        let original = transferDialogTree()
        let dialog = PDDAXSemanticTree(rootSnapshot: original.rootSnapshot, nodes: original.nodes.map { node in
            guard node.id.rawValue == 6 else { return node }
            return .init(id: node.id, parentID: node.parentID, role: node.role, value: node.value,
                title: node.title, domIdentifier: node.domIdentifier, domClasses: node.domClasses,
                actionNames: ["AXPress"], isSettable: false, frame: node.frame)
        })
        let backend = TransferBackendStub(tree: dialog)
        let clicker = TransferClickerSpy { _ in backend.tree = self.transferredTree(recipient: "客服甲") }
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: dialog),
            clicker: clicker, menuSubmitter: clicker, sleep: { _ in })
        let result = try await transferer.transferToAnyHuman(uid: "customer", lease: UIOperationLeaseRegistry().acquire(uid: "customer"))
        XCTAssertEqual(result, .transferred(agentLabel: "客服甲"))
        XCTAssertEqual(backend.pressedIDs.map(\.rawValue), [6])
        XCTAssertTrue(clicker.clickedPoints.isEmpty)
    }

    func testFailedTransferDismissesItsDialogSoOtherCustomersCanContinue() async throws {
        let original = transferDialogTree(onlyMainAccount: true)
        let close = PDDAXSemanticNode(id: AXElementToken(rawValue: 99), parentID: .init(rawValue: 1),
            role: "AXButton", value: "关闭", title: nil, domIdentifier: nil, domClasses: [],
            actionNames: ["AXPress"], isSettable: false)
        let dialog = PDDAXSemanticTree(rootSnapshot: original.rootSnapshot, nodes: original.nodes + [close])
        let backend = TransferBackendStub(tree: dialog)
        let clicker = TransferClickerSpy()
        let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: dialog),
            clicker: clicker, menuSubmitter: clicker, sleep: { _ in })
        guard case .failed = try await transferer.transferToAnyHuman(uid: "customer",
            lease: UIOperationLeaseRegistry().acquire(uid: "customer")) else { return XCTFail("Expected failure") }
        XCTAssertEqual(backend.pressedIDs, [.init(rawValue: 99)])
    }
    func testStopsTryingAccountsAfterFirstConfirmedSuccess() async throws {
        let dialog = transferDialogTree()
        let backend = TransferBackendStub(tree: dialog)
        let opener = TransferOpenerStub(tree: chatTree())
        let clicker = TransferClickerSpy {
            if $0 == 2 { backend.tree = self.transferredTree(recipient: "客服乙") }
        }
        let transferer = PDDAXConversationTransferer(
            backend: backend, opener: opener, clicker: clicker, menuSubmitter: clicker,
            sleep: { _ in }
        )
        let lease = UIOperationLeaseRegistry().acquire(uid: "PDD-customer")

        let result = try await transferer.transferToAnyHuman(
            uid: "PDD-customer", lease: lease
        )

        XCTAssertEqual(result, .transferred(agentLabel: "客服乙"))
        XCTAssertEqual(opener.openedUIDs, ["PDD-customer"])
        XCTAssertEqual(clicker.clickedPoints.count, 3) // header + two ordinary transfer controls
        XCTAssertEqual(clicker.noReasonAnchors.count, 2)
    }

    func testClosedDialogWithoutMatchingRecipientDoesNotClaimSuccessOrTryAnotherRecipient() async throws {
        let backend = TransferBackendStub(tree: transferDialogTree())
        let clicker = TransferClickerSpy { _ in backend.tree = self.transferredTree(recipient: "主账号") }
        let transferer = PDDAXConversationTransferer(backend: backend,
            opener: TransferOpenerStub(tree: chatTree()), clicker: clicker, menuSubmitter: clicker, sleep: { _ in })
        let result = try await transferer.transferToAnyHuman(uid: "PDD-customer",
            lease: UIOperationLeaseRegistry().acquire(uid: "PDD-customer"))
        XCTAssertEqual(result, .failed("转移弹窗已关闭，但未确认接收客服为选定客服；停止进一步转移"))
        XCTAssertEqual(clicker.noReasonAnchors.count, 1)
    }

    func testRotatesAcrossAccountsAndRestartsAfterConfirmedTransfersOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dialog = transferDialogTree(includePreSales: true)

        let expected: [(recipient: String?, rowY: CGFloat)] = [
            ("客服甲", 180), (nil, 220), ("客服乙", 220), ("客服丙", 260), ("客服甲", 180)
        ]
        for (index, step) in expected.enumerated() {
            // Closing the dialog can expose an old notice for the chosen recipient.
            let oldNotice = transferredTree(recipient: "客服乙")
            let initial = step.recipient == nil
                ? PDDAXSemanticTree(rootSnapshot: oldNotice.rootSnapshot, nodes: dialog.nodes) : dialog
            let backend = TransferBackendStub(tree: initial)
            let clicker = TransferClickerSpy { _ in
                backend.tree = step.recipient.map { self.transferredTree(recipient: $0) } ?? oldNotice
            }
            let transferer = PDDAXConversationTransferer(backend: backend, opener: TransferOpenerStub(tree: initial),
                clicker: clicker, logRoot: root, menuSubmitter: clicker, sleep: { _ in })
            let uid = "customer-\(index)"
            let result = try await transferer.transferToAnyHuman(uid: uid, lease: UIOperationLeaseRegistry().acquire(uid: uid))

            XCTAssertEqual(clicker.noReasonAnchors.map(\.minY), [step.rowY])
            if let recipient = step.recipient {
                XCTAssertEqual(result, .transferred(agentLabel: recipient))
            } else if case .transferred = result {
                XCTFail("Unconfirmed transfer must preserve the rotation position")
            }
        }
    }

    private func transferredTree(recipient: String) -> PDDAXSemanticTree {
        PDDAXSemanticTree(rootSnapshot: AXNodeSnapshot(role: "AXWindow", children: [
            AXNodeSnapshot(role: "AXStaticText", attributes: [("AXValue", "小硕 将该会话转移给 \(recipient)，请及时处理")])
        ]), nodes: chatTree().nodes)
    }

    func testReportsFailureAfterEveryEligibleAccountWasTried() async throws {
        let dialog = transferDialogTree()
        let backend = TransferBackendStub(tree: dialog)
        let clicker = TransferClickerSpy()
        let transferer = PDDAXConversationTransferer(
            backend: backend, opener: TransferOpenerStub(tree: chatTree()),
            clicker: clicker, menuSubmitter: clicker, sleep: { _ in }
        )
        let lease = UIOperationLeaseRegistry().acquire(uid: "PDD-customer")

        let result = try await transferer.transferToAnyHuman(
            uid: "PDD-customer", lease: lease
        )

        XCTAssertEqual(result, .failed("已尝试全部可转移客服，均未确认转移成功"))
        XCTAssertEqual(clicker.noReasonAnchors.count, 2)
    }

    func testOnlyMainAccountAvailableSkipsTransfer() async throws {
        let dialog = transferDialogTree(onlyMainAccount: true)
        let backend = TransferBackendStub(tree: dialog)
        let clicker = TransferClickerSpy()
        let transferer = PDDAXConversationTransferer(
            backend: backend, opener: TransferOpenerStub(tree: dialog), clicker: clicker, menuSubmitter: clicker, sleep: { _ in }
        )
        let result = try await transferer.transferToAnyHuman(
            uid: "PDD-customer", lease: UIOperationLeaseRegistry().acquire(uid: "PDD-customer")
        )
        XCTAssertEqual(result, .failed("未找到可转移的客服账号"))
        XCTAssertTrue(clicker.clickedPoints.isEmpty)
        XCTAssertTrue(clicker.noReasonAnchors.isEmpty)
    }

    private func chatTree() -> PDDAXSemanticTree {
        tree([
            node(0, role: "AXWindow"),
            node(1, parent: 0, role: "AXGroup", classes: ["middle-panel"]),
            node(2, parent: 1, role: "AXStaticText", value: "转移会话",
                 frame: .init(x: 800, y: 100, width: 70, height: 24))
        ])
    }

    private func transferDialogTree(onlyMainAccount: Bool = false, includePreSales: Bool = false) -> PDDAXSemanticTree {
        var nodes = [
            node(0, role: "AXWindow"),
            node(1, parent: 0, role: "AXGroup", value: "转移会话"),
            node(2, parent: 1, role: "AXTextField", value: "请输入内容", settable: true),
            node(3, parent: 1, role: "AXTable"),
            node(20, parent: 3, role: "AXRow"),
            node(21, parent: 20, role: "AXStaticText", value: "主账号"),
            node(22, parent: 20, role: "AXGroup", value: "转移",
                 frame: .init(x: 500, y: 140, width: 48, height: 24))
        ]
        if onlyMainAccount { return tree(nodes) }
        nodes += [
            node(4, parent: 3, role: "AXRow"),
            node(5, parent: 4, role: "AXStaticText", value: "客服甲"),
            node(12, parent: 4, role: "AXStaticText", value: "售后After-salesservice"),
            node(6, parent: 4, role: "AXGroup", value: "转移",
                 frame: .init(x: 500, y: 180, width: 48, height: 24)),
            node(7, parent: 4, role: "AXGroup", value: "转移并微信通知"),
            node(8, parent: 3, role: "AXRow"),
            node(9, parent: 8, role: "AXStaticText", value: "客服乙"),
            node(13, parent: 8, role: "AXStaticText", value: "After-sales service"),
            node(10, parent: 8, role: "AXGroup", value: "转移",
                 frame: .init(x: 500, y: 220, width: 48, height: 24)),
            node(11, parent: 8, role: "AXGroup", value: "转移并微信通知")
        ]
        if includePreSales {
            nodes += [
                node(30, parent: 3, role: "AXRow"),
                node(31, parent: 30, role: "AXStaticText", value: "客服丙"),
                node(32, parent: 30, role: "AXStaticText", value: "售前"),
                node(33, parent: 30, role: "AXGroup", value: "转移",
                     frame: .init(x: 500, y: 260, width: 48, height: 24))
            ]
        }
        return tree(nodes)
    }

    private func tree(_ nodes: [PDDAXSemanticNode<AXElementToken>]) -> PDDAXSemanticTree {
        PDDAXSemanticTree(rootSnapshot: AXNodeSnapshot(role: "AXWindow"), nodes: nodes)
    }

    private func node(
        _ rawID: Int, parent: Int? = nil, role: String, value: String? = nil,
        classes: Set<String> = [], settable: Bool = false, frame: CGRect = .zero
    ) -> PDDAXSemanticNode<AXElementToken> {
        PDDAXSemanticNode(
            id: AXElementToken(rawValue: rawID),
            parentID: parent.map(AXElementToken.init(rawValue:)), role: role,
            value: value, title: nil, domIdentifier: nil, domClasses: classes,
            actionNames: [], isSettable: settable, frame: frame
        )
    }
}

@MainActor
private final class TransferBackendStub: PDDAXBackend {
    var foregroundPreparations = 0
    var onPrepare: (() -> Void)?
    var pressedIDs: [AXElementToken] = []
    var tree: PDDAXSemanticTree
    init(tree: PDDAXSemanticTree) { self.tree = tree }
    func prepareForeground() async throws { foregroundPreparations += 1; onPrepare?() }
    func readSemanticTree() throws -> PDDAXSemanticTree { tree }
    func performPress(_ id: AXElementToken) throws { pressedIDs.append(id) }
    func setValue(_ text: String, on id: AXElementToken) throws {}
    func value(of id: AXElementToken) throws -> String { "" }
}

@MainActor
private final class TransferOpenerStub: PDDConversationOpening {
    var tree: PDDAXSemanticTree
    private(set) var openedUIDs: [String] = []
    init(tree: PDDAXSemanticTree) { self.tree = tree }
    func openAndResolve(uid: String) async throws -> PDDAXSemanticTree {
        openedUIDs.append(uid)
        return tree
    }
}

@MainActor
private final class TransferClickerSpy: PDDTransferClicking, PDDTransferMenuSubmitting {
    var onClick: ((CGPoint) -> Void)?
    private let onSubmit: (Int) -> Void
    private(set) var clickedPoints: [CGPoint] = []
    private(set) var noReasonAnchors: [CGRect] = []
    init(onSubmit: @escaping (Int) -> Void = { _ in }) { self.onSubmit = onSubmit }
    func click(at point: CGPoint) throws { clickedPoints.append(point); onClick?(point) }
    func submit(uid: String, anchor: CGRect, lease: UIOperationLease) async throws {
        noReasonAnchors.append(anchor)
        onSubmit(noReasonAnchors.count)
    }
}
